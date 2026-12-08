//! Backup: a copy of mineta.db - the saved points, the cities with their
//! places and buildings, the API log - saved to wherever the driver picks with
//! the system's file picker (Downloads, a cloud drive), so it outlives the app.
//! Restore reads such a copy back after the app is installed again: the file is
//! checked, waits next to the database and takes its place when the app starts
//! afresh (dbm.takeRestored). map.db is left out: it is downloaded again.

const std = @import("std");
const lv = @import("lvgl");
const dbm = @import("db");
const kit = @import("kit.zig");
const ui = @import("../ui.zig");

const is_android = @import("builtin").abi.isAndroid();

extern fn mineta_android_file_save(path: [*:0]const u8, name: [*:0]const u8) void;
extern fn mineta_android_file_open(path: [*:0]const u8) void;
extern fn mineta_android_file_state() c_int;
extern fn mineta_android_file_clear() void;
extern fn mineta_android_restart() void;

// Only the phone has the file picker; elsewhere the buttons are disabled.
fn fileSave(path: [*:0]const u8, name: [*:0]const u8) void {
    if (is_android) mineta_android_file_save(path, name);
}
fn fileOpen(path: [*:0]const u8) void {
    if (is_android) mineta_android_file_open(path);
}
fn fileState() c_int {
    return if (is_android) mineta_android_file_state() else 3;
}
fn fileClear() void {
    if (is_android) mineta_android_file_clear();
}
fn restart() void {
    if (is_android) mineta_android_restart();
}

const FileState = enum(c_int) { idle = 0, pending = 1, ok = 2, failed = 3, cancelled = 4 };

/// The app's own folder, where mineta.db lives.
var data_dir_buf: [1024]u8 = undefined;
var data_dir: []const u8 = "";

pub fn setDataDir(dir: []const u8) void {
    const n = @min(dir.len, data_dir_buf.len);
    @memcpy(data_dir_buf[0..n], dir[0..n]);
    data_dir = data_dir_buf[0..n];
}

const Job = enum { none, save, open };
var job: Job = .none;
var poll_timer: ?*lv.lv_timer_t = null;

/// The copy made for saving, and where a picked file arrives.
fn tempPath(buf: []u8, name: []const u8) ?[:0]const u8 {
    return std.fmt.bufPrintSentinel(buf, "{s}/{s}", .{ data_dir, name }, 0) catch null;
}

pub fn renderBody(a: std.mem.Allocator) void {
    const c = kit.card(kit.page());
    _ = kit.bold(c, "Back up");
    _ = kit.label(c, "Saves a copy of your saved points, the city data with its buildings, and the API log to a file you choose, for example in Downloads or on a cloud drive. Keep it there: when the app is installed again, Restore brings everything back without downloading the city again.");
    const save = kit.button(c, "Back up", onSave, null);
    if (job != .none or !is_android) lv.lv_obj_add_state(save, lv.LV_STATE_DISABLED);

    const r = kit.card(kit.page());
    _ = kit.bold(r, "Restore");
    _ = kit.label(r, "Opens a backup file and puts it in place of what is on this phone now. The app starts again with the backup's data.");
    const open = kit.outlineButton(r, "Restore", onRestore, null, true);
    if (job != .none or !is_android) lv.lv_obj_add_state(open, lv.LV_STATE_DISABLED);

    if (!is_android) _ = kit.muted(kit.page(), "Backups are made on the phone.");
    if (job != .none) _ = kit.muted(kit.page(), kit.zfmt(a, "{s}", .{if (job == .save) "Saving the backup..." else "Reading the backup..."}));
}

fn onSave(_: ?*lv.lv_event_t) callconv(.c) void {
    if (job != .none) return;
    var buf: [1100]u8 = undefined;
    const path = tempPath(&buf, "backup.db") orelse return;
    ui.db.backupTo(path) catch return kit.showMsg(.warning, "The backup could not be made.");
    const name = kit.zfmt(kit.pageArena(), "mineta-backup-{s}.db", .{today()});
    start(.save);
    fileSave(path.ptr, name);
}

fn onRestore(_: ?*lv.lv_event_t) callconv(.c) void {
    if (job != .none) return;
    kit.confirm("Do you really want to restore a backup?", "Everything on this phone now is replaced by the backup's data.", onRestoreYes);
}

fn onRestoreYes(e: ?*lv.lv_event_t) callconv(.c) void {
    kit.closeConfirm(e);
    var buf: [1100]u8 = undefined;
    const path = tempPath(&buf, "incoming.db") orelse return;
    _ = std.c.unlink(path.ptr);
    start(.open);
    fileOpen(path.ptr);
}

fn start(j: Job) void {
    job = j;
    if (poll_timer == null) poll_timer = lv.lv_timer_create(onPoll, 200, null);
    ui.refreshLater();
}

fn onPoll(_: ?*lv.lv_timer_t) callconv(.c) void {
    const st: FileState = @enumFromInt(fileState());
    if (st == .pending or st == .idle) return;
    fileClear();
    const done = job;
    job = .none;
    if (poll_timer) |t| lv.lv_timer_delete(t);
    poll_timer = null;
    var buf: [1100]u8 = undefined;
    switch (done) {
        .save => {
            if (tempPath(&buf, "backup.db")) |p| _ = std.c.unlink(p.ptr);
            switch (st) {
                .ok => kit.setPendingMsg(@intFromEnum(ui.Tab.other), .success, "The backup has been saved."),
                .cancelled => kit.setPendingMsg(@intFromEnum(ui.Tab.other), .info, "No backup was saved."),
                else => kit.setPendingMsg(@intFromEnum(ui.Tab.other), .warning, failure("backup.db", "The backup could not be saved")),
            }
        },
        .open => afterOpen(st),
        .none => {},
    }
    ui.refreshLater();
}

fn afterOpen(st: FileState) void {
    var buf: [1100]u8 = undefined;
    const tab = @intFromEnum(ui.Tab.other);
    switch (st) {
        .cancelled => return kit.setPendingMsg(tab, .info, "Nothing was restored."),
        .ok => {},
        else => return kit.setPendingMsg(tab, .warning, failure("incoming.db", "The file could not be read")),
    }
    const incoming = tempPath(&buf, "incoming.db") orelse return;
    if (!dbm.isBackup(incoming.ptr)) {
        _ = std.c.unlink(incoming.ptr);
        return kit.setPendingMsg(tab, .warning, "The chosen file is not a mineta backup. Nothing was restored.");
    }
    var dest_buf: [1100]u8 = undefined;
    const dest = std.fmt.bufPrintSentinel(&dest_buf, "{s}/mineta.db{s}", .{ data_dir, dbm.restore_suffix }, 0) catch return;
    if (std.c.rename(incoming.ptr, dest.ptr) != 0) {
        _ = std.c.unlink(incoming.ptr);
        return kit.setPendingMsg(tab, .warning, "The backup could not be put in place. Nothing was restored.");
    }
    // The database is swapped when the app starts: start it again now.
    restart();
}

/// The last failure's message: pending messages must outlive the call.
var failure_buf: [400]u8 = undefined;

/// The message for a failed copy, with Java's reason when it left one.
fn failure(file: []const u8, what: []const u8) []const u8 {
    const buf = &failure_buf;
    var path_buf: [1100]u8 = undefined;
    const err_path = std.fmt.bufPrintSentinel(&path_buf, "{s}/{s}.err", .{ data_dir, file }, 0) catch return what;
    var reason_buf: [300]u8 = undefined;
    var reason: []const u8 = "";
    if (std.c.fopen(err_path.ptr, "rb")) |f| {
        defer _ = std.c.fclose(f);
        const n = std.c.fread(&reason_buf, 1, reason_buf.len, f);
        reason = reason_buf[0..n];
        _ = std.c.unlink(err_path.ptr);
    }
    if (reason.len == 0) return std.fmt.bufPrint(buf, "{s}.", .{what}) catch what;
    return std.fmt.bufPrint(buf, "{s}: {s}", .{ what, reason[0..@min(reason.len, 300)] }) catch what;
}

/// Shown once, on the first page after a restart that restored a backup.
pub fn restoredAtStart() void {
    kit.setPendingMsg(@intFromEnum(ui.Tab.hotspots), .success, "The backup has been restored.");
}

/// "2026-12-08" on the phone's clock, for the file name.
fn today() []const u8 {
    const t = dbm.now();
    const local: u64 = @intCast(t + kit.utcOffset(t));
    const day = (std.time.epoch.EpochSeconds{ .secs = local }).getEpochDay().calculateYearDay();
    const md = day.calculateMonthDay();
    return kit.zfmt(kit.pageArena(), "{d}-{d:0>2}-{d:0>2}", .{ day.year, md.month.numeric(), md.day_index + 1 })[0..10];
}
