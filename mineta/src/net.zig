//! HTTPS requests. Java's HttpURLConnection runs them on its own thread (with
//! Android's certificate store) and writes the answer to a file; this side
//! polls. The headless UI test answers with a fake and never goes online.
//!
//! Each kind of request has its own slot, so they run side by side.

const std = @import("std");

const is_android = @import("builtin").abi.isAndroid();

extern fn mineta_android_http_start(slot: c_int, url: [*:0]const u8, user_agent: [*:0]const u8, path: [*:0]const u8, body_path: [*:0]const u8, timeout_ms: c_int) void;
extern fn mineta_android_http_state(slot: c_int, status: *c_int) c_int;
extern fn mineta_android_http_clear(slot: c_int) void;

extern fn fopen(path: [*:0]const u8, mode: [*:0]const u8) ?*anyopaque;
extern fn fclose(f: ?*anyopaque) c_int;
extern fn fread(buf: [*]u8, size: usize, n: usize, f: ?*anyopaque) usize;
extern fn fwrite(buf: [*]const u8, size: usize, n: usize, f: ?*anyopaque) usize;
extern fn remove(path: [*:0]const u8) c_int;

/// Java keeps one state per slot (MinetaActivity.HTTP_SLOTS).
pub const Slot = enum(u8) { tile0 = 0, tile1 = 1, rain = 2, road = 3, build = 4 };
const slot_count = 5;

pub const Request = struct {
    url: []const u8,
    user_agent: []const u8,
    timeout_ms: i32,
    /// A form body makes it a POST.
    body: ?[]const u8 = null,
};

pub const State = union(enum) {
    idle,
    pending,
    /// HTTP status; the body is read with `take`.
    done: i32,
    failed,
};

// --- API log ---------------------------------------------------------------------

pub const LogKind = enum { info, @"error" };

/// Writes a line to the API log. Errors: a request that ends without an answer
/// or with a status other than 200, and answers the caller could not use
/// (`report`). Info: what the app fetched and when (`info`).
pub const LogFn = *const fn (kind: LogKind, source: []const u8, message: []const u8) void;
pub var on_log: ?LogFn = null;

pub fn log(kind: LogKind, source: []const u8, message: []const u8) void {
    if (on_log) |f| f(kind, source, message);
}

/// An info line, formatted.
pub fn info(source: []const u8, comptime fmt: []const u8, args: anytype) void {
    var buf: [256]u8 = undefined;
    log(.info, source, std.fmt.bufPrint(&buf, fmt, args) catch return);
}

/// Per slot: the host the request went to, and whether its end was logged.
var hosts: [slot_count][128]u8 = undefined;
var host_lens: [slot_count]usize = @splat(0);
var reported: [slot_count]bool = @splat(false);

fn rememberHost(i: usize, url: []const u8) void {
    var rest = url;
    if (std.mem.indexOf(u8, rest, "://")) |p| rest = rest[p + 3 ..];
    if (std.mem.indexOfScalar(u8, rest, '/')) |p| rest = rest[0..p];
    const n = @min(rest.len, hosts[i].len);
    @memcpy(hosts[i][0..n], rest[0..n]);
    host_lens[i] = n;
    reported[i] = false;
}

pub fn host(slot: Slot) []const u8 {
    const i: usize = @intFromEnum(slot);
    return hosts[i][0..host_lens[i]];
}

pub fn slotSource(slot: Slot) []const u8 {
    return switch (slot) {
        .tile0, .tile1 => "map tile",
        .rain => "radar",
        .road => "road data",
        .build => "city build",
    };
}

/// Logs a 200 answer the caller could not use: the parser's error and the
/// start of the answer itself.
pub fn reportAnswer(slot: Slot, err: ?anyerror, body: []const u8) void {
    var text: [300]u8 = undefined;
    var buf: [512]u8 = undefined;
    const said = plainText(&text, body);
    const msg = if (err) |e|
        std.fmt.bufPrint(&buf, "{s} HTTP 200, {s}: {s}", .{ host(slot), @errorName(e), said }) catch "unreadable answer"
    else
        std.fmt.bufPrint(&buf, "{s} HTTP 200: {s}", .{ host(slot), said }) catch "unreadable answer";
    log(.@"error", slotSource(slot), msg);
}

/// The log gets what the other end said, not a paraphrase: the status and the
/// server's own text, or Java's exception.
fn reportEnd(slot: Slot, st: State) State {
    const i: usize = @intFromEnum(slot);
    if (reported[i]) return st;
    var head: [4096]u8 = undefined;
    var text: [400]u8 = undefined;
    var buf: [512]u8 = undefined;
    switch (st) {
        .done => |status| {
            reported[i] = true;
            if (status == 200) return st;
            const said = plainText(&text, readHead(slot, "", &head));
            log(.@"error", slotSource(slot), std.fmt.bufPrint(&buf, "{s} HTTP {d}: {s}", .{ host(slot), status, said }) catch "HTTP error");
        },
        .failed => {
            reported[i] = true;
            const said = plainText(&text, readHead(slot, ".err", &head));
            log(.@"error", slotSource(slot), std.fmt.bufPrint(&buf, "{s}: {s}", .{ host(slot), said }) catch "request failed");
        },
        else => {},
    }
    return st;
}

/// The first bytes of the slot's answer file (ext "") or error file (".err").
fn readHead(slot: Slot, ext: []const u8, out: []u8) []const u8 {
    const i: usize = @intFromEnum(slot);
    if (fake != null) {
        const r = fake_result[i] orelse return "";
        const s = if (ext.len > 0) r.err else r.body;
        const n = @min(s.len, out.len);
        @memcpy(out[0..n], s[0..n]);
        return out[0..n];
    }
    var path_buf: [600]u8 = undefined;
    const path = std.fmt.bufPrintSentinel(&path_buf, "{s}net{d}{s}", .{ dir, i, ext }, 0) catch return "";
    const f = fopen(path.ptr, "rb") orelse return "";
    defer _ = fclose(f);
    return out[0..fread(out.ptr, 1, out.len, f)];
}

/// An answer as one line of text: HTML tags and the head dropped, runs of
/// white space made one space, cut to fit.
pub fn plainText(out: []u8, s: []const u8) []const u8 {
    var body = s;
    if (std.mem.indexOf(u8, body, "<body")) |b| body = body[b..];
    var n: usize = 0;
    var in_tag = false;
    var space = false;
    for (body) |ch| {
        if (n >= out.len) break;
        if (ch == '<') {
            in_tag = true;
            space = true;
            continue;
        }
        if (in_tag) {
            if (ch == '>') in_tag = false;
            continue;
        }
        if (std.ascii.isWhitespace(ch)) {
            space = true;
            continue;
        }
        if (space and n > 0 and n < out.len) {
            out[n] = ' ';
            n += 1;
        }
        space = false;
        if (n < out.len) {
            out[n] = ch;
            n += 1;
        }
    }
    if (n == 0) return "(empty answer)";
    return out[0..n];
}

/// Folder of the answer files, ending in "/".
var dir_buf: [512]u8 = undefined;
var dir: []const u8 = "";

pub fn init(path: []const u8) void {
    const n = @min(path.len, dir_buf.len);
    @memcpy(dir_buf[0..n], path[0..n]);
    dir = dir_buf[0..n];
}

/// The largest answer accepted (a city's restaurants run to megabytes).
const max_response = 64 << 20;

// --- Fake answers (UI test) ----------------------------------------------------

/// err: what Java would say when the request fails.
pub const FakeResponse = struct { status: i32 = 200, body: []const u8 = "", failed: bool = false, err: []const u8 = "java.net.UnknownHostException: fake" };
pub const FakeFn = *const fn (url: []const u8, body: ?[]const u8) FakeResponse;
/// When set, nothing goes online; the answer is ready at the next poll.
pub var fake: ?FakeFn = null;
var fake_result: [slot_count]?FakeResponse = @splat(null);
/// Test: how many requests went out per slot.
pub var started: [slot_count]usize = @splat(0);

// --- Common ---------------------------------------------------------------------

/// Starts the request. A finished result in the slot is dropped.
pub fn start(slot: Slot, req: Request, a: std.mem.Allocator) void {
    const i: usize = @intFromEnum(slot);
    started[i] += 1;
    rememberHost(i, req.url);
    if (fake) |f| {
        fake_result[i] = f(req.url, req.body);
        return;
    }
    if (!is_android) return;
    var path_buf: [600]u8 = undefined;
    const path = std.fmt.bufPrintSentinel(&path_buf, "{s}net{d}", .{ dir, i }, 0) catch return;
    var body_buf: [600]u8 = undefined;
    var body_path: [:0]const u8 = "";
    if (req.body) |body| {
        body_path = std.fmt.bufPrintSentinel(&body_buf, "{s}net{d}.req", .{ dir, i }, 0) catch return;
        const f = fopen(body_path.ptr, "wb") orelse return;
        const n = fwrite(body.ptr, 1, body.len, f);
        _ = fclose(f);
        if (n != body.len) return;
    }
    const url = a.dupeSentinel(u8, req.url, 0) catch return;
    const agent = a.dupeSentinel(u8, req.user_agent, 0) catch return;
    mineta_android_http_start(@intCast(i), url.ptr, agent.ptr, path.ptr, body_path.ptr, req.timeout_ms);
}

pub fn state(slot: Slot) State {
    return reportEnd(slot, rawState(slot));
}

fn rawState(slot: Slot) State {
    const i: usize = @intFromEnum(slot);
    if (fake != null) {
        const r = fake_result[i] orelse return .idle;
        return if (r.failed) .failed else .{ .done = r.status };
    }
    if (is_android) {
        var status: c_int = 0;
        return switch (mineta_android_http_state(@intCast(i), &status)) {
            1 => .pending,
            2 => .{ .done = status },
            3 => .failed,
            else => .idle,
        };
    }
    return .idle;
}

/// Reads the answer's body.
pub fn take(slot: Slot, a: std.mem.Allocator) ![]const u8 {
    const i: usize = @intFromEnum(slot);
    if (fake != null) return a.dupe(u8, (fake_result[i] orelse return error.NoResponse).body);
    var path_buf: [600]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&path_buf, "{s}net{d}", .{ dir, i }, 0);
    const f = fopen(path.ptr, "rb") orelse return error.NoResponse;
    defer _ = fclose(f);
    var out: std.ArrayList(u8) = .empty;
    var chunk: [65536]u8 = undefined;
    while (true) {
        const n = fread(&chunk, 1, chunk.len, f);
        if (n == 0) break;
        if (out.items.len + n > max_response) return error.ResponseTooLarge;
        try out.appendSlice(a, chunk[0..n]);
    }
    return out.items;
}

/// Drops the result and its files; the slot can be used again.
pub fn clear(slot: Slot) void {
    const i: usize = @intFromEnum(slot);
    if (fake != null) {
        fake_result[i] = null;
        return;
    }
    if (is_android) mineta_android_http_clear(@intCast(i));
    var buf: [600]u8 = undefined;
    for ([_][]const u8{ "", ".part", ".req", ".err" }) |ext| {
        const path = std.fmt.bufPrintSentinel(&buf, "{s}net{d}{s}", .{ dir, i, ext }, 0) catch continue;
        _ = remove(path.ptr);
    }
}

test "plainText: an Overpass error page comes out as its words" {
    var buf: [200]u8 = undefined;
    const page =
        \\<?xml version="1.0" encoding="UTF-8"?>
        \\<html><head><title>OSM3S Response</title></head>
        \\<body>
        \\<p>The data included in this document is from www.openstreetmap.org.</p>
        \\<p><strong style="color:#FF0000">Error</strong>: runtime error: Query timed out in "query" at line 1 after 181 seconds. </p>
        \\</body></html>
    ;
    try std.testing.expectEqualStrings("The data included in this document is from www.openstreetmap.org. Error : runtime error: Query timed out in \"query\" at line 1 after 181 seconds.", plainText(&buf, page));
    try std.testing.expectEqualStrings("(empty answer)", plainText(&buf, ""));
}
