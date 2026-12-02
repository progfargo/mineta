//! The density picture: one 256-pixel tile at a time, each place splatted onto
//! it with the same linear kernel the score uses, and the total coloured on a
//! pale-yellow to violet ramp. The server drew these; the phone draws them now,
//! from the same arithmetic.

const std = @import("std");
const geo = @import("geo");
const poi = @import("poi");

pub const size = 256;

/// Metres per pixel at the equator, zoom 0 (Web Mercator).
const equator_metres_per_pixel = 156543.033928;

const Stop = struct { at: f64, r: f64, g: f64, b: f64 };

const ramp = [_]Stop{
    .{ .at = 0.00, .r = 0xff, .g = 0xef, .b = 0x5c }, // pale yellow
    .{ .at = 0.30, .r = 0xff, .g = 0x9d, .b = 0x00 }, // orange
    .{ .at = 0.55, .r = 0xf0, .g = 0x27, .b = 0x1f }, // red
    .{ .at = 0.78, .r = 0xc2, .g = 0x1b, .b = 0xb8 }, // magenta
    .{ .at = 1.00, .r = 0x5e, .g = 0x10, .b = 0x9e }, // violet
};

/// Ground below this share of the scale is left unpainted.
const floor = 0.06;
/// Where the ramp tops out, read against the spread the kernel produces.
const anchor = 40.0;

pub const Venue = struct { lat: f64, lng: f64, weight: f64 };

/// The box of ground a tile needs places from: the tile widened by the kernel
/// radius, since a place just off the edge still spreads onto it.
pub fn tileBox(z: i32, x: i32, y: i32) struct { south: f64, west: f64, north: f64, east: f64 } {
    const nw = geo.tileCorner(z, @floatFromInt(x), @floatFromInt(y));
    const se = geo.tileCorner(z, @floatFromInt(x + 1), @floatFromInt(y + 1));
    const mid = (nw.lat + se.lat) / 2;
    const d_lat = poi.kernel_radius_m / 110540.0;
    const d_lng = d_lat / @max(0.2, @cos(mid * std.math.pi / 180.0));
    return .{ .south = se.lat - d_lat, .west = nw.lng - d_lng, .north = nw.lat + d_lat, .east = se.lng + d_lng };
}

/// Paints the tile into out (size*size RGBA, straight alpha). acc is scratch of
/// size*size. Returns false when nothing was painted.
pub fn paint(venues: []const Venue, z: i32, x: i32, y: i32, acc: []f64, out: []u8) bool {
    std.debug.assert(acc.len == size * size and out.len == size * size * 4);
    @memset(acc, 0);
    @memset(out, 0);
    const nw = geo.tileCorner(z, @floatFromInt(x), @floatFromInt(y));
    const se = geo.tileCorner(z, @floatFromInt(x + 1), @floatFromInt(y + 1));
    const north = nw.lat;
    const west = nw.lng;
    const south = se.lat;
    const east = se.lng;
    const mid = (north + south) / 2;
    const m_per_px = equator_metres_per_pixel * @cos(mid * std.math.pi / 180.0) / std.math.pow(f64, 2.0, @floatFromInt(z));
    const radius_px = poi.kernel_radius_m / m_per_px;
    if (radius_px < 1) return false;

    const last: f64 = size - 1;
    for (venues) |v| {
        const px = (v.lng - west) / (east - west) * size;
        const py = (north - v.lat) / (north - south) * size;
        const x0: usize = @intFromFloat(std.math.clamp(@floor(px - radius_px), 0, last));
        const x1: usize = @intFromFloat(std.math.clamp(@ceil(px + radius_px), 0, last));
        const y0: usize = @intFromFloat(std.math.clamp(@floor(py - radius_px), 0, last));
        const y1: usize = @intFromFloat(std.math.clamp(@ceil(py + radius_px), 0, last));
        if (px + radius_px < 0 or py + radius_px < 0 or px - radius_px > last or py - radius_px > last) continue;
        var iy = y0;
        while (iy <= y1) : (iy += 1) {
            var ix = x0;
            while (ix <= x1) : (ix += 1) {
                const d = std.math.hypot(@as(f64, @floatFromInt(ix)) + 0.5 - px, @as(f64, @floatFromInt(iy)) + 0.5 - py);
                if (d >= radius_px) continue;
                acc[iy * size + ix] += v.weight * (1 - d / radius_px);
            }
        }
    }

    var any = false;
    for (acc, 0..) |v, i| {
        if (v <= 0) continue;
        var t = @log(1 + v) / @log(1 + anchor);
        if (t > 1) t = 1;
        if (t < floor) continue;
        t = (t - floor) / (1 - floor);
        const c = rampAt(t);
        // Never opaque: the streets underneath say which ground a colour is on.
        const alpha = 0.12 + t * 0.66;
        out[i * 4 + 0] = @intFromFloat(c[0]);
        out[i * 4 + 1] = @intFromFloat(c[1]);
        out[i * 4 + 2] = @intFromFloat(c[2]);
        out[i * 4 + 3] = @intFromFloat(alpha * 255);
        any = true;
    }
    return any;
}

/// Mixes between the stops: a blob has to shade into the ground it sits on.
fn rampAt(t: f64) [3]f64 {
    if (t <= ramp[0].at) return .{ ramp[0].r, ramp[0].g, ramp[0].b };
    for (ramp[1..], 1..) |c, i| {
        if (t > c.at) continue;
        const p = ramp[i - 1];
        const f = (t - p.at) / (c.at - p.at);
        return .{ p.r + (c.r - p.r) * f, p.g + (c.g - p.g) * f, p.b + (c.b - p.b) * f };
    }
    const l = ramp[ramp.len - 1];
    return .{ l.r, l.g, l.b };
}

const testing = std.testing;

test "a busy corner is painted, an empty tile is not" {
    const acc = try testing.allocator.alloc(f64, size * size);
    defer testing.allocator.free(acc);
    const out = try testing.allocator.alloc(u8, size * size * 4);
    defer testing.allocator.free(out);
    // Tile z=15 over Kadikoy.
    const z = 15;
    const x: i32 = @intFromFloat(geo.worldX(29.026, z) / geo.tile_px);
    const y: i32 = @intFromFloat(geo.worldY(40.99, z) / geo.tile_px);
    var venues: [40]Venue = undefined;
    for (&venues) |*v| v.* = .{ .lat = 40.99, .lng = 29.026, .weight = 1 };
    try testing.expect(paint(&venues, z, x, y, acc, out));
    try testing.expect(!paint(&.{}, z, x, y, acc, out));
    // At the bottom of the scale the colour is pale yellow.
    const c = rampAt(0);
    try testing.expectEqual(0xff, c[0]);
}
