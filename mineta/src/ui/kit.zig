//! The screens' shared parts: white cards with soft shadows, title and muted
//! text, the message box, text fields with their copy-paste menu, the confirm
//! dialog, and the phone's other apps (links, share sheet, position).
//!
//! Each tab has its own arena: a redraw deletes the LVGL objects first and then
//! resets the arena. Data the objects hold as user_data lives in that arena.

const std = @import("std");
const lv = @import("lvgl");
const sdl = @import("sdl3");

pub const Allocator = std.mem.Allocator;
pub const Obj = ?*lv.lv_obj_t;
pub const Cb = lv.lv_event_cb_t;

// src/lv_helpers.c
extern fn mineta_font_set_fallback(font: ?*lv.lv_font_t, fallback: ?*const lv.lv_font_t) void;

// ---------------------------------------------------------------------------
// Look

/// mineta's accent (the web app's buttonAccent).
pub const color_primary = 0x276EF1;
pub const color_danger = 0xE11900;
pub const color_text = 0x212121;
pub const color_link = 0x1565C0;
pub const color_success = 0x06C167;

pub const MsgKind = enum { success, warning, info };

fn msgColors(kind: MsgKind) struct { bg: u32, fg: u32, icon: [*:0]const u8 } {
    return switch (kind) {
        .success => .{ .bg = 0xE8F5E9, .fg = 0x1B5E20, .icon = lv.LV_SYMBOL_OK },
        .warning => .{ .bg = 0xFFF3E0, .fg = 0xBF360C, .icon = lv.LV_SYMBOL_WARNING },
        .info => .{ .bg = 0xE3F2FD, .fg = 0x0D47A1, .icon = lv.LV_SYMBOL_BELL },
    };
}

// Sizes are 1x pixels; dp() scales them to the screen.
pub const pad = 12;
pub const gap = 12;
pub const icon_btn = 34;
/// Buttons and one-line fields share this height.
pub const control_h = 34;

/// Screen scale (1.0 = 1x). Above 1 on phones.
pub var scale: f32 = 1.0;

pub fn dp(v: i32) i32 {
    if (v == 0) return 0;
    return @max(1, @as(i32, @intFromFloat(@round(@as(f32, @floatFromInt(v)) * scale))));
}

pub var font_normal: ?*lv.lv_font_t = null;
pub var font_small: ?*lv.lv_font_t = null;
pub var font_bold: ?*lv.lv_font_t = null;
pub var font_title: ?*lv.lv_font_t = null;
pub var font_tab: ?*lv.lv_font_t = null;
/// Map buttons and markers.
pub var font_icon: ?*lv.lv_font_t = null;
/// The icon (Font Awesome) fallback of each text font.
var icon_fonts: [6]?*lv.lv_font_t = @splat(null);

const font_regular_data = @embedFile("font_regular");
const font_semibold_data = @embedFile("font_semibold");
const font_icons_data = @embedFile("font_icons");

/// A TTF font at this scale, with Font Awesome behind it for icons.
fn makeFont(data: []const u8, size: i32, icon_slot: usize) ?*lv.lv_font_t {
    const px = dp(size);
    const f = lv.lv_tiny_ttf_create_data(data.ptr, data.len, px);
    const icons = lv.lv_tiny_ttf_create_data(font_icons_data.ptr, font_icons_data.len, px);
    icon_fonts[icon_slot] = icons;
    mineta_font_set_fallback(f, icons);
    return f;
}

pub fn createFonts() !void {
    font_normal = makeFont(font_regular_data, 16, 0);
    font_small = makeFont(font_regular_data, 13, 1);
    font_bold = makeFont(font_semibold_data, 16, 2);
    font_title = makeFont(font_semibold_data, 20, 3);
    font_tab = makeFont(font_semibold_data, 14, 4);
    font_icon = makeFont(font_regular_data, 20, 5);
    if (font_normal == null or font_small == null or font_bold == null or font_title == null or font_tab == null or font_icon == null)
        return error.FontLoadFailed;
}

pub fn destroyFonts() void {
    for ([_]*?*lv.lv_font_t{ &font_normal, &font_small, &font_bold, &font_title, &font_tab, &font_icon }) |f| {
        if (f.*) |ff| lv.lv_tiny_ttf_destroy(ff);
        f.* = null;
    }
    for (&icon_fonts) |*f| {
        if (f.*) |ff| lv.lv_tiny_ttf_destroy(ff);
        f.* = null;
    }
}

/// Font Awesome icons LVGL has no LV_SYMBOL_* for; the icon font covers them.
pub const icon_location_arrow = "\u{f124}";
pub const icon_taxi = "\u{f1ba}";
pub const icon_spinner = "\u{f110}";
pub const icon_eye = "\u{f06e}";
pub const icon_eye_slash = "\u{f070}";
pub const icon_cloud_rain = "\u{f73d}";
pub const icon_cloud = "\u{f0c2}";
pub const icon_pen = "\u{f304}";
pub const icon_share = "\u{f1e0}";
pub const icon_trash = "\u{f1f8}";
pub const icon_pin = "\u{f3c5}";
pub const icon_arrow_up = "\u{f062}";

// ---------------------------------------------------------------------------
// Tab state

pub const tab_count = 4;
pub var gpa: Allocator = undefined;
pub var tabs: [tab_count]Obj = @splat(null);
pub var arenas: [tab_count]std.heap.ArenaAllocator = undefined;
/// The tab being drawn.
pub var active: usize = 0;
var msg_boxes: [tab_count]Obj = @splat(null);
var msg_labels: [tab_count]Obj = @splat(null);
var msg_timers: [tab_count]?*lv.lv_timer_t = @splat(null);
/// Event messages go away after this long; messages about the page's state stay (showStickyMsg).
pub var msg_timeout_ms: u32 = 10_000;

const PendingMsg = struct { kind: MsgKind, text: []const u8 };
var pending_msg: [tab_count]?PendingMsg = @splat(null);

/// Clears the page, resets its arena and returns the arena's allocator.
pub fn beginPage() Allocator {
    lv.lv_obj_clean(tabs[active]);
    msg_boxes[active] = null;
    msg_labels[active] = null;
    stopMsgTimer(active);
    default_buttons[active] = null;
    _ = arenas[active].reset(.retain_capacity);
    lv.lv_obj_set_style_pad_bottom(tabs[active], dp(pad), 0);
    lv.lv_obj_scroll_to_y(tabs[active], 0, false);
    return arenas[active].allocator();
}

/// Empties a tab that is not on screen; its message box goes with it.
pub fn dropTab(t: usize) void {
    lv.lv_obj_clean(tabs[t]);
    msg_boxes[t] = null;
    msg_labels[t] = null;
    stopMsgTimer(t);
    default_buttons[t] = null;
}

pub fn page() Obj {
    return tabs[active];
}

pub fn pageArena() Allocator {
    return arenas[active].allocator();
}

const Tm = extern struct {
    sec: c_int,
    min: c_int,
    hour: c_int,
    mday: c_int,
    mon: c_int,
    year: c_int,
    wday: c_int,
    yday: c_int,
    isdst: c_int,
    gmtoff: c_long,
    zone: ?[*:0]const u8,
};
extern fn localtime_r(t: *const c_long, out: *Tm) ?*Tm;

/// How far the phone's clock is ahead of UTC at Unix time t, in seconds:
/// its time zone, summer time included. 0 if the C library cannot tell.
pub fn utcOffset(t: i64) i64 {
    const ct: c_long = @intCast(t);
    var tm: Tm = undefined;
    _ = localtime_r(&ct, &tm) orelse return 0;
    return tm.gmtoff;
}

pub fn zfmt(a: Allocator, comptime fmt: []const u8, args: anytype) [*:0]const u8 {
    return (a.printSentinel(fmt, args, 0) catch return "").ptr;
}

pub fn dupz(a: Allocator, s: []const u8) [*:0]const u8 {
    return (a.dupeSentinel(u8, s, 0) catch return "").ptr;
}

/// A record id as an event's user_data.
pub fn idPtr(id: i64) ?*anyopaque {
    return @ptrFromInt(@as(usize, @intCast(id)));
}

pub fn idOf(e: ?*lv.lv_event_t) i64 {
    return @intCast(@intFromPtr(lv.lv_event_get_user_data(e)));
}

// ---------------------------------------------------------------------------
// Basic parts

/// A borderless, transparent container for layout.
pub fn box(parent: Obj, flow: lv.lv_flex_flow_t) Obj {
    const b = lv.lv_obj_create(parent);
    lv.lv_obj_remove_style_all(b);
    lv.lv_obj_set_size(b, lv.lv_pct(100), lv.LV_SIZE_CONTENT);
    lv.lv_obj_set_flex_flow(b, flow);
    lv.lv_obj_set_flex_align(b, lv.LV_FLEX_ALIGN_START, lv.LV_FLEX_ALIGN_CENTER, lv.LV_FLEX_ALIGN_CENTER);
    lv.lv_obj_set_style_pad_column(b, dp(8), 0);
    lv.lv_obj_set_style_pad_row(b, dp(6), 0);
    return b;
}

/// A white card with a soft shadow (vertical).
pub fn card(parent: Obj) Obj {
    const c = lv.lv_obj_create(parent);
    lv.lv_obj_set_size(c, lv.lv_pct(100), lv.LV_SIZE_CONTENT);
    lv.lv_obj_set_flex_flow(c, lv.LV_FLEX_FLOW_COLUMN);
    lv.lv_obj_set_style_pad_all(c, dp(pad + 2), 0);
    lv.lv_obj_set_style_pad_row(c, dp(8), 0);
    lv.lv_obj_set_style_radius(c, dp(12), 0);
    lv.lv_obj_set_style_border_width(c, 0, 0);
    lv.lv_obj_set_style_shadow_width(c, dp(16), 0);
    lv.lv_obj_set_style_shadow_offset_y(c, dp(3), 0);
    lv.lv_obj_set_style_shadow_opa(c, lv.LV_OPA_10, 0);
    lv.lv_obj_set_scrollable(c, false);
    return c;
}

pub fn label(parent: Obj, s: [*:0]const u8) Obj {
    const l = lv.lv_label_create(parent);
    lv.lv_label_set_text(l, s);
    lv.lv_label_set_long_mode(l, lv.LV_LABEL_LONG_MODE_WRAP);
    lv.lv_obj_set_width(l, lv.lv_pct(100));
    return l;
}

pub fn title(parent: Obj, s: [*:0]const u8) Obj {
    const l = label(parent, s);
    lv.lv_obj_set_style_text_font(l, font_title, 0);
    lv.lv_obj_set_style_text_color(l, lv.lv_color_hex(color_text), 0);
    return l;
}

pub fn bold(parent: Obj, s: [*:0]const u8) Obj {
    const l = label(parent, s);
    lv.lv_obj_set_style_text_font(l, font_bold, 0);
    return l;
}

/// Small, faded text.
pub fn muted(parent: Obj, s: [*:0]const u8) Obj {
    const l = label(parent, s);
    lv.lv_obj_set_style_text_font(l, font_small, 0);
    lv.lv_obj_set_style_text_opa(l, lv.LV_OPA_60, 0);
    return l;
}

/// Text that looks and acts like a link.
pub fn link(parent: Obj, s: [*:0]const u8, cb: Cb, user_data: ?*anyopaque) Obj {
    const l = label(parent, s);
    lv.lv_obj_set_style_text_color(l, lv.lv_color_hex(color_link), 0);
    lv.lv_obj_set_style_text_decor(l, lv.LV_TEXT_DECOR_UNDERLINE, 0);
    lv.lv_obj_set_clickable(l, true);
    _ = lv.lv_obj_add_event_cb(l, cb, lv.LV_EVENT_CLICKED, user_data);
    return l;
}

/// The form's main button: Enter on a one-line field presses it.
var default_buttons: [tab_count]Obj = @splat(null);

pub fn defaultButton(parent: Obj, s: [*:0]const u8, cb: Cb, user_data: ?*anyopaque) Obj {
    const b = button(parent, s, cb, user_data);
    default_buttons[active] = b;
    return b;
}

fn onTaEnter(_: ?*lv.lv_event_t) callconv(.c) void {
    const b = default_buttons[active];
    if (b == null or !lv.lv_obj_is_valid(b)) return;
    _ = lv.lv_obj_send_event(b, lv.LV_EVENT_CLICKED, null);
}

/// The filled, accent-coloured button (the theme's own style).
pub fn button(parent: Obj, s: [*:0]const u8, cb: Cb, user_data: ?*anyopaque) Obj {
    const b = lv.lv_button_create(parent);
    const l = lv.lv_label_create(b);
    lv.lv_label_set_text(l, s);
    lv.lv_obj_center(l);
    lv.lv_obj_set_style_radius(b, dp(8), 0);
    lv.lv_obj_set_style_text_font(b, font_small, 0);
    lv.lv_obj_set_style_pad_hor(b, dp(12), 0);
    lv.lv_obj_set_style_pad_ver(b, 0, 0);
    lv.lv_obj_set_height(b, dp(control_h));
    _ = lv.lv_obj_add_event_cb(b, cb, lv.LV_EVENT_CLICKED, user_data);
    return b;
}

/// A white button with a grey border (buttonDefault).
pub fn outlineButton(parent: Obj, s: [*:0]const u8, cb: Cb, user_data: ?*anyopaque, danger: bool) Obj {
    const b = button(parent, s, cb, user_data);
    lv.lv_obj_set_style_bg_color(b, lv.lv_color_hex(0xFFFFFF), 0);
    lv.lv_obj_set_style_border_color(b, lv.lv_color_hex(if (danger) color_danger else 0xCCCCCC), 0);
    lv.lv_obj_set_style_border_width(b, dp(1), 0);
    lv.lv_obj_set_style_text_color(b, lv.lv_color_hex(if (danger) color_danger else color_text), 0);
    lv.lv_obj_set_style_shadow_width(b, 0, 0);
    return b;
}

/// A square icon button (LV_SYMBOL_* or one of the icon_* constants).
pub fn iconButton(parent: Obj, symbol: [*:0]const u8, cb: Cb, user_data: ?*anyopaque, danger: bool) Obj {
    const b = outlineButton(parent, symbol, cb, user_data, danger);
    lv.lv_obj_set_size(b, dp(icon_btn), dp(icon_btn));
    lv.lv_obj_set_style_text_font(b, font_normal, 0);
    lv.lv_obj_set_style_pad_all(b, 0, 0);
    return b;
}

/// Buttons side by side, wrapping when they do not fit.
pub fn buttonRow(parent: Obj) Obj {
    return box(parent, lv.LV_FLEX_FLOW_ROW_WRAP);
}

/// A key: value row (the web's record table). Returns the value label.
pub fn infoRow(parent: Obj, key: [*:0]const u8, value: [*:0]const u8) Obj {
    const r = box(parent, lv.LV_FLEX_FLOW_ROW);
    lv.lv_obj_set_flex_align(r, lv.LV_FLEX_ALIGN_START, lv.LV_FLEX_ALIGN_START, lv.LV_FLEX_ALIGN_START);
    const k = bold(r, key);
    lv.lv_obj_set_width(k, lv.lv_pct(40));
    const v = label(r, value);
    lv.lv_obj_set_width(v, 1);
    lv.lv_obj_set_flex_grow(v, 1);
    return v;
}

/// A back button and a title (sub pages).
pub fn formHeader(parent: Obj, title_text: [*:0]const u8, on_back: Cb) Obj {
    const c = card(parent);
    const top = box(c, lv.LV_FLEX_FLOW_ROW);
    lv.lv_obj_set_style_pad_column(top, dp(12), 0);
    _ = iconButton(top, lv.LV_SYMBOL_LEFT, on_back, null, false);
    const t = title(top, title_text);
    lv.lv_obj_set_width(t, 1);
    lv.lv_obj_set_flex_grow(t, 1);
    return c;
}

// ---------------------------------------------------------------------------
// Text fields: selection and a Select all / Copy / Cut / Paste menu

pub fn textarea(parent: Obj, one_line: bool, max_len: u32, initial: []const u8, a: Allocator) Obj {
    const ta = lv.lv_textarea_create(parent);
    lv.lv_obj_set_width(ta, lv.lv_pct(100));
    lv.lv_textarea_set_one_line(ta, one_line);
    lv.lv_textarea_set_max_length(ta, max_len);
    lv.lv_obj_set_style_radius(ta, dp(10), 0);
    lv.lv_textarea_set_text(ta, dupz(a, initial));
    if (one_line) {
        lv.lv_obj_set_height(ta, dp(control_h));
        lv.lv_obj_set_style_pad_ver(ta, dp(5), 0);
        // No vertical scrolling on one line; the cursor's room must not show a bar.
        lv.lv_obj_set_scrollbar_mode(ta, lv.LV_SCROLLBAR_MODE_OFF);
        _ = lv.lv_obj_add_event_cb(ta, onTaEnter, lv.LV_EVENT_READY, null);
    }
    // Drag to select; a long press or a finished selection opens the menu.
    lv.lv_textarea_set_text_selection(ta, true);
    _ = lv.lv_obj_add_event_cb(ta, onTaPointer, lv.LV_EVENT_ALL, null);
    _ = lv.lv_obj_add_event_cb(ta, onTaKey, lv.LV_EVENT_KEY | lv.LV_EVENT_PREPROCESS, null);
    return ta;
}

pub fn taText(ta: Obj) []const u8 {
    return std.mem.span(lv.lv_textarea_get_text(ta));
}

/// A form field: a bold label over a one-line text field.
pub fn field(parent: Obj, a: Allocator, name: [*:0]const u8, max_len: u32, initial: []const u8) Obj {
    _ = bold(parent, name);
    return textarea(parent, true, max_len, initial, a);
}

const no_sel: u32 = 0xFFFF; // LV_LABEL_TEXT_SELECTION_OFF

/// The field the menu belongs to, and the menu itself (on layer_top).
var edit_ta: Obj = null;
var edit_menu: Obj = null;
var long_pressed = false;

const EditAction = enum(usize) { select_all = 1, copy, cut, paste };

const Sel = struct { start: u32, end: u32 };

// The menu's buttons, for the tests.
pub var edit_select_all_btn: Obj = null;
pub var edit_cut_btn: Obj = null;
pub var edit_copy_btn: Obj = null;
pub var edit_paste_btn: Obj = null;

fn clearEditRefs() void {
    edit_select_all_btn = null;
    edit_cut_btn = null;
    edit_copy_btn = null;
    edit_paste_btn = null;
}

/// The selected character range [start, end), or null.
fn selection(ta: Obj) ?Sel {
    const lbl = lv.lv_textarea_get_label(ta);
    const s = lv.lv_label_get_text_selection_start(lbl);
    const e = lv.lv_label_get_text_selection_end(lbl);
    if (s == no_sel or e == no_sel or s == e) return null;
    return .{ .start = @min(s, e), .end = @max(s, e) };
}

/// Character index to UTF-8 byte offset.
fn byteOffset(s: []const u8, char_idx: u32) usize {
    var n: u32 = 0;
    for (s, 0..) |b, i| {
        if (b & 0xC0 != 0x80) {
            if (n == char_idx) return i;
            n += 1;
        }
    }
    return s.len;
}

fn charCount(s: []const u8) u32 {
    var n: u32 = 0;
    for (s) |b| {
        if (b & 0xC0 != 0x80) n += 1;
    }
    return n;
}

fn selectedText(ta: Obj, sel: Sel) []const u8 {
    const t = taText(ta);
    return t[byteOffset(t, sel.start)..byteOffset(t, sel.end)];
}

/// Deletes the selection and puts the cursor where it began.
fn deleteSelection(ta: Obj, sel: Sel) void {
    const t = taText(ta);
    const b0 = byteOffset(t, sel.start);
    const b1 = byteOffset(t, sel.end);
    const joined = std.mem.concatWithSentinel(gpa, u8, &.{ t[0..b0], t[b1..] }, 0) catch return;
    defer gpa.free(joined);
    lv.lv_textarea_clear_selection(ta);
    lv.lv_textarea_set_text(ta, joined.ptr);
    lv.lv_textarea_set_cursor_pos(ta, @intCast(sel.start));
}

fn copyToClipboard(s: []const u8) void {
    const z = gpa.dupeSentinel(u8, s, 0) catch return;
    defer gpa.free(z);
    _ = sdl.SDL_SetClipboardText(z.ptr);
}

fn paste(ta: Obj) void {
    const clip = sdl.SDL_GetClipboardText() orelse return;
    defer sdl.SDL_free(clip);
    const s = std.mem.span(clip);
    if (s.len == 0) return;
    if (selection(ta)) |sel| deleteSelection(ta, sel);
    if (lv.lv_textarea_get_one_line(ta)) {
        // No line breaks into a one-line field.
        for (s) |*ch| {
            if (ch.* == '\n' or ch.* == '\r' or ch.* == '\t') ch.* = ' ';
        }
    }
    lv.lv_textarea_add_text(ta, clip);
}

/// A key typed over a selection replaces it; backspace deletes it.
fn onTaKey(e: ?*lv.lv_event_t) callconv(.c) void {
    const ta = lv.lv_event_get_target_obj(e);
    if (edit_ta == ta) closeEditMenu(false);
    const sel = selection(ta) orelse return;
    const key = lv.lv_event_get_key(e);
    switch (key) {
        lv.LV_KEY_BACKSPACE, lv.LV_KEY_DEL => {
            deleteSelection(ta, sel);
            lv.lv_event_stop_processing(e);
        },
        lv.LV_KEY_ENTER => deleteSelection(ta, sel),
        else => if (key >= 0x20) deleteSelection(ta, sel) else lv.lv_textarea_clear_selection(ta),
    }
}

fn onTaPointer(e: ?*lv.lv_event_t) callconv(.c) void {
    const ta = lv.lv_event_get_target_obj(e);
    switch (lv.lv_event_get_code(e)) {
        lv.LV_EVENT_FOCUSED => liftAboveKeyboard(ta),
        lv.LV_EVENT_DEFOCUSED => dropKeyboardRoom(),
        lv.LV_EVENT_PRESSED => long_pressed = false,
        lv.LV_EVENT_LONG_PRESSED => long_pressed = true,
        lv.LV_EVENT_RELEASED => {
            if (long_pressed or selection(ta) != null) openEditMenu(ta);
            long_pressed = false;
        },
        lv.LV_EVENT_DELETE => if (edit_ta == ta) closeEditMenu(false),
        else => {},
    }
}

/// The on-screen keyboard covers the bottom half. A field not near the top is
/// scrolled up, with room added under the page so it can be.
fn liftAboveKeyboard(ta: Obj) void {
    const tab = tabs[active];
    const scr_h = lv.lv_display_get_vertical_resolution(lv.lv_display_get_default());
    lv.lv_obj_set_style_pad_bottom(tab, @divTrunc(scr_h * 6, 10), 0);
    lv.lv_obj_update_layout(tab);
    var area: lv.lv_area_t = undefined;
    lv.lv_obj_get_coords(ta, &area);
    var tab_area: lv.lv_area_t = undefined;
    lv.lv_obj_get_coords(tab, &tab_area);
    const top = tab_area.y1 + dp(pad + 28);
    const limit = top + @divTrunc(scr_h * 2, 10);
    if (area.y1 > limit or area.y1 < top) lv.lv_obj_scroll_by(tab, 0, top - area.y1, false);
}

fn dropKeyboardRoom() void {
    lv.lv_obj_set_style_pad_bottom(tabs[active], dp(pad), 0);
}

fn closeEditMenu(clear_sel: bool) void {
    if (clear_sel) {
        if (edit_ta) |ta| lv.lv_textarea_clear_selection(ta);
    }
    edit_ta = null;
    if (edit_menu) |m| {
        edit_menu = null;
        clearEditRefs();
        lv.lv_obj_set_hidden(m, true);
        lv.lv_obj_delete_async(m);
    }
}

fn onEditMenuDeleted(e: ?*lv.lv_event_t) callconv(.c) void {
    if (lv.lv_event_get_target_obj(e) != edit_menu) return;
    edit_menu = null;
    edit_ta = null;
    clearEditRefs();
}

fn onEditBackdrop(_: ?*lv.lv_event_t) callconv(.c) void {
    closeEditMenu(true);
}

fn onEditItem(e: ?*lv.lv_event_t) callconv(.c) void {
    const ta = edit_ta orelse return;
    const action: EditAction = @enumFromInt(@intFromPtr(lv.lv_event_get_user_data(e)));
    switch (action) {
        .select_all => {
            const lbl = lv.lv_textarea_get_label(ta);
            lv.lv_label_set_text_selection_start(lbl, 0);
            lv.lv_label_set_text_selection_end(lbl, charCount(taText(ta)));
            openEditMenu(ta);
            return;
        },
        .copy => if (selection(ta)) |sel| copyToClipboard(selectedText(ta, sel)),
        .cut => if (selection(ta)) |sel| {
            copyToClipboard(selectedText(ta, sel));
            deleteSelection(ta, sel);
        },
        .paste => paste(ta),
    }
    closeEditMenu(true);
}

/// A dark menu above the field (below it when there is no room).
fn openEditMenu(ta: Obj) void {
    closeEditMenu(false);
    const has_sel = selection(ta) != null;
    const has_text = taText(ta).len > 0;
    const has_clip = sdl.SDL_HasClipboardText();
    if (!has_sel and !has_text and !has_clip) return;

    // A transparent layer over everything: a tap outside closes the menu.
    const backdrop = lv.lv_obj_create(lv.lv_layer_top());
    lv.lv_obj_remove_style_all(backdrop);
    lv.lv_obj_set_size(backdrop, lv.lv_pct(100), lv.lv_pct(100));
    _ = lv.lv_obj_add_event_cb(backdrop, onEditBackdrop, lv.LV_EVENT_PRESSED, null);
    _ = lv.lv_obj_add_event_cb(backdrop, onEditMenuDeleted, lv.LV_EVENT_DELETE, null);

    const bar = lv.lv_obj_create(backdrop);
    lv.lv_obj_remove_style_all(bar);
    lv.lv_obj_set_size(bar, lv.LV_SIZE_CONTENT, lv.LV_SIZE_CONTENT);
    lv.lv_obj_set_style_bg_color(bar, lv.lv_color_hex(0x303030), 0);
    lv.lv_obj_set_style_bg_opa(bar, lv.LV_OPA_COVER, 0);
    lv.lv_obj_set_style_radius(bar, dp(8), 0);
    lv.lv_obj_set_style_shadow_width(bar, dp(12), 0);
    lv.lv_obj_set_style_shadow_opa(bar, lv.LV_OPA_30, 0);
    lv.lv_obj_set_style_pad_hor(bar, dp(4), 0);
    lv.lv_obj_set_flex_flow(bar, lv.LV_FLEX_FLOW_ROW);
    lv.lv_obj_set_scrollable(bar, false);

    const Item = struct { name: [*:0]const u8, action: EditAction, show: bool };
    const items = [_]Item{
        .{ .name = "Select all", .action = .select_all, .show = has_text and !has_sel },
        .{ .name = "Cut", .action = .cut, .show = has_sel },
        .{ .name = "Copy", .action = .copy, .show = has_sel },
        .{ .name = "Paste", .action = .paste, .show = has_clip },
    };
    for (items) |it| {
        if (!it.show) continue;
        const l = lv.lv_label_create(bar);
        lv.lv_label_set_text(l, it.name);
        lv.lv_obj_set_style_text_color(l, lv.lv_color_hex(0xFFFFFF), 0);
        lv.lv_obj_set_style_text_font(l, font_bold, 0);
        lv.lv_obj_set_style_pad_hor(l, dp(12), 0);
        lv.lv_obj_set_style_pad_ver(l, dp(12), 0);
        lv.lv_obj_set_clickable(l, true);
        lv.lv_obj_set_style_bg_color(l, lv.lv_color_hex(0x505050), lv.LV_STATE_PRESSED);
        lv.lv_obj_set_style_bg_opa(l, lv.LV_OPA_COVER, lv.LV_STATE_PRESSED);
        _ = lv.lv_obj_add_event_cb(l, onEditItem, lv.LV_EVENT_CLICKED, @ptrFromInt(@intFromEnum(it.action)));
        switch (it.action) {
            .paste => edit_paste_btn = l,
            .copy => edit_copy_btn = l,
            .select_all => edit_select_all_btn = l,
            .cut => edit_cut_btn = l,
        }
    }

    lv.lv_obj_update_layout(bar);
    var area: lv.lv_area_t = undefined;
    lv.lv_obj_get_coords(ta, &area);
    const w = lv.lv_obj_get_width(bar);
    const h = lv.lv_obj_get_height(bar);
    const scr_w = lv.lv_display_get_horizontal_resolution(lv.lv_display_get_default());
    const top_inset = lv.lv_obj_get_style_pad_top(lv.lv_screen_active(), 0);
    var y = area.y1 - h - dp(6);
    if (y < top_inset) y = area.y2 + dp(6);
    const x = std.math.clamp(area.x1, dp(4), @max(dp(4), scr_w - w - dp(4)));
    lv.lv_obj_set_pos(bar, x, y);

    edit_ta = ta;
    edit_menu = backdrop;
}

// ---------------------------------------------------------------------------
// Messages

/// An event message: goes away after a while.
pub fn showMsg(kind: MsgKind, msg: []const u8) void {
    putMsg(kind, msg);
    const i = active;
    msg_timers[i] = lv.lv_timer_create(onMsgTimeout, msg_timeout_ms, @ptrFromInt(i + 1));
}

/// A message about the page's state: stays until the page changes.
pub fn showStickyMsg(kind: MsgKind, msg: []const u8) void {
    putMsg(kind, msg);
}

fn stopMsgTimer(i: usize) void {
    if (msg_timers[i]) |t| lv.lv_timer_delete(t);
    msg_timers[i] = null;
}

fn onMsgTimeout(t: ?*lv.lv_timer_t) callconv(.c) void {
    const i = @intFromPtr(lv.lv_timer_get_user_data(t)) - 1;
    stopMsgTimer(i);
    hideMsg(i);
}

fn hideMsg(i: usize) void {
    if (msg_boxes[i]) |b| {
        lv.lv_obj_set_hidden(b, true);
        lv.lv_label_set_text(msg_labels[i], "");
    }
}

fn putMsg(kind: MsgKind, msg: []const u8) void {
    const i = active;
    stopMsgTimer(i);
    const a = arenas[i].allocator();
    const colors = msgColors(kind);
    if (msg_boxes[i] == null) {
        // The status bar: two lines floating over the bottom of the page, out of
        // the layout, so the page does not move when a message comes or goes.
        const line_h = lv.lv_font_get_line_height(font_normal);
        const b = lv.lv_obj_create(tabs[i]);
        lv.lv_obj_add_flag(b, lv.LV_OBJ_FLAG_FLOATING);
        lv.lv_obj_set_size(b, lv.lv_pct(100), 2 * line_h + 2 * dp(10));
        lv.lv_obj_align(b, lv.LV_ALIGN_BOTTOM_MID, 0, 0);
        lv.lv_obj_set_style_pad_hor(b, dp(pad), 0);
        lv.lv_obj_set_style_pad_ver(b, dp(10), 0);
        lv.lv_obj_set_style_radius(b, dp(12), 0);
        lv.lv_obj_set_style_border_width(b, 0, 0);
        lv.lv_obj_set_style_shadow_width(b, dp(12), 0);
        lv.lv_obj_set_style_shadow_opa(b, lv.LV_OPA_20, 0);
        lv.lv_obj_set_scrollable(b, false);
        // It covers the bottom of the page: a tap puts it away.
        _ = lv.lv_obj_add_event_cb(b, onMsgTap, lv.LV_EVENT_CLICKED, null);
        lv.lv_obj_set_flex_flow(b, lv.LV_FLEX_FLOW_ROW);
        lv.lv_obj_set_flex_align(b, lv.LV_FLEX_ALIGN_START, lv.LV_FLEX_ALIGN_CENTER, lv.LV_FLEX_ALIGN_CENTER);
        lv.lv_obj_set_style_pad_column(b, dp(10), 0);
        _ = lv.lv_label_create(b); // icon
        const l = label(b, "");
        lv.lv_obj_set_width(l, 1);
        lv.lv_obj_set_flex_grow(l, 1);
        // Two lines at most; a longer text ends in "...".
        lv.lv_obj_set_style_max_height(l, 2 * line_h, 0);
        lv.lv_label_set_long_mode(l, lv.LV_LABEL_LONG_MODE_DOTS);
        msg_boxes[i] = b;
        msg_labels[i] = l;
    }
    lv.lv_obj_move_foreground(msg_boxes[i]);
    const b = msg_boxes[i];
    lv.lv_obj_set_hidden(b, false);
    lv.lv_obj_set_style_bg_color(b, lv.lv_color_hex(colors.bg), 0);
    lv.lv_obj_set_style_text_color(b, lv.lv_color_hex(colors.fg), 0);
    lv.lv_label_set_text(lv.lv_obj_get_child(b, 0), colors.icon);
    lv.lv_label_set_text(msg_labels[i], zfmt(a, "{s}", .{msg}));
}

fn onMsgTap(_: ?*lv.lv_event_t) callconv(.c) void {
    clearMsg();
}

/// Test: the status bar of a tab, when it shows.
pub fn msgBar(tab: usize) Obj {
    const b = msg_boxes[tab] orelse return null;
    return if (lv.lv_obj_is_hidden(b)) null else b;
}

pub fn clearMsg() void {
    stopMsgTimer(active);
    hideMsg(active);
}

/// A message for the next draw of a tab; the text must be static.
pub fn setPendingMsg(tab: usize, kind: MsgKind, msg: []const u8) void {
    pending_msg[tab] = .{ .kind = kind, .text = msg };
}

pub fn hasPendingMsg(tab: usize) bool {
    return pending_msg[tab] != null;
}

pub fn flushPendingMsg() void {
    if (pending_msg[active]) |m| {
        pending_msg[active] = null;
        showMsg(m.kind, m.text);
    }
}

pub fn dbError() void {
    showStickyMsg(.warning, "Database error.");
}

/// Test: the message box's text ("" when there is none).
pub fn currentMsg(tab: usize) []const u8 {
    const l = msg_labels[tab] orelse return "";
    if (msg_boxes[tab]) |b| {
        if (lv.lv_obj_is_hidden(b)) return "";
    }
    return std.mem.span(lv.lv_label_get_text(l));
}

// ---------------------------------------------------------------------------
// Confirm dialog

pub var confirm_yes_btn: Obj = null;

/// A modal confirm dialog. LVGL copies the texts.
pub fn confirm(question: [*:0]const u8, detail: [*:0]const u8, on_yes: Cb) void {
    const mb = lv.lv_msgbox_create(null);
    lv.lv_obj_set_width(mb, lv.lv_pct(88));
    lv.lv_obj_set_style_radius(mb, dp(14), 0);
    lv.lv_obj_set_style_pad_all(mb, dp(6), 0);
    const t = lv.lv_msgbox_add_title(mb, "Please Confirm:");
    lv.lv_obj_set_style_text_font(t, font_bold, 0);
    const q = lv.lv_msgbox_add_text(mb, question);
    lv.lv_label_set_long_mode(q, lv.LV_LABEL_LONG_MODE_WRAP);
    const d = lv.lv_msgbox_add_text(mb, detail);
    lv.lv_label_set_long_mode(d, lv.LV_LABEL_LONG_MODE_WRAP);
    lv.lv_obj_set_style_text_opa(d, lv.LV_OPA_60, 0);

    const cancel = lv.lv_msgbox_add_footer_button(mb, "Cancel");
    lv.lv_obj_set_style_bg_color(cancel, lv.lv_color_hex(0xEEEEEE), 0);
    lv.lv_obj_set_style_text_color(cancel, lv.lv_color_hex(color_text), 0);
    _ = lv.lv_obj_add_event_cb(cancel, onConfirmCancel, lv.LV_EVENT_CLICKED, mb);
    const yes = lv.lv_msgbox_add_footer_button(mb, "Yes");
    lv.lv_obj_set_style_bg_color(yes, lv.lv_color_hex(color_primary), 0);
    _ = lv.lv_obj_add_event_cb(yes, on_yes, lv.LV_EVENT_CLICKED, mb);
    confirm_yes_btn = yes;

    // LVGL's footer height is fixed; at a large font the buttons do not fit.
    const footer = lv.lv_msgbox_get_footer(mb);
    lv.lv_obj_set_height(footer, lv.LV_SIZE_CONTENT);
    lv.lv_obj_set_style_pad_all(footer, dp(10), 0);
    lv.lv_obj_set_style_pad_column(footer, dp(12), 0);
    for ([_]Obj{ cancel, yes }) |b| {
        lv.lv_obj_set_height(b, lv.LV_SIZE_CONTENT);
        lv.lv_obj_set_style_pad_ver(b, dp(10), 0);
        lv.lv_obj_set_style_radius(b, dp(10), 0);
    }
}

pub fn closeConfirm(e: ?*lv.lv_event_t) void {
    const mb: Obj = @ptrCast(@alignCast(lv.lv_event_get_user_data(e)));
    lv.lv_msgbox_close_async(mb);
    confirm_yes_btn = null;
}

fn onConfirmCancel(e: ?*lv.lv_event_t) callconv(.c) void {
    closeConfirm(e);
}

// ---------------------------------------------------------------------------
// The phone's other apps

const is_android = @import("builtin").abi.isAndroid();
extern fn mineta_android_open_url(url: [*:0]const u8) bool;
extern fn mineta_android_share(title: [*:0]const u8, text: [*:0]const u8) void;
extern fn mineta_android_watch_start() void;
extern fn mineta_android_watch_state(lat: *f64, lng: *f64) c_int;

/// Tests open no other app; the last link asked for is kept here.
pub var test_mode = false;
pub var last_opened_url_buf: [512]u8 = undefined;
pub var last_opened_url: []const u8 = "";
pub var last_shared_buf: [512]u8 = undefined;
pub var last_shared: []const u8 = "";

pub fn openUrl(url: []const u8) void {
    const n = @min(url.len, last_opened_url_buf.len - 1);
    @memcpy(last_opened_url_buf[0..n], url[0..n]);
    last_opened_url_buf[n] = 0;
    last_opened_url = last_opened_url_buf[0..n];
    if (test_mode) return;
    const z: [*:0]const u8 = @ptrCast(&last_opened_url_buf);
    const ok = if (is_android) mineta_android_open_url(z) else false;
    if (!ok) _ = sdl.SDL_OpenURL(z);
}

/// Android's share sheet.
pub fn share(title_text: []const u8, text: []const u8) void {
    const n = @min(text.len, last_shared_buf.len - 1);
    @memcpy(last_shared_buf[0..n], text[0..n]);
    last_shared_buf[n] = 0;
    last_shared = last_shared_buf[0..n];
    if (test_mode or !is_android) return;
    var tbuf: [256]u8 = undefined;
    const t = std.fmt.bufPrintSentinel(&tbuf, "{s}", .{title_text}, 0) catch return;
    mineta_android_share(t.ptr, @ptrCast(&last_shared_buf));
}

// --- Position: watched all the time, like the web's watchPosition

pub const Watch = enum { off, waiting, fix, refused };

/// The UI test's position (null: none yet).
pub var test_position: ?struct { lat: f64, lng: f64 } = null;

pub fn watchStart() void {
    if (is_android) mineta_android_watch_start();
}

/// The latest fix, if there is one.
pub fn position() ?struct { lat: f64, lng: f64 } {
    if (!is_android) {
        const p = test_position orelse return null;
        return .{ .lat = p.lat, .lng = p.lng };
    }
    var lat: f64 = 0;
    var lng: f64 = 0;
    if (mineta_android_watch_state(&lat, &lng) != 2) return null;
    return .{ .lat = lat, .lng = lng };
}
