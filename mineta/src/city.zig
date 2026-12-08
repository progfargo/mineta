//! A city's places, read from Overpass by the phone itself: what the server's
//! poi_lib job did, one request at a time and at the same pace.
//!
//! A position in no known city starts a discovery: the province around it is
//! looked up (is_in, admin_level 4) and stored with no places. A stored city
//! with no places, or with places a year old, is then built: the islands no road
//! reaches, then the ten categories, each answer kept a day in map.db so a
//! build cut short does not ask again. Once the places are stored the city's
//! buildings follow, tile by tile; each tile is stored as it comes, so the map
//! fills in as they arrive and a stopped app goes on from the next tile.
//! Parsing runs on a worker thread; the database is only touched here, on the
//! main thread.

const std = @import("std");
const dbm = @import("db");
const geo = @import("geo");
const poi = @import("poi");
const net = @import("net.zig");
const worker = @import("worker.zig");

const Allocator = std.mem.Allocator;

/// A city is built again after this long.
const refresh_after_s = 365 * 24 * 3600;
/// A category answer is good for a day.
const cache_max_age_s = 24 * 3600;
/// The islands (and the roads that reach them) are kept as long as the city's
/// data: a buildings download that runs over days does not ask for them again.
const island_max_age_s = refresh_after_s;
/// What the phone waits for one Overpass answer.
const client_timeout_ms = 200_000;
/// Between two category requests to the same public servers.
const request_gap_ms = 10_000;
const max_attempts = 3;
const retry_backoff_ms = 60_000;
/// After a build or a lookup failed, nothing is tried for this long.
const failure_pause_ms = 60_000;

const Phase = enum { idle, discover, islands, links, category, finish, buildings };

var db: *dbm.Db = undefined;
var map_db: *dbm.Db = undefined;

var phase: Phase = .idle;
/// The city being built.
var city_id: i64 = 0;
var city_box: dbm.Box = undefined;
var city_name_buf: [128]u8 = undefined;
var city_name: []const u8 = "";
var category: usize = 0;
/// The building tile being fetched, of building_tiles.
var building_tile: usize = 0;
var building_tiles: usize = 0;
/// The places are in; only the buildings are left (an app restarted midway).
var buildings_only = false;
/// One building tile's answer and cells; emptied for every tile.
var tile_arena: std.heap.ArenaAllocator = undefined;
var tile_cells: []const dbm.Place = &.{};

/// Where the discovery was asked from.
var discover_lat: f64 = 0;
var discover_lng: f64 = 0;

/// The request in the air: which mirror, which attempt, and when it may go.
var in_flight = false;
var mirror: usize = 0;
var attempt: usize = 1;
var send_at_ms: u32 = 0;
var last_category_request_ms: ?u32 = null;
var failed_at_ms: ?u32 = null;

/// Everything the build gathers lives here until the places are stored.
var build_arena: std.heap.ArenaAllocator = undefined;
/// The answer being parsed.
var data_arena: std.heap.ArenaAllocator = undefined;
var task: worker.Task = .{};
var islands: []const poi.Island = &.{};
var filter: poi.IslandFilter = .{};
var points: std.ArrayList(poi.Point) = .empty;
var parse_failed = false;
/// Why the worker could not read the answer.
var parse_error: ?anyerror = null;
var parse_data: []const u8 = "";
/// parse_data came from poiCache, not from a server.
var parse_from_cache = false;

/// Called after a city's places have been stored (the map repaints).
pub var on_built: ?*const fn () void = null;
/// Test: the last failure.
pub var last_error: []const u8 = "";

pub fn init(database: *dbm.Db, map_database: *dbm.Db) void {
    db = database;
    map_db = map_database;
    build_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    data_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    tile_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
}

pub fn deinit() void {
    task.wait();
    build_arena.deinit();
    data_arena.deinit();
    tile_arena.deinit();
}

pub fn busy() bool {
    return phase != .idle;
}

fn paused(now_ms: u32) bool {
    const f = failed_at_ms orelse return false;
    return now_ms -% f < failure_pause_ms;
}

/// A position no stored city covers: look its province up.
pub fn discover(lat: f64, lng: f64, now_ms: u32) void {
    if (phase != .idle or paused(now_ms)) return;
    city_name = "";
    net.info(source, "Looking up the city at {d:.4}, {d:.4}", .{ lat, lng });
    discover_lat = lat;
    discover_lng = lng;
    phase = .discover;
    mirror = 0;
    attempt = 1;
    send_at_ms = now_ms;
}

/// Builds the city most in need of it, if there is one. Old answers are
/// dropped first, as the server did before a job.
pub fn kick(now_ms: u32) void {
    if (phase != .idle or paused(now_ms)) return;
    map_db.poiCacheClear(dbm.now() - cache_max_age_s, dbm.now() - island_max_age_s) catch {};
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const due = db.cityNextToBuild(arena.allocator(), dbm.now() - refresh_after_s) catch return;
    const c = due orelse (db.cityBuildingsPending(arena.allocator()) catch return) orelse return;
    buildings_only = due == null;
    _ = build_arena.reset(.free_all);
    city_id = c.id;
    city_box = c.box();
    const n = @min(c.name.len, city_name_buf.len);
    @memcpy(city_name_buf[0..n], c.name[0..n]);
    city_name = city_name_buf[0..n];
    building_tiles = poi.buildingTileCount(city_box);
    building_tile = if (buildings_only) @intCast(@max(c.buildings_at, 0)) else 0;
    if (buildings_only) {
        net.info(source, "{s}: buildings download goes on at tile {d} of {d}", .{ city_name, building_tile + 1, building_tiles });
    } else if (c.last_update == 0) {
        net.info(source, "{s}: data download started", .{city_name});
    } else {
        net.info(source, "{s}: yearly data refresh started", .{city_name});
    }
    islands = &.{};
    filter = .{};
    points = .empty;
    category = 0;
    last_category_request_ms = null;
    startStep(.islands, now_ms);
}

fn startStep(p: Phase, now_ms: u32) void {
    phase = p;
    mirror = 0;
    attempt = 1;
    send_at_ms = now_ms;
    // A cached answer goes straight to parsing.
    const id = cacheId(build_arena.allocator()) orelse return;
    var tmp = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer tmp.deinit();
    const hit = map_db.poiCacheGet(tmp.allocator(), id) catch null;
    if (hit) |c| {
        const max_age_s: i64 = if (p == .islands or p == .links) island_max_age_s else cache_max_age_s;
        if (c.fetch_time >= dbm.now() - max_age_s) {
            net.info(source, "{s}: {s} taken from the phone (fetched {s})", .{ city_name, stepName(), if (max_age_s == cache_max_age_s) "in the last 24 hours" else "with the city's data" });
            _ = data_arena.reset(.free_all);
            parse_from_cache = true;
            parse(data_arena.allocator().dupe(u8, c.data) catch return fail("out of memory", now_ms));
            return;
        }
    }
    if (p == .category or p == .buildings) {
        if (last_category_request_ms) |t| send_at_ms = t +% request_gap_ms;
    }
}

/// The log's name for the city's work.
const source = "city build";

var step_name_buf: [64]u8 = undefined;

/// What the step fetches, for the log.
fn stepName() []const u8 {
    return switch (phase) {
        .discover => "the city boundary",
        .islands => "islands",
        .links => "island links",
        .category => poi.categories[category].name,
        .buildings => std.fmt.bufPrint(&step_name_buf, "buildings (tile {d} of {d})", .{ building_tile + 1, building_tiles }) catch "buildings",
        else => @tagName(phase),
    };
}

/// The cache row of the step's answer; null for steps that are not cached.
fn cacheId(a: Allocator) ?[]const u8 {
    return switch (phase) {
        .islands => poi.boxCacheId(a, "island", city_box) catch null,
        .links => poi.boxCacheId(a, "island_link", city_box) catch null,
        .category => poi.categoryCacheId(a, poi.categories[category], city_box) catch null,
        else => null,
    };
}

fn query(a: Allocator) ![]const u8 {
    return switch (phase) {
        .discover => poi.boundaryQuery(a, discover_lat, discover_lng),
        .islands => poi.islandQuery(a, city_box),
        .links => poi.islandLinkQuery(a, islands),
        .category => poi.categoryQuery(a, poi.categories[category], city_box),
        .buildings => poi.buildingQuery(a, poi.buildingTile(city_box, building_tile)),
        else => error.NoQuery,
    };
}

/// Overpass answers 200 even when the query ran out of time or memory; it says
/// so in a "remark" and the elements are cut short.
fn reportRemark(body: []const u8) void {
    const key = "\"remark\":";
    const at = std.mem.indexOf(u8, body, key) orelse return;
    var rest = std.mem.trimStart(u8, body[at + key.len ..], " \"");
    if (std.mem.indexOfScalar(u8, rest, '"')) |end| rest = rest[0..end];
    var buf: [320]u8 = undefined;
    const msg = std.fmt.bufPrint(&buf, "{s} HTTP 200, remark: {s}", .{ net.host(.build), rest[0..@min(rest.len, 250)] }) catch "remark";
    net.log(.@"error", "city build", msg);
}

fn fail(what: []const u8, now_ms: u32) void {
    last_error = what;
    var buf: [160]u8 = undefined;
    const who = if (city_name.len > 0) city_name else "City lookup";
    // The app's own state, not something an API said: an info line. The
    // error that caused it is logged above it as the server gave it.
    net.log(.info, source, std.fmt.bufPrint(&buf, "{s}: stopped at {s}; next try in a minute", .{ who, what }) catch what);
    failed_at_ms = now_ms;
    phase = .idle;
    in_flight = false;
    net.clear(.build);
}

/// One step of the work; called a few times a second.
pub fn tick(now_ms: u32) void {
    if (phase == .idle) {
        // After a failure the build starts again by itself once the pause is
        // over; otherwise only a new position (Hotspots) would start it.
        if (failed_at_ms != null and !paused(now_ms)) {
            failed_at_ms = null;
            kick(now_ms);
        }
        return;
    }
    if (task.busy()) {
        if (task.finished()) afterParse(now_ms);
        return;
    }
    if (in_flight) return collect(now_ms);
    if (@as(i32, @bitCast(now_ms -% send_at_ms)) < 0) return;
    send(now_ms);
}

fn send(now_ms: u32) void {
    var tmp = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer tmp.deinit();
    const a = tmp.allocator();
    const q = query(a) catch return fail("query", now_ms);
    const body = poi.formBody(a, q) catch return fail("query", now_ms);
    net.clear(.build);
    net.start(.build, .{ .url = poi.mirrors[mirror], .user_agent = poi.user_agent, .timeout_ms = client_timeout_ms, .body = body }, a);
    if (phase == .discover) {
        net.info(source, "Requesting the city boundary from {s}", .{net.host(.build)});
    } else {
        net.info(source, "{s}: requesting {s} from {s} (try {d})", .{ city_name, stepName(), net.host(.build), attempt });
    }
    if (phase == .category or phase == .buildings) last_category_request_ms = now_ms;
    in_flight = true;
}

fn collect(now_ms: u32) void {
    const st = net.state(.build);
    var ok = false;
    switch (st) {
        .pending, .idle => return,
        .failed => {},
        .done => |status| ok = status == 200,
    }
    in_flight = false;
    if (ok) {
        _ = data_arena.reset(.free_all);
        const body = net.take(.build, data_arena.allocator()) catch "";
        net.clear(.build);
        if (body.len == 0) net.reportAnswer(.build, null, body);
        if (body.len > 0) {
            // A remark means Overpass stopped midway (a timeout, out of
            // memory): the answer is partial, so the same request goes to the
            // next mirror and is tried again, never read or kept.
            if (poi.hasRemark(body)) {
                reportRemark(body);
                return nextMirror(now_ms);
            }
            // Kept in poiCache once it has been read (afterParse)
            parse_from_cache = false;
            return parse(body);
        }
    }
    net.clear(.build);
    nextMirror(now_ms);
}

/// The next mirror, and after the last one another round after a pause: three
/// rounds for a category, one for everything else (the server's requestAny).
fn nextMirror(now_ms: u32) void {
    mirror += 1;
    if (mirror < poi.mirrors.len) {
        send_at_ms = now_ms;
        return;
    }
    mirror = 0;
    if ((phase != .category and phase != .buildings) or attempt >= max_attempts) return fail(@tagName(phase), now_ms);
    send_at_ms = now_ms +% @as(u32, @intCast(attempt)) * retry_backoff_ms;
    attempt += 1;
}

fn parse(data: []const u8) void {
    parse_failed = false;
    parse_error = null;
    parse_data = data;
    if (phase == .discover) return parseBoundaryNow();
    runParse();
}

/// Parses on the worker; where no thread can be made, here and now.
fn runParse() void {
    if (task.start(parseWork, .{phase})) return;
    parseWork(phase);
    afterParse(send_at_ms);
}

/// The boundary answer is a few hundred bytes: no thread for it.
fn parseBoundaryNow() void {
    var tmp = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer tmp.deinit();
    const b = poi.parseBoundary(tmp.allocator(), parse_data) catch null;
    const now_ms = send_at_ms;
    if (b) |found| {
        db.cityInsert(found.name, found.box) catch return fail("city insert", now_ms);
        net.info(source, "Found {s}", .{found.name});
        phase = .idle;
        // No one starts a build by hand any more: the new city is built next.
        return kick(now_ms);
    }
    // A mirror that answers with something unreadable is passed over; an
    // answer with no boundary in it is final.
    if (std.mem.indexOf(u8, parse_data, "\"elements\"") == null) {
        net.reportAnswer(.build, null, parse_data);
        return nextMirror(now_ms);
    }
    fail("no administrative boundary here", now_ms);
}

/// On the worker thread: reads build_arena-owned state the main thread leaves
/// alone while the task runs.
fn parseWork(p: Phase) void {
    const a = build_arena.allocator();
    switch (p) {
        .islands => islands = poi.parseIslands(a, parse_data) catch |err| {
            parse_error = err;
            parse_failed = true;
            return;
        },
        .links => {
            const links = poi.parseWayGeometry(a, parse_data) catch |err| {
                parse_error = err;
                parse_failed = true;
                return;
            };
            filter = poi.IslandFilter.init(a, islands, links) catch |err| {
                parse_error = err;
                parse_failed = true;
                return;
            };
        },
        .category => {
            const part = poi.parseCategory(a, parse_data, category, &filter) catch |err| {
                parse_error = err;
                parse_failed = true;
                return;
            };
            points.appendSlice(a, part) catch |err| {
                parse_error = err;
                parse_failed = true;
            };
        },
        .buildings => {
            _ = tile_arena.reset(.retain_capacity);
            tile_cells = poi.parseBuildings(tile_arena.allocator(), parse_data, poi.buildingTile(city_box, building_tile), &filter) catch |err| {
                parse_error = err;
                parse_failed = true;
                return;
            };
        },
        .finish => {
            const collapsed = poi.collapseOffices(a, points.items, city_box) catch |err| {
                parse_error = err;
                parse_failed = true;
                return;
            };
            poi.fillHours(a, collapsed, city_box) catch |err| {
                parse_error = err;
                parse_failed = true;
                return;
            };
            points = .fromOwnedSlice(collapsed);
        },
        else => {},
    }
}

fn afterParse(now_ms: u32) void {
    if (parse_failed) net.reportAnswer(.build, parse_error, parse_data);
    // Only an answer that could be read is kept for a day; one that cannot
    // (a server's error page sent as HTTP 200) is dropped, cached or not, so
    // the next try asks a server again.
    var id_buf: [256]u8 = undefined;
    var id_alloc = std.heap.FixedBufferAllocator.init(&id_buf);
    if (cacheId(id_alloc.allocator())) |id| {
        if (parse_failed) {
            map_db.poiCacheDelete(id) catch {};
        } else if (!parse_from_cache) {
            map_db.poiCachePut(id, dbm.now(), parse_data) catch {};
        }
    }
    _ = data_arena.reset(.free_all);
    parse_data = "";
    if (parse_failed) return fail(@tagName(phase), now_ms);
    switch (phase) {
        .islands => {
            if (islands.len == 0) return afterIslands(now_ms);
            startStep(.links, now_ms);
        },
        .links => afterIslands(now_ms),
        .category => {
            net.info(source, "{s}: {s} read, {d} places so far", .{ city_name, stepName(), points.items.len });
            category += 1;
            if (category < poi.categories.len) return startStep(.category, now_ms);
            phase = .finish;
            runParse();
        },
        .finish => store(now_ms),
        .buildings => storeBuildings(now_ms),
        else => {},
    }
}

/// The shore is known: the places next, or straight on to the buildings.
fn afterIslands(now_ms: u32) void {
    if (buildings_only) return startStep(.buildings, now_ms);
    startCategories(now_ms);
}

fn storeBuildings(now_ms: u32) void {
    const tile = poi.buildingTile(city_box, building_tile);
    const last = building_tile + 1 >= building_tiles;
    const next: i64 = if (last) -1 else @intCast(building_tile + 1);
    db.cityAddBuildings(city_id, poi.residents, tile, tile_cells, next) catch return fail("store buildings", now_ms);
    net.info(source, "{s}: {s} read, {d} cells", .{ city_name, stepName(), tile_cells.len });
    tile_cells = &.{};
    _ = tile_arena.reset(.free_all);
    if (on_built) |f| f();
    if (!last) {
        building_tile += 1;
        return startStep(.buildings, now_ms);
    }
    net.info(source, "{s}: buildings done", .{city_name});
    _ = build_arena.reset(.free_all);
    phase = .idle;
    failed_at_ms = null;
}

fn startCategories(now_ms: u32) void {
    category = 0;
    startStep(.category, now_ms);
}

fn store(now_ms: u32) void {
    if (points.items.len == 0) return fail("nothing in this city to work from", now_ms);
    const a = build_arena.allocator();
    const places = a.alloc(dbm.Place, points.items.len) catch return fail("out of memory", now_ms);
    for (points.items, places) |p, *q| q.* = .{
        .lat = p.lat,
        .lng = p.lng,
        .category = poi.categories[p.category].name,
        .open_hour = p.open,
        .close_hour = p.close,
    };
    db.cityReplacePlaces(city_id, places, dbm.now()) catch return fail("store", now_ms);
    net.info(source, "{s}: data refreshed, {d} places stored", .{ city_name, places.len });
    points = .empty;
    if (on_built) |f| f();
    // The shore filter stays in build_arena for the buildings, which follow.
    building_tile = 0;
    net.info(source, "{s}: buildings download started, {d} tiles", .{ city_name, building_tiles });
    startStep(.buildings, now_ms);
}

/// Test: runs the work to the end, answering every request at once.
pub fn testRun() void {
    var guard: usize = 0;
    var now: u32 = 1;
    while (phase != .idle and guard < 10_000) : (guard += 1) {
        tick(now);
        while (task.busy() and !task.done.load(.acquire)) std.Thread.yield() catch {};
        now +%= 61_000;
    }
}
