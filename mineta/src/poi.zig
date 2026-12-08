//! The density model: which places people come out of, when, and how much the
//! ground around a point is worth at an hour. Ported from the server's poi_lib
//! with the same numbers; the reasoning behind each one is in the Go source and
//! the FAQ.
//!
//! Also here: the Overpass queries a city build makes and the parsing of their
//! answers, including the filter that drops islands no road reaches.

const std = @import("std");
const dbm = @import("db");
const geo = @import("geo");

const Allocator = std.mem.Allocator;

// ---------------------------------------------------------------------------
// Categories and their timetables

/// One OSM tag and the timetable that goes with it. Every hit counts 1; the
/// category decides only when it is worth anything.
pub const Category = struct {
    name: []const u8,
    key: []const u8,
    /// "*" means the key on its own (office=* is one node per firm).
    value: []const u8,
    /// Share of the category's own peak per hour, 00..23 (stations break 100).
    curve: [24]f64,
    /// The closing hour the curve was drawn around; null: never shifted.
    nominal_close: ?i64,
};

pub const categories = [_]Category{
    .{ .name = "office", .key = "office", .value = "*", .nominal_close = 18, .curve = .{ 0, 0, 0, 0, 0, 0, 0, 0, 2, 3, 3, 4, 15, 15, 8, 8, 25, 85, 100, 90, 40, 12, 3, 0 } },
    .{ .name = "metro", .key = "railway", .value = "station", .nominal_close = null, .curve = .{ 0, 0, 0, 0, 0, 0, 80, 240, 300, 260, 160, 120, 120, 120, 120, 130, 190, 280, 300, 280, 200, 150, 100, 50 } },
    .{ .name = "pier", .key = "amenity", .value = "ferry_terminal", .nominal_close = null, .curve = .{ 0, 0, 0, 0, 0, 0, 50, 160, 200, 170, 100, 80, 80, 80, 80, 90, 130, 190, 200, 170, 110, 70, 30, 0 } },
    .{ .name = "hotel", .key = "tourism", .value = "hotel", .nominal_close = null, .curve = .{ 10, 5, 0, 0, 8, 30, 50, 60, 55, 45, 55, 80, 100, 75, 40, 30, 30, 35, 45, 55, 50, 40, 30, 20 } },
    .{ .name = "attraction", .key = "tourism", .value = "attraction", .nominal_close = 18, .curve = .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 10, 20, 30, 35, 40, 55, 70, 100, 90, 45, 15, 5, 0, 0 } },
    .{ .name = "mall", .key = "shop", .value = "mall", .nominal_close = 22, .curve = .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 3, 8, 15, 20, 25, 30, 40, 50, 65, 80, 95, 100, 70, 10 } },
    .{ .name = "nightclub", .key = "amenity", .value = "nightclub", .nominal_close = 4, .curve = .{ 25, 45, 70, 100, 95, 55, 25, 5, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 3, 8, 15 } },
    .{ .name = "restaurant", .key = "amenity", .value = "restaurant", .nominal_close = 23, .curve = .{ 50, 25, 8, 0, 0, 0, 0, 0, 0, 0, 0, 3, 20, 55, 60, 35, 20, 25, 40, 60, 75, 85, 100, 95 } },
    .{ .name = "bar", .key = "amenity", .value = "bar", .nominal_close = 1, .curve = .{ 100, 100, 90, 55, 25, 8, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 5, 12, 25, 40, 60, 85 } },
    .{ .name = "cafe", .key = "amenity", .value = "cafe", .nominal_close = 23, .curve = .{ 8, 0, 0, 0, 0, 0, 0, 0, 3, 8, 15, 20, 30, 35, 40, 45, 55, 70, 90, 100, 95, 85, 60, 30 } },
};

pub fn categoryIndex(name: []const u8) ?usize {
    for (categories, 0..) |cat, i| {
        if (std.mem.eql(u8, cat.name, name)) return i;
    }
    return null;
}

/// The hour the score is read at, 0-23: t in Unix seconds, read on a clock
/// utc_offset_s seconds ahead of UTC (the phone's).
pub fn currentHour(t: i64, utc_offset_s: i64) i64 {
    return @mod(@divFloor(t + utc_offset_s, 3600), 24);
}

// ---------------------------------------------------------------------------
// Opening hours

/// Puts the small hours after the late ones, so 02:00 reads as later than 23:00.
fn dayCycle(hour: i64) i64 {
    return if (hour < 6) hour + 24 else hour;
}

pub const Hours = struct { open: i64, close: i64 };
const no_hours: Hours = .{ .open = -1, .close = -1 };

/// Reads an OSM opening_hours value: the earliest opening and latest closing of
/// every "HH:MM-HH:MM" range in it, or -1, -1 when it says nothing usable.
pub fn parseHours(value: []const u8) Hours {
    const s = std.mem.trim(u8, value, " \t\r\n");
    if (s.len == 0) return no_hours;
    if (std.mem.indexOf(u8, s, "24/7") != null) return no_hours;

    var open: i64 = -1;
    var close: i64 = -1;
    var best_open: i64 = 0;
    var best_close: i64 = 0;
    var found = false;
    var i: usize = 0;
    while (i < s.len) {
        const m = matchRange(s, i) orelse {
            i += 1;
            continue;
        };
        found = true;
        i = m.end;
        var from = m.from;
        var to = m.to;
        _ = &from;
        if (to == 24) {
            if (from == 0) return no_hours;
            to = 0;
        }
        if (from > 23 or to > 23) continue;
        if (open < 0 or dayCycle(from) < best_open) {
            open = from;
            best_open = dayCycle(from);
        }
        if (close < 0 or dayCycle(to) > best_close) {
            close = to;
            best_close = dayCycle(to);
        }
    }
    if (!found) return no_hours;
    return .{ .open = open, .close = close };
}

const RangeMatch = struct { from: i64, to: i64, end: usize };

/// `(\d{1,2}):(\d{2})\s*-\s*(\d{1,2}):(\d{2})` anchored at i.
fn matchRange(s: []const u8, i: usize) ?RangeMatch {
    const a = matchTime(s, i) orelse return null;
    var j = skipSpace(s, a.end);
    if (j >= s.len or s[j] != '-') return null;
    j = skipSpace(s, j + 1);
    const b = matchTime(s, j) orelse return null;
    return .{ .from = a.hour, .to = b.hour, .end = b.end };
}

const TimeMatch = struct { hour: i64, end: usize };

fn matchTime(s: []const u8, i: usize) ?TimeMatch {
    // Two hour digits first, one if that fails: the regex's greedy-then-backtrack.
    var n: usize = 2;
    while (n >= 1) : (n -= 1) {
        if (i + n + 3 > s.len) continue;
        if (!allDigits(s[i .. i + n])) continue;
        if (s[i + n] != ':') continue;
        if (!allDigits(s[i + n + 1 .. i + n + 3])) continue;
        const hour = std.fmt.parseInt(i64, s[i .. i + n], 10) catch continue;
        return .{ .hour = hour, .end = i + n + 3 };
    }
    return null;
}

fn allDigits(s: []const u8) bool {
    for (s) |ch| {
        if (!std.ascii.isDigit(ch)) return false;
    }
    return true;
}

fn skipSpace(s: []const u8, from: usize) usize {
    var j = from;
    while (j < s.len and std.ascii.isWhitespace(s[j])) j += 1;
    return j;
}

/// Whether a place with these hours still has anyone to put on the street at
/// this hour. The closing hour counts, nothing after it does; circular.
pub fn isOpen(hour: i64, open: i64, close: i64) bool {
    if (open < 0 or close < 0) return true;
    const end = @mod(close, 24);
    if (open == end) return true;
    if (open < end) return hour >= open and hour <= end;
    return hour >= open or hour <= end;
}

/// The middle of a set of hours taken around the clock rather than along a line.
fn circularMedian(a: Allocator, hours: []const i64) !i64 {
    if (hours.len == 0) return -1;
    const scaled = try a.alloc(i64, hours.len);
    defer a.free(scaled);
    for (hours, scaled) |h, *s| s.* = dayCycle(h);
    std.mem.sort(i64, scaled, {}, std.sort.asc(i64));
    return @mod(scaled[scaled.len / 2], 24);
}

/// What one place is worth at this hour: its category's curve moved to sit on
/// the place's own closing time, and zero while the place is shut.
pub fn hourWeight(category: usize, open: i64, close: i64, hour: i64) f64 {
    if (hour < 0 or hour > 23) return 0;
    const cat = categories[category];
    var shift: i64 = 0;
    if (close >= 0) {
        if (cat.nominal_close) |nominal| shift = close - nominal;
    }
    const value = cat.curve[@intCast(@mod(hour - shift, 24))] / 100.0;
    if (value == 0) return 0;
    if (!isOpen(hour, open, close)) return 0;
    return value;
}

// ---------------------------------------------------------------------------
// A city build's points

pub const Point = struct {
    lat: f64,
    lng: f64,
    category: usize,
    open: i64,
    close: i64,
};

pub const meters_per_deg_lat = 111320.0;

fn metersPerDegLng(box: dbm.Box) f64 {
    return meters_per_deg_lat * @cos((box.south + box.north) / 2.0 * std.math.pi / 180.0);
}

/// How close two office nodes have to be to be taken for the same building.
const office_building_m = 60.0;

/// Counts an office block once instead of once per firm. Every other category
/// passes through untouched.
pub fn collapseOffices(a: Allocator, points: []const Point, box: dbm.Box) ![]Point {
    const m_per_lng = metersPerDegLng(box);
    const office = categoryIndex("office").?;
    const Key = [2]i64;
    var kept: std.AutoHashMapUnmanaged(Key, std.ArrayList(Point)) = .empty;
    defer {
        var it = kept.valueIterator();
        while (it.next()) |l| l.deinit(a);
        kept.deinit(a);
    }
    var out: std.ArrayList(Point) = .empty;
    errdefer out.deinit(a);

    for (points) |p| {
        if (p.category != office) {
            try out.append(a, p);
            continue;
        }
        const bx: i64 = @intFromFloat((p.lng * m_per_lng) / office_building_m);
        const by: i64 = @intFromFloat((p.lat * meters_per_deg_lat) / office_building_m);
        var same = false;
        outer: for ([_]i64{ -1, 0, 1 }) |dx| {
            for ([_]i64{ -1, 0, 1 }) |dy| {
                const list = kept.get(.{ bx + dx, by + dy }) orelse continue;
                for (list.items) |q| {
                    const ex = (p.lng - q.lng) * m_per_lng;
                    const ey = (p.lat - q.lat) * meters_per_deg_lat;
                    if (std.math.hypot(ex, ey) <= office_building_m) {
                        same = true;
                        break :outer;
                    }
                }
            }
        }
        if (same) continue;
        const gop = try kept.getOrPut(a, .{ bx, by });
        if (!gop.found_existing) gop.value_ptr.* = .empty;
        try gop.value_ptr.append(a, p);
        try out.append(a, p);
    }
    return out.toOwnedSlice(a);
}

/// How far away a place may borrow hours from, and how many neighbours make the
/// street's answer rather than one shopkeeper's habit.
const impute_radius_m = 500.0;
const impute_min_samples = 3;

/// Gives the places without opening_hours the hours of the ones around them of
/// the same category, or the city-wide median of the category.
pub fn fillHours(a: Allocator, points: []Point, box: dbm.Box) !void {
    const m_per_lng = metersPerDegLng(box);
    var known: [categories.len]std.ArrayList(Point) = @splat(.empty);
    defer for (&known) |*l| l.deinit(a);
    for (points) |p| {
        if (p.close < 0) continue;
        try known[p.category].append(a, p);
    }

    var city_open: [categories.len]i64 = @splat(-1);
    var city_close: [categories.len]i64 = @splat(-1);
    var opens: std.ArrayList(i64) = .empty;
    defer opens.deinit(a);
    var closes: std.ArrayList(i64) = .empty;
    defer closes.deinit(a);
    for (known, 0..) |list, ci| {
        if (list.items.len == 0) continue;
        opens.clearRetainingCapacity();
        closes.clearRetainingCapacity();
        for (list.items) |k| {
            if (k.open >= 0) try opens.append(a, k.open);
            try closes.append(a, k.close);
        }
        city_open[ci] = try circularMedian(a, opens.items);
        city_close[ci] = try circularMedian(a, closes.items);
    }

    for (points) |*p| {
        if (p.close >= 0) continue;
        const list = known[p.category].items;
        if (list.len == 0) continue;
        opens.clearRetainingCapacity();
        closes.clearRetainingCapacity();
        for (list) |k| {
            const dx = (p.lng - k.lng) * m_per_lng;
            const dy = (p.lat - k.lat) * meters_per_deg_lat;
            if (dx * dx + dy * dy > impute_radius_m * impute_radius_m) continue;
            try closes.append(a, k.close);
            if (k.open >= 0) try opens.append(a, k.open);
        }
        if (closes.items.len >= impute_min_samples) {
            p.close = try circularMedian(a, closes.items);
            p.open = try circularMedian(a, opens.items);
            continue;
        }
        p.open = city_open[p.category];
        p.close = city_close[p.category];
    }
}

// ---------------------------------------------------------------------------
// Density: a sum over places, each spread over the ground around it

/// How far a fare walks from the door.
pub const kernel_radius_m = 200.0;
pub const metres_per_deg_lat_k = 110540.0;

/// What one place at distance d contributes: linear, full at the door.
pub fn kernel(weight: f64, d: f64) f64 {
    if (d >= kernel_radius_m) return 0;
    return weight * (1 - d / kernel_radius_m);
}

/// The box around a point the kernel can reach.
pub fn kernelBox(lat: f64, lng: f64) dbm.Box {
    const d_lat = kernel_radius_m / metres_per_deg_lat_k;
    const d_lng = d_lat / @max(0.2, @cos(lat * std.math.pi / 180.0));
    return .{ .south = lat - d_lat, .west = lng - d_lng, .north = lat + d_lat, .east = lng + d_lng };
}

/// What a stored place is worth at an hour: its category's timetable, times
/// its weight (1 for a place, the floor area for a cell of buildings). Zero
/// for a category this build no longer knows.
pub fn weightOf(p: dbm.Place, hour: i64) f64 {
    if (std.mem.eql(u8, p.category, residents)) return residentsWeight(hour) * p.weight;
    const ci = categoryIndex(p.category) orelse return 0;
    return hourWeight(ci, p.open_hour, p.close_hour, hour) * p.weight;
}

// ---------------------------------------------------------------------------
// Residents: the buildings, read as where people live and work, setting off
// in the morning. Every building counts, homes and offices alike, by its floor
// area; the office category above is a separate thing and stays as it was.

/// The category name of a cell of buildings in poiPlace.
pub const residents = "residents";

/// Share of the peak per hour, 00..23: most in the morning, falling through
/// the afternoon and evening, nothing from two to four at night.
pub const residents_curve = [24]f64{ 2, 1, 0, 0, 0, 10, 45, 90, 100, 75, 40, 25, 20, 20, 20, 20, 18, 15, 12, 10, 8, 6, 4, 3 };

pub fn residentsWeight(hour: i64) f64 {
    if (hour < 0 or hour > 23) return 0;
    return residents_curve[@intCast(hour)] / 100.0;
}

/// Floor area (m²) that weighs as much as one place at its peak hour. A dense
/// hectare of one-floor footprints (~10,000 m²) comes to four; about five
/// such cells fall within a kernel, so a dense quarter reads ~20 at 08:00.
pub const floor_area_unit = 2_500.0;
/// A building without building:levels is taken as one floor.
pub const default_levels = 1.0;
/// A building's bounding box overstates its footprint; this much of it is kept.
const footprint_share = 0.75;
/// One odd outline is not allowed to weigh as a whole quarter.
const max_footprint_m2 = 20_000.0;
/// Buildings are summed into cells this size (about 100 m).
pub const cell_deg_lat = 0.0009;
pub const cell_deg_lng = 0.0012;
/// The city's buildings are fetched in tiles this size (about 11 × 8 km).
pub const building_tile_deg = 0.1;

/// Structures nobody sets off from.
const not_lived_in = [_][]const u8{ "roof", "garage", "garages", "shed", "carport", "ruins", "construction", "hut", "cabin", "greenhouse", "transformer_tower", "bunker", "container", "service", "kiosk", "toilets" };

pub fn buildingTileCount(b: dbm.Box) usize {
    const rows: usize = @intFromFloat(@ceil((b.north - b.south) / building_tile_deg));
    const cols: usize = @intFromFloat(@ceil((b.east - b.west) / building_tile_deg));
    return @max(rows, 1) * @max(cols, 1);
}

/// Tile i of the city, row by row from the south-west corner.
pub fn buildingTile(b: dbm.Box, i: usize) dbm.Box {
    const cols: usize = @max(@as(usize, @intFromFloat(@ceil((b.east - b.west) / building_tile_deg))), 1);
    const r: f64 = @floatFromInt(i / cols);
    const col: f64 = @floatFromInt(i % cols);
    const south = b.south + r * building_tile_deg;
    const west = b.west + col * building_tile_deg;
    return .{ .south = south, .west = west, .north = @min(south + building_tile_deg, b.north), .east = @min(west + building_tile_deg, b.east) };
}

pub fn buildingQuery(a: Allocator, b: dbm.Box) ![]const u8 {
    return std.fmt.allocPrint(a, "[out:json][timeout:{d}];way[\"building\"]({d:.4},{d:.4},{d:.4},{d:.4});out tags bb qt;", .{ server_timeout, b.south, b.west, b.north, b.east });
}

fn parseLevels(s: []const u8) f64 {
    const t = std.mem.trim(u8, s, " ");
    var end: usize = 0;
    while (end < t.len and std.ascii.isDigit(t[end])) end += 1;
    const n = std.fmt.parseInt(u32, t[0..end], 10) catch return default_levels;
    if (n == 0) return default_levels;
    return @floatFromInt(@min(n, 80));
}

/// One tile's buildings, summed into cells. A building belongs to the tile
/// its centre lies in, so one on a tile's edge is not counted twice; a cell is
/// stored at the floor-area-weighted centre of its buildings, which lies in the
/// tile too.
pub fn parseBuildings(a: Allocator, data: []const u8, tile: dbm.Box, filter: *const IslandFilter) ![]dbm.Place {
    const elements = try parseAnswer(a, data);
    const Cell = struct { area: f64 = 0, lat: f64 = 0, lng: f64 = 0 };
    var cells: std.AutoArrayHashMapUnmanaged(i64, Cell) = .empty;
    outer: for (elements) |e| {
        const bb = e.bounds orelse continue;
        const kind = e.tag("building");
        for (not_lived_in) |n| {
            if (std.mem.eql(u8, kind, n)) continue :outer;
        }
        const lat = (bb.minlat + bb.maxlat) / 2;
        const lng = (bb.minlon + bb.maxlon) / 2;
        if (lat < tile.south or lat >= tile.north or lng < tile.west or lng >= tile.east) continue;
        if (filter.cutOff(lat, lng)) continue;
        const h = (bb.maxlat - bb.minlat) * metres_per_deg_lat_k;
        const w = (bb.maxlon - bb.minlon) * metres_per_deg_lat_k * @cos(lat * std.math.pi / 180.0);
        const footprint = @min(h * w * footprint_share, max_footprint_m2);
        const floor = footprint * parseLevels(e.tag("building:levels"));
        if (floor <= 0) continue;
        const row: i64 = @intFromFloat(@floor(lat / cell_deg_lat));
        const col: i64 = @intFromFloat(@floor(lng / cell_deg_lng));
        const g = try cells.getOrPut(a, row * 1_000_000 + col);
        if (!g.found_existing) g.value_ptr.* = .{};
        g.value_ptr.area += floor;
        g.value_ptr.lat += lat * floor;
        g.value_ptr.lng += lng * floor;
    }
    const out = try a.alloc(dbm.Place, cells.count());
    for (cells.values(), out) |c, *p| p.* = .{
        .lat = c.lat / c.area,
        .lng = c.lng / c.area,
        .category = residents,
        .open_hour = -1,
        .close_hour = -1,
        .weight = c.area / floor_area_unit,
    };
    return out;
}

/// What a point is worth at an hour: every place within reach, each at its
/// distance. The same sum the map is painted with.
pub fn score(places: []const dbm.Place, lat: f64, lng: f64, hour: i64) f64 {
    const m_lng = metres_per_deg_lat_k * @cos(lat * std.math.pi / 180.0);
    var sum: f64 = 0;
    for (places) |p| {
        const w = weightOf(p, hour);
        if (w <= 0) continue;
        const dx = (p.lng - lng) * m_lng;
        const dy = (p.lat - lat) * metres_per_deg_lat_k;
        sum += kernel(w, std.math.hypot(dx, dy));
    }
    return sum;
}

/// How far below its own best hour a point may fall and still count as busy.
const window_share = 0.6;

pub const Window = struct { from: i64, to: i64 };

/// The stretch of the day a point is worth driving to: the hours its score
/// holds within window_share of its own best, as one run around the peak.
pub fn busyWindow(places: []const dbm.Place, lat: f64, lng: f64) ?Window {
    if (places.len == 0) return null;
    const m_lng = metres_per_deg_lat_k * @cos(lat * std.math.pi / 180.0);
    var by_hour: [24]f64 = @splat(0);
    for (places) |p| {
        const dx = (p.lng - lng) * m_lng;
        const dy = (p.lat - lat) * metres_per_deg_lat_k;
        const d = std.math.hypot(dx, dy);
        if (d >= kernel_radius_m) continue;
        for (0..24) |h| by_hour[h] += kernel(weightOf(p, @intCast(h)), d);
    }
    var peak: f64 = 0;
    var peak_hour: i64 = 0;
    for (by_hour, 0..) |v, h| {
        if (v > peak) {
            peak = v;
            peak_hour = @intCast(h);
        }
    }
    if (peak <= 0) return null;
    const bar = peak * window_share;
    var from = peak_hour;
    var to = peak_hour;
    var i: i64 = 1;
    while (i < 24 and by_hour[@intCast(@mod(peak_hour - i, 24))] >= bar) : (i += 1) from = @mod(peak_hour - i, 24);
    i = 1;
    while (i < 24 and by_hour[@intCast(@mod(peak_hour + i, 24))] >= bar) : (i += 1) to = @mod(peak_hour + i, 24);
    return .{ .from = from, .to = to };
}

/// Whether the window holds this hour.
pub fn windowHolds(w: Window, hour: i64) bool {
    if (w.from <= w.to) return hour >= w.from and hour <= w.to;
    return hour >= w.from or hour <= w.to;
}

// --- Call reach: how far out a call is still this driver's

const min_score = 3.0;
const road_reach_min_m = 350.0;
const road_reach_max_m = 600.0;
const reach_full_score = 30.0;

pub fn callReach(s: f64) f64 {
    if (s <= min_score) return road_reach_max_m;
    if (s >= reach_full_score) return road_reach_min_m;
    const t = @log(s / min_score) / @log(reach_full_score / min_score);
    return road_reach_max_m - t * (road_reach_max_m - road_reach_min_m);
}

// ---------------------------------------------------------------------------
// Overpass

pub const mirrors = [_][]const u8{
    "https://overpass-api.de/api/interpreter",
    "https://overpass.kumi.systems/api/interpreter",
    "https://overpass.private.coffee/api/interpreter",
};

/// What Overpass is allowed to spend on one city-build query.
pub const server_timeout = 180;
/// The OSM administrative level a city is looked up at (province in Turkey).
const city_admin_level = 4;

pub const user_agent = "mineta/1.0 (+https://mineta.app)";

/// The POST body Overpass takes: data=<query>, form-encoded.
pub fn formBody(a: Allocator, query: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, "data=");
    for (query) |ch| {
        if (std.ascii.isAlphanumeric(ch) or ch == '-' or ch == '_' or ch == '.' or ch == '~') {
            try out.append(a, ch);
        } else if (ch == ' ') {
            try out.append(a, '+');
        } else {
            try out.print(a, "%{X:0>2}", .{ch});
        }
    }
    return out.items;
}

fn selector(a: Allocator, cat: Category) ![]const u8 {
    if (std.mem.eql(u8, cat.value, "*")) return std.fmt.allocPrint(a, "[\"{s}\"]", .{cat.key});
    return std.fmt.allocPrint(a, "[\"{s}\"=\"{s}\"]", .{ cat.key, cat.value });
}

/// "out center" collapses a way to one coordinate, so buildings and nodes come
/// back in the same shape.
pub fn categoryQuery(a: Allocator, cat: Category, b: dbm.Box) ![]const u8 {
    const sel = try selector(a, cat);
    return std.fmt.allocPrint(a, "[out:json][timeout:{d}];(node{s}({d:.4},{d:.4},{d:.4},{d:.4});way{s}({d:.4},{d:.4},{d:.4},{d:.4}););out center;", .{ server_timeout, sel, b.south, b.west, b.north, b.east, sel, b.south, b.west, b.north, b.east });
}

/// The cache key of anything fetched once per city area; keyed on the query
/// so a changed category or area does not reuse the old answer.
/// Whether an Overpass answer carries a remark: Overpass adds one when a
/// query stopped midway (timed out, ran out of memory), and the elements
/// are then only part of the answer.
pub fn hasRemark(body: []const u8) bool {
    return std.mem.indexOf(u8, body, "\"remark\"") != null;
}

pub fn boxCacheId(a: Allocator, name: []const u8, b: dbm.Box) ![]const u8 {
    return std.fmt.allocPrint(a, "{s}_{d:.4}_{d:.4}_{d:.4}_{d:.4}", .{ name, b.south, b.west, b.north, b.east });
}

pub fn categoryCacheId(a: Allocator, cat: Category, b: dbm.Box) ![]const u8 {
    const name = try std.fmt.allocPrint(a, "{s}={s}", .{ cat.key, cat.value });
    return boxCacheId(a, name, b);
}

pub fn boundaryQuery(a: Allocator, lat: f64, lng: f64) ![]const u8 {
    return std.fmt.allocPrint(a, "[out:json][timeout:{d}];is_in({d:.6},{d:.6})->.a;rel(pivot.a)[\"boundary\"=\"administrative\"][\"admin_level\"=\"{d}\"];out tags bb;", .{ server_timeout, lat, lng, city_admin_level });
}

pub fn islandQuery(a: Allocator, b: dbm.Box) ![]const u8 {
    return std.fmt.allocPrint(a, "[out:json][timeout:{d}];(way[\"place\"~\"^(island|islet)$\"]({d:.4},{d:.4},{d:.4},{d:.4});relation[\"place\"~\"^(island|islet)$\"]({d:.4},{d:.4},{d:.4},{d:.4}););out geom;", .{ server_timeout, b.south, b.west, b.north, b.east, b.south, b.west, b.north, b.east });
}

/// About half a kilometre of the far bank, enough to catch a whole bridge.
const link_pad_deg = 0.005;

/// Bridges, tunnels and embankments around each island: anything else that
/// reaches an island reaches it by boat.
pub fn islandLinkQuery(a: Allocator, islands: []const Island) ![]const u8 {
    var sel: std.ArrayList(u8) = .empty;
    for (islands) |is| {
        const s = is.south - link_pad_deg;
        const w = is.west - link_pad_deg;
        const n = is.north + link_pad_deg;
        const e = is.east + link_pad_deg;
        for ([_][]const u8{ "bridge", "tunnel", "embankment" }) |k| {
            try sel.print(a, "way[\"highway\"][\"{s}\"]({d:.4},{d:.4},{d:.4},{d:.4});", .{ k, s, w, n, e });
        }
    }
    return std.fmt.allocPrint(a, "[out:json][timeout:{d}];({s});out geom;", .{ server_timeout, sel.items });
}

// --- Answers

const LL = struct { lat: f64 = 0, lon: f64 = 0 };

const Member = struct {
    role: []const u8 = "",
    geometry: ?[]const ?LL = null,
};

const Bounds = struct { minlat: f64, minlon: f64, maxlat: f64, maxlon: f64 };

pub const Element = struct {
    type: []const u8 = "",
    id: i64 = 0,
    lat: f64 = 0,
    lon: f64 = 0,
    center: ?LL = null,
    tags: ?std.json.ArrayHashMap([]const u8) = null,
    nodes: ?[]const i64 = null,
    geometry: ?[]const ?LL = null,
    members: ?[]const Member = null,
    bounds: ?Bounds = null,

    pub fn tag(e: Element, key: []const u8) []const u8 {
        const t = e.tags orelse return "";
        return t.map.get(key) orelse "";
    }
};

const Answer = struct { elements: []const Element = &.{} };

/// Parses an Overpass JSON answer. Everything lives in the arena.
pub fn parseAnswer(a: Allocator, data: []const u8) ![]const Element {
    const ans = try std.json.parseFromSliceLeaky(Answer, a, data, .{ .ignore_unknown_fields = true, .allocate = .alloc_always });
    return ans.elements;
}

/// A category answer turned into points, dropping anything on an island no
/// road reaches.
pub fn parseCategory(a: Allocator, data: []const u8, category: usize, filter: *const IslandFilter) ![]Point {
    const elements = try parseAnswer(a, data);
    var out: std.ArrayList(Point) = .empty;
    for (elements) |e| {
        var lat = e.lat;
        var lng = e.lon;
        if (e.center) |cn| {
            lat = cn.lat;
            lng = cn.lon;
        }
        if (lat == 0 and lng == 0) continue;
        if (filter.cutOff(lat, lng)) continue;
        const h = parseHours(e.tag("opening_hours"));
        try out.append(a, .{ .lat = lat, .lng = lng, .category = category, .open = h.open, .close = h.close });
    }
    return out.items;
}

pub const Boundary = struct { name: []const u8, box: dbm.Box };

/// The first administrative boundary with bounds and a name; the English name
/// where OSM carries one.
pub fn parseBoundary(a: Allocator, data: []const u8) !?Boundary {
    const elements = try parseAnswer(a, data);
    for (elements) |e| {
        const b = e.bounds orelse continue;
        var name = std.mem.trim(u8, e.tag("name:en"), " ");
        if (name.len == 0) name = std.mem.trim(u8, e.tag("name"), " ");
        if (name.len == 0) continue;
        return .{ .name = name, .box = .{ .south = b.minlat, .west = b.minlon, .north = b.maxlat, .east = b.maxlon } };
    }
    return null;
}

// --- Islands

/// A hundred metres of water around a car-free island is not somewhere a taxi
/// waits either; piers are drawn on the water.
const shore_margin_m = 100.0;

pub const Island = struct {
    rings: []const []const geo.LatLng,
    south: f64,
    west: f64,
    north: f64,
    east: f64,

    fn init(rings: []const []const geo.LatLng) Island {
        var is: Island = .{ .rings = rings, .south = std.math.inf(f64), .west = std.math.inf(f64), .north = -std.math.inf(f64), .east = -std.math.inf(f64) };
        for (rings) |ring| {
            for (ring) |p| {
                is.south = @min(is.south, p.lat);
                is.north = @max(is.north, p.lat);
                is.west = @min(is.west, p.lng);
                is.east = @max(is.east, p.lng);
            }
        }
        return is;
    }

    fn contains(is: Island, lat: f64, lng: f64) bool {
        if (lat < is.south or lat > is.north or lng < is.west or lng > is.east) return false;
        for (is.rings) |ring| {
            if (ringContains(ring, lat, lng)) return true;
        }
        return false;
    }

    /// Containment with the shore margin on it.
    fn holds(is: Island, lat: f64, lng: f64) bool {
        const pad = shore_margin_m / meters_per_deg_lat;
        const cos_lat = @cos(lat * std.math.pi / 180.0);
        if (lat < is.south - pad or lat > is.north + pad or lng < is.west - pad / cos_lat or lng > is.east + pad / cos_lat) return false;
        if (is.contains(lat, lng)) return true;
        const m_lng = meters_per_deg_lat * cos_lat;
        for (is.rings) |ring| {
            for (ring) |p| {
                const dx = (p.lng - lng) * m_lng;
                const dy = (p.lat - lat) * meters_per_deg_lat;
                if (std.math.hypot(dx, dy) <= shore_margin_m) return true;
            }
        }
        return false;
    }
};

fn ringContains(r: []const geo.LatLng, lat: f64, lng: f64) bool {
    var inside = false;
    var j: usize = r.len - 1;
    for (r, 0..) |pi, i| {
        const pj = r[j];
        j = i;
        if ((pi.lat > lat) == (pj.lat > lat)) continue;
        const x = (pj.lng - pi.lng) * (lat - pi.lat) / (pj.lat - pi.lat) + pi.lng;
        if (lng < x) inside = !inside;
    }
    return inside;
}

fn geometryOf(a: Allocator, g: []const ?LL) ![]geo.LatLng {
    var out: std.ArrayList(geo.LatLng) = .empty;
    for (g) |p| {
        const q = p orelse continue;
        try out.append(a, .{ .lat = q.lat, .lng = q.lon });
    }
    return out.items;
}

pub fn parseIslands(a: Allocator, data: []const u8) ![]Island {
    const elements = try parseAnswer(a, data);
    var out: std.ArrayList(Island) = .empty;
    for (elements) |e| {
        var rings: std.ArrayList([]const geo.LatLng) = .empty;
        if (std.mem.eql(u8, e.type, "way")) {
            const ring = try geometryOf(a, e.geometry orelse &.{});
            if (ring.len >= 3) try rings.append(a, ring);
        } else {
            // A relation's outline arrives as its member ways, open lines in no
            // promised order; inner rings are left out.
            var parts: std.ArrayList([]geo.LatLng) = .empty;
            for (e.members orelse &.{}) |m| {
                if (m.role.len != 0 and !std.mem.eql(u8, m.role, "outer")) continue;
                const part = try geometryOf(a, m.geometry orelse &.{});
                if (part.len >= 2) try parts.append(a, part);
            }
            for (try assembleRings(a, parts.items)) |r| try rings.append(a, r);
        }
        if (rings.items.len == 0) continue;
        try out.append(a, Island.init(rings.items));
    }
    return out.items;
}

/// Strings open pieces of coastline into closed outlines.
fn assembleRings(a: Allocator, parts: []const []geo.LatLng) ![]const []const geo.LatLng {
    const used = try a.alloc(bool, parts.len);
    @memset(used, false);
    var rings: std.ArrayList([]const geo.LatLng) = .empty;
    for (parts, 0..) |first, i| {
        if (used[i]) continue;
        used[i] = true;
        var ring: std.ArrayList(geo.LatLng) = .empty;
        try ring.appendSlice(a, first);
        while (true) {
            var grew = false;
            for (parts, 0..) |part, j| {
                if (used[j]) continue;
                const end = ring.items[ring.items.len - 1];
                if (samePoint(end, part[0])) {
                    try ring.appendSlice(a, part[1..]);
                } else if (samePoint(end, part[part.len - 1])) {
                    var k = part.len - 1;
                    while (k > 0) {
                        k -= 1;
                        try ring.append(a, part[k]);
                    }
                } else continue;
                used[j] = true;
                grew = true;
            }
            if (!grew) break;
        }
        if (ring.items.len >= 3) try rings.append(a, ring.items);
    }
    return rings.items;
}

fn samePoint(p: geo.LatLng, q: geo.LatLng) bool {
    return @abs(p.lat - q.lat) < 1e-7 and @abs(p.lng - q.lng) < 1e-7;
}

pub fn parseWayGeometry(a: Allocator, data: []const u8) ![]const []const geo.LatLng {
    const elements = try parseAnswer(a, data);
    var out: std.ArrayList([]const geo.LatLng) = .empty;
    for (elements) |e| {
        const g = e.geometry orelse continue;
        if (g.len == 0) continue;
        try out.append(a, try geometryOf(a, g));
    }
    return out.items;
}

/// Answers, for any point of a city, whether it stands on an island no road
/// reaches: one with no way crossing its shore.
pub const IslandFilter = struct {
    cut: []const Island = &.{},

    pub fn init(a: Allocator, islands: []const Island, links: []const []const geo.LatLng) !IslandFilter {
        var cut: std.ArrayList(Island) = .empty;
        for (islands) |is| {
            if (!roadConnected(is, links)) try cut.append(a, is);
        }
        return .{ .cut = cut.items };
    }

    pub fn cutOff(f: *const IslandFilter, lat: f64, lng: f64) bool {
        for (f.cut) |is| {
            if (is.holds(lat, lng)) return true;
        }
        return false;
    }
};

fn roadConnected(is: Island, links: []const []const geo.LatLng) bool {
    for (links) |way| {
        var in = false;
        var out = false;
        for (way) |p| {
            if (is.contains(p.lat, p.lng)) in = true else out = true;
            if (in and out) return true;
        }
    }
    return false;
}

// ---------------------------------------------------------------------------
// Tests (zig build test)

const testing = std.testing;

test "opening hours" {
    try testing.expectEqual(Hours{ .open = 9, .close = 22 }, parseHours("Mo-Su 09:00-22:00"));
    try testing.expectEqual(Hours{ .open = 18, .close = 2 }, parseHours("Mo-Th 18:00-01:00; Fr-Sa 18:00-02:00"));
    try testing.expectEqual(no_hours, parseHours("24/7"));
    try testing.expectEqual(no_hours, parseHours("00:00-24:00"));
    try testing.expectEqual(Hours{ .open = 10, .close = 0 }, parseHours("10:00-24:00"));
    try testing.expectEqual(no_hours, parseHours("sunrise-sunset"));
    try testing.expectEqual(Hours{ .open = 8, .close = 17 }, parseHours("8:00 - 17:00"));
    try testing.expect(isOpen(1, 18, 2));
    try testing.expect(!isOpen(3, 18, 2));
    try testing.expect(isOpen(12, -1, -1));
}

test "hour weight follows the closing time" {
    const bar = categoryIndex("bar").?;
    try testing.expectEqual(1.0, hourWeight(bar, 18, 1, 0));
    // A bar that shuts at 03:00 peaks two hours later than the curve.
    try testing.expectEqual(1.0, hourWeight(bar, 18, 3, 2));
    try testing.expectEqual(0.0, hourWeight(bar, 18, 1, 2));
}

test "density and busy window" {
    const places = [_]dbm.Place{
        .{ .lat = 41.0, .lng = 29.0, .category = "bar", .open_hour = 18, .close_hour = 1 },
        .{ .lat = 41.0, .lng = 29.0, .category = "unknown", .open_hour = -1, .close_hour = -1 },
    };
    try testing.expectApproxEqAbs(1.0, score(&places, 41.0, 29.0, 0), 1e-9);
    try testing.expectApproxEqAbs(0.5, score(&places, 41.0 + 100.0 / metres_per_deg_lat_k, 29.0, 0), 1e-9);
    const w = busyWindow(&places, 41.0, 29.0).?;
    try testing.expectEqual(Window{ .from = 22, .to = 1 }, w);
    try testing.expect(windowHolds(w, 23));
    try testing.expect(!windowHolds(w, 12));
    try testing.expectEqual(600.0, callReach(1));
    try testing.expectEqual(350.0, callReach(50));
}

test "hours borrowed from the neighbours" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const bar = categoryIndex("bar").?;
    var pts = [_]Point{
        .{ .lat = 41.0, .lng = 29.0, .category = bar, .open = 18, .close = 2 },
        .{ .lat = 41.0001, .lng = 29.0, .category = bar, .open = 18, .close = 2 },
        .{ .lat = 41.0002, .lng = 29.0, .category = bar, .open = 19, .close = 1 },
        .{ .lat = 41.0003, .lng = 29.0, .category = bar, .open = -1, .close = -1 },
        .{ .lat = 41.1, .lng = 29.0, .category = bar, .open = -1, .close = -1 },
    };
    try fillHours(a, &pts, .{ .south = 40.9, .west = 28.9, .north = 41.2, .east = 29.1 });
    try testing.expectEqual(2, pts[3].close);
    try testing.expectEqual(18, pts[3].open);
    try testing.expectEqual(2, pts[4].close);
}

test "offices in one building count once" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const office = categoryIndex("office").?;
    const cafe = categoryIndex("cafe").?;
    const pts = [_]Point{
        .{ .lat = 41.0, .lng = 29.0, .category = office, .open = -1, .close = -1 },
        .{ .lat = 41.0001, .lng = 29.0, .category = office, .open = -1, .close = -1 },
        .{ .lat = 41.0, .lng = 29.0, .category = cafe, .open = -1, .close = -1 },
        .{ .lat = 41.01, .lng = 29.0, .category = office, .open = -1, .close = -1 },
    };
    const out = try collapseOffices(a, &pts, .{ .south = 40.9, .west = 28.9, .north = 41.2, .east = 29.1 });
    try testing.expectEqual(3, out.len);
}

test "overpass answers and islands" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const islands = try parseIslands(a,
        \\{"elements":[{"type":"way","id":1,"geometry":[{"lat":40.0,"lon":29.0},{"lat":40.0,"lon":29.01},{"lat":40.01,"lon":29.01},{"lat":40.01,"lon":29.0},{"lat":40.0,"lon":29.0}],"tags":{"place":"island"}},
        \\{"type":"relation","id":2,"members":[{"type":"way","role":"outer","geometry":[{"lat":41.0,"lon":30.0},{"lat":41.0,"lon":30.01}]},{"type":"way","role":"outer","geometry":[{"lat":41.01,"lon":30.0},{"lat":41.01,"lon":30.01},{"lat":41.0,"lon":30.01}]},{"type":"way","role":"outer","geometry":[{"lat":41.01,"lon":30.0},{"lat":41.0,"lon":30.0}]}]}]}
    );
    try testing.expectEqual(2, islands.len);
    const links = try parseWayGeometry(a,
        \\{"elements":[{"type":"way","id":9,"geometry":[{"lat":41.005,"lon":30.005},{"lat":41.02,"lon":30.005}]}]}
    );
    const f = try IslandFilter.init(a, islands, links);
    try testing.expectEqual(1, f.cut.len);
    try testing.expect(f.cutOff(40.005, 29.005));
    // A pier a few metres off the shore goes with the island.
    try testing.expect(f.cutOff(40.0, 29.0101));
    try testing.expect(!f.cutOff(41.005, 30.005));

    const pts = try parseCategory(a,
        \\{"elements":[{"type":"node","id":1,"lat":41.0,"lon":29.0,"tags":{"opening_hours":"18:00-02:00"}},{"type":"way","id":2,"center":{"lat":40.005,"lon":29.005}}]}
    , categoryIndex("bar").?, &f);
    try testing.expectEqual(1, pts.len);
    try testing.expectEqual(2, pts[0].close);

    const b = (try parseBoundary(a,
        \\{"elements":[{"type":"relation","id":3,"bounds":{"minlat":40.8,"minlon":27.9,"maxlat":41.6,"maxlon":29.9},"tags":{"name":"Istanbul (local)","name:en":"Istanbul"}}]}
    )).?;
    try testing.expectEqualStrings("Istanbul", b.name);
    try testing.expectEqualStrings("data=a+b%22%5B", try formBody(a, "a b\"["));
}

test "residents: morning peak, nothing at night, floor area by levels" {
    try testing.expectEqual(1.0, residentsWeight(8));
    try testing.expectEqual(0.0, residentsWeight(3));
    try testing.expect(residentsWeight(7) > residentsWeight(18));
    try testing.expect(residentsWeight(18) > residentsWeight(23));

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const tile: dbm.Box = .{ .south = 41.0, .west = 29.0, .north = 41.1, .east = 29.1 };
    // Two 10 × 10 m blocks in one cell, one of three floors; a garage; and a
    // block whose centre is in the next tile.
    const data =
        \\{"elements":[
        \\{"type":"way","id":1,"bounds":{"minlat":41.05,"minlon":29.05,"maxlat":41.05009,"maxlon":29.050119},"tags":{"building":"yes"}},
        \\{"type":"way","id":2,"bounds":{"minlat":41.0502,"minlon":29.0502,"maxlat":41.05029,"maxlon":29.050319},"tags":{"building":"apartments","building:levels":"3"}},
        \\{"type":"way","id":3,"bounds":{"minlat":41.06,"minlon":29.06,"maxlat":41.0601,"maxlon":29.0601},"tags":{"building":"garage"}},
        \\{"type":"way","id":4,"bounds":{"minlat":41.09999,"minlon":29.05,"maxlat":41.1001,"maxlon":29.0501},"tags":{"building":"yes"}}
        \\]}
    ;
    const f: IslandFilter = .{};
    const cells = try parseBuildings(a, data, tile, &f);
    try testing.expectEqual(1, cells.len);
    try testing.expectEqualStrings(residents, cells[0].category);
    // About (1 + 3) × 100 m² × 0.75 of floor.
    try testing.expectApproxEqRel(4 * 100 * footprint_share / floor_area_unit, cells[0].weight, 0.05);
    try testing.expectEqual(residentsWeight(8) * cells[0].weight, weightOf(cells[0], 8));
}

test "hasRemark: a stopped query is partial" {
    const partial =
        \\{"version":0.6,"elements":[],"remark":"runtime error: Query timed out in \"query\" at line 1 after 181 seconds."}
    ;
    const whole =
        \\{"version":0.6,"elements":[{"type":"way","id":1}]}
    ;
    try std.testing.expect(hasRemark(partial));
    try std.testing.expect(!hasRemark(whole));
}
