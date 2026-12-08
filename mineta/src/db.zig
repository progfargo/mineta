//! The data layer: SQLite on the phone.
//!
//! mineta.db holds what the driver made and what a city build produced: their
//! saved locations, the cities the app has met, and the places of each city.
//! map.db holds what can be downloaded again - map tiles, road data and the raw
//! Overpass answers of a city build - so losing it costs network, not data.

const std = @import("std");
const c = @import("c");

pub const Error = error{SqliteError};

/// sqlite3_bind_text's "copy the text" marker, from src/sqlite_helpers.c.
extern fn mineta_sqlite_transient() c.sqlite3_destructor_type;

/// Now (unix seconds).
pub fn now() i64 {
    return @intCast(c.time(null));
}

// ---------------------------------------------------------------------------
// Records

pub const Location = struct { id: i64, name: []const u8, lat: f64, lng: f64 };

pub const Box = struct { south: f64, west: f64, north: f64, east: f64 };

pub const City = struct {
    id: i64,
    name: []const u8,
    south: f64,
    west: f64,
    north: f64,
    east: f64,
    last_update: i64,
    /// The next building tile to fetch; -1 when the buildings are in.
    buildings_at: i64,

    pub fn box(rec: City) Box {
        return .{ .south = rec.south, .west = rec.west, .north = rec.north, .east = rec.east };
    }
};

/// One place a city build found: where it is, which category's timetable it
/// keeps, and its own hours (-1 when unknown). weight is 1 for a place; for
/// a cell of buildings ("residents") it is the floor area in units.
pub const Place = struct { lat: f64, lng: f64, category: []const u8, open_hour: i64, close_hour: i64, weight: f64 = 1 };

/// One line of the API log: what happened in one minute, and how often.
/// kind is "info" or "error".
pub const ApiLog = struct { minute: i64, kind: []const u8, source: []const u8, message: []const u8, count: i64 };

pub const InsertError = error{Duplicate} || Error;

pub const Db = struct {
    handle: *c.sqlite3,

    pub fn open(path: [*:0]const u8) Error!Db {
        var db = try openRaw(path);
        errdefer db.close();
        try db.exec("PRAGMA foreign_keys = ON");
        try db.exec(
            \\CREATE TABLE IF NOT EXISTS location (
            \\    locationId INTEGER PRIMARY KEY,
            \\    name TEXT NOT NULL UNIQUE,
            \\    lat REAL NOT NULL,
            \\    lng REAL NOT NULL
            \\);
            \\DROP TABLE IF EXISTS apiError;
            \\CREATE TABLE IF NOT EXISTS apiLog (
            \\    minute INTEGER NOT NULL,
            \\    kind TEXT NOT NULL,
            \\    source TEXT NOT NULL,
            \\    message TEXT NOT NULL,
            \\    count INTEGER NOT NULL DEFAULT 1,
            \\    PRIMARY KEY (minute, kind, source, message)
            \\);
            \\CREATE TABLE IF NOT EXISTS city (
            \\    cityId INTEGER PRIMARY KEY,
            \\    name TEXT NOT NULL UNIQUE,
            \\    south REAL NOT NULL,
            \\    west REAL NOT NULL,
            \\    north REAL NOT NULL,
            \\    east REAL NOT NULL,
            \\    lastUpdate INTEGER NOT NULL DEFAULT 0,
            \\    buildingsAt INTEGER NOT NULL DEFAULT 0
            \\);
            \\CREATE TABLE IF NOT EXISTS poiPlace (
            \\    cityId INTEGER NOT NULL REFERENCES city(cityId) ON DELETE CASCADE,
            \\    lat REAL NOT NULL,
            \\    lng REAL NOT NULL,
            \\    category TEXT NOT NULL,
            \\    openHour INTEGER NOT NULL DEFAULT -1,
            \\    closeHour INTEGER NOT NULL DEFAULT -1,
            \\    weight REAL NOT NULL DEFAULT 1
            \\);
            \\CREATE INDEX IF NOT EXISTS poiPlaceCityLatLng ON poiPlace(cityId, lat, lng);
            \\CREATE INDEX IF NOT EXISTS poiPlaceLatLng ON poiPlace(lat, lng);
        );
        // Columns added after the first release: an older file gets them here
        // (SQLite refuses a column that is already there; that is fine).
        db.exec("ALTER TABLE poiPlace ADD COLUMN weight REAL NOT NULL DEFAULT 1") catch {};
        db.exec("ALTER TABLE city ADD COLUMN buildingsAt INTEGER NOT NULL DEFAULT 0") catch {};
        return db;
    }

    /// map.db: everything here is downloaded again when missing.
    pub fn openMap(path: [*:0]const u8) Error!Db {
        var db = try openRaw(path);
        errdefer db.close();
        try db.exec(
            \\CREATE TABLE IF NOT EXISTS tile (
            \\    z INTEGER NOT NULL,
            \\    x INTEGER NOT NULL,
            \\    y INTEGER NOT NULL,
            \\    fetchTime INTEGER NOT NULL,
            \\    data BLOB NOT NULL,
            \\    PRIMARY KEY (z, x, y)
            \\);
            \\CREATE INDEX IF NOT EXISTS tileTime ON tile(fetchTime);
            \\CREATE TABLE IF NOT EXISTS roadTile (
            \\    tileId TEXT PRIMARY KEY,
            \\    fetchTime INTEGER NOT NULL,
            \\    data BLOB NOT NULL
            \\);
            \\CREATE TABLE IF NOT EXISTS poiCache (
            \\    cacheId TEXT PRIMARY KEY,
            \\    fetchTime INTEGER NOT NULL,
            \\    data BLOB NOT NULL
            \\);
        );
        return db;
    }

    fn openRaw(path: [*:0]const u8) Error!Db {
        var h: ?*c.sqlite3 = null;
        if (c.sqlite3_open(path, &h) != c.SQLITE_OK) {
            if (h) |hh| {
                keepOpenError(hh);
                _ = c.sqlite3_close(hh);
            }
            return error.SqliteError;
        }
        return .{ .handle = h.? };
    }

    /// SQLite's message when open failed; the connection is closed by then.
    pub var open_error_buf: [256]u8 = @splat(0);

    fn keepOpenError(h: *c.sqlite3) void {
        const msg = std.mem.span(c.sqlite3_errmsg(h));
        const n = @min(msg.len, open_error_buf.len - 1);
        @memcpy(open_error_buf[0..n], msg[0..n]);
        open_error_buf[n] = 0;
    }

    /// An unfinalized statement makes sqlite3_close return SQLITE_BUSY; debug
    /// builds catch that here.
    pub fn close(db: *Db) void {
        const rc = c.sqlite3_close(db.handle);
        std.debug.assert(rc == c.SQLITE_OK);
    }

    pub fn errorMessage(db: *Db) [*:0]const u8 {
        return c.sqlite3_errmsg(db.handle);
    }

    pub fn exec(db: *Db, sql: [*:0]const u8) Error!void {
        if (c.sqlite3_exec(db.handle, sql, null, null, null) != c.SQLITE_OK) return error.SqliteError;
    }

    // --- Saved locations -----------------------------------------------------

    pub fn locationList(db: *Db, a: std.mem.Allocator) ![]Location {
        return db.list(Location, a, "select locationId, name, lat, lng from location order by name", .{});
    }

    pub fn locationGet(db: *Db, a: std.mem.Allocator, id: i64) !?Location {
        return db.one(Location, a, "select locationId, name, lat, lng from location where locationId = ?", .{id});
    }

    pub fn locationInsert(db: *Db, name: []const u8, lat: f64, lng: f64) InsertError!void {
        db.run("insert into location(name, lat, lng) values(?, ?, ?)", .{ name, lat, lng }) catch |err| {
            if (db.isUniqueViolation()) return error.Duplicate;
            return err;
        };
    }

    pub fn locationRename(db: *Db, id: i64, name: []const u8) InsertError!void {
        db.run("update location set name = ? where locationId = ?", .{ name, id }) catch |err| {
            if (db.isUniqueViolation()) return error.Duplicate;
            return err;
        };
    }

    pub fn locationDelete(db: *Db, id: i64) Error!void {
        try db.run("delete from location where locationId = ?", .{id});
    }

    fn isUniqueViolation(db: *Db) bool {
        return c.sqlite3_extended_errcode(db.handle) == c.SQLITE_CONSTRAINT_UNIQUE;
    }

    // --- API log -----------------------------------------------------------------

    /// How long the log keeps a line.
    pub const api_log_keep_minutes = 30 * 24 * 60;

    /// The same line in the same minute is one row with a count.
    pub fn apiLogAdd(db: *Db, minute: i64, kind: []const u8, source: []const u8, message: []const u8) Error!void {
        try db.run("insert into apiLog(minute, kind, source, message) values(?, ?, ?, ?) on conflict(minute, kind, source, message) do update set count = count + 1", .{ minute, kind, source, message });
        try db.run("delete from apiLog where minute < ?", .{minute - api_log_keep_minutes});
    }

    pub fn apiLogClear(db: *Db) Error!void {
        try db.run("delete from apiLog", .{});
    }

    pub fn apiLogCount(db: *Db) Error!i64 {
        return db.count("select count(*) from apiLog", .{});
    }

    /// Newest first; within a minute, the last written first.
    pub fn apiLogPage(db: *Db, a: std.mem.Allocator, limit: i64, offset: i64) ![]ApiLog {
        return db.list(ApiLog, a, "select minute, kind, source, message, count from apiLog order by minute desc, rowid desc limit ? offset ?", .{ limit, offset });
    }

    // --- Cities ---------------------------------------------------------------

    const city_cols = "cityId, name, south, west, north, east, lastUpdate, buildingsAt";

    /// The city whose bounds hold the point. Bounding boxes overlap where two
    /// cities lie side by side, so the smallest match wins.
    pub fn cityFind(db: *Db, a: std.mem.Allocator, lat: f64, lng: f64) !?City {
        return db.one(City, a, "select " ++ city_cols ++ " from city where ? between south and north and ? between west and east order by (north - south) * (east - west) limit 1", .{ lat, lng });
    }

    /// A name already in the table is not an error: the existing row stands.
    pub fn cityInsert(db: *Db, name: []const u8, b: Box) Error!void {
        try db.run("insert or ignore into city(name, south, west, north, east, lastUpdate) values(?, ?, ?, ?, ?, 0)", .{ name, b.south, b.west, b.north, b.east });
    }

    /// The city most in need of a build: never built first, then the stalest
    /// past the cutoff.
    pub fn cityNextToBuild(db: *Db, a: std.mem.Allocator, cutoff: i64) !?City {
        return db.one(City, a, "select " ++ city_cols ++ " from city where lastUpdate = 0 or lastUpdate < ? order by lastUpdate limit 1", .{cutoff});
    }

    /// Replaces a city's places and stamps it, in one transaction: the stamp
    /// and the places can never disagree.
    pub fn cityReplacePlaces(db: *Db, city_id: i64, places: []const Place, t: i64) Error!void {
        try db.exec("BEGIN");
        errdefer db.exec("ROLLBACK") catch {};
        try db.run("delete from poiPlace where cityId = ?", .{city_id});
        try db.insertPlaces(city_id, places);
        // The buildings are fetched again after the places.
        try db.run("update city set lastUpdate = ?, buildingsAt = 0 where cityId = ?", .{ t, city_id });
        try db.exec("COMMIT");
    }

    /// Every place inside the box, whatever city it belongs to.
    fn insertPlaces(db: *Db, city_id: i64, places: []const Place) Error!void {
        var st = try Stmt.prepare(db, "insert into poiPlace(cityId, lat, lng, category, openHour, closeHour, weight) values(?, ?, ?, ?, ?, ?, ?)");
        defer st.finalize();
        for (places) |p| {
            _ = c.sqlite3_reset(st.handle);
            try st.bindAll(.{ city_id, p.lat, p.lng, p.category, p.open_hour, p.close_hour, p.weight });
            try st.done();
        }
    }

    /// A built city whose buildings are not all in yet.
    pub fn cityBuildingsPending(db: *Db, a: std.mem.Allocator) !?City {
        return db.one(City, a, "select " ++ city_cols ++ " from city where lastUpdate > 0 and buildingsAt >= 0 order by lastUpdate limit 1", .{});
    }

    /// Stores one building tile's cells (replacing any from an earlier try)
    /// and moves the city on to the next tile; next = -1 when it was the last.
    pub fn cityAddBuildings(db: *Db, city_id: i64, category: []const u8, tile: Box, cells: []const Place, next: i64) Error!void {
        try db.exec("BEGIN");
        errdefer db.exec("ROLLBACK") catch {};
        try db.run("delete from poiPlace where cityId = ? and category = ? and lat >= ? and lat < ? and lng >= ? and lng < ?", .{ city_id, category, tile.south, tile.north, tile.west, tile.east });
        try db.insertPlaces(city_id, cells);
        try db.run("update city set buildingsAt = ? where cityId = ?", .{ next, city_id });
        try db.exec("COMMIT");
    }

    pub fn placesInBox(db: *Db, a: std.mem.Allocator, b: Box) ![]Place {
        return db.list(Place, a, "select lat, lng, category, openHour, closeHour, weight from poiPlace where lat between ? and ? and lng between ? and ?", .{ b.south, b.north, b.west, b.east });
    }

    // --- map.db ----------------------------------------------------------------

    /// Map tile cache; anything older than not_before is ignored.
    pub fn tileGet(db: *Db, a: std.mem.Allocator, z: i64, x: i64, y: i64, not_before: i64) !?[]const u8 {
        var st = try Stmt.prepare(db, "select data from tile where z = ? and x = ? and y = ? and fetchTime >= ?");
        defer st.finalize();
        try st.bindAll(.{ z, x, y, not_before });
        if (!try st.step()) return null;
        return try st.blob(a, 0);
    }

    const tile_cache_max = 4000;

    pub fn tilePut(db: *Db, z: i64, x: i64, y: i64, t: i64, data: []const u8) Error!void {
        var st = try Stmt.prepare(db, "insert or replace into tile(z, x, y, fetchTime, data) values(?, ?, ?, ?, ?)");
        defer st.finalize();
        try st.bindAll(.{ z, x, y, t });
        try st.bindBlob(5, data);
        try st.done();
        // The cache must not grow without bound: the oldest tiles go.
        try db.run("delete from tile where rowid in (select rowid from tile order by fetchTime desc limit -1 offset ?)", .{tile_cache_max});
    }

    pub const Cached = struct { data: []const u8, fetch_time: i64 };

    /// A cached Overpass answer by key, from roadTile or poiCache.
    pub fn cacheGet(db: *Db, a: std.mem.Allocator, comptime table: []const u8, comptime id_col: []const u8, id: []const u8) !?Cached {
        var st = try Stmt.prepare(db, "select data, fetchTime from " ++ table ++ " where " ++ id_col ++ " = ?");
        defer st.finalize();
        try st.bindAll(.{id});
        if (!try st.step()) return null;
        return .{ .data = try st.blob(a, 0), .fetch_time = st.int(1) };
    }

    pub fn cachePut(db: *Db, comptime table: []const u8, comptime id_col: []const u8, id: []const u8, t: i64, data: []const u8) Error!void {
        var st = try Stmt.prepare(db, "insert or replace into " ++ table ++ "(" ++ id_col ++ ", fetchTime, data) values(?, ?, ?)");
        defer st.finalize();
        try st.bindAll(.{ id, t });
        try st.bindBlob(3, data);
        try st.done();
    }

    pub fn roadGet(db: *Db, a: std.mem.Allocator, id: []const u8) !?Cached {
        return db.cacheGet(a, "roadTile", "tileId", id);
    }

    pub fn roadPut(db: *Db, id: []const u8, t: i64, data: []const u8) Error!void {
        return db.cachePut("roadTile", "tileId", id, t, data);
    }

    pub fn roadDelete(db: *Db, id: []const u8) Error!void {
        try db.run("delete from roadTile where tileId = ?", .{id});
    }

    pub fn poiCacheGet(db: *Db, a: std.mem.Allocator, id: []const u8) !?Cached {
        return db.cacheGet(a, "poiCache", "cacheId", id);
    }

    pub fn poiCachePut(db: *Db, id: []const u8, t: i64, data: []const u8) Error!void {
        return db.cachePut("poiCache", "cacheId", id, t, data);
    }

    pub fn poiCacheDelete(db: *Db, id: []const u8) Error!void {
        try db.run("delete from poiCache where cacheId = ?", .{id});
    }

    /// Drops city-build answers that are out of date, so the file does not
    /// grow with every city met: the islands (ids starting "island") once
    /// older than island_cutoff, everything else once older than cutoff.
    pub fn poiCacheClear(db: *Db, cutoff: i64, island_cutoff: i64) Error!void {
        try db.run("delete from poiCache where fetchTime < ? and cacheId not like 'island%'", .{cutoff});
        try db.run("delete from poiCache where fetchTime < ? and cacheId like 'island%'", .{island_cutoff});
    }

    // --- Backup --------------------------------------------------------------

    /// Writes a consistent copy of the database to path (VACUUM INTO), in
    /// place of any file there.
    pub fn backupTo(db: *Db, path: [:0]const u8) Error!void {
        _ = c.remove(path.ptr);
        try db.run("VACUUM INTO ?", .{path});
    }

    // --- Query helpers ----------------------------------------------------------

    pub fn run(db: *Db, sql: [:0]const u8, args: anytype) Error!void {
        var st = try Stmt.prepare(db, sql);
        defer st.finalize();
        try st.bindAll(args);
        try st.done();
    }

    pub fn changes(db: *Db) i64 {
        return c.sqlite3_changes(db.handle);
    }

    pub fn one(db: *Db, comptime T: type, a: std.mem.Allocator, sql: [:0]const u8, args: anytype) !?T {
        var st = try Stmt.prepare(db, sql);
        defer st.finalize();
        try st.bindAll(args);
        if (!try st.step()) return null;
        return try st.read(T, a);
    }

    pub fn list(db: *Db, comptime T: type, a: std.mem.Allocator, sql: [:0]const u8, args: anytype) ![]T {
        var st = try Stmt.prepare(db, sql);
        defer st.finalize();
        try st.bindAll(args);
        var out: std.ArrayList(T) = .empty;
        while (try st.step()) try out.append(a, try st.read(T, a));
        return out.items;
    }

    pub fn count(db: *Db, sql: [:0]const u8, args: anytype) Error!i64 {
        var st = try Stmt.prepare(db, sql);
        defer st.finalize();
        try st.bindAll(args);
        _ = try st.step();
        return st.int(0);
    }
};

/// The file a restored backup waits in until the next start: next to the
/// database, with this added to its name.
pub const restore_suffix = ".restore";

/// Before the database is opened: a backup waiting at path ++ restore_suffix
/// takes the database's place, and the old database's journal files go, so
/// SQLite does not play them into the restored one. True when it did.
pub fn takeRestored(path: [:0]const u8) bool {
    var buf: [1100]u8 = undefined;
    const from = std.fmt.bufPrintSentinel(&buf, "{s}{s}", .{ path, restore_suffix }, 0) catch return false;
    var probe: ?*c.FILE = c.fopen(from.ptr, "rb");
    if (probe == null) return false;
    _ = c.fclose(probe);
    probe = null;
    inline for (.{ "-journal", "-wal", "-shm" }) |ext| {
        var jbuf: [1100]u8 = undefined;
        const j = std.fmt.bufPrintSentinel(&jbuf, "{s}{s}", .{ path, ext }, 0) catch return false;
        _ = c.remove(j.ptr);
    }
    return c.rename(from.ptr, path.ptr) == 0;
}

/// Whether the file at path is a mineta database a backup can be restored
/// from: SQLite reads it, it is sound, and it has the saved locations and the
/// cities. Opened read-only; nothing in it changes.
pub fn isBackup(path: [*:0]const u8) bool {
    var h: ?*c.sqlite3 = null;
    defer _ = c.sqlite3_close(h);
    if (c.sqlite3_open_v2(path, &h, c.SQLITE_OPEN_READONLY, null) != c.SQLITE_OK) return false;
    var db: Db = .{ .handle = h.? };
    const tables = db.count("select count(*) from sqlite_master where type = 'table' and name in ('location', 'city')", .{}) catch return false;
    if (tables != 2) return false;
    var st = Stmt.prepare(&db, "PRAGMA quick_check") catch return false;
    defer st.finalize();
    if (!(st.step() catch return false)) return false;
    const r = c.sqlite3_column_text(st.handle, 0) orelse return false;
    return std.mem.eql(u8, std.mem.span(r), "ok");
}

/// A thin wrapper over sqlite3_stmt.
const Stmt = struct {
    db: *Db,
    handle: *c.sqlite3_stmt,

    fn prepare(db: *Db, sql: [:0]const u8) Error!Stmt {
        var h: ?*c.sqlite3_stmt = null;
        if (c.sqlite3_prepare_v2(db.handle, sql.ptr, @intCast(sql.len + 1), &h, null) != c.SQLITE_OK)
            return error.SqliteError;
        return .{ .db = db, .handle = h.? };
    }

    fn finalize(st: *Stmt) void {
        _ = c.sqlite3_finalize(st.handle);
    }

    fn bindOne(st: *Stmt, idx: c_int, v: anytype) Error!void {
        const rc = switch (@typeInfo(@TypeOf(v))) {
            .int, .comptime_int => c.sqlite3_bind_int64(st.handle, idx, v),
            .float, .comptime_float => c.sqlite3_bind_double(st.handle, idx, v),
            .bool => c.sqlite3_bind_int64(st.handle, idx, if (v) 1 else 0),
            .pointer => c.sqlite3_bind_text(st.handle, idx, v.ptr, @intCast(v.len), mineta_sqlite_transient()),
            else => @compileError("cannot bind " ++ @typeName(@TypeOf(v))),
        };
        if (rc != c.SQLITE_OK) return error.SqliteError;
    }

    fn bindAll(st: *Stmt, args: anytype) Error!void {
        inline for (args, 1..) |v, i| try st.bindOne(@intCast(i), v);
    }

    fn bindBlob(st: *Stmt, idx: c_int, data: []const u8) Error!void {
        if (c.sqlite3_bind_blob(st.handle, idx, data.ptr, @intCast(data.len), mineta_sqlite_transient()) != c.SQLITE_OK)
            return error.SqliteError;
    }

    /// True while there is a row, false when done.
    fn step(st: *Stmt) Error!bool {
        return switch (c.sqlite3_step(st.handle)) {
            c.SQLITE_ROW => true,
            c.SQLITE_DONE => false,
            else => error.SqliteError,
        };
    }

    fn done(st: *Stmt) Error!void {
        if (try st.step()) return error.SqliteError;
    }

    fn int(st: *Stmt, col: c_int) i64 {
        return c.sqlite3_column_int64(st.handle, col);
    }

    fn text(st: *Stmt, a: std.mem.Allocator, col: c_int) ![]const u8 {
        const p = c.sqlite3_column_text(st.handle, col);
        const n: usize = @intCast(c.sqlite3_column_bytes(st.handle, col));
        if (p == null) return a.dupe(u8, "");
        return a.dupe(u8, p[0..n]);
    }

    fn blob(st: *Stmt, a: std.mem.Allocator, col: c_int) ![]const u8 {
        const p: ?[*]const u8 = @ptrCast(c.sqlite3_column_blob(st.handle, col));
        const n: usize = @intCast(c.sqlite3_column_bytes(st.handle, col));
        return a.dupe(u8, (p orelse return a.dupe(u8, ""))[0..n]);
    }

    fn column(st: *Stmt, comptime F: type, a: std.mem.Allocator, col: c_int) !F {
        return switch (F) {
            i64 => st.int(col),
            f64 => c.sqlite3_column_double(st.handle, col),
            bool => st.int(col) != 0,
            []const u8 => try st.text(a, col),
            else => @compileError("cannot read " ++ @typeName(F)),
        };
    }

    /// Reads a row into T's fields in column order; a non-struct reads column 0.
    fn read(st: *Stmt, comptime T: type, a: std.mem.Allocator) !T {
        if (@typeInfo(T) != .@"struct") return st.column(T, a, 0);
        var out: T = undefined;
        const types = comptime std.meta.fieldTypes(T);
        inline for (comptime std.meta.fieldNames(T), 0..) |name, i| {
            @field(out, name) = try st.column(types[i], a, @intCast(i));
        }
        return out;
    }
};

// ---------------------------------------------------------------------------
// Tests (zig build test)

const testing = std.testing;

test "locations: unique names, rename, delete" {
    var db = try Db.open(":memory:");
    defer db.close();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try db.locationInsert("Kadikoy", 40.99, 29.02);
    try testing.expectError(error.Duplicate, db.locationInsert("Kadikoy", 41, 29));
    try db.locationInsert("Bulgurlu", 41.01, 29.07);
    const rows = try db.locationList(a);
    try testing.expectEqual(2, rows.len);
    try testing.expectEqualStrings("Bulgurlu", rows[0].name);
    try testing.expectError(error.Duplicate, db.locationRename(rows[0].id, "Kadikoy"));
    try db.locationRename(rows[0].id, "Altunizade");
    try db.locationDelete(rows[1].id);
    const left = try db.locationList(a);
    try testing.expectEqual(1, left.len);
    try testing.expectEqualStrings("Altunizade", left[0].name);
}

test "cities: smallest box wins, places replaced with the stamp" {
    var db = try Db.open(":memory:");
    defer db.close();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try db.cityInsert("Big", .{ .south = 40, .west = 28, .north = 42, .east = 30 });
    try db.cityInsert("Small", .{ .south = 40.9, .west = 28.9, .north = 41.1, .east = 29.1 });
    try db.cityInsert("Small", .{ .south = 0, .west = 0, .north = 1, .east = 1 });
    const city = (try db.cityFind(a, 41, 29)).?;
    try testing.expectEqualStrings("Small", city.name);
    try testing.expectEqual(0, city.last_update);
    try testing.expect((try db.cityFind(a, 10, 10)) == null);

    try db.cityReplacePlaces(city.id, &.{
        .{ .lat = 41, .lng = 29, .category = "bar", .open_hour = 18, .close_hour = 2 },
        .{ .lat = 41.001, .lng = 29.001, .category = "cafe", .open_hour = -1, .close_hour = -1 },
    }, 500);
    const places = try db.placesInBox(a, .{ .south = 40.99, .west = 28.99, .north = 41.0005, .east = 29.0005 });
    try testing.expectEqual(1, places.len);
    try testing.expectEqualStrings("bar", places[0].category);
    try testing.expectEqual(2, places[0].close_hour);
    try testing.expectEqual(500, (try db.cityFind(a, 41, 29)).?.last_update);
    try testing.expectEqualStrings("Big", (try db.cityNextToBuild(a, 100)).?.name);
}

test "map.db: road and city-build caches" {
    var db = try Db.openMap(":memory:");
    defer db.close();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try db.roadPut("41.00_29.00", 100, "{}");
    const r = (try db.roadGet(a, "41.00_29.00")).?;
    try testing.expectEqualStrings("{}", r.data);
    try testing.expectEqual(100, r.fetch_time);
    try db.poiCachePut("bar", 10, "x");
    try db.poiCachePut("island_1", 10, "y");
    try db.poiCacheClear(20, 5);
    try testing.expect((try db.poiCacheGet(a, "bar")) == null);
    try testing.expect((try db.poiCacheGet(a, "island_1")) != null);
    try db.poiCacheClear(20, 20);
    try testing.expect((try db.poiCacheGet(a, "island_1")) == null);
    try db.tilePut(3, 1, 2, 50, "png");
    try testing.expect((try db.tileGet(a, 3, 1, 2, 60)) == null);
    try testing.expectEqualStrings("png", (try db.tileGet(a, 3, 1, 2, 40)).?);
}

test "a backup is a sound copy" {
    var path_buf: [64]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&path_buf, "/tmp/mineta-backup-test-{d}.db", .{now()}, 0);
    defer _ = c.remove(path.ptr);
    var db = try Db.open(":memory:");
    defer db.close();
    try db.locationInsert("Moda", 40.98, 29.02);
    try db.backupTo(path);
    try testing.expect(isBackup(path.ptr));
    var copy = try Db.open(path.ptr);
    defer copy.close();
    try testing.expectEqual(1, try copy.count("select count(*) from location", .{}));
    try testing.expect(!isBackup("/tmp/mineta-no-such-file.db"));
}
