//! Rain: the radar's latest picture, in one blue, over the density. Off to
//! begin with; the driver asks for it. It is not in the score and does not move
//! it: the driver reads the two together and decides.
//!
//! Source RainViewer: the latest past frame only, drawn from zoom 7 at the
//! closest. Where the radar sees nothing the tile is empty.

const std = @import("std");
const lv = @import("lvgl");
const dbm = @import("db");
const geo = @import("geo");
const net = @import("../net.zig");
const kit = @import("kit.zig");
const map = @import("map.zig");

extern fn mineta_png_decode(data: [*]const u8, len: usize, w: *c_uint, h: *c_uint) ?[*]u8;
extern fn mineta_png_free(p: ?[*]u8) void;
extern fn mineta_tile_new_alpha(bgra: [*]const u8, w: c_int, h: c_int) ?*anyopaque;
extern fn mineta_tile_free(t: ?*anyopaque) void;

const index_url = "https://api.rainviewer.com/public/weather-maps.json";
const timeout_ms = 15_000;
/// The frame is asked for again after this long; the source moves every ten minutes.
const index_max_age_s = 5 * 60;
const tile_slots = 24;
/// The closest level the source draws; past it comes a picture of a refusal.
const max_zoom = 7;
/// Alpha below this is a smear, not weather.
const floor_alpha = 96;
/// The refusal picture is drawn in pure black, which the radar's scale has none of.
const refusal_pixels = 1000;
const rain_r = 0x1c;
const rain_g = 0x6e;
const rain_b = 0xa8;
const rain_a = 110;

pub var on = false;

const Tile = struct {
    z: i32 = 0,
    x: i32 = 0,
    y: i32 = 0,
    /// An empty or unreadable tile has no image and is not asked for again.
    used: bool = false,
    image: ?*anyopaque = null,
    pixels: []u8 = &.{},
};

var frame_buf: [256]u8 = undefined;
/// host + path of the latest frame; empty until the index is read.
var frame: []const u8 = "";
var read_at: i64 = 0;
var index_pending = false;
var tiles: [tile_slots]Tile = @splat(.{});
var pending: ?Tile = null;
var timer: ?*lv.lv_timer_t = null;
var map_obj: kit.Obj = null;

const IndexJson = struct {
    host: []const u8,
    radar: struct { past: []const struct { path: []const u8 } },
};

fn sourceZoom() i32 {
    return @min(map.view.zoom, max_zoom);
}

fn sourceRange() geo.TileRange {
    var v = map.view;
    const z = sourceZoom();
    v.tile_scale = v.pixelScale() * std.math.pow(f64, 2.0, @floatFromInt(v.zoom - z));
    v.gesture = 1;
    v.zoom = z;
    return v.tileRange();
}

fn findTile(z: i32, x: i32, y: i32) ?*Tile {
    for (&tiles) |*t| {
        if (t.used and t.z == z and t.x == x and t.y == y) return t;
    }
    return null;
}

fn clearTiles() void {
    for (&tiles) |*t| {
        if (t.image != null) {
            mineta_tile_free(t.image);
            std.heap.page_allocator.free(t.pixels);
        }
        t.* = .{};
    }
}

fn nextMissing() ?Tile {
    if (frame.len == 0) return null;
    const r = sourceRange();
    const z = sourceZoom();
    var y = r.y0;
    while (y <= r.y1) : (y += 1) {
        var x = r.x0;
        while (x <= r.x1) : (x += 1) {
            if (findTile(z, x, y) == null) return .{ .z = z, .x = x, .y = y };
        }
    }
    return null;
}

fn slotForNew() *Tile {
    var t = &tiles[0];
    for (&tiles) |*s| {
        if (!s.used) {
            t = s;
            break;
        }
    } else {
        // Full: drop the oldest, which went in first.
        t = &tiles[next_evict];
        next_evict = (next_evict + 1) % tile_slots;
    }
    if (t.image != null) {
        mineta_tile_free(t.image);
        std.heap.page_allocator.free(t.pixels);
    }
    t.* = .{};
    return t;
}
var next_evict: usize = 0;

/// Everywhere the source paints is one blue: rain or no rain.
fn install(k: Tile, png: []const u8) void {
    const t = slotForNew();
    t.* = k;
    t.used = true;
    var w: c_uint = 0;
    var h: c_uint = 0;
    const rgba = mineta_png_decode(png.ptr, png.len, &w, &h) orelse return;
    defer mineta_png_free(rgba);
    const count = @as(usize, w) * h;
    if (count == 0) return;
    var black: usize = 0;
    var any = false;
    for (0..count) |i| {
        const p = rgba[i * 4 ..][0..4];
        if (p[3] > 0 and p[0] == 0 and p[1] == 0 and p[2] == 0) black += 1;
        if (p[3] >= floor_alpha) any = true;
    }
    if (black > refusal_pixels or !any) return;
    const pixels = std.heap.page_allocator.alloc(u8, count * 4) catch return;
    for (0..count) |i| {
        // The colour stays the same in the gaps, so smoothing does not darken the edge.
        pixels[i * 4 + 0] = rain_b;
        pixels[i * 4 + 1] = rain_g;
        pixels[i * 4 + 2] = rain_r;
        pixels[i * 4 + 3] = if (rgba[i * 4 + 3] >= floor_alpha) rain_a else 0;
    }
    const image = mineta_tile_new_alpha(pixels.ptr, @intCast(w), @intCast(h)) orelse {
        std.heap.page_allocator.free(pixels);
        return;
    };
    t.image = image;
    t.pixels = pixels;
}

fn fetch(url: []const u8) void {
    var tmp = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer tmp.deinit();
    net.clear(.rain);
    net.start(.rain, .{ .url = url, .user_agent = map.user_agent, .timeout_ms = timeout_ms }, tmp.allocator());
}

fn parseIndex(body: []const u8) bool {
    var tmp = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer tmp.deinit();
    const parsed = std.json.parseFromSliceLeaky(IndexJson, tmp.allocator(), body, .{ .ignore_unknown_fields = true }) catch return false;
    const past = parsed.radar.past;
    if (parsed.host.len == 0 or past.len == 0) return false;
    const next = std.fmt.bufPrint(&frame_buf, "{s}{s}", .{ parsed.host, past[past.len - 1].path }) catch return false;
    frame = next;
    read_at = dbm.now();
    clearTiles();
    return true;
}

fn onTick(_: ?*lv.lv_timer_t) callconv(.c) void {
    if (!on) return;
    if (index_pending) {
        switch (net.state(.rain)) {
            .pending, .idle => return,
            .failed => {},
            .done => |status| {
                var tmp = std.heap.ArenaAllocator.init(std.heap.page_allocator);
                defer tmp.deinit();
                const body = net.take(.rain, tmp.allocator()) catch "";
                if (status == 200) {
                    if (parseIndex(body)) {
                        net.info("radar", "Radar index refreshed from {s}", .{net.host(.rain)});
                    } else {
                        net.reportAnswer(.rain, null, body);
                    }
                }
            },
        }
        net.clear(.rain);
        index_pending = false;
        read_at = dbm.now();
        return;
    }
    if (dbm.now() - read_at >= index_max_age_s) {
        index_pending = true;
        fetch(index_url);
        return;
    }
    if (pending) |k| {
        switch (net.state(.rain)) {
            .pending, .idle => return,
            .failed => install(k, ""),
            .done => |status| {
                var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
                defer arena.deinit();
                const png = if (status == 200) net.take(.rain, arena.allocator()) catch "" else "";
                install(k, png);
            },
        }
        net.clear(.rain);
        pending = null;
        if (map_obj != null) _ = lv.lv_obj_invalidate(map_obj);
    }
    // One request at a time; a failed tile counts as empty and is not asked again.
    const k = nextMissing() orelse return;
    var buf: [512]u8 = undefined;
    const url = std.fmt.bufPrint(&buf, "{s}/256/{d}/{d}/{d}/2/1_0.png", .{ frame, k.z, k.x, k.y }) catch return;
    pending = k;
    fetch(url);
}

pub fn toggle() void {
    on = !on;
    if (on and timer == null) timer = lv.lv_timer_create(onTick, 50, null);
}

pub fn attach(o: kit.Obj) void {
    map_obj = o;
}

pub fn detach() void {
    map_obj = null;
}

/// The latest frame's images; the map draws them.
pub fn visible(cb: *const fn (image: ?*anyopaque, z: i32, x: i32, y: i32) void) void {
    if (!on) return;
    for (tiles) |t| {
        if (t.used and t.image != null and t.z == sourceZoom()) cb(t.image, t.z, t.x, t.y);
    }
}

pub fn deinit() void {
    if (timer) |t| lv.lv_timer_delete(t);
    timer = null;
    clearTiles();
}

/// Test: tiles of the frame with rain on them.
pub fn testImages() usize {
    var n: usize = 0;
    for (tiles) |t| {
        if (t.used and t.image != null) n += 1;
    }
    return n;
}
