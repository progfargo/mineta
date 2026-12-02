//! Map arithmetic: Web Mercator, the on-screen view, and distances and bearings
//! on the ground. Knows nothing of LVGL or the network, so all of it is tested.

const std = @import("std");

pub const tile_px = 256.0;
pub const max_zoom = 19;
pub const min_zoom = 3;

pub const LatLng = struct { lat: f64, lng: f64 };

const deg = std.math.pi / 180.0;

/// World pixel (x) at the given zoom, 256 pixels per tile.
pub fn worldX(lng: f64, zoom: i32) f64 {
    return (lng + 180.0) / 360.0 * worldSize(zoom);
}

pub fn worldY(lat: f64, zoom: i32) f64 {
    const rad = lat * deg;
    const y = (1.0 - @log(@tan(rad) + 1.0 / @cos(rad)) / std.math.pi) / 2.0;
    return y * worldSize(zoom);
}

pub fn worldSize(zoom: i32) f64 {
    return tile_px * std.math.pow(f64, 2.0, @floatFromInt(zoom));
}

pub fn lngOf(x: f64, zoom: i32) f64 {
    return x / worldSize(zoom) * 360.0 - 180.0;
}

pub fn latOf(y: f64, zoom: i32) f64 {
    const n = std.math.pi * (1.0 - 2.0 * y / worldSize(zoom));
    return std.math.atan(std.math.sinh(n)) * 180.0 / std.math.pi;
}

/// North-west corner of a tile; fractions give points inside it, so the
/// south-east corner is the corner of the next tile along.
pub fn tileCorner(z: i32, x: f64, y: f64) LatLng {
    return .{ .lat = latOf(y * tile_px, z), .lng = lngOf(x * tile_px, z) };
}

/// The map on screen: centre, zoom, screen size and tile magnification (tiles
/// are drawn at the pixel density so 256-pixel tiles stay readable on a phone).
pub const View = struct {
    lat: f64 = 41.0082,
    lng: f64 = 28.9784,
    zoom: i32 = 11,
    w: f64 = 1,
    h: f64 = 1,
    tile_scale: f64 = 1,
    /// During a pinch: the scale between the integer zoom and the real one.
    gesture: f64 = 1,

    /// Screen size of one world pixel.
    pub fn pixelScale(v: View) f64 {
        return v.tile_scale * v.gesture;
    }

    pub fn exactZoom(v: View) f64 {
        return @as(f64, @floatFromInt(v.zoom)) + std.math.log2(v.gesture);
    }

    pub fn screenX(v: View, lng: f64) f64 {
        return (worldX(lng, v.zoom) - worldX(v.lng, v.zoom)) * v.pixelScale() + v.w / 2.0;
    }

    pub fn screenY(v: View, lat: f64) f64 {
        return (worldY(lat, v.zoom) - worldY(v.lat, v.zoom)) * v.pixelScale() + v.h / 2.0;
    }

    /// The ground under a screen point.
    pub fn pointAt(v: View, x: f64, y: f64) LatLng {
        const wx = worldX(v.lng, v.zoom) + (x - v.w / 2.0) / v.pixelScale();
        const wy = worldY(v.lat, v.zoom) + (y - v.h / 2.0) / v.pixelScale();
        return .{ .lat = latOf(wy, v.zoom), .lng = lngOf(wx, v.zoom) };
    }

    /// Dragging the map: the content moves with the finger.
    pub fn pan(v: *View, dx: f64, dy: f64) void {
        const x = worldX(v.lng, v.zoom) - dx / v.pixelScale();
        const y = worldY(v.lat, v.zoom) - dy / v.pixelScale();
        const size = worldSize(v.zoom);
        v.lng = lngOf(std.math.clamp(x, 0, size), v.zoom);
        v.lat = latOf(std.math.clamp(y, 0, size), v.zoom);
    }

    pub fn zoomBy(v: *View, delta: i32) void {
        v.zoom = std.math.clamp(v.zoom + delta, min_zoom, max_zoom);
        v.gesture = 1;
    }

    pub fn setZoom(v: *View, z: i32) void {
        v.zoom = std.math.clamp(z, min_zoom, max_zoom);
        v.gesture = 1;
    }

    /// Fractional zoom: the nearest tile level, the rest as a scale. The point
    /// under the fingers stays where it is.
    pub fn setZoomAt(v: *View, exact: f64, x: f64, y: f64) void {
        const p = v.pointAt(x, y);
        const z = std.math.clamp(exact, @as(f64, min_zoom), @as(f64, max_zoom));
        v.zoom = @intFromFloat(@round(z));
        v.gesture = std.math.pow(f64, 2.0, z - @as(f64, @floatFromInt(v.zoom)));
        v.pan(x - v.screenX(p.lng), y - v.screenY(p.lat));
    }

    /// Visible tile range (inclusive), clipped to the world.
    pub fn tileRange(v: View) TileRange {
        const span = tile_px * v.pixelScale();
        const cx = worldX(v.lng, v.zoom) * v.pixelScale();
        const cy = worldY(v.lat, v.zoom) * v.pixelScale();
        const count: i32 = @intCast(@as(i64, 1) << @intCast(v.zoom));
        return .{
            .x0 = std.math.clamp(tileIndex((cx - v.w / 2.0) / span), 0, count - 1),
            .x1 = std.math.clamp(tileIndex((cx + v.w / 2.0) / span), 0, count - 1),
            .y0 = std.math.clamp(tileIndex((cy - v.h / 2.0) / span), 0, count - 1),
            .y1 = std.math.clamp(tileIndex((cy + v.h / 2.0) / span), 0, count - 1),
        };
    }

    /// Screen position of the top-left corner of a tile at any level: other
    /// levels are drawn scaled until the current one arrives.
    pub fn tileLeftAt(v: View, x: i32, z: i32) f64 {
        return (@as(f64, @floatFromInt(x)) * tile_px * levelScale(v.zoom, z) - worldX(v.lng, v.zoom)) * v.pixelScale() + v.w / 2.0;
    }

    pub fn tileTopAt(v: View, y: i32, z: i32) f64 {
        return (@as(f64, @floatFromInt(y)) * tile_px * levelScale(v.zoom, z) - worldY(v.lat, v.zoom)) * v.pixelScale() + v.h / 2.0;
    }
};

fn levelScale(view_zoom: i32, tile_zoom: i32) f64 {
    return std.math.pow(f64, 2.0, @floatFromInt(view_zoom - tile_zoom));
}

fn tileIndex(x: f64) i32 {
    return @intFromFloat(std.math.clamp(@floor(x), -1.0, 1048576.0));
}

pub const TileRange = struct { x0: i32, x1: i32, y0: i32, y1: i32 };

// ---------------------------------------------------------------------------
// Ground distances

/// Great-circle distance in metres.
pub fn haversineM(lat1: f64, lng1: f64, lat2: f64, lng2: f64) f64 {
    const earth_m = 6371000.0;
    const d_lat = (lat2 - lat1) * deg;
    const d_lng = (lng2 - lng1) * deg;
    const a = @sin(d_lat / 2) * @sin(d_lat / 2) +
        @cos(lat1 * deg) * @cos(lat2 * deg) * @sin(d_lng / 2) * @sin(d_lng / 2);
    return earth_m * 2 * std.math.atan2(@sqrt(a), @sqrt(1 - a));
}

/// Initial bearing from point 1 to point 2 in degrees, 0 = north, clockwise,
/// range (-180, 180].
pub fn bearingDeg(lat1: f64, lng1: f64, lat2: f64, lng2: f64) f64 {
    const d_lng = (lng2 - lng1) * deg;
    const y = @sin(d_lng) * @cos(lat2 * deg);
    const x = @cos(lat1 * deg) * @sin(lat2 * deg) - @sin(lat1 * deg) * @cos(lat2 * deg) * @cos(d_lng);
    return std.math.atan2(y, x) / deg;
}

/// An angle difference normalised into (-180, 180].
pub fn normDeltaDeg(d0: f64) f64 {
    var d = d0;
    while (d > 180) d -= 360;
    while (d <= -180) d += 360;
    return d;
}

pub const Projection = struct { frac: f64, lat: f64, lng: f64 };

/// Projects p onto segment a-b (equirectangular, good enough at street scale):
/// the clamped fraction along the segment and the projected point.
pub fn projectOnSegment(p_lat: f64, p_lng: f64, a_lat: f64, a_lng: f64, b_lat: f64, b_lng: f64) Projection {
    const kx = @cos(p_lat * deg) * 111320.0;
    const ky = 110540.0;
    const ax = (a_lng - p_lng) * kx;
    const ay = (a_lat - p_lat) * ky;
    const bx = (b_lng - p_lng) * kx;
    const by = (b_lat - p_lat) * ky;
    const dx = bx - ax;
    const dy = by - ay;
    const len2 = dx * dx + dy * dy;
    if (len2 == 0) return .{ .frac = 0, .lat = a_lat, .lng = a_lng };
    const frac = std.math.clamp(-(ax * dx + ay * dy) / len2, 0.0, 1.0);
    return .{ .frac = frac, .lat = a_lat + (b_lat - a_lat) * frac, .lng = a_lng + (b_lng - a_lng) * frac };
}

// ---------------------------------------------------------------------------
// Tests (zig build test)

const testing = std.testing;

test "tile arithmetic matches known values" {
    try testing.expectEqual(2377, @as(i32, @intFromFloat(worldX(28.9784, 12) / tile_px)));
    try testing.expectEqual(1535, @as(i32, @intFromFloat(worldY(41.0082, 12) / tile_px)));
    try testing.expectApproxEqAbs(28.9784, lngOf(worldX(28.9784, 15), 15), 1e-9);
    try testing.expectApproxEqAbs(41.0082, latOf(worldY(41.0082, 15), 15), 1e-9);
}

test "view: centre in the middle, dragging moves the content" {
    var v: View = .{ .lat = 41, .lng = 29, .zoom = 15, .w = 1000, .h = 800, .tile_scale = 3 };
    try testing.expectApproxEqAbs(500, v.screenX(29), 1e-6);
    try testing.expectApproxEqAbs(400, v.screenY(41), 1e-6);
    const x_before = v.screenX(29.01);
    v.pan(30, -20);
    try testing.expectApproxEqAbs(x_before + 30, v.screenX(29.01), 1e-6);
    const p = v.pointAt(v.screenX(29.01), v.screenY(41.01));
    try testing.expectApproxEqAbs(41.01, p.lat, 1e-9);
    try testing.expectApproxEqAbs(29.01, p.lng, 1e-9);
}

test "fractional zoom keeps the point under the fingers" {
    var v: View = .{ .lat = 41.0, .lng = 29.0, .zoom = 14, .w = 1080, .h = 700, .tile_scale = 3 };
    const lng = v.lng + 0.01;
    const lat = v.lat - 0.005;
    const x = v.screenX(lng);
    const y = v.screenY(lat);
    v.setZoomAt(14.7, x, y);
    try testing.expectEqual(@as(i32, 15), v.zoom);
    try testing.expectApproxEqAbs(x, v.screenX(lng), 0.01);
    try testing.expectApproxEqAbs(y, v.screenY(lat), 0.01);
}

test "distances and bearings" {
    try testing.expectApproxEqAbs(111195.0, haversineM(0, 0, 1, 0), 1);
    try testing.expectApproxEqAbs(90.0, bearingDeg(0, 0, 0, 1), 1e-9);
    try testing.expectApproxEqAbs(-170.0, normDeltaDeg(190), 1e-9);
    const p = projectOnSegment(41.0005, 29.0005, 41.0, 29.0, 41.0, 29.001);
    try testing.expectApproxEqAbs(0.5, p.frac, 1e-6);
    try testing.expectApproxEqAbs(41.0, p.lat, 1e-12);
}
