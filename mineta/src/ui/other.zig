//! Other: the API log (shown first) and Backup, one at a time, chosen with
//! the two buttons at the top.

const std = @import("std");
const lv = @import("lvgl");
const kit = @import("kit.zig");
const ui = @import("../ui.zig");
const apilog = @import("apilog.zig");
const backup = @import("backup.zig");

pub const Section = enum { api_log, backup };
pub var section: Section = .api_log;

pub fn render() void {
    const a = kit.beginPage();
    const row = kit.box(kit.page(), lv.LV_FLEX_FLOW_ROW);
    switchButton(row, "API Log", .api_log);
    switchButton(row, "Backup", .backup);
    switch (section) {
        .api_log => apilog.renderBody(a),
        .backup => backup.renderBody(a),
    }
    kit.flushPendingMsg();
}

fn switchButton(row: kit.Obj, name: [*:0]const u8, s: Section) void {
    const data: ?*anyopaque = @ptrFromInt(@as(usize, @intFromEnum(s)) + 1);
    const b = if (section == s) kit.button(row, name, onSwitch, data) else kit.outlineButton(row, name, onSwitch, data, false);
    lv.lv_obj_set_width(b, 1);
    lv.lv_obj_set_flex_grow(b, 1);
}

fn onSwitch(e: ?*lv.lv_event_t) callconv(.c) void {
    const s: Section = @enumFromInt(@intFromPtr(lv.lv_event_get_user_data(e)) - 1);
    if (s == section) return;
    section = s;
    ui.refreshLater();
}
