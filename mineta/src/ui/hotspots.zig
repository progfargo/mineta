//! Hotspots: the map, the score line above it and the one line under it that
//! says what to do next, in whichever of three states the screen is in -
//! nothing chosen, a point chosen, spots worked out.
//!
//! Also here: the form that saves the picked point, and the return page a
//! waiting spot or a saved pin opens, which hands the drive to Google Maps.

const std = @import("std");
const lv = @import("lvgl");
const dbm = @import("db");
const geo = @import("geo");
const poi = @import("poi");
const spot = @import("spot");
const net = @import("../net.zig");
const worker = @import("../worker.zig");
const city = @import("../city.zig");
const kit = @import("kit.zig");
const map = @import("map.zig");
const ui = @import("../ui.zig");

const Obj = kit.Obj;

pub const no_point = "No point selected. Tap the map to choose one.";
pub const road_failed = "Road data could not be downloaded. Please try again.";
pub const no_spot = "No suitable waiting spot found nearby.";
pub const city_unknown = "This city is new to mineta. Its map is being worked out; check back later.";

const road_timeout_ms = 40_000;

// --- State that outlives the page ---------------------------------------------

/// What the ground in question is worth; null until there is a number.
var note_score: ?f64 = null;
/// The waiting spots on the map, with what the return page says about them.
const ShownSpot = struct { lat: f64, lng: f64, seconds: i64, bearing: i64, street_buf: [128]u8 = undefined, street_len: usize = 0 };
var shown: [spot.top_n]ShownSpot = undefined;
var shown_count: usize = 0;
/// The driver's saved points, in the order the pins were drawn.
var saved: []dbm.Location = &.{};
var saved_arena: ?std.heap.ArenaAllocator = null;
/// The city check runs once per visit to the page, when a fix is there.
var city_checked = false;

var score_label: Obj = null;
var note_label: Obj = null;

pub fn deinit() void {
    search_task.wait();
    if (saved_arena) |*a| a.deinit();
    saved_arena = null;
    search_arena.deinit();
}

pub fn init() void {
    search_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    city.on_built = onCityBuilt;
}

fn onCityBuilt() void {
    map.heatChanged();
    if (ui.currentPage() == .hotspots) refreshScore();
}

fn noteText(a: kit.Allocator) [*:0]const u8 {
    if (shown_count > 0) return kit.zfmt(a, "{d} waiting points on the map. Tap one to drive there.", .{shown_count});
    if (map.pick != null) return "Tap the car icon for the best waiting points here, or tap the ring to drop it.";
    return "Tap the map to choose a point, then tap the car icon for the best waiting points there.";
}

fn scoreText(a: kit.Allocator) [*:0]const u8 {
    const s = note_score orelse return "";
    const where = if (map.pick != null) "selected point score" else "current location point score";
    return kit.zfmt(a, "{s}: {d:.0}", .{ where, s });
}

/// Redraws the two lines; the map keeps the car button in step.
fn showNote() void {
    if (score_label == null) return;
    const a = kit.arenas[@intFromEnum(ui.Tab.hotspots)].allocator();
    lv.lv_label_set_text(score_label, scoreText(a));
    lv.lv_label_set_text(note_label, noteText(a));
}

pub fn render() void {
    const a = kit.beginPage();
    const tab = kit.page();
    lv.lv_obj_set_style_pad_row(tab, kit.dp(8), 0);

    score_label = kit.label(tab, "");
    lv.lv_obj_set_style_text_align(score_label, lv.LV_TEXT_ALIGN_RIGHT, 0);
    styleCaption(score_label);
    note_label = kit.label(tab, "");
    styleCaption(note_label);

    loadSaved();
    lv.lv_obj_update_layout(tab);
    const room = lv.lv_obj_get_content_height(tab) - lv.lv_obj_get_height(score_label) - lv.lv_obj_get_height(note_label) - 2 * kit.dp(8);
    const m = map.create(tab, @max(room, kit.dp(240)), .{
        .pick = onPick,
        .clear_pick = onClearPick,
        .spot = onSpotTap,
        .saved = onSavedTap,
        .best = onBest,
        .add = onAdd,
        .locate = onLocate,
    });
    lv.lv_obj_move_to_index(m, 1);
    // The note wraps to two lines on a phone and a message box may come and
    // go: the map takes whatever is left, so the page never scrolls.
    lv.lv_obj_set_flex_grow(m, 1);
    lv.lv_obj_set_style_min_height(m, kit.dp(240), 0);
    lv.lv_obj_update_layout(tab);
    _ = a;

    showNote();
    city_checked = false;
    onPosition();
    if (map.pick) |p| scoreFor(p.lat, p.lng);
    kit.flushPendingMsg();
}

fn styleCaption(l: Obj) void {
    lv.lv_obj_set_style_text_font(l, kit.font_small, 0);
    lv.lv_obj_set_style_text_color(l, lv.lv_color_hex(0x757575), 0);
}

fn loadSaved() void {
    if (saved_arena) |*x| x.deinit();
    saved_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    const a = saved_arena.?.allocator();
    saved = ui.db.locationList(a) catch &.{};
    const pins = a.alloc(map.Pin, saved.len) catch return;
    for (saved, pins) |s, *p| p.* = .{ .lat = s.lat, .lng = s.lng };
    map.setPins(pins);
}

/// A new fix: the score line for where the driver stands, and the city check.
pub fn onPosition() void {
    if (ui.currentPage() != .hotspots or score_label == null) return;
    const p = map.me orelse return;
    if (map.pick == null) scoreFor(p.lat, p.lng);
    if (!city_checked) {
        city_checked = true;
        cityCheck(p.lat, p.lng);
    }
}

fn refreshScore() void {
    if (map.pick) |p| return scoreFor(p.lat, p.lng);
    if (map.me) |m| scoreFor(m.lat, m.lng);
}

/// Whether there is a city here, and if it is ready. A position in no known
/// city starts the lookup; a known city without places is being built.
fn cityCheck(lat: f64, lng: f64) void {
    var tmp = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer tmp.deinit();
    const now = lv.lv_tick_get();
    const c = ui.db.cityFind(tmp.allocator(), lat, lng) catch return kit.dbError();
    const found = c orelse {
        city.discover(lat, lng, now);
        kit.showMsg(.info, city_unknown);
        return;
    };
    city.kick(now);
    if (found.last_update == 0) {
        kit.showMsg(.info, std.mem.span(kit.zfmt(kit.pageArena(), "{s} is being prepared. Check back later.", .{found.name})));
    }
}

/// The score of a point at this hour; nothing when no city holds it.
pub fn scoreAt(lat: f64, lng: f64) ?f64 {
    var tmp = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer tmp.deinit();
    const a = tmp.allocator();
    _ = (ui.db.cityFind(a, lat, lng) catch return null) orelse return null;
    return densityAt(a, lat, lng);
}

/// The density at a point at this hour, whether or not a city holds it.
fn densityAt(a: kit.Allocator, lat: f64, lng: f64) f64 {
    const places = ui.db.placesInBox(a, poi.kernelBox(lat, lng)) catch return 0;
    return poi.score(places, lat, lng, map.currentHour());
}

fn scoreFor(lat: f64, lng: f64) void {
    note_score = scoreAt(lat, lng);
    showNote();
}

fn forgetPick() void {
    note_score = null;
    shown_count = 0;
    showNote();
    if (map.me) |m| scoreFor(m.lat, m.lng);
}

fn onPick(lat: f64, lng: f64) void {
    shown_count = 0;
    note_score = null;
    showNote();
    scoreFor(lat, lng);
}

fn onClearPick() void {
    forgetPick();
}

fn onLocate() void {
    forgetPick();
}

// --- Waiting spots --------------------------------------------------------------
// The road tile comes from map.db or Overpass on the main thread; the graph and
// the search run on a worker.

var search_task: worker.Task = .{};
var search_arena: std.heap.ArenaAllocator = undefined;
var search_lat: f64 = 0;
var search_lng: f64 = 0;
var search_reach: f64 = 0;
var search_road: []const u8 = "";
/// A tile past its month, kept in case the network fails.
var search_stale: ?[]const u8 = null;
var search_result: []spot.Spot = &.{};
var search_failed = false;
var road_pending = false;
var poll_timer: ?*lv.lv_timer_t = null;

fn onBest() void {
    const p = map.pick orelse return kit.showMsg(.warning, no_point);
    if (busy()) return;
    _ = search_arena.reset(.free_all);
    const a = search_arena.allocator();
    search_lat = p.lat;
    search_lng = p.lng;
    search_reach = poi.callReach(densityAt(a, p.lat, p.lng));
    search_stale = null;
    map.setBestBusy(true);
    if (poll_timer == null) poll_timer = lv.lv_timer_create(onPoll, 50, null);

    const key = spot.tileKey(a, p.lat, p.lng) catch return finish(road_failed);
    if (ui.map_db.roadGet(a, key) catch null) |c| {
        // A stored server error page is not road data: asked for again
        if (!isOverpassAnswer(c.data)) {
            ui.map_db.roadDelete(key) catch {};
        } else if (dbm.now() - c.fetch_time < spot.cache_max_age_s) {
            net.info(road_source, "Road data {s} taken from the phone", .{key});
            return startSearch(c.data);
        }
        if (isOverpassAnswer(c.data)) search_stale = c.data;
    }
    const q = spot.roadQuery(a, p.lat, p.lng) catch return finish(road_failed);
    const body = poi.formBody(a, q) catch return finish(road_failed);
    net.clear(.road);
    net.start(.road, .{ .url = spot.road_url, .user_agent = poi.user_agent, .timeout_ms = road_timeout_ms, .body = body }, a);
    net.info(road_source, "Requesting road data {s} from {s}", .{ key, net.host(.road) });
    road_pending = true;
}

const road_source = "road data";

/// Whether a body is a whole Overpass answer: an error page has no elements,
/// and one that stopped midway carries a remark.
fn isOverpassAnswer(body: []const u8) bool {
    return std.mem.indexOf(u8, body, "\"elements\"") != null and !poi.hasRemark(body);
}

fn busy() bool {
    return road_pending or search_task.busy();
}

fn onPoll(_: ?*lv.lv_timer_t) callconv(.c) void {
    if (road_pending) {
        const st = net.state(.road);
        switch (st) {
            .pending, .idle => return,
            else => {},
        }
        road_pending = false;
        const a = search_arena.allocator();
        var data: ?[]const u8 = null;
        if (st == .done and st.done == 200) {
            const body = net.take(.road, a) catch "";
            if (body.len > 0) {
                const key = spot.tileKey(a, search_lat, search_lng) catch "";
                // Used and kept only when whole: not an error page sent as
                // HTTP 200, not an answer that stopped midway
                if (isOverpassAnswer(body)) {
                    data = body;
                    ui.map_db.roadPut(key, dbm.now(), body) catch {};
                    net.info(road_source, "Road data {s} downloaded, kept for 30 days", .{key});
                } else net.reportAnswer(.road, null, body);
            }
        }
        net.clear(.road);
        if (data == null and search_stale != null) net.info(road_source, "Download failed; using the older road data on the phone", .{});
        const road = data orelse search_stale orelse return finish(road_failed);
        return startSearch(road);
    }
    if (search_task.finished()) afterSearch();
}

/// Why the search could not use the road data.
var search_error: ?anyerror = null;

fn startSearch(road: []const u8) void {
    search_road = road;
    search_failed = false;
    search_error = null;
    if (!search_task.start(searchWork, .{})) {
        searchWork();
        afterSearch();
    }
}

/// On the worker: only the search arena and the search inputs are touched.
fn searchWork() void {
    const a = search_arena.allocator();
    const g = spot.buildGraph(a, search_road) catch |err| {
        search_error = err;
        search_failed = true;
        return;
    };
    search_result = spot.findSpots(a, &g, search_lat, search_lng, search_reach) catch |err| {
        search_error = err;
        search_failed = true;
        return;
    };
}

fn afterSearch() void {
    if (search_failed) {
        net.reportAnswer(.road, search_error, search_road);
        return finish(road_failed);
    }
    if (search_result.len == 0) return finish(no_spot);
    // The driver may have moved the question meanwhile: the answer is for a
    // point that is no longer asked about.
    const p = map.pick orelse return finish(null);
    if (p.lat != search_lat or p.lng != search_lng) return finish(null);
    var marks: [spot.top_n]map.Spot = undefined;
    shown_count = search_result.len;
    for (search_result, 0..) |s, i| {
        const street = if (s.street.len == 0) "unnamed road" else s.street;
        const n = @min(street.len, shown[i].street_buf.len);
        shown[i] = .{ .lat = s.lat, .lng = s.lng, .seconds = s.seconds, .bearing = s.bearing };
        @memcpy(shown[i].street_buf[0..n], street[0..n]);
        shown[i].street_len = n;
        marks[i] = .{ .lat = s.lat, .lng = s.lng, .bearing = s.bearing };
    }
    map.setSpots(marks[0..shown_count]);
    finish(null);
    showNote();
}

fn finish(msg: ?[]const u8) void {
    map.setBestBusy(false);
    if (msg) |m| {
        if (ui.currentPage() == .hotspots) kit.showMsg(.warning, m);
    }
}

/// Test: waits for the search to end.
pub fn testWaitSearch() void {
    var guard: usize = 0;
    while (busy() and guard < 100_000) : (guard += 1) {
        onPoll(null);
        if (search_task.busy()) {
            while (!search_task.done.load(.acquire)) std.Thread.yield() catch {};
        }
    }
}

// --- Return page ------------------------------------------------------------------

pub const Return = struct {
    lat: f64 = 0,
    lng: f64 = 0,
    name_buf: [128]u8 = undefined,
    name_len: usize = 0,
    score: f64 = 0,
    /// 1, 2 or 3 when it is a waiting spot.
    rank: usize = 0,
    seconds: i64 = 0,
    bearing: i64 = 0,
    placed: bool = false,
    street_buf: [128]u8 = undefined,
    street_len: usize = 0,

    fn name(r: *const Return) []const u8 {
        return r.name_buf[0..r.name_len];
    }

    fn street(r: *const Return) []const u8 {
        return r.street_buf[0..r.street_len];
    }
};

pub var ret: Return = .{};

/// A saved point opens the return page (from the map or the list).
pub fn openSaved(loc: dbm.Location) void {
    ret = .{ .lat = loc.lat, .lng = loc.lng, .score = scoreAt(loc.lat, loc.lng) orelse 0 };
    const n = @min(loc.name.len, ret.name_buf.len);
    @memcpy(ret.name_buf[0..n], loc.name[0..n]);
    ret.name_len = n;
    ui.push(.ret);
}

fn onSavedTap(i: usize) void {
    if (i >= saved.len) return;
    openSaved(saved[i]);
}

fn onSpotTap(i: usize) void {
    if (i >= shown_count) return;
    const s = &shown[i];
    ret = .{ .lat = s.lat, .lng = s.lng, .rank = i + 1, .seconds = s.seconds, .bearing = s.bearing, .placed = true };
    @memcpy(ret.street_buf[0..s.street_len], s.street_buf[0..s.street_len]);
    ret.street_len = s.street_len;
    @memcpy(ret.name_buf[0..s.street_len], s.street_buf[0..s.street_len]);
    ret.name_len = s.street_len;
    ui.push(.ret);
}

pub fn renderReturn() void {
    const a = kit.beginPage();
    const c = kit.formHeader(kit.page(), "Return", ui.onBack);
    const r = &ret;
    if (r.rank > 0) {
        _ = kit.infoRow(c, "Waiting spot:", kit.zfmt(a, "#{d}", .{r.rank}));
        _ = kit.infoRow(c, "Average exit:", kit.zfmt(a, "~{d} s", .{r.seconds}));
    } else {
        _ = kit.infoRow(c, "Going back to:", kit.dupz(a, r.name()));
    }
    if (r.score > 0) _ = kit.infoRow(c, "Score:", kit.zfmt(a, "{d:.0}", .{r.score}));
    if (r.street_len > 0) _ = kit.infoRow(c, "Street:", kit.dupz(a, r.street()));
    if (r.placed) _ = kit.label(c, kit.zfmt(a, "Park facing {s}.", .{spot.compassWord(r.bearing)}));

    const btns = kit.box(c, lv.LV_FLEX_FLOW_COLUMN);
    const direct = kit.button(btns, "Return immediately", onReturnDirect, null);
    lv.lv_obj_set_width(direct, lv.lv_pct(100));
    const listening = kit.outlineButton(btns, "Return listening for calls", onReturnListening, null, false);
    lv.lv_obj_set_width(listening, lv.lv_pct(100));
}

fn onReturnDirect(_: ?*lv.lv_event_t) callconv(.c) void {
    openReturn(false);
}

fn onReturnListening(_: ?*lv.lv_event_t) callconv(.c) void {
    openReturn(true);
}

/// Hands the drive to Google Maps: it knows the traffic and the one-way
/// streets. Listening for calls keeps off the motorways, where a call cannot
/// be taken. Then back to the map or the list the page came from.
fn openReturn(listening: bool) void {
    var buf: [256]u8 = undefined;
    const url = std.fmt.bufPrint(&buf, "https://www.google.com/maps/dir/?api=1&destination={d:.6},{d:.6}&travelmode=driving{s}", .{
        ret.lat, ret.lng, if (listening) "&avoid=highways" else "",
    }) catch return;
    kit.openUrl(url);
    ui.popLater();
}

// --- Add a point --------------------------------------------------------------------

var add_lat: f64 = 0;
var add_lng: f64 = 0;
var name_field: Obj = null;

fn onAdd() void {
    const p = map.pick orelse return kit.showMsg(.warning, no_point);
    add_lat = p.lat;
    add_lng = p.lng;
    ui.push(.add);
}

pub fn renderAdd() void {
    const a = kit.beginPage();
    const c = kit.formHeader(kit.page(), "Add point", ui.onBack);
    name_field = kit.field(c, a, "Location name:", 100, "");
    const btns = kit.buttonRow(c);
    _ = kit.defaultButton(btns, "Save", onSave, null);
    _ = kit.outlineButton(btns, "Cancel", ui.onBack, null, false);
    lv.lv_group_focus_obj(name_field);
}

fn onSave(_: ?*lv.lv_event_t) callconv(.c) void {
    const name = std.mem.trim(u8, kit.taText(name_field), " \t\r\n");
    if (name.len == 0) return kit.showMsg(.warning, "You have left one or more fields empty.");
    ui.db.locationInsert(name, add_lat, add_lng) catch |err| switch (err) {
        error.Duplicate => return kit.showMsg(.warning, "You already have a location with this name."),
        else => return kit.dbError(),
    };
    kit.setPendingMsg(@intFromEnum(ui.Tab.favorites), .success, "Location has been saved.");
    ui.popThenShowLater(.favorites);
}
