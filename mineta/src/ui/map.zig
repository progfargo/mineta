//! The Hotspots map: a greyscaled OSM basemap, the density painted over it, the
//! radar when asked for, and the markers - the driver's saved pins, the point
//! they tapped, the waiting spots worked out around it and the blue dot.
//!
//! Everything here outlives the page: the view, the tapped point, the spots and
//! the two switches stand while the driver looks at another page and are back
//! when they return. Only Centre clears them.
//!
//! OSM tiles are kept a week in map.db, at most two requests run at once and the
//! attribution stays on screen: tile.openstreetmap.org's usage policy.

const std = @import("std");
const lv = @import("lvgl");
const dbm = @import("db");
const geo = @import("geo");
const poi = @import("poi");
const heat = @import("heat");
const net = @import("../net.zig");
const kit = @import("kit.zig");
const rain = @import("rain.zig");
const ui = @import("../ui.zig");

const Obj = kit.Obj;

// src/lv_helpers.c
extern fn mineta_png_decode(data: [*]const u8, len: usize, w: *c_uint, h: *c_uint) ?[*]u8;
extern fn mineta_png_free(p: ?[*]u8) void;
extern fn mineta_tile_new(bgra: [*]const u8, w: c_int, h: c_int) ?*anyopaque;
extern fn mineta_tile_new_alpha(bgra: [*]const u8, w: c_int, h: c_int) ?*anyopaque;
extern fn mineta_tile_free(t: ?*anyopaque) void;
extern fn mineta_draw_tile(layer: ?*lv.lv_layer_t, t: ?*anyopaque, x: c_int, y: c_int, w: c_int, h: c_int, smooth: c_int) void;
extern fn mineta_draw_line(layer: ?*lv.lv_layer_t, x1: f32, y1: f32, x2: f32, y2: f32, width: c_int, color: u32, opa: c_int) void;
extern fn mineta_draw_disc(layer: ?*lv.lv_layer_t, cx: c_int, cy: c_int, radius: c_int, border: c_int, fill: u32, fill_opa: c_int, border_color: u32, shadow: c_int) void;
extern fn mineta_draw_glyph(layer: ?*lv.lv_layer_t, text: [*:0]const u8, cx: c_int, cy: c_int, font: ?*const lv.lv_font_t, color: u32, opa: c_int) void;
extern fn mineta_font_height(font: ?*const lv.lv_font_t) c_int;

const tile_url = "https://tile.openstreetmap.org";
const tile_timeout_ms = 15_000;
const tile_max_age_s = 7 * 24 * 3600;
const tile_retry_ms = 30_000;
/// Decoded tiles kept in memory.
const tile_slots = 20;
const heat_slots = 20;
/// How many levels away an old tile may be shown until the new one arrives.
const other_level_max = 3;

/// Where Centre goes, and where the map opens until the driver is found.
const center_zoom = 16;

const pin_color = 0x2A81CB;
const success_color = kit.color_success;
const me_color = kit.color_primary;
const background = 0xDDDDDD;

pub const user_agent = "mineta/1.0 (Android)";

pub const Spot = struct { lat: f64, lng: f64, bearing: i64 };
pub const Pin = struct { lat: f64, lng: f64 };

pub const Listener = struct {
    pick: *const fn (lat: f64, lng: f64) void,
    clear_pick: *const fn () void,
    spot: *const fn (index: usize) void,
    saved: *const fn (index: usize) void,
    best: *const fn () void,
    add: *const fn () void,
    locate: *const fn () void,
};

// --- State that outlives the page ---------------------------------------------

pub var view: geo.View = .{};
/// The map has been put on the driver once; later fixes leave it alone.
var centered_on_user = false;
/// The point the driver tapped.
pub var pick: ?geo.LatLng = null;
var spots_buf: [3]Spot = undefined;
pub var spots: []const Spot = &.{};
/// Saved pins start hidden: they sit over the colours being read.
pub var saved_visible = false;
var pins: []const Pin = &.{};
var pins_arena: ?std.heap.ArenaAllocator = null;
/// The last fix, drawn as the blue dot.
pub var me: ?geo.LatLng = null;
var best_busy = false;

var obj: Obj = null;
var listener: ?Listener = null;
var best_btn: Obj = null;
var saved_btn: Obj = null;
var rain_btn: Obj = null;

// --- Tile store ---------------------------------------------------------------

const Tile = struct {
    z: i32 = -1,
    x: i32 = 0,
    y: i32 = 0,
    image: ?*anyopaque = null,
    pixels: []u8 = &.{},
    used: u32 = 0,
};
var tiles: [tile_slots]Tile = @splat(.{});
var use_counter: u32 = 0;

const Key = struct { z: i32, x: i32, y: i32 };
const Fetch = struct { key: ?Key = null };
var fetches: [2]Fetch = .{ .{}, .{} };
const fetch_slots = [2]net.Slot{ .tile0, .tile1 };

/// Recent failures: not asked again and again while there is no network.
const failed_slots = 16;
var failed: [failed_slots]struct { key: Key, at_ms: u32 } = @splat(.{ .key = .{ .z = -1, .x = 0, .y = 0 }, .at_ms = 0 });
var failed_next: usize = 0;

var timer: ?*lv.lv_timer_t = null;

fn sameKey(a: Key, b: Key) bool {
    return a.z == b.z and a.x == b.x and a.y == b.y;
}

fn findTile(k: Key) ?*Tile {
    for (&tiles) |*t| {
        if (t.image != null and t.z == k.z and t.x == k.x and t.y == k.y) return t;
    }
    return null;
}

fn isVisible(z: i32, x: i32, y: i32) bool {
    if (z != view.zoom) return false;
    const r = view.tileRange();
    return x >= r.x0 and x <= r.x1 and y >= r.y0 and y <= r.y1;
}

fn freeTile(t: *Tile) void {
    mineta_tile_free(t.image);
    std.heap.page_allocator.free(t.pixels);
    t.* = .{};
}

fn slotForNew() *Tile {
    var best = &tiles[0];
    for (&tiles) |*t| {
        if (t.image == null) return t;
        const tv = isVisible(t.z, t.x, t.y);
        if (!tv and (isVisible(best.z, best.x, best.y) or t.used < best.used)) best = t;
    }
    freeTile(best);
    return best;
}

/// The basemap in grey, as the web drew it: grayscale(1) contrast(0.9)
/// brightness(1.06). The colours on the map are the density's alone.
fn grey(r: u8, g: u8, b: u8) u8 {
    const l = 0.2126 * @as(f64, @floatFromInt(r)) + 0.7152 * @as(f64, @floatFromInt(g)) + 0.0722 * @as(f64, @floatFromInt(b));
    const c = (l - 127.5) * 0.9 + 127.5;
    return @intFromFloat(std.math.clamp(c * 1.06, 0, 255));
}

/// Decodes the PNG, greys and enlarges it for the screen, and keeps it.
fn install(k: Key, png: []const u8) bool {
    var w: c_uint = 0;
    var h: c_uint = 0;
    const rgba = mineta_png_decode(png.ptr, png.len, &w, &h) orelse return false;
    defer mineta_png_free(rgba);
    if (w == 0 or h == 0) return false;
    const factor: usize = @intFromFloat(view.tile_scale);
    const out_w = @as(usize, w) * factor;
    const out_h = @as(usize, h) * factor;
    const pixels = std.heap.page_allocator.alloc(u8, out_w * out_h * 4) catch return false;
    scaleToBgra(pixels, out_w, out_h, rgba, w, h);
    const image = mineta_tile_new(pixels.ptr, @intCast(out_w), @intCast(out_h)) orelse {
        std.heap.page_allocator.free(pixels);
        return false;
    };
    const t = slotForNew();
    t.* = .{ .z = k.z, .x = k.x, .y = k.y, .image = image, .pixels = pixels, .used = use_counter };
    if (obj != null) _ = lv.lv_obj_invalidate(obj);
    return true;
}

/// Bilinear enlargement, greyed. The outer pixel repeats at the tile's edges.
fn scaleToBgra(out: []u8, out_w: usize, out_h: usize, src: [*]const u8, w: c_uint, h: c_uint) void {
    const sw: usize = w;
    const sh: usize = h;
    var i: usize = 0;
    for (0..out_h) |oy| {
        const fy = (@as(u32, @intCast(oy)) * 256 * @as(u32, @intCast(sh))) / @as(u32, @intCast(out_h));
        const y0: usize = fy >> 8;
        const y1 = @min(y0 + 1, sh - 1);
        const wy: u32 = fy & 255;
        for (0..out_w) |ox| {
            const fx = (@as(u32, @intCast(ox)) * 256 * @as(u32, @intCast(sw))) / @as(u32, @intCast(out_w));
            const x0: usize = fx >> 8;
            const x1 = @min(x0 + 1, sw - 1);
            const wx: u32 = fx & 255;
            var ch: [3]u32 = undefined;
            for (0..3) |c| {
                const a = @as(u32, src[(y0 * sw + x0) * 4 + c]);
                const b = @as(u32, src[(y0 * sw + x1) * 4 + c]);
                const d = @as(u32, src[(y1 * sw + x0) * 4 + c]);
                const e = @as(u32, src[(y1 * sw + x1) * 4 + c]);
                const top = a * (256 - wx) + b * wx;
                const bot = d * (256 - wx) + e * wx;
                ch[c] = (top * (256 - wy) + bot * wy) >> 16;
            }
            const g = grey(@intCast(ch[0]), @intCast(ch[1]), @intCast(ch[2]));
            out[i] = g;
            out[i + 1] = g;
            out[i + 2] = g;
            out[i + 3] = 255;
            i += 4;
        }
    }
}

fn recentlyFailed(k: Key) bool {
    const now = lv.lv_tick_get();
    for (failed) |f| {
        if (sameKey(f.key, k) and now -% f.at_ms < tile_retry_ms) return true;
    }
    return false;
}

fn markFailed(k: Key) void {
    failed[failed_next] = .{ .key = k, .at_ms = lv.lv_tick_get() };
    failed_next = (failed_next + 1) % failed_slots;
}

fn inFlight(k: Key) bool {
    for (fetches) |f| {
        if (f.key) |x| {
            if (sameKey(x, k)) return true;
        }
    }
    return false;
}

fn onTick(_: ?*lv.lv_timer_t) callconv(.c) void {
    collect();
    watchPosition();
    if (obj == null) return;
    // Nothing is decoded or asked for while the fingers move.
    if (pinching) return;
    loadVisible();
    paintHeat();
}

/// The blue dot follows the phone; the first fix puts the map on the driver
/// without changing the zoom.
fn watchPosition() void {
    const p = kit.position() orelse return;
    const moved = if (me) |m| m.lat != p.lat or m.lng != p.lng else true;
    if (!moved) return;
    me = .{ .lat = p.lat, .lng = p.lng };
    if (!centered_on_user) {
        centered_on_user = true;
        view.lat = p.lat;
        view.lng = p.lng;
    }
    if (obj != null) _ = lv.lv_obj_invalidate(obj);
    ui.hotspots.onPosition();
}

/// Takes finished requests: stores and decodes them.
fn collect() void {
    for (&fetches, fetch_slots) |*f, slot| {
        const k = f.key orelse continue;
        switch (net.state(slot)) {
            .pending, .idle => continue,
            .failed => markFailed(k),
            .done => |status| {
                if (status != 200) {
                    markFailed(k);
                } else {
                    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
                    defer arena.deinit();
                    const png = net.take(slot, arena.allocator()) catch &[_]u8{};
                    if (png.len > 0) {
                        ui.map_db.tilePut(k.z, k.x, k.y, dbm.now(), png) catch {};
                        if (!install(k, png)) markFailed(k);
                    } else {
                        markFailed(k);
                    }
                }
            },
        }
        net.clear(slot);
        f.key = null;
    }
}

/// The missing visible tile nearest the centre, from the cache or the
/// network. One decode per tick, so a drag does not stutter.
fn loadVisible() void {
    const r = view.tileRange();
    const cx = @divTrunc(r.x0 + r.x1, 2);
    const cy = @divTrunc(r.y0 + r.y1, 2);
    var best: ?Key = null;
    var best_d: i32 = std.math.maxInt(i32);
    var y = r.y0;
    while (y <= r.y1) : (y += 1) {
        var x = r.x0;
        while (x <= r.x1) : (x += 1) {
            const k: Key = .{ .z = view.zoom, .x = x, .y = y };
            if (findTile(k) != null or inFlight(k) or recentlyFailed(k)) continue;
            const d = @as(i32, @intCast(@abs(x - cx) + @abs(y - cy)));
            if (d < best_d) {
                best = k;
                best_d = d;
            }
        }
    }
    const k = best orelse return;

    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    if (ui.map_db.tileGet(a, k.z, k.x, k.y, dbm.now() - tile_max_age_s) catch null) |png| {
        if (install(k, png)) return;
    }
    for (&fetches, fetch_slots) |*f, slot| {
        if (f.key != null) continue;
        const url = std.fmt.allocPrint(a, "{s}/{d}/{d}/{d}.png", .{ tile_url, k.z, k.x, k.y }) catch return;
        f.key = k;
        net.clear(slot);
        net.start(slot, .{ .url = url, .user_agent = user_agent, .timeout_ms = tile_timeout_ms }, a);
        return;
    }
}

// --- Density tiles ------------------------------------------------------------
// Painted here from the places in the database, with the arithmetic the score
// uses. A tile is good for the hour it was painted in.

const HeatTile = struct {
    z: i32 = -1,
    x: i32 = 0,
    y: i32 = 0,
    hour: i64 = -1,
    generation: u32 = 0,
    /// Painted; image is null when there was nothing to paint.
    done: bool = false,
    image: ?*anyopaque = null,
    pixels: []u8 = &.{},
    used: u32 = 0,
};
var heat_tiles: [heat_slots]HeatTile = @splat(.{});
/// Moves on when a city's places change: every heat tile is stale then.
var heat_generation: u32 = 0;
var heat_acc: []f64 = &.{};
/// Test: the hour the map is painted at; null: the clock.
pub var test_hour: ?i64 = null;

pub fn currentHour() i64 {
    const t = dbm.now();
    return test_hour orelse poi.currentHour(t, kit.utcOffset(t));
}

/// A city's places were stored: paint again.
pub fn heatChanged() void {
    heat_generation +%= 1;
    if (obj != null) _ = lv.lv_obj_invalidate(obj);
}

fn findHeat(z: i32, x: i32, y: i32, hour: i64) ?*HeatTile {
    for (&heat_tiles) |*t| {
        if (t.done and t.z == z and t.x == x and t.y == y and t.hour == hour and t.generation == heat_generation) return t;
    }
    return null;
}

fn freeHeat(t: *HeatTile) void {
    if (t.image != null) {
        mineta_tile_free(t.image);
        std.heap.page_allocator.free(t.pixels);
    }
    t.* = .{};
}

fn heatSlot() *HeatTile {
    var best = &heat_tiles[0];
    for (&heat_tiles) |*t| {
        if (!t.done) return t;
        const stale = t.generation != heat_generation;
        if (stale or (!isVisible(t.z, t.x, t.y) and (isVisible(best.z, best.x, best.y) or t.used < best.used))) best = t;
        if (stale) break;
    }
    freeHeat(best);
    return best;
}

/// One missing visible density tile per tick, nearest the centre first.
fn paintHeat() void {
    const hour = currentHour();
    const r = view.tileRange();
    const cx = @divTrunc(r.x0 + r.x1, 2);
    const cy = @divTrunc(r.y0 + r.y1, 2);
    var best: ?Key = null;
    var best_d: i32 = std.math.maxInt(i32);
    var y = r.y0;
    while (y <= r.y1) : (y += 1) {
        var x = r.x0;
        while (x <= r.x1) : (x += 1) {
            if (findHeat(view.zoom, x, y, hour) != null) continue;
            const d = @as(i32, @intCast(@abs(x - cx) + @abs(y - cy)));
            if (d < best_d) {
                best = .{ .z = view.zoom, .x = x, .y = y };
                best_d = d;
            }
        }
    }
    const k = best orelse return;
    paintHeatTile(k, hour);
}

fn paintHeatTile(k: Key, hour: i64) void {
    if (heat_acc.len == 0) heat_acc = std.heap.page_allocator.alloc(f64, heat.size * heat.size) catch return;
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const t = heatSlot();
    t.* = .{ .z = k.z, .x = k.x, .y = k.y, .hour = hour, .generation = heat_generation, .done = true, .used = use_counter };
    const tb = heat.tileBox(k.z, k.x, k.y);
    const places = ui.db.placesInBox(a, .{ .south = tb.south, .west = tb.west, .north = tb.north, .east = tb.east }) catch return;
    if (places.len == 0) return;
    var venues: std.ArrayList(heat.Venue) = .empty;
    for (places) |p| {
        const w = poi.weightOf(p, hour);
        if (w <= 0) continue;
        venues.append(a, .{ .lat = p.lat, .lng = p.lng, .weight = w }) catch return;
    }
    if (venues.items.len == 0) return;
    const pixels = std.heap.page_allocator.alloc(u8, heat.size * heat.size * 4) catch return;
    if (!heat.paint(venues.items, k.z, k.x, k.y, heat_acc, pixels)) {
        std.heap.page_allocator.free(pixels);
        return;
    }
    // RGBA -> BGRA, what LVGL's ARGB8888 is in memory.
    var i: usize = 0;
    while (i < pixels.len) : (i += 4) std.mem.swap(u8, &pixels[i], &pixels[i + 2]);
    t.image = mineta_tile_new_alpha(pixels.ptr, heat.size, heat.size) orelse {
        std.heap.page_allocator.free(pixels);
        return;
    };
    t.pixels = pixels;
    if (obj != null) _ = lv.lv_obj_invalidate(obj);
}

pub fn deinit() void {
    if (timer) |t| lv.lv_timer_delete(t);
    timer = null;
    for (&tiles) |*t| {
        if (t.image != null) freeTile(t);
    }
    for (&heat_tiles) |*t| freeHeat(t);
    if (heat_acc.len > 0) std.heap.page_allocator.free(heat_acc);
    heat_acc = &.{};
    if (pins_arena) |*p| p.deinit();
    pins_arena = null;
    pins = &.{};
}

/// Starts the clock that loads tiles and follows the position, before the map
/// is ever drawn: the first fix and the score above the map do not wait for it.
pub fn start() void {
    if (timer == null) timer = lv.lv_timer_create(onTick, 60, null);
}

// --- Object -------------------------------------------------------------------

var press_x: i32 = 0;
var press_y: i32 = 0;
var dragged = false;
/// While dragging, scaled tiles are drawn without smoothing, for speed.
var dragging = false;

/// The map fills what its page leaves it (a message box takes room from it).
fn onResize(e: ?*lv.lv_event_t) callconv(.c) void {
    const o: Obj = @ptrCast(lv.lv_event_get_target(e));
    view.w = @floatFromInt(lv.lv_obj_get_width(o));
    view.h = @floatFromInt(lv.lv_obj_get_height(o));
}

/// Builds the map in parent at this height.
pub fn create(parent: Obj, height: i32, l: Listener) Obj {
    obj = lv.lv_obj_create(parent);
    const o = obj;
    lv.lv_obj_remove_style_all(o);
    lv.lv_obj_set_size(o, lv.lv_pct(100), height);
    lv.lv_obj_set_style_bg_color(o, lv.lv_color_hex(background), 0);
    lv.lv_obj_set_style_bg_opa(o, lv.LV_OPA_COVER, 0);
    lv.lv_obj_set_scrollable(o, false);
    lv.lv_obj_set_scroll_chain(o, false);
    lv.lv_obj_set_clickable(o, true);
    lv.lv_obj_set_press_lock(o, true);
    _ = lv.lv_obj_add_event_cb(o, onDraw, lv.LV_EVENT_DRAW_MAIN, null);
    _ = lv.lv_obj_add_event_cb(o, onInput, lv.LV_EVENT_ALL, null);
    _ = lv.lv_obj_add_event_cb(o, onResize, lv.LV_EVENT_SIZE_CHANGED, null);

    listener = l;
    lv.lv_obj_update_layout(lv.lv_screen_active());
    view.tile_scale = @max(@round(@as(f64, kit.scale)), 1.0);
    view.w = @floatFromInt(lv.lv_obj_get_width(o));
    view.h = @floatFromInt(height);

    // Leaflet's zoom control, top left.
    const zoom = kit.box(o, lv.LV_FLEX_FLOW_COLUMN);
    lv.lv_obj_set_size(zoom, lv.LV_SIZE_CONTENT, lv.LV_SIZE_CONTENT);
    lv.lv_obj_set_pos(zoom, kit.dp(10), kit.dp(10));
    test_zoom_in = mapButton(zoom, lv.LV_SYMBOL_PLUS, onZoomIn, false);
    test_zoom_out = mapButton(zoom, lv.LV_SYMBOL_MINUS, onZoomOut, false);

    const edge = kit.dp(12);
    const step = kit.dp(kit.icon_btn + 14);
    test_locate = mapButton(o, kit.icon_location_arrow, onLocate, false);
    lv.lv_obj_align(test_locate, lv.LV_ALIGN_BOTTOM_LEFT, edge, -edge - kit.dp(14));
    best_btn = mapButton(o, kit.icon_taxi, onBest, false);
    lv.lv_obj_align(best_btn, lv.LV_ALIGN_BOTTOM_LEFT, edge, -edge - kit.dp(14) - step);
    test_add = mapButton(o, lv.LV_SYMBOL_PLUS, onAdd, true);
    lv.lv_obj_align(test_add, lv.LV_ALIGN_BOTTOM_RIGHT, -edge, -edge - kit.dp(14));
    saved_btn = mapButton(o, kit.icon_eye, onToggleSaved, false);
    lv.lv_obj_align(saved_btn, lv.LV_ALIGN_TOP_RIGHT, -edge, edge);
    rain_btn = mapButton(o, kit.icon_cloud_rain, onToggleRain, false);
    lv.lv_obj_align(rain_btn, lv.LV_ALIGN_TOP_RIGHT, -edge, edge + step);
    rain.attach(o);
    refreshButtons();

    const attribution = lv.lv_label_create(o);
    lv.lv_label_set_text(attribution, "© OpenStreetMap");
    lv.lv_obj_set_style_text_font(attribution, kit.font_small, 0);
    lv.lv_obj_set_style_bg_color(attribution, lv.lv_color_hex(0xFFFFFF), 0);
    lv.lv_obj_set_style_bg_opa(attribution, lv.LV_OPA_70, 0);
    lv.lv_obj_set_style_pad_hor(attribution, kit.dp(4), 0);
    lv.lv_obj_align(attribution, lv.LV_ALIGN_BOTTOM_RIGHT, 0, 0);

    start();
    return o;
}

/// A round map button (mapBtn); accent for the plus.
fn mapButton(parent: Obj, symbol: [*:0]const u8, cb: kit.Cb, accent: bool) Obj {
    const b = kit.iconButton(parent, symbol, cb, null, false);
    const size = kit.dp(kit.icon_btn + 8);
    lv.lv_obj_set_size(b, size, size);
    lv.lv_obj_set_style_radius(b, lv.LV_RADIUS_CIRCLE, 0);
    lv.lv_obj_set_style_text_font(b, kit.font_icon, 0);
    lv.lv_obj_set_style_shadow_width(b, kit.dp(6), 0);
    lv.lv_obj_set_style_shadow_opa(b, lv.LV_OPA_20, 0);
    if (accent) setAccent(b, true);
    return b;
}

fn setAccent(b: Obj, on: bool) void {
    lv.lv_obj_set_style_bg_color(b, lv.lv_color_hex(if (on) kit.color_primary else 0xFFFFFF), 0);
    lv.lv_obj_set_style_border_color(b, lv.lv_color_hex(if (on) kit.color_primary else 0xCCCCCC), 0);
    lv.lv_obj_set_style_text_color(b, lv.lv_color_hex(if (on) 0xFFFFFF else kit.color_text), 0);
}

fn setIcon(b: Obj, symbol: [*:0]const u8) void {
    if (b == null) return;
    lv.lv_label_set_text(lv.lv_obj_get_child(b, 0), symbol);
}

/// The buttons say what pressing them will do: an eye while the pins are
/// hidden, a crossed eye while they show; a raincloud while the radar is off, a
/// plain cloud while it is on. The car is accented while a point is picked.
fn refreshButtons() void {
    if (obj == null) return;
    setIcon(saved_btn, if (saved_visible) kit.icon_eye_slash else kit.icon_eye);
    setIcon(rain_btn, if (rain.on) kit.icon_cloud else kit.icon_cloud_rain);
    setIcon(best_btn, if (best_busy) kit.icon_spinner else kit.icon_taxi);
    if (best_btn != null) spin(lv.lv_obj_get_child(best_btn, 0), best_busy);
    setAccent(best_btn, pick != null);
}

/// Turns the icon round while the search runs (the web's fa-spin).
extern fn mineta_spin(obj: Obj, on: bool) void;

fn spin(label: Obj, on: bool) void {
    mineta_spin(label, on);
}

pub var test_zoom_in: Obj = null;
pub var test_zoom_out: Obj = null;
pub var test_locate: Obj = null;
pub var test_add: Obj = null;

pub fn testBestButton() Obj {
    return best_btn;
}

pub fn testSavedButton() Obj {
    return saved_btn;
}

pub fn testRainButton() Obj {
    return rain_btn;
}

pub fn invalidate() void {
    if (obj != null) _ = lv.lv_obj_invalidate(obj);
}

/// The driver's saved points, as pins.
pub fn setPins(list: []const Pin) void {
    if (pins_arena) |*p| p.deinit();
    pins_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    pins = pins_arena.?.allocator().dupe(Pin, list) catch &.{};
    invalidate();
}

/// The waiting spots worked out around the picked point; the map pans to the
/// best one.
pub fn setSpots(list: []const Spot) void {
    const n = @min(list.len, spots_buf.len);
    @memcpy(spots_buf[0..n], list[0..n]);
    spots = spots_buf[0..n];
    if (n > 0) {
        view.lat = list[0].lat;
        view.lng = list[0].lng;
    }
    invalidate();
}

pub fn setBestBusy(on: bool) void {
    best_busy = on;
    refreshButtons();
}

/// The point and the spots around it go.
pub fn clearPick() void {
    pick = null;
    spots = &.{};
    refreshButtons();
    invalidate();
}

// --- Pinch --------------------------------------------------------------------
// LVGL knows one finger; the platform layer (main.zig) passes two on. The map
// follows them and stays at the scale they leave it at.

var pinching = false;
var pinch_base: f64 = 0;
var pinch_zoom: f64 = 0;
var pinch_x: f64 = 0;
var pinch_y: f64 = 0;

/// Whether a screen point is on the map.
pub fn contains(x: i32, y: i32) bool {
    if (obj == null) return false;
    var area: lv.lv_area_t = undefined;
    _ = lv.lv_obj_get_coords(obj, &area);
    return x >= area.x1 and x <= area.x2 and y >= area.y1 and y <= area.y2;
}

fn localPoint(x: i32, y: i32) struct { x: f64, y: f64 } {
    var area: lv.lv_area_t = undefined;
    _ = lv.lv_obj_get_coords(obj, &area);
    return .{ .x = @floatFromInt(x - area.x1), .y = @floatFromInt(y - area.y1) };
}

pub fn pinchBegin(distance: f64, x: i32, y: i32) void {
    if (obj == null) return;
    const p = localPoint(x, y);
    pinching = true;
    pinch_base = distance;
    pinch_zoom = view.exactZoom();
    pinch_x = p.x;
    pinch_y = p.y;
    dragged = true;
}

pub fn pinchMove(distance: f64, x: i32, y: i32) void {
    if (!pinching or obj == null or pinch_base <= 0 or distance <= 0) return;
    const p = localPoint(x, y);
    view.pan(p.x - pinch_x, p.y - pinch_y);
    pinch_x = p.x;
    pinch_y = p.y;
    view.setZoomAt(pinch_zoom + std.math.log2(distance / pinch_base), p.x, p.y);
    _ = lv.lv_obj_invalidate(obj);
}

pub fn pinchEnd() void {
    if (!pinching) return;
    pinching = false;
    invalidate();
}

fn onZoomIn(_: ?*lv.lv_event_t) callconv(.c) void {
    view.zoomBy(1);
    invalidate();
}

fn onZoomOut(_: ?*lv.lv_event_t) callconv(.c) void {
    view.zoomBy(-1);
    invalidate();
}

/// Centre: back on the driver at street level, and the question dropped.
fn onLocate(_: ?*lv.lv_event_t) callconv(.c) void {
    clearPick();
    if (me) |m| {
        view.lat = m.lat;
        view.lng = m.lng;
        view.setZoom(center_zoom);
    }
    invalidate();
    if (listener) |l| l.locate();
}

fn onBest(_: ?*lv.lv_event_t) callconv(.c) void {
    if (best_busy) return;
    if (listener) |l| l.best();
}

fn onAdd(_: ?*lv.lv_event_t) callconv(.c) void {
    if (listener) |l| l.add();
}

fn onToggleSaved(_: ?*lv.lv_event_t) callconv(.c) void {
    saved_visible = !saved_visible;
    refreshButtons();
    invalidate();
}

fn onToggleRain(_: ?*lv.lv_event_t) callconv(.c) void {
    rain.toggle();
    refreshButtons();
    invalidate();
}

fn onInput(e: ?*lv.lv_event_t) callconv(.c) void {
    switch (lv.lv_event_get_code(e)) {
        lv.LV_EVENT_DELETE => {
            obj = null;
            listener = null;
            best_btn = null;
            saved_btn = null;
            rain_btn = null;
            rain.detach();
        },
        lv.LV_EVENT_PRESSED => {
            var p: lv.lv_point_t = undefined;
            lv.lv_indev_get_point(lv.lv_indev_active(), &p);
            press_x = p.x;
            press_y = p.y;
            dragged = false;
        },
        lv.LV_EVENT_PRESSING => {
            var p: lv.lv_point_t = undefined;
            lv.lv_indev_get_point(lv.lv_indev_active(), &p);
            if (pinching) {
                press_x = p.x;
                press_y = p.y;
                return;
            }
            const dx = p.x - press_x;
            const dy = p.y - press_y;
            // A trembling finger is a tap, not a drag.
            if (!dragged and @abs(dx) + @abs(dy) < kit.dp(6)) return;
            dragged = true;
            dragging = true;
            press_x = p.x;
            press_y = p.y;
            view.pan(@floatFromInt(dx), @floatFromInt(dy));
            _ = lv.lv_obj_invalidate(obj);
        },
        lv.LV_EVENT_RELEASED, lv.LV_EVENT_PRESS_LOST => {
            if (dragging) {
                dragging = false;
                _ = lv.lv_obj_invalidate(obj);
            }
        },
        lv.LV_EVENT_CLICKED => {
            if (dragged) return;
            var p: lv.lv_point_t = undefined;
            lv.lv_indev_get_point(lv.lv_indev_active(), &p);
            const lp = localPoint(p.x, p.y);
            handleTap(lp.x, lp.y);
        },
        else => {},
    }
}

fn near(lat: f64, lng: f64, x: f64, y: f64, r: f64) bool {
    return std.math.hypot(view.screenX(lng) - x, view.screenY(lat) - y) <= r;
}

/// The markers take the tap before the ground does, topmost first: a waiting
/// spot, the ring, a saved pin. The blue dot takes none.
fn handleTap(x: f64, y: f64) void {
    const l = listener orelse return;
    const r: f64 = @floatFromInt(markerRadius() + kit.dp(4));
    var i = spots.len;
    while (i > 0) {
        i -= 1;
        if (near(spots[i].lat, spots[i].lng, x, y, r)) return l.spot(i);
    }
    if (pick) |p| {
        if (near(p.lat, p.lng, x, y, r)) {
            clearPick();
            return l.clear_pick();
        }
    }
    if (saved_visible) {
        const ph: f64 = @floatFromInt(mineta_font_height(kit.font_icon));
        var j = pins.len;
        while (j > 0) {
            j -= 1;
            // The pin stands on its point: its middle is half a glyph above it.
            if (near(pins[j].lat, pins[j].lng, x, y + ph / 2, r)) return l.saved(j);
        }
    }
    const ground = view.pointAt(x, y);
    pick = ground;
    // The old spots belong to the old question.
    spots = &.{};
    refreshButtons();
    invalidate();
    l.pick(ground.lat, ground.lng);
}

fn markerRadius() i32 {
    return kit.dp(16);
}

fn onDraw(e: ?*lv.lv_event_t) callconv(.c) void {
    const layer = lv.lv_event_get_layer(e);
    var area: lv.lv_area_t = undefined;
    _ = lv.lv_obj_get_coords(obj, &area);
    const ox: f64 = @floatFromInt(area.x1);
    const oy: f64 = @floatFromInt(area.y1);
    use_counter +%= 1;

    const r = view.tileRange();
    if (!allVisibleLoaded(r)) drawOtherLevels(layer, area, ox, oy);
    const hour = currentHour();
    var ty = r.y0;
    while (ty <= r.y1) : (ty += 1) {
        var tx = r.x0;
        while (tx <= r.x1) : (tx += 1) {
            if (findTile(.{ .z = view.zoom, .x = tx, .y = ty })) |t| {
                t.used = use_counter;
                drawImage(layer, t.image, t.z, t.x, t.y, ox, oy);
            }
        }
    }
    ty = r.y0;
    while (ty <= r.y1) : (ty += 1) {
        var tx = r.x0;
        while (tx <= r.x1) : (tx += 1) {
            if (findHeat(view.zoom, tx, ty, hour)) |t| {
                t.used = use_counter;
                if (t.image != null) drawImage(layer, t.image, t.z, t.x, t.y, ox, oy);
            }
        }
    }

    // The radar sits over the density and under the markers.
    rain_layer = layer;
    rain_ox = ox;
    rain_oy = oy;
    rain.visible(drawRainTile);

    drawMarkers(layer, ox, oy);
}

fn drawMarkers(layer: ?*lv.lv_layer_t, ox: f64, oy: f64) void {
    if (me) |m| {
        const x: c_int = @intFromFloat(view.screenX(m.lng) + ox);
        const y: c_int = @intFromFloat(view.screenY(m.lat) + oy);
        mineta_draw_disc(layer, x, y, kit.dp(8), kit.dp(3), me_color, 230, me_color, 0);
    }
    if (saved_visible) {
        const ph = mineta_font_height(kit.font_icon);
        for (pins) |p| {
            const x: c_int = @intFromFloat(view.screenX(p.lng) + ox);
            const y: c_int = @intFromFloat(view.screenY(p.lat) + oy);
            mineta_draw_glyph(layer, kit.icon_pin, x, y - @divTrunc(ph, 2), kit.font_icon, pin_color, 153);
        }
    }
    const radius = markerRadius();
    if (pick) |p| {
        const x: c_int = @intFromFloat(view.screenX(p.lng) + ox);
        const y: c_int = @intFromFloat(view.screenY(p.lat) + oy);
        // A hole with a dot in it: the ground being asked about shows through.
        mineta_draw_disc(layer, x, y, radius + kit.dp(1), 0, 0xFFFFFF, 230, 0xFFFFFF, kit.dp(4));
        mineta_draw_disc(layer, x, y, radius, kit.dp(3), 0xFFFFFF, 64, kit.color_primary, 0);
        mineta_draw_disc(layer, x, y, kit.dp(4), 0, kit.color_primary, 255, kit.color_primary, 0);
    }
    var i = spots.len;
    while (i > 0) {
        i -= 1;
        const s = spots[i];
        const x: c_int = @intFromFloat(view.screenX(s.lng) + ox);
        const y: c_int = @intFromFloat(view.screenY(s.lat) + oy);
        const fill: u32 = if (i == 0) kit.color_primary else success_color;
        mineta_draw_disc(layer, x, y, radius, kit.dp(3), fill, 255, 0xFFFFFF, kit.dp(5));
        drawArrow(layer, @floatFromInt(x), @floatFromInt(y), @floatFromInt(s.bearing));
    }
}

/// The way to park: an arrow turned by the bearing (0 = north, clockwise).
fn drawArrow(layer: ?*lv.lv_layer_t, cx: f32, cy: f32, bearing: f32) void {
    const a = bearing * std.math.pi / 180.0;
    const dx = @sin(a);
    const dy = -@cos(a);
    const len: f32 = @floatFromInt(kit.dp(8));
    const head: f32 = @floatFromInt(kit.dp(5));
    const w = kit.dp(2);
    const tip_x = cx + dx * len;
    const tip_y = cy + dy * len;
    mineta_draw_line(layer, cx - dx * len, cy - dy * len, tip_x, tip_y, w, 0xFFFFFF, 255);
    // The two strokes of the head point back, 40 degrees either side.
    for ([_]f32{ 0.7, -0.7 }) |turn| {
        const side = a + std.math.pi + turn;
        mineta_draw_line(layer, tip_x, tip_y, tip_x + @sin(side) * head, tip_y - @cos(side) * head, w, 0xFFFFFF, 255);
    }
}

fn allVisibleLoaded(r: geo.TileRange) bool {
    var y = r.y0;
    while (y <= r.y1) : (y += 1) {
        var x = r.x0;
        while (x <= r.x1) : (x += 1) {
            if (findTile(.{ .z = view.zoom, .x = x, .y = y }) == null) return false;
        }
    }
    return true;
}

var rain_layer: ?*lv.lv_layer_t = null;
var rain_ox: f64 = 0;
var rain_oy: f64 = 0;

fn drawRainTile(image: ?*anyopaque, z: i32, x: i32, y: i32) void {
    drawImage(rain_layer, image, z, x, y, rain_ox, rain_oy);
}

/// Corners are rounded one by one, so no gap opens between neighbours.
fn drawImage(layer: ?*lv.lv_layer_t, image: ?*anyopaque, z: i32, tx: i32, ty: i32, ox: f64, oy: f64) void {
    const x0 = view.tileLeftAt(tx, z) + ox;
    const y0 = view.tileTopAt(ty, z) + oy;
    const x1 = view.tileLeftAt(tx + 1, z) + ox;
    const y1 = view.tileTopAt(ty + 1, z) + oy;
    const left: c_int = @intFromFloat(@floor(x0));
    const top: c_int = @intFromFloat(@floor(y0));
    mineta_draw_tile(layer, image, left, top, @as(c_int, @intFromFloat(@floor(x1))) - left, @as(c_int, @intFromFloat(@floor(y1))) - top, if (pinching or dragging) 0 else 1);
}

/// Until the new level arrives, nearby levels in memory are drawn scaled, the
/// nearest on top.
fn drawOtherLevels(layer: ?*lv.lv_layer_t, area: lv.lv_area_t, ox: f64, oy: f64) void {
    var distance: i32 = other_level_max;
    while (distance >= 1) : (distance -= 1) {
        for (&tiles) |*t| {
            if (t.image == null or @abs(t.z - view.zoom) != distance) continue;
            const x0 = view.tileLeftAt(t.x, t.z) + ox;
            const y0 = view.tileTopAt(t.y, t.z) + oy;
            const x1 = view.tileLeftAt(t.x + 1, t.z) + ox;
            const y1 = view.tileTopAt(t.y + 1, t.z) + oy;
            if (x1 < @as(f64, @floatFromInt(area.x1)) or x0 > @as(f64, @floatFromInt(area.x2)) or
                y1 < @as(f64, @floatFromInt(area.y1)) or y0 > @as(f64, @floatFromInt(area.y2))) continue;
            drawImage(layer, t.image, t.z, t.x, t.y, ox, oy);
        }
    }
}

/// Test: where a point is on the screen.
pub fn screenPoint(lat: f64, lng: f64) struct { x: i32, y: i32 } {
    var area: lv.lv_area_t = undefined;
    _ = lv.lv_obj_get_coords(obj, &area);
    return .{
        .x = area.x1 + @as(i32, @intFromFloat(view.screenX(lng))),
        .y = area.y1 + @as(i32, @intFromFloat(view.screenY(lat))),
    };
}

/// Test: painted density tiles with something on them.
pub fn paintedHeatTiles() usize {
    var n: usize = 0;
    for (heat_tiles) |t| {
        if (t.done and t.image != null) n += 1;
    }
    return n;
}

/// Test: paints every visible density tile now.
pub fn testPaintAll() void {
    var guard: usize = 0;
    while (guard < 64) : (guard += 1) paintHeat();
}
