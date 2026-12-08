//! The screens' shell: four tabs - Hotspots (the map, where the app opens),
//! Favorites (the driver's own points), the FAQ and Other (the API log and
//! Backup) - and a page stack per tab.
//! Back empties the stack first, then returns to Hotspots, then leaves the app.
//! Parts are in ui/kit.zig, pages under ui/.

const std = @import("std");
const lv = @import("lvgl");
const dbm = @import("db");
pub const kit = @import("ui/kit.zig");
pub const map = @import("ui/map.zig");
pub const rain = @import("ui/rain.zig");
pub const hotspots = @import("ui/hotspots.zig");
pub const favorites = @import("ui/favorites.zig");
pub const faq = @import("ui/faq.zig");
pub const apilog = @import("ui/apilog.zig");
pub const backup = @import("ui/backup.zig");
pub const other = @import("ui/other.zig");
pub const net = @import("net.zig");
pub const city = @import("city.zig");

pub const Tab = enum(u32) { hotspots = 0, favorites = 1, faq = 2, other = 3 };
const tab_names = [kit.tab_count][*:0]const u8{ "Hotspots", "Favorites", "FAQ", "Other" };

pub const Page = enum { hotspots, favorites, faq, other, add, ret, rename };

const roots = [kit.tab_count]Page{ .hotspots, .favorites, .faq, .other };
const max_depth = 4;

const Entry = struct { page: Page, scroll: i32 = 0 };
var stacks: [kit.tab_count][max_depth]Entry = undefined;
var depths: [kit.tab_count]usize = @splat(1);

pub var db: *dbm.Db = undefined;
/// map.db: map data that can be downloaded again.
pub var map_db: *dbm.Db = undefined;
var tabview: kit.Obj = null;
var city_timer: ?*lv.lv_timer_t = null;

pub fn init(allocator: std.mem.Allocator, database: *dbm.Db, map_database: *dbm.Db, ui_scale: f32) !void {
    kit.gpa = allocator;
    db = database;
    map_db = map_database;
    for (&kit.arenas) |*a| a.* = std.heap.ArenaAllocator.init(allocator);
    for (&stacks, roots) |*s, r| s[0] = .{ .page = r };
    net.on_log = apilog.log;
    city.init(database, map_database);
    hotspots.init();
    kit.watchStart();
    map.start();
    city_timer = lv.lv_timer_create(onCityTick, 200, null);
    city.kick(lv.lv_tick_get());
    try build(ui_scale, .hotspots);
}

fn onCityTick(_: ?*lv.lv_timer_t) callconv(.c) void {
    city.tick(lv.lv_tick_get());
}

/// Rebuilds the screens at a new scale; the open page stays.
pub fn setScale(ui_scale: f32) !void {
    if (@abs(ui_scale - kit.scale) < 0.01) return;
    const active = activeTab();
    lv.lv_obj_delete(tabview);
    lv.lv_obj_clean(lv.lv_layer_top());
    kit.confirm_yes_btn = null;
    kit.destroyFonts();
    try build(ui_scale, active);
}

fn build(ui_scale: f32, active: Tab) !void {
    kit.scale = ui_scale;
    try kit.createFonts();

    // The font goes to the theme, so every widget uses it.
    const disp = lv.lv_display_get_default();
    const theme = lv.lv_theme_default_init(disp, lv.lv_color_hex(kit.color_primary), lv.lv_color_hex(kit.color_danger), false, kit.font_normal);
    lv.lv_display_set_theme(disp, theme);

    const scr = lv.lv_screen_active();
    lv.lv_obj_set_style_text_font(scr, kit.font_normal, 0);
    lv.lv_obj_set_style_text_font(lv.lv_layer_top(), kit.font_normal, 0);

    tabview = lv.lv_tabview_create(scr);
    lv.lv_obj_set_size(tabview, lv.lv_pct(100), lv.lv_pct(100));
    lv.lv_tabview_set_tab_bar_size(tabview, kit.dp(48));
    lv.lv_obj_set_style_text_font(lv.lv_tabview_get_tab_bar(tabview), kit.font_tab, 0);
    // No swiping between tabs: it fights the map and the lists.
    lv.lv_obj_set_scrollable(lv.lv_tabview_get_content(tabview), false);

    for (&kit.tabs, tab_names) |*t, name| {
        t.* = lv.lv_tabview_add_tab(tabview, name);
        lv.lv_obj_set_flex_flow(t.*, lv.LV_FLEX_FLOW_COLUMN);
        lv.lv_obj_set_style_pad_all(t.*, kit.dp(kit.pad), 0);
        lv.lv_obj_set_style_pad_row(t.*, kit.dp(kit.gap), 0);
    }
    _ = lv.lv_obj_add_event_cb(tabview, onTabChanged, lv.LV_EVENT_VALUE_CHANGED, null);

    lv.lv_tabview_set_active(tabview, @intFromEnum(active), false);
    refresh();
}

pub fn deinit() void {
    if (city_timer) |t| lv.lv_timer_delete(t);
    city_timer = null;
    city.deinit();
    hotspots.deinit();
    favorites.deinit();
    for (&kit.arenas) |*a| a.deinit();
    rain.deinit();
    map.deinit();
    kit.destroyFonts();
}

pub fn activeTab() Tab {
    return @enumFromInt(lv.lv_tabview_get_tab_active(tabview));
}

pub fn tabButton(tab: Tab) kit.Obj {
    return lv.lv_tabview_get_tab_button(tabview, @intCast(@intFromEnum(tab)));
}

fn onTabChanged(_: ?*lv.lv_event_t) callconv(.c) void {
    refresh();
}

/// Opens a tab at the page its stack holds.
pub fn showTab(tab: Tab) void {
    if (activeTab() != tab) lv.lv_tabview_set_active(tabview, @intFromEnum(tab), false);
    refresh();
}

pub fn currentPage() Page {
    const i = @intFromEnum(activeTab());
    return stacks[i][depths[i] - 1].page;
}

/// Draws the open page again. Only the open tab holds objects: the map exists
/// once, on whichever page shows it.
pub fn refresh() void {
    const i: usize = @intFromEnum(activeTab());
    for (0..kit.tab_count) |t| {
        if (t != i) kit.dropTab(t);
    }
    kit.active = i;
    renderPage(currentPage());
}

/// Redraws later, so an object's own event does not delete it.
pub fn refreshLater() void {
    _ = lv.lv_async_call(onRefreshLater, null);
}

fn onRefreshLater(_: ?*anyopaque) callconv(.c) void {
    refresh();
}

fn renderPage(p: Page) void {
    switch (p) {
        .hotspots => hotspots.render(),
        .favorites => favorites.render(),
        .faq => faq.render(),
        .other => other.render(),
        .add => hotspots.renderAdd(),
        .ret => hotspots.renderReturn(),
        .rename => favorites.renderRename(),
    }
}

/// Opens a page; the scroll position of the one under it is kept.
pub fn push(p: Page) void {
    const i: usize = @intFromEnum(activeTab());
    if (depths[i] >= max_depth) return;
    stacks[i][depths[i] - 1].scroll = lv.lv_obj_get_scroll_y(kit.tabs[i]);
    stacks[i][depths[i]] = .{ .page = p };
    depths[i] += 1;
    refreshLater();
}

/// Back one page.
pub fn pop() void {
    const i: usize = @intFromEnum(activeTab());
    if (depths[i] <= 1) return;
    depths[i] -= 1;
    const had_msg = kit.hasPendingMsg(i);
    refresh();
    if (had_msg) return;
    lv.lv_obj_update_layout(kit.tabs[i]);
    lv.lv_obj_scroll_to_y(kit.tabs[i], stacks[i][depths[i] - 1].scroll, false);
}

pub fn onBack(_: ?*lv.lv_event_t) callconv(.c) void {
    popLater();
}

/// Back, after the pressed button's own event is over.
pub fn popLater() void {
    _ = lv.lv_async_call(onPopLater, null);
}

fn onPopLater(_: ?*anyopaque) callconv(.c) void {
    pop();
}

/// Back one page, then to another tab, after the pressed button's own event is
/// over. One call: LVGL runs async calls last-in first-out.
pub fn popThenShowLater(tab: Tab) void {
    _ = lv.lv_async_call(onPopThenShow, @ptrFromInt(@intFromEnum(tab) + 1));
}

fn onPopThenShow(p: ?*anyopaque) callconv(.c) void {
    pop();
    showTab(@enumFromInt(@intFromPtr(p) - 1));
}

/// The back key: closes an open dialog, leaves a sub page, goes from the other
/// tabs to Hotspots. False when there is nothing left to do.
pub fn back() bool {
    if (lv.lv_obj_get_child_count(lv.lv_layer_top()) > 0) {
        lv.lv_obj_clean(lv.lv_layer_top());
        kit.confirm_yes_btn = null;
        return true;
    }
    const i: usize = @intFromEnum(activeTab());
    if (depths[i] > 1) {
        pop();
        return true;
    }
    if (activeTab() != .hotspots) {
        showTab(.hotspots);
        return true;
    }
    return false;
}

/// Room at the screen's edges for the system bars and the notch (pixels).
pub fn setInsets(top: i32, bottom: i32, left: i32, right: i32) void {
    const scr = lv.lv_screen_active();
    lv.lv_obj_set_style_pad_top(scr, top, 0);
    lv.lv_obj_set_style_pad_bottom(scr, bottom, 0);
    lv.lv_obj_set_style_pad_left(scr, left, 0);
    lv.lv_obj_set_style_pad_right(scr, right, 0);
}

/// Test: the message box's text on a tab ("" when there is none).
pub fn currentMsg(tab: Tab) []const u8 {
    return kit.currentMsg(@intFromEnum(tab));
}
