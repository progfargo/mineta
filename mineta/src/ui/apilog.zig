//! API Log: what the app fetched from Overpass, the map tiles and the radar,
//! and what went wrong. The same line is one row per minute with a count,
//! newest first, a page at a time.

const std = @import("std");
const lv = @import("lvgl");
const dbm = @import("db");
const net = @import("../net.zig");
const kit = @import("kit.zig");
const ui = @import("../ui.zig");
const other = @import("other.zig");

pub const per_page = 20;
pub const empty_text = "Nothing logged yet.";

/// Page shown, from 0 (the newest).
var page_no: i64 = 0;

/// Writes a line into the log; net.zig calls it. An open log shows it.
pub fn log(kind: net.LogKind, source: []const u8, message: []const u8) void {
    ui.db.apiLogAdd(@divFloor(dbm.now(), 60), @tagName(kind), source, message) catch return;
    if (!redraw_queued) {
        redraw_queued = true;
        _ = lv.lv_async_call(onNewLines, null);
    }
}

/// Lines written in one go are drawn once.
var redraw_queued = false;

/// Draws the log again when it is on screen at its newest lines: its first
/// page, scrolled to the top, no dialog open. Otherwise the reader is left in
/// peace; the new lines show the next time the log is opened.
fn onNewLines(_: ?*anyopaque) callconv(.c) void {
    redraw_queued = false;
    if (ui.activeTab() != .other or ui.currentPage() != .other or other.section != .api_log) return;
    if (page_no != 0) return;
    if (lv.lv_obj_get_scroll_y(kit.page()) > kit.dp(8)) return;
    if (lv.lv_obj_get_child_count(lv.lv_layer_top()) > 0) return;
    ui.refresh();
}

/// "02.12 23:58" on the phone's clock, as the rest of the app reads it.
fn stamp(a: kit.Allocator, minute: i64) [*:0]const u8 {
    const utc = minute * 60;
    const t: u64 = @intCast(utc + kit.utcOffset(utc));
    const es = std.time.epoch.EpochSeconds{ .secs = t };
    const day = es.getEpochDay().calculateYearDay();
    const md = day.calculateMonthDay();
    const ds = es.getDaySeconds();
    return kit.zfmt(a, "{d:0>2}.{d:0>2} {d:0>2}:{d:0>2}", .{ md.day_index + 1, md.month.numeric(), ds.getHoursIntoDay(), ds.getMinutesIntoHour() });
}

/// The log under the Other tab's buttons (other.zig).
pub fn renderBody(a: std.mem.Allocator) void {
    const total = ui.db.apiLogCount() catch return kit.dbError();
    if (total == 0) {
        page_no = 0;
        _ = kit.muted(kit.page(), empty_text);
        return;
    }
    // Delete all, small and at the top right
    const bar = kit.box(kit.page(), lv.LV_FLEX_FLOW_ROW);
    lv.lv_obj_set_flex_align(bar, lv.LV_FLEX_ALIGN_END, lv.LV_FLEX_ALIGN_CENTER, lv.LV_FLEX_ALIGN_CENTER);
    _ = kit.outlineButton(bar, "Delete all", onDeleteAll, null, true);

    const pages = @divFloor(total + per_page - 1, per_page);
    page_no = std.math.clamp(page_no, 0, pages - 1);
    const rows = ui.db.apiLogPage(a, per_page, page_no * per_page) catch return kit.dbError();

    for (rows) |r| {
        const is_error = std.mem.eql(u8, r.kind, "error");
        const c = kit.card(kit.page());
        const top = kit.box(c, lv.LV_FLEX_FLOW_ROW);
        const head = kit.bold(top, kit.zfmt(a, "{s} · {s}", .{ std.mem.span(stamp(a, r.minute)), r.source }));
        lv.lv_obj_set_width(head, 1);
        lv.lv_obj_set_flex_grow(head, 1);
        if (r.count > 1) _ = kit.bold(top, kit.zfmt(a, "×{d}", .{r.count}));
        const msg = kit.label(c, kit.dupz(a, r.message));
        // Errors stand out; info lines are quiet.
        if (is_error) {
            lv.lv_obj_set_style_text_color(msg, lv.lv_color_hex(kit.color_danger), 0);
            lv.lv_obj_set_style_border_side(c, lv.LV_BORDER_SIDE_LEFT, 0);
            lv.lv_obj_set_style_border_width(c, kit.dp(4), 0);
            lv.lv_obj_set_style_border_color(c, lv.lv_color_hex(kit.color_danger), 0);
        }
    }

    if (pages > 1) {
        const row = kit.box(kit.page(), lv.LV_FLEX_FLOW_ROW);
        lv.lv_obj_set_flex_align(row, lv.LV_FLEX_ALIGN_START, lv.LV_FLEX_ALIGN_CENTER, lv.LV_FLEX_ALIGN_CENTER);
        const newer = kit.outlineButton(row, "Newer", onNewer, null, false);
        if (page_no == 0) lv.lv_obj_add_state(newer, lv.LV_STATE_DISABLED);
        const at = kit.muted(row, kit.zfmt(a, "Page {d} of {d}", .{ page_no + 1, pages }));
        lv.lv_obj_set_style_text_align(at, lv.LV_TEXT_ALIGN_CENTER, 0);
        lv.lv_obj_set_width(at, 1);
        lv.lv_obj_set_flex_grow(at, 1);
        const older = kit.outlineButton(row, "Older", onOlder, null, false);
        if (page_no + 1 >= pages) lv.lv_obj_add_state(older, lv.LV_STATE_DISABLED);
    }
}

fn onDeleteAll(_: ?*lv.lv_event_t) callconv(.c) void {
    kit.confirm("Do you really want to delete every log line?", "This cannot be undone.", onDeleteAllYes);
}

fn onDeleteAllYes(e: ?*lv.lv_event_t) callconv(.c) void {
    kit.closeConfirm(e);
    ui.db.apiLogClear() catch return kit.dbError();
    page_no = 0;
    ui.refreshLater();
}

fn onNewer(_: ?*lv.lv_event_t) callconv(.c) void {
    if (page_no > 0) page_no -= 1;
    ui.refreshLater();
}

fn onOlder(_: ?*lv.lv_event_t) callconv(.c) void {
    page_no += 1;
    ui.refreshLater();
}
