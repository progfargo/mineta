//! The best waiting spots near a point: points on the roads around it that a
//! car gets away from fastest, judged on the average turn-penalised driving time
//! to the roads within the call reach. Ported from the server's best_spot_lib
//! with the same numbers.
//!
//! Pure arithmetic over an Overpass answer: no database, no network, so it can
//! run on a worker thread.

const std = @import("std");
const geo = @import("geo");
const poi = @import("poi");

const Allocator = std.mem.Allocator;

const candidate_radius_m = 350.0;
const max_candidates = 120;
const max_targets = 150;
pub const top_n = 3;
const min_spot_separation_m = 75.0;
const max_travel_seconds = 600.0;
const min_reached_fraction = 0.7;

const u_turn_penalty_s = 45.0;
const left_turn_penalty_s = 20.0;
const right_turn_penalty_s = 5.0;
const signal_penalty_s = 25.0;

// --- Road data -----------------------------------------------------------------

/// Covers the widest call reach from anywhere inside a tile.
pub const fetch_radius_m = 2000;
/// Tile grid size, about 1 km.
pub const tile_snap_deg = 0.01;
pub const cache_max_age_s = 30 * 24 * 3600;
pub const road_url = "https://overpass-api.de/api/interpreter";

pub const Tile = struct { lat: f64, lng: f64 };

pub fn tileOf(lat: f64, lng: f64) Tile {
    return .{ .lat = @round(lat / tile_snap_deg) * tile_snap_deg, .lng = @round(lng / tile_snap_deg) * tile_snap_deg };
}

/// The cache row covering a point.
pub fn tileKey(a: Allocator, lat: f64, lng: f64) ![]const u8 {
    const t = tileOf(lat, lng);
    return std.fmt.allocPrint(a, "{d:.2}_{d:.2}", .{ t.lat, t.lng });
}

pub fn roadQuery(a: Allocator, lat: f64, lng: f64) ![]const u8 {
    const t = tileOf(lat, lng);
    return std.fmt.allocPrint(a, "[out:json][timeout:30];way(around:{d},{d:.6},{d:.6})[\"highway\"~\"^(motorway|trunk|primary|secondary|tertiary|unclassified|residential|living_street|service|motorway_link|trunk_link|primary_link|secondary_link|tertiary_link)$\"];(._;>;);out;", .{ fetch_radius_m, t.lat, t.lng });
}

// --- Graph ---------------------------------------------------------------------

const Node = struct { lat: f64, lng: f64, signal: bool };

const Edge = struct {
    from: u32,
    to: u32,
    seconds: f64,
    /// Segment bearing in degrees, 0 = north, clockwise.
    bearing: f64,
    class: []const u8,
    name: []const u8,
    /// OSM lanes, 0 when the way does not say.
    lanes: i64,
    oneway: bool,
    /// Bridge or tunnel: nowhere to pull over.
    blocked: bool,
};

pub const Graph = struct {
    nodes: []const Node,
    edges: []const Edge,
    out: []const []const u32,
    rev: []const []const u32,
};

/// Typical urban speeds per highway class, km/h. Static; no live traffic.
fn classSpeed(class: []const u8) ?f64 {
    const table = .{
        .{ "motorway", 90 },     .{ "motorway_link", 60 },  .{ "trunk", 70 },         .{ "trunk_link", 50 },
        .{ "primary", 55 },      .{ "primary_link", 45 },   .{ "secondary", 50 },     .{ "secondary_link", 40 },
        .{ "tertiary", 45 },     .{ "tertiary_link", 40 },  .{ "unclassified", 40 },  .{ "residential", 30 },
        .{ "living_street", 15 }, .{ "service", 15 },
    };
    inline for (table) |row| {
        if (std.mem.eql(u8, class, row[0])) return row[1];
    }
    return null;
}

fn lanesOf(e: poi.Element) i64 {
    const n = std.fmt.parseInt(i64, std.mem.trim(u8, e.tag("lanes"), " "), 10) catch return 0;
    return if (n < 0) 0 else n;
}

fn isBlocked(e: poi.Element) bool {
    for ([_][]const u8{ "bridge", "tunnel" }) |k| {
        const v = e.tag(k);
        if (v.len != 0 and !std.mem.eql(u8, v, "no")) return true;
    }
    return false;
}

pub fn buildGraph(a: Allocator, data: []const u8) !Graph {
    const elements = try poi.parseAnswer(a, data);
    var nodes: std.ArrayList(Node) = .empty;
    var index: std.AutoHashMapUnmanaged(i64, u32) = .empty;
    for (elements) |el| {
        if (!std.mem.eql(u8, el.type, "node")) continue;
        try index.put(a, el.id, @intCast(nodes.items.len));
        try nodes.append(a, .{ .lat = el.lat, .lng = el.lon, .signal = std.mem.eql(u8, el.tag("highway"), "traffic_signals") });
    }

    var edges: std.ArrayList(Edge) = .empty;
    for (elements) |el| {
        if (!std.mem.eql(u8, el.type, "way")) continue;
        const class = el.tag("highway");
        const speed = classSpeed(class) orelse continue;
        var oneway = el.tag("oneway");
        if (oneway.len == 0 and std.mem.eql(u8, el.tag("junction"), "roundabout")) oneway = "yes";
        const forward = !std.mem.eql(u8, oneway, "-1") and !std.mem.eql(u8, oneway, "reverse");
        const backward = !std.mem.eql(u8, oneway, "yes") and !std.mem.eql(u8, oneway, "1") and !std.mem.eql(u8, oneway, "true");
        const info: Edge = .{
            .from = 0,
            .to = 0,
            .seconds = 0,
            .bearing = 0,
            .class = class,
            .name = el.tag("name"),
            .lanes = lanesOf(el),
            .oneway = forward != backward,
            .blocked = isBlocked(el),
        };
        const way_nodes = el.nodes orelse continue;
        if (way_nodes.len < 2) continue;
        for (0..way_nodes.len - 1) |i| {
            const na = index.get(way_nodes[i]) orelse continue;
            const nb = index.get(way_nodes[i + 1]) orelse continue;
            const pa = nodes.items[na];
            const pb = nodes.items[nb];
            const meters = geo.haversineM(pa.lat, pa.lng, pb.lat, pb.lng);
            if (meters < 0.5) continue;
            const seconds = meters / (speed / 3.6);
            if (forward) try edges.append(a, withEnds(info, nodes.items, na, nb, seconds));
            if (backward) try edges.append(a, withEnds(info, nodes.items, nb, na, seconds));
        }
    }

    const out = try adjacency(a, nodes.items.len, edges.items, false);
    const rev = try adjacency(a, nodes.items.len, edges.items, true);
    return .{ .nodes = nodes.items, .edges = edges.items, .out = out, .rev = rev };
}

fn withEnds(info: Edge, nodes: []const Node, from: u32, to: u32, seconds: f64) Edge {
    var e = info;
    e.from = from;
    e.to = to;
    e.seconds = seconds;
    e.bearing = geo.bearingDeg(nodes[from].lat, nodes[from].lng, nodes[to].lat, nodes[to].lng);
    return e;
}

/// Edge indices leaving each node, or arriving at it when reverse.
fn adjacency(a: Allocator, node_count: usize, edges: []const Edge, reverse: bool) ![]const []const u32 {
    const counts = try a.alloc(u32, node_count);
    @memset(counts, 0);
    for (edges) |e| counts[if (reverse) e.to else e.from] += 1;
    const lists = try a.alloc([]u32, node_count);
    for (lists, counts) |*l, n| l.* = try a.alloc(u32, n);
    @memset(counts, 0);
    for (edges, 0..) |e, i| {
        const n = if (reverse) e.to else e.from;
        lists[n][counts[n]] = @intCast(i);
        counts[n] += 1;
    }
    return lists;
}

// --- Which roads a driver can wait on --------------------------------------------

fn isWaitable(class: []const u8) bool {
    for ([_][]const u8{ "motorway", "trunk", "service" }) |c| {
        if (std.mem.eql(u8, class, c)) return false;
    }
    return !std.mem.endsWith(u8, class, "_link");
}

fn isMainRoad(class: []const u8) bool {
    for ([_][]const u8{ "primary", "secondary", "tertiary" }) |c| {
        if (std.mem.eql(u8, class, c)) return true;
    }
    return false;
}

fn isWide(e: *const Edge) bool {
    if (!isMainRoad(e.class) or e.lanes == 0) return false;
    if (e.oneway) return e.lanes >= 3;
    return e.lanes >= 4;
}

/// A main road with no name: a slip road at a junction drawn as primary.
fn isConnector(e: *const Edge) bool {
    return isMainRoad(e.class) and e.name.len == 0;
}

const twin_search_m = 35.0;
const twin_near_m = 6.0;

/// A coarse grid over the middles of one-way main-road segments, so a candidate
/// can look for the other half of a divided road beside it.
const CarriageIndex = struct {
    cells: std.AutoHashMapUnmanaged([2]i64, std.ArrayList(u32)) = .empty,
    d_lat: f64 = 1,
    d_lng: f64 = 1,

    fn init(a: Allocator, g: *const Graph) !CarriageIndex {
        var ix: CarriageIndex = .{};
        if (g.nodes.len == 0) return ix;
        ix.d_lat = twin_search_m / 110540.0;
        ix.d_lng = ix.d_lat / @max(0.2, @cos(g.nodes[0].lat * std.math.pi / 180.0));
        for (g.edges, 0..) |e, i| {
            if (!e.oneway or !isMainRoad(e.class)) continue;
            const m = edgeMid(g, @intCast(i));
            const gop = try ix.cells.getOrPut(a, ix.key(m.lat, m.lng));
            if (!gop.found_existing) gop.value_ptr.* = .empty;
            try gop.value_ptr.append(a, @intCast(i));
        }
        return ix;
    }

    fn key(ix: *const CarriageIndex, lat: f64, lng: f64) [2]i64 {
        return .{ @intFromFloat(@floor(lat / ix.d_lat)), @intFromFloat(@floor(lng / ix.d_lng)) };
    }

    /// One carriageway of a divided road: a one-way main road with another one
    /// running the other way a few metres off.
    fn isDivided(ix: *const CarriageIndex, g: *const Graph, edge: u32) bool {
        const e = &g.edges[edge];
        if (!e.oneway or !isMainRoad(e.class)) return false;
        const m = edgeMid(g, edge);
        const k = ix.key(m.lat, m.lng);
        var dx: i64 = -1;
        while (dx <= 1) : (dx += 1) {
            var dy: i64 = -1;
            while (dy <= 1) : (dy += 1) {
                const list = ix.cells.get(.{ k[0] + dx, k[1] + dy }) orelse continue;
                for (list.items) |other| {
                    if (other == edge) continue;
                    const f = &g.edges[other];
                    if (@abs(geo.normDeltaDeg(f.bearing - e.bearing)) <= 150) continue;
                    const o = edgeMid(g, other);
                    const d = geo.haversineM(m.lat, m.lng, o.lat, o.lng);
                    if (d > twin_near_m and d <= twin_search_m) return true;
                }
            }
        }
        return false;
    }
};

fn edgeMid(g: *const Graph, edge: u32) geo.LatLng {
    const e = &g.edges[edge];
    const p = g.nodes[e.from];
    const q = g.nodes[e.to];
    return .{ .lat = (p.lat + q.lat) / 2, .lng = (p.lng + q.lng) / 2 };
}

const dead_end_span_m = 400.0;
const dead_end_nodes = 120;

/// The edge sits in a pocket of streets with one way in and out of it.
fn inDeadEnd(a: Allocator, g: *const Graph, edge: u32) !bool {
    const e = &g.edges[edge];
    return try closedPocket(a, g, edge, e.to) or try closedPocket(a, g, edge, e.from);
}

/// Walks the streets on one side of an edge without using the edge itself: a
/// pocket when the walk runs out inside the caps, ordinary road when it grows
/// past them or comes round to the other end of the edge.
fn closedPocket(a: Allocator, g: *const Graph, edge: u32, start: u32) !bool {
    const e = &g.edges[edge];
    const other = if (start == e.to) e.from else e.to;
    var seen: std.AutoHashMapUnmanaged(u32, void) = .empty;
    defer seen.deinit(a);
    try seen.put(a, start, {});
    var queue: std.ArrayList(u32) = .empty;
    defer queue.deinit(a);
    try queue.append(a, start);
    var head: usize = 0;
    var span: f64 = 0;
    while (head < queue.items.len) {
        const n = queue.items[head];
        head += 1;
        for ([2][]const u32{ g.out[n], g.rev[n] }) |list| {
            for (list) |f| {
                const g2 = &g.edges[f];
                if (f == edge or (g2.from == e.to and g2.to == e.from)) continue;
                const next = if (g2.to == n) g2.from else g2.to;
                if (next == other) return false;
                if (seen.contains(next)) continue;
                span += geo.haversineM(g.nodes[n].lat, g.nodes[n].lng, g.nodes[next].lat, g.nodes[next].lng);
                if (span > dead_end_span_m or seen.count() >= dead_end_nodes) return false;
                try seen.put(a, next, {});
                try queue.append(a, next);
            }
        }
    }
    return true;
}

// --- Search ----------------------------------------------------------------------

pub const Spot = struct {
    lat: f64,
    lng: f64,
    /// Average turn-penalised exit time to the sampled area.
    seconds: i64,
    /// Parking heading in degrees, 0 = north, clockwise.
    bearing: i64,
    /// OSM way name, may be empty.
    street: []const u8,
};

const Candidate = struct { edge: u32, frac: f64, lat: f64, lng: f64, dist: f64 };

/// Up to top_n waiting spots near the point, best first. area_radius_m is the
/// ground they are judged on (poi.callReach).
pub fn findSpots(a: Allocator, g: *const Graph, lat: f64, lng: f64, area_radius_m: f64) ![]Spot {
    const targets = try sampleTargets(a, g, lat, lng, area_radius_m);
    if (targets.len == 0) return &.{};

    const Scored = struct { cand: Candidate, score: f64 };
    var list: std.ArrayList(Scored) = .empty;
    const cands = try candidates(a, g, lat, lng);
    const edge_dist = try a.alloc(f64, g.edges.len);
    const node_arr = try a.alloc(f64, g.nodes.len);
    for (cands) |c| {
        if (try scoreCandidate(a, g, c, targets, edge_dist, node_arr)) |s| try list.append(a, .{ .cand = c, .score = s });
    }
    std.mem.sort(Scored, list.items, {}, struct {
        fn lt(_: void, x: Scored, y: Scored) bool {
            return x.score < y.score;
        }
    }.lt);

    var spots: std.ArrayList(Spot) = .empty;
    for (list.items) |sc| {
        if (tooClose(spots.items, sc.cand.lat, sc.cand.lng)) continue;
        const e = g.edges[sc.cand.edge];
        try spots.append(a, .{
            .lat = sc.cand.lat,
            .lng = sc.cand.lng,
            .seconds = @intFromFloat(@round(sc.score)),
            .bearing = @intFromFloat(@round(e.bearing)),
            .street = e.name,
        });
        if (spots.items.len == top_n) break;
    }
    return spots.items;
}

/// Points on waitable directed edges near the point. The first pass keeps out
/// the roads a driver cannot stand on; where that leaves nothing, the wide
/// roads come back in.
fn candidates(a: Allocator, g: *const Graph, lat: f64, lng: f64) ![]Candidate {
    const strict = try gather(a, g, lat, lng, true);
    if (strict.len > 0) return strict;
    return gather(a, g, lat, lng, false);
}

fn gather(a: Allocator, g: *const Graph, lat: f64, lng: f64, strict: bool) ![]Candidate {
    var ix: CarriageIndex = if (strict) try CarriageIndex.init(a, g) else .{};
    _ = &ix;
    var list: std.ArrayList(Candidate) = .empty;
    for (g.edges, 0..) |*e, i| {
        const ei: u32 = @intCast(i);
        if (!isWaitable(e.class)) continue;
        if (strict and (e.blocked or isWide(e) or isConnector(e) or ix.isDivided(g, ei))) continue;
        const p = g.nodes[e.from];
        const q = g.nodes[e.to];
        const proj = geo.projectOnSegment(lat, lng, p.lat, p.lng, q.lat, q.lng);
        const dist = geo.haversineM(lat, lng, proj.lat, proj.lng);
        if (dist > candidate_radius_m) continue;
        // Last: it walks the streets around the edge.
        if (try inDeadEnd(a, g, ei)) continue;
        try list.append(a, .{ .edge = ei, .frac = proj.frac, .lat = proj.lat, .lng = proj.lng, .dist = dist });
    }
    std.mem.sort(Candidate, list.items, {}, struct {
        fn lt(_: void, x: Candidate, y: Candidate) bool {
            return x.dist < y.dist;
        }
    }.lt);
    if (list.items.len > max_candidates) return list.items[0..max_candidates];
    return list.items;
}

/// Up to max_targets graph nodes around the point, spread evenly: stand-ins for
/// where a pickup could be.
fn sampleTargets(a: Allocator, g: *const Graph, lat: f64, lng: f64, radius_m: f64) ![]u32 {
    var all: std.ArrayList(u32) = .empty;
    for (g.nodes, 0..) |n, i| {
        if (geo.haversineM(lat, lng, n.lat, n.lng) <= radius_m) try all.append(a, @intCast(i));
    }
    if (all.items.len <= max_targets) return all.items;
    const sampled = try a.alloc(u32, max_targets);
    const stride = @as(f64, @floatFromInt(all.items.len)) / @as(f64, max_targets);
    for (sampled, 0..) |*s, i| s.* = all.items[@intFromFloat(@as(f64, @floatFromInt(i)) * stride)];
    return sampled;
}

/// The average arrival time from the candidate to the targets; null when it
/// reaches too few of them.
fn scoreCandidate(a: Allocator, g: *const Graph, c: Candidate, targets: []const u32, edge_dist: []f64, node_arr: []f64) !?f64 {
    const start_cost = (1 - c.frac) * g.edges[c.edge].seconds;
    try travelTimes(a, g, c.edge, start_cost, edge_dist, node_arr);
    var sum: f64 = 0;
    var reached: usize = 0;
    for (targets) |t| {
        const v = node_arr[t];
        if (!std.math.isInf(v)) {
            sum += v;
            reached += 1;
        }
    }
    if (@as(f64, @floatFromInt(reached)) < min_reached_fraction * @as(f64, @floatFromInt(targets.len))) return null;
    return sum / @as(f64, @floatFromInt(reached));
}

fn tooClose(spots: []const Spot, lat: f64, lng: f64) bool {
    for (spots) |s| {
        if (geo.haversineM(lat, lng, s.lat, s.lng) < min_spot_separation_m) return true;
    }
    return false;
}

/// The manoeuvre from edge e onto edge f at their shared node: signal, then turn
/// sharpness. Right-hand traffic.
fn transitionPenalty(g: *const Graph, e: *const Edge, f: *const Edge) f64 {
    var p: f64 = 0;
    if (g.nodes[e.to].signal) p += signal_penalty_s;
    const d = geo.normDeltaDeg(f.bearing - e.bearing);
    if (d > 150 or d < -150) {
        p += u_turn_penalty_s;
    } else if (d < -45) {
        p += left_turn_penalty_s;
    } else if (d > 45) {
        p += right_turn_penalty_s;
    }
    return p;
}

const QItem = struct { edge: u32, dist: f64 };

fn qLess(_: void, x: QItem, y: QItem) std.math.Order {
    return std.math.order(x.dist, y.dist);
}

/// Dijkstra over directed edges from start_edge: the earliest arrival per node,
/// +inf past max_travel_seconds. States are edges because the turn penalty
/// depends on the pair taken.
fn travelTimes(a: Allocator, g: *const Graph, start_edge: u32, start_cost: f64, edge_dist: []f64, node_arr: []f64) !void {
    const inf = std.math.inf(f64);
    @memset(edge_dist, inf);
    @memset(node_arr, inf);
    var q = std.PriorityQueue(QItem, void, qLess).initContext({});
    defer q.deinit(a);
    try q.push(a, .{ .edge = start_edge, .dist = start_cost });
    edge_dist[start_edge] = start_cost;
    while (q.pop()) |it| {
        if (it.dist > edge_dist[it.edge]) continue;
        const e = &g.edges[it.edge];
        if (it.dist < node_arr[e.to]) node_arr[e.to] = it.dist;
        if (it.dist >= max_travel_seconds) continue;
        for (g.out[e.to]) |fi| {
            const f = &g.edges[fi];
            const nd = it.dist + transitionPenalty(g, e, f) + f.seconds;
            if (nd < edge_dist[fi]) {
                edge_dist[fi] = nd;
                try q.push(a, .{ .edge = fi, .dist = nd });
            }
        }
    }
}

/// The heading in words: eight points of the compass.
pub fn compassWord(bearing: i64) []const u8 {
    const words = [_][]const u8{ "north", "north-east", "east", "south-east", "south", "south-west", "west", "north-west" };
    const d: f64 = @floatFromInt(@mod(bearing, 360));
    const i: usize = @intFromFloat(@round(d / 45.0));
    return words[i % 8];
}

// ---------------------------------------------------------------------------
// Tests (zig build test)

const testing = std.testing;

/// A small grid of two-way residential streets, 0.001 degrees apart.
fn gridAnswer(a: Allocator, size: usize) ![]const u8 {
    var s: std.ArrayList(u8) = .empty;
    try s.appendSlice(a, "{\"elements\":[");
    var first = true;
    for (0..size) |r| {
        for (0..size) |c| {
            if (!first) try s.append(a, ',');
            first = false;
            try s.print(a, "{{\"type\":\"node\",\"id\":{d},\"lat\":{d},\"lon\":{d}}}", .{ r * 100 + c + 1, 41.0 + @as(f64, @floatFromInt(r)) * 0.001, 29.0 + @as(f64, @floatFromInt(c)) * 0.001 });
        }
    }
    var way: usize = 1000;
    for (0..size) |r| {
        try s.print(a, ",{{\"type\":\"way\",\"id\":{d},\"nodes\":[", .{way});
        way += 1;
        for (0..size) |c| try s.print(a, "{s}{d}", .{ if (c == 0) "" else ",", r * 100 + c + 1 });
        try s.print(a, "],\"tags\":{{\"highway\":\"residential\",\"name\":\"Row {d}\"}}}}", .{r});
    }
    for (0..size) |c| {
        try s.print(a, ",{{\"type\":\"way\",\"id\":{d},\"nodes\":[", .{way});
        way += 1;
        for (0..size) |r| try s.print(a, "{s}{d}", .{ if (r == 0) "" else ",", r * 100 + c + 1 });
        try s.print(a, "],\"tags\":{{\"highway\":\"residential\",\"name\":\"Col {d}\"}}}}", .{c});
    }
    try s.appendSlice(a, "]}");
    return s.items;
}

test "spots on a street grid" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const g = try buildGraph(a, try gridAnswer(a, 7));
    try testing.expectEqual(49, g.nodes.len);
    // 7 rows x 6 segments x 2 directions, twice.
    try testing.expectEqual(168, g.edges.len);
    const spots = try findSpots(a, &g, 41.003, 29.003, 400);
    try testing.expectEqual(3, spots.len);
    for (spots[1..], 0..) |s, i| try testing.expect(s.seconds >= spots[i].seconds);
    try testing.expect(std.mem.startsWith(u8, spots[0].street, "Row") or std.mem.startsWith(u8, spots[0].street, "Col"));
    try testing.expect(geo.haversineM(spots[0].lat, spots[0].lng, spots[1].lat, spots[1].lng) >= min_spot_separation_m);
}

test "dead ends and compass words" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const g = try buildGraph(a,
        \\{"elements":[{"type":"node","id":1,"lat":41.0,"lon":29.0},{"type":"node","id":2,"lat":41.0,"lon":29.001},{"type":"node","id":3,"lat":41.001,"lon":29.001},
        \\{"type":"way","id":10,"nodes":[1,2,3],"tags":{"highway":"residential","oneway":"yes"}}]}
    );
    try testing.expectEqual(2, g.edges.len);
    try testing.expect(try inDeadEnd(a, &g, 0));
    try testing.expectEqualStrings("north", compassWord(-10));
    try testing.expectEqualStrings("south-west", compassWord(225));
    try testing.expectEqualStrings("41.01_29.00", try tileKey(a, 41.0123, 29.0049));
}
