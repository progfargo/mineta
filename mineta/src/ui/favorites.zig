//! Favorites: the driver's saved points, the ones worth driving to at this hour
//! first and then the nearest. Under each name: how far, what the ground is
//! worth now, and the stretch of the day it is worth driving to, with a star
//! when that stretch holds this hour.

const std = @import("std");
const lv = @import("lvgl");
const dbm = @import("db");
const geo = @import("geo");
const poi = @import("poi");
const kit = @import("kit.zig");
const map = @import("map.zig");
const hotspots = @import("hotspots.zig");
const ui = @import("../ui.zig");

const Obj = kit.Obj;

/// The list waits this many seconds for a fix.
const position_wait_tries = 60;

const Item = struct {
    loc: dbm.Location,
    score: f64,
    has_score: bool,
    window: ?poi.Window,
    dist: f64,
    has_dist: bool,

    fn openNow(it: Item, hour: i64) bool {
        const w = it.window orelse return false;
        return poi.windowHolds(w, hour);
    }
};

var items: []Item = &.{};
var wait_timer: ?*lv.lv_timer_t = null;
var wait_tries: usize = 0;

pub fn render() void {
    const a = kit.beginPage();
    stopWait();
    const here = map.me orelse return waitForPosition();

    const locs = ui.db.locationList(a) catch return kit.dbError();
    if (locs.len == 0) {
        kit.showStickyMsg(.info, "No locations yet. Add one from the map.");
        kit.flushPendingMsg();
        return;
    }
    const hour = map.currentHour();
    items = a.alloc(Item, locs.len) catch return;
    for (locs, items) |l, *it| {
        const places = ui.db.placesInBox(a, poi.kernelBox(l.lat, l.lng)) catch &.{};
        it.* = .{
            .loc = l,
            .score = poi.score(places, l.lat, l.lng, hour),
            .has_score = true,
            .window = poi.busyWindow(places, l.lat, l.lng),
            .dist = geo.haversineM(here.lat, here.lng, l.lat, l.lng) / 1000.0,
            .has_dist = true,
        };
    }
    const Ctx = struct { hour: i64 };
    std.sort.insertion(Item, items, Ctx{ .hour = hour }, struct {
        fn lt(c: Ctx, x: Item, y: Item) bool {
            const ox = x.openNow(c.hour);
            const oy = y.openNow(c.hour);
            if (ox != oy) return ox;
            return x.dist < y.dist;
        }
    }.lt);

    const list = kit.card(kit.page());
    for (items, 0..) |it, i| row(list, a, it, i, hour);
    kit.flushPendingMsg();
}

fn row(parent: Obj, a: kit.Allocator, it: Item, i: usize, hour: i64) void {
    const r = kit.box(parent, lv.LV_FLEX_FLOW_ROW);
    const left = kit.box(r, lv.LV_FLEX_FLOW_COLUMN);
    lv.lv_obj_set_width(left, 1);
    lv.lv_obj_set_flex_grow(left, 1);
    lv.lv_obj_set_style_pad_row(left, kit.dp(2), 0);
    const star = if (it.openNow(hour)) " *" else "";
    _ = kit.link(left, kit.zfmt(a, "{s}{s}", .{ it.loc.name, star }), onOpen, @ptrFromInt(i + 1));

    var parts: std.ArrayList(u8) = .empty;
    if (it.has_dist) parts.print(a, "{d:.1}km", .{it.dist}) catch {};
    if (it.has_score) parts.print(a, "{s}{d:.0}", .{ if (parts.items.len > 0) "-" else "", it.score }) catch {};
    if (it.window) |w| parts.print(a, "{s}{d:0>2}-{d:0>2}", .{ if (parts.items.len > 0) "-" else "", @as(u8, @intCast(w.from)), @as(u8, @intCast(w.to)) }) catch {};
    if (parts.items.len > 0) _ = kit.muted(left, kit.zfmt(a, "({s})", .{parts.items}));

    const id = kit.idPtr(it.loc.id);
    const btns = kit.box(r, lv.LV_FLEX_FLOW_ROW);
    lv.lv_obj_set_width(btns, lv.LV_SIZE_CONTENT);
    _ = kit.iconButton(btns, kit.icon_pen, onRename, id, false);
    _ = kit.iconButton(btns, kit.icon_share, onShare, id, false);
    _ = kit.iconButton(btns, kit.icon_trash, onDelete, id, false);
}

fn itemOf(e: ?*lv.lv_event_t) ?Item {
    const i = @intFromPtr(lv.lv_event_get_user_data(e));
    if (i == 0 or i > items.len) return null;
    return items[i - 1];
}

fn byId(id: i64) ?Item {
    for (items) |it| {
        if (it.loc.id == id) return it;
    }
    return null;
}

fn onOpen(e: ?*lv.lv_event_t) callconv(.c) void {
    const it = itemOf(e) orelse return;
    hotspots.openSaved(it.loc);
}

/// Name and a Google Maps link, through Android's share sheet.
fn onShare(e: ?*lv.lv_event_t) callconv(.c) void {
    const it = byId(kit.idOf(e)) orelse return;
    var buf: [512]u8 = undefined;
    const text = std.fmt.bufPrint(&buf, "{s}\nhttps://www.google.com/maps/search/?api=1&query={d:.6},{d:.6}", .{ it.loc.name, it.loc.lat, it.loc.lng }) catch return;
    kit.share(it.loc.name, text);
}

var delete_id: i64 = 0;

fn onDelete(e: ?*lv.lv_event_t) callconv(.c) void {
    const it = byId(kit.idOf(e)) orelse return;
    delete_id = it.loc.id;
    kit.confirm("Do you really want to delete this location?", kit.zfmt(kit.pageArena(), "Name: {s}", .{it.loc.name}), onDeleteYes);
}

fn onDeleteYes(e: ?*lv.lv_event_t) callconv(.c) void {
    kit.closeConfirm(e);
    ui.db.locationDelete(delete_id) catch return kit.dbError();
    kit.setPendingMsg(@intFromEnum(ui.Tab.favorites), .success, "Location has been deleted.");
    ui.refreshLater();
}

// --- Waiting for a fix

fn waitForPosition() void {
    wait_tries = 0;
    kit.showStickyMsg(.info, "Getting your location...");
    wait_timer = lv.lv_timer_create(onWait, 1000, null);
}

fn stopWait() void {
    if (wait_timer) |t| lv.lv_timer_delete(t);
    wait_timer = null;
}

fn onWait(_: ?*lv.lv_timer_t) callconv(.c) void {
    if (ui.currentPage() != .favorites) return stopWait();
    if (map.me != null) {
        stopWait();
        return ui.refresh();
    }
    wait_tries += 1;
    if (wait_tries < position_wait_tries) return;
    stopWait();
    kit.clearMsg();
    kit.showStickyMsg(.warning, "Your location is unknown, so distances cannot be shown.");
}

// --- Rename

var rename_id: i64 = 0;
var rename_old_buf: [128]u8 = undefined;
var rename_old: []const u8 = "";
var name_field: Obj = null;

fn onRename(e: ?*lv.lv_event_t) callconv(.c) void {
    const it = byId(kit.idOf(e)) orelse return;
    rename_id = it.loc.id;
    const n = @min(it.loc.name.len, rename_old_buf.len);
    @memcpy(rename_old_buf[0..n], it.loc.name[0..n]);
    rename_old = rename_old_buf[0..n];
    ui.push(.rename);
}

pub fn renderRename() void {
    const a = kit.beginPage();
    const c = kit.formHeader(kit.page(), "Rename", ui.onBack);
    name_field = kit.field(c, a, "Location name:", 100, rename_old);
    const btns = kit.buttonRow(c);
    _ = kit.defaultButton(btns, "Save", onSave, null);
    _ = kit.outlineButton(btns, "Cancel", ui.onBack, null, false);
    lv.lv_group_focus_obj(name_field);
}

fn onSave(_: ?*lv.lv_event_t) callconv(.c) void {
    const name = std.mem.trim(u8, kit.taText(name_field), " \t\r\n");
    if (name.len == 0) return kit.showMsg(.warning, "You have left one or more fields empty.");
    if (std.mem.eql(u8, name, rename_old)) return kit.showMsg(.warning, "You did not change the record.");
    ui.db.locationRename(rename_id, name) catch |err| switch (err) {
        error.Duplicate => return kit.showMsg(.warning, "You already have a location with this name."),
        else => return kit.dbError(),
    };
    kit.setPendingMsg(@intFromEnum(ui.Tab.favorites), .success, "Location has been renamed.");
    ui.popLater();
}

pub fn deinit() void {
    stopWait();
}
