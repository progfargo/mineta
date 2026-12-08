//! Platform layer: the SDL3 window, LVGL's display driver, touch and keyboard
//! input, and opening the databases. The screens are in src/ui.zig.
//!
//! The app is Android only. mineta-test, built on a computer, is not an app: it
//! opens offscreen, runs the UI test and exits.

const std = @import("std");
const builtin = @import("builtin");
const sdl = @import("sdl3");
const lv = @import("lvgl");
const dbm = @import("db");
const ui = @import("ui");
const net = ui.net;

/// The UI test's screen (a phone's proportions).
const base_w = 360;
const base_h = 720;

var window: ?*sdl.SDL_Window = null;
var renderer: ?*sdl.SDL_Renderer = null;
var texture: ?*sdl.SDL_Texture = null;
/// The buffer LVGL draws into; as large as the window in pixels.
var frame: []u32 = &.{};
var frame_w: i32 = 0;
var frame_h: i32 = 0;
var display: ?*lv.lv_display_t = null;
var gpa: std.mem.Allocator = undefined;
/// Window coordinates -> pixels.
var pixel_density: f32 = 1.0;

// Touch state, read by the pointer indev. SDL turns touches into mouse events.
var mouse_x: i32 = 0;
var mouse_y: i32 = 0;
var mouse_down = false;
var pointer: ?*lv.lv_indev_t = null;

// Key queue, read by the keypad indev. Each entry is a character's UTF-8 bytes
// packed little-endian into a u32, or an LV_KEY_* control key.
var key_queue: [64]u32 = undefined;
var key_count: usize = 0;
var key_release_pending = false;
var keypad: ?*lv.lv_indev_t = null;

var db: dbm.Db = undefined;
var map_db: dbm.Db = undefined;

const is_android = builtin.abi.isAndroid();

// src/lv_helpers.c
extern fn mineta_is_textarea(obj: ?*const lv.lv_obj_t) bool;
extern fn mineta_is_label(obj: ?*const lv.lv_obj_t) bool;

/// A log line: logcat on Android, stderr in the test.
fn log(comptime fmt: []const u8, args: anytype) void {
    var buf: [512]u8 = undefined;
    const s = std.fmt.bufPrintSentinel(&buf, fmt, args, 0) catch return;
    sdl.SDL_Log("mineta: %s", s.ptr);
}

/// Opens the on-screen keyboard when a text field takes the focus, closes it
/// when anything else does.
fn onFocusChanged(g: ?*lv.lv_group_t) callconv(.c) void {
    const focused = lv.lv_group_get_focused(g);
    if (mineta_is_textarea(focused)) {
        _ = sdl.SDL_StartTextInput(window);
    } else {
        _ = sdl.SDL_StopTextInput(window);
    }
}

/// Room for the system bars and the notch.
fn syncSafeArea() void {
    var r: sdl.SDL_Rect = undefined;
    if (!sdl.SDL_GetWindowSafeArea(window, &r)) return;
    var w: c_int = 0;
    var h: c_int = 0;
    _ = sdl.SDL_GetWindowSize(window, &w, &h);
    const d = pixel_density;
    ui.setInsets(
        @intFromFloat(@as(f32, @floatFromInt(r.y)) * d),
        @intFromFloat(@as(f32, @floatFromInt(h - r.y - r.h)) * d),
        @intFromFloat(@as(f32, @floatFromInt(r.x)) * d),
        @intFromFloat(@as(f32, @floatFromInt(w - r.x - r.w)) * d),
    );
}

// On Android SDL's Java side (SDLActivity) starts the app through SDL_main.
comptime {
    if (is_android) @export(&sdlMain, .{ .name = "SDL_main" });
}

fn sdlMain(_: c_int, _: [*c][*c]u8) callconv(.c) c_int {
    appMain() catch |err| {
        log("error: {s}", .{@errorName(err)});
        return 1;
    };
    return 0;
}

fn fail(msg: []const u8) noreturn {
    std.debug.panic("{s}: {s}", .{ msg, sdl.SDL_GetError() });
}

fn tickCb() callconv(.c) u32 {
    return @truncate(sdl.SDL_GetTicks());
}

fn flushCb(disp: ?*lv.lv_display_t, area: [*c]const lv.lv_area_t, px: [*c]u8) callconv(.c) void {
    _ = area;
    _ = px;
    if (lv.lv_display_flush_is_last(disp)) present();
    lv.lv_display_flush_ready(disp);
}

/// Puts the last frame on the window.
fn present() void {
    _ = sdl.SDL_UpdateTexture(texture, null, frame.ptr, frame_w * 4);
    _ = sdl.SDL_RenderClear(renderer);
    _ = sdl.SDL_RenderTexture(renderer, texture, null, null);
    _ = sdl.SDL_RenderPresent(renderer);
}

fn pointerRead(_: ?*lv.lv_indev_t, data: [*c]lv.lv_indev_data_t) callconv(.c) void {
    data.*.point.x = mouse_x;
    data.*.point.y = mouse_y;
    data.*.state = if (mouse_down) lv.LV_INDEV_STATE_PRESSED else lv.LV_INDEV_STATE_RELEASED;
}

fn keypadRead(_: ?*lv.lv_indev_t, data: [*c]lv.lv_indev_data_t) callconv(.c) void {
    if (key_release_pending) {
        key_release_pending = false;
        data.*.state = lv.LV_INDEV_STATE_RELEASED;
        return;
    }
    if (key_count > 0) {
        data.*.key = key_queue[0];
        data.*.state = lv.LV_INDEV_STATE_PRESSED;
        std.mem.copyForwards(u32, key_queue[0 .. key_count - 1], key_queue[1..key_count]);
        key_count -= 1;
        key_release_pending = true;
    }
}

fn pushKey(key: u32) void {
    if (key_count < key_queue.len) {
        key_queue[key_count] = key;
        key_count += 1;
    }
}

/// Queues UTF-8 text a character at a time.
fn pushText(s: []const u8) void {
    var i: usize = 0;
    while (i < s.len) {
        const n = std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
        const end = @min(i + n, s.len);
        var packed_key: u32 = 0;
        for (s[i..end], 0..) |byte, j| packed_key |= @as(u32, byte) << @intCast(j * 8);
        pushKey(packed_key);
        i = end;
    }
}

fn flushKeys() void {
    while (key_count > 0) {
        lv.lv_indev_read(keypad); // press
        lv.lv_indev_read(keypad); // release
    }
}

fn ctrlKey(key: sdl.SDL_Keycode) ?u32 {
    return switch (key) {
        sdl.SDLK_BACKSPACE => lv.LV_KEY_BACKSPACE,
        sdl.SDLK_DELETE => lv.LV_KEY_DEL,
        sdl.SDLK_RETURN, sdl.SDLK_KP_ENTER => lv.LV_KEY_ENTER,
        sdl.SDLK_LEFT => lv.LV_KEY_LEFT,
        sdl.SDLK_RIGHT => lv.LV_KEY_RIGHT,
        sdl.SDLK_UP => lv.LV_KEY_UP,
        sdl.SDLK_DOWN => lv.LV_KEY_DOWN,
        sdl.SDLK_HOME => lv.LV_KEY_HOME,
        sdl.SDLK_END => lv.LV_KEY_END,
        sdl.SDLK_ESCAPE => lv.LV_KEY_ESC,
        else => null,
    };
}

/// Sizes the draw buffer, the SDL texture and LVGL's resolution to the window.
fn resizeDisplay(w: i32, h: i32) !void {
    if (w == frame_w and h == frame_h) return;
    const new_frame = try gpa.alloc(u32, @intCast(w * h));
    @memset(new_frame, 0);
    if (texture) |t| sdl.SDL_DestroyTexture(t);
    texture = sdl.SDL_CreateTexture(renderer, sdl.SDL_PIXELFORMAT_ARGB8888, sdl.SDL_TEXTUREACCESS_STREAMING, w, h) orelse fail("SDL_CreateTexture");
    const old = frame;
    frame = new_frame;
    frame_w = w;
    frame_h = h;
    if (display == null) {
        display = lv.lv_display_create(w, h);
        lv.lv_display_set_flush_cb(display, flushCb);
    } else {
        lv.lv_display_set_resolution(display, w, h);
    }
    lv.lv_display_set_buffers(display, frame.ptr, null, @intCast(frame.len * 4), lv.LV_DISPLAY_RENDER_MODE_DIRECT);
    if (old.len > 0) gpa.free(old);
}

fn syncWindowSize() !void {
    var w: c_int = 0;
    var h: c_int = 0;
    _ = sdl.SDL_GetWindowSizeInPixels(window, &w, &h);
    pixel_density = sdl.SDL_GetWindowPixelDensity(window);
    if (pixel_density <= 0) pixel_density = 1;
    try resizeDisplay(w, h);
}

/// The UI scale: the display's DPI scale.
fn uiScale() f32 {
    const s = sdl.SDL_GetWindowDisplayScale(window);
    return if (s > 0) s else 1.0;
}

fn applyScale(s: f32) !void {
    lv.lv_display_set_dpi(display, @intFromFloat(@round(130.0 * s)));
    try ui.setScale(s);
}

// Two fingers: LVGL knows one pointer, so a pinch goes to the map from here.
const Finger = struct { id: u64 = 0, x: i32 = 0, y: i32 = 0, down: bool = false };
var fingers: [2]Finger = .{ .{}, .{} };
var pinch_active = false;

fn onFinger(ev: *const sdl.SDL_Event) void {
    const id: u64 = ev.tfinger.fingerID;
    const x: i32 = @intFromFloat(ev.tfinger.x * @as(f32, @floatFromInt(frame_w)));
    const y: i32 = @intFromFloat(ev.tfinger.y * @as(f32, @floatFromInt(frame_h)));
    var slot: ?*Finger = null;
    for (&fingers) |*f| {
        if (f.down and f.id == id) slot = f;
    }
    if (ev.type == sdl.SDL_EVENT_FINGER_DOWN) {
        if (slot == null) {
            for (&fingers) |*f| {
                if (!f.down) {
                    slot = f;
                    break;
                }
            }
        }
        const f = slot orelse return;
        f.* = .{ .id = id, .x = x, .y = y, .down = true };
        if (fingers[0].down and fingers[1].down and ui.map.contains(midX(), midY())) {
            pinch_active = true;
            ui.map.pinchBegin(fingerDistance(), midX(), midY());
        }
        return;
    }
    const f = slot orelse return;
    if (ev.type == sdl.SDL_EVENT_FINGER_MOTION) {
        f.x = x;
        f.y = y;
        if (pinch_active) ui.map.pinchMove(fingerDistance(), midX(), midY());
        return;
    }
    f.down = false;
    if (pinch_active) {
        pinch_active = false;
        ui.map.pinchEnd();
    }
}

fn midX() i32 {
    return @divTrunc(fingers[0].x + fingers[1].x, 2);
}

fn midY() i32 {
    return @divTrunc(fingers[0].y + fingers[1].y, 2);
}

fn fingerDistance() f64 {
    const dx: f64 = @floatFromInt(fingers[0].x - fingers[1].x);
    const dy: f64 = @floatFromInt(fingers[0].y - fingers[1].y);
    return std.math.hypot(dx, dy);
}

/// Passes one SDL event on to LVGL.
fn handleEvent(ev: *const sdl.SDL_Event) !void {
    switch (ev.type) {
        sdl.SDL_EVENT_WINDOW_PIXEL_SIZE_CHANGED => {
            try syncWindowSize();
            syncSafeArea();
        },
        sdl.SDL_EVENT_WINDOW_SAFE_AREA_CHANGED => syncSafeArea(),
        // Back from the background the surface is empty and LVGL sees no
        // reason to draw; the last frame is put up again.
        sdl.SDL_EVENT_WINDOW_EXPOSED, sdl.SDL_EVENT_WINDOW_RESTORED, sdl.SDL_EVENT_WINDOW_SHOWN, sdl.SDL_EVENT_DID_ENTER_FOREGROUND, sdl.SDL_EVENT_RENDER_TARGETS_RESET => present(),
        // A lost GL context takes the textures with it.
        sdl.SDL_EVENT_RENDER_DEVICE_RESET => {
            texture = sdl.SDL_CreateTexture(renderer, sdl.SDL_PIXELFORMAT_ARGB8888, sdl.SDL_TEXTUREACCESS_STREAMING, frame_w, frame_h) orelse fail("SDL_CreateTexture");
            present();
        },
        sdl.SDL_EVENT_WINDOW_DISPLAY_SCALE_CHANGED => {
            try syncWindowSize();
            try applyScale(uiScale());
        },
        // Touches are read at once, so quick taps between two LVGL rounds are not lost.
        sdl.SDL_EVENT_MOUSE_MOTION => {
            mouse_x = @intFromFloat(ev.motion.x * pixel_density);
            mouse_y = @intFromFloat(ev.motion.y * pixel_density);
            lv.lv_indev_read(pointer);
        },
        sdl.SDL_EVENT_MOUSE_BUTTON_DOWN, sdl.SDL_EVENT_MOUSE_BUTTON_UP => {
            mouse_x = @intFromFloat(ev.button.x * pixel_density);
            mouse_y = @intFromFloat(ev.button.y * pixel_density);
            mouse_down = ev.type == sdl.SDL_EVENT_MOUSE_BUTTON_DOWN;
            lv.lv_indev_read(pointer);
        },
        sdl.SDL_EVENT_FINGER_DOWN, sdl.SDL_EVENT_FINGER_MOTION, sdl.SDL_EVENT_FINGER_UP, sdl.SDL_EVENT_FINGER_CANCELED => onFinger(ev),
        sdl.SDL_EVENT_TEXT_INPUT => {
            pushText(std.mem.span(ev.text.text));
            flushKeys();
        },
        sdl.SDL_EVENT_KEY_DOWN => {
            // Android's back key: back inside the app first; with nowhere to
            // go, Android's own behaviour (leaving the app).
            if (ev.key.key == sdl.SDLK_AC_BACK) {
                if (!ui.back() and is_android) sdl.SDL_SendAndroidBackButton();
                return;
            }
            if (ctrlKey(ev.key.key)) |k| {
                pushKey(k);
                flushKeys();
            }
        },
        else => {},
    }
}

pub fn main() !void {
    return appMain();
}

fn appMain() !void {
    // All Zig-side memory goes through this allocator; leaks are reported at exit.
    var debug_alloc: std.heap.DebugAllocator(.{}) = .init;
    defer if (debug_alloc.deinit() == .leak) std.debug.print("WARNING: memory leak (see the report above)\n", .{});
    gpa = debug_alloc.allocator();
    defer if (frame.len > 0) gpa.free(frame);

    // On a computer the only use is the UI test: no window.
    const test_mode = !is_android;
    if (test_mode) _ = sdl.SDL_SetHint(sdl.SDL_HINT_VIDEO_DRIVER, "offscreen");
    _ = sdl.SDL_SetHint(sdl.SDL_HINT_ANDROID_TRAP_BACK_BUTTON, "1");
    // Portrait only: there is no design for landscape. SDL overrides the manifest itself.
    _ = sdl.SDL_SetHint(sdl.SDL_HINT_ORIENTATIONS, "Portrait");
    if (!sdl.SDL_Init(sdl.SDL_INIT_VIDEO)) fail("SDL_Init");
    defer sdl.SDL_Quit();

    window = sdl.SDL_CreateWindow("mineta", base_w, base_h, sdl.SDL_WINDOW_RESIZABLE | sdl.SDL_WINDOW_HIGH_PIXEL_DENSITY) orelse fail("SDL_CreateWindow");
    renderer = sdl.SDL_CreateRenderer(window, null) orelse fail("SDL_CreateRenderer");

    lv.lv_init();
    lv.lv_tick_set_cb(tickCb);
    try syncWindowSize();
    const ui_scale = uiScale();
    lv.lv_display_set_dpi(display, @intFromFloat(@round(130.0 * ui_scale)));

    pointer = lv.lv_indev_create();
    lv.lv_indev_set_type(pointer, lv.LV_INDEV_TYPE_POINTER);
    lv.lv_indev_set_read_cb(pointer, pointerRead);
    lv.lv_indev_set_mode(pointer, lv.LV_INDEV_MODE_EVENT);

    const group = lv.lv_group_create();
    lv.lv_group_set_default(group);
    keypad = lv.lv_indev_create();
    lv.lv_indev_set_type(keypad, lv.LV_INDEV_TYPE_KEYPAD);
    lv.lv_indev_set_read_cb(keypad, keypadRead);
    lv.lv_indev_set_mode(keypad, lv.LV_INDEV_MODE_EVENT);
    lv.lv_indev_set_group(keypad, group);
    lv.lv_group_set_focus_cb(group, onFocusChanged);

    // The databases live in the app's folder. The UI test runs in memory.
    var path_buf: [1024]u8 = undefined;
    var map_buf: [1024]u8 = undefined;
    var db_path: [:0]const u8 = ":memory:";
    var map_path: [:0]const u8 = ":memory:";
    if (!test_mode) {
        const pref = sdl.SDL_GetPrefPath("mineta", "mineta") orelse fail("SDL_GetPrefPath");
        defer sdl.SDL_free(pref);
        db_path = try std.fmt.bufPrintSentinel(&path_buf, "{s}mineta.db", .{std.mem.span(pref)}, 0);
        map_path = try std.fmt.bufPrintSentinel(&map_buf, "{s}map.db", .{std.mem.span(pref)}, 0);
        net.init(std.mem.span(pref));
    }
    // A backup restored on the Backup page takes over now, before anything
    // has the database open.
    const restored = !test_mode and dbm.takeRestored(db_path);
    db = try dbm.Db.open(db_path.ptr);
    defer db.close();
    map_db = try dbm.Db.openMap(map_path.ptr);
    defer map_db.close();
    log("database: {s}, scale: {d:.2}", .{ db_path, ui_scale });

    ui.kit.test_mode = test_mode;
    if (test_mode) {
        net.fake = fakeNet;
        ui.map.test_hour = 23;
    }
    if (!test_mode) ui.backup.setDataDir(std.fs.path.dirname(db_path) orelse ".");
    try ui.init(gpa, &db, &map_db, ui_scale);
    if (restored) ui.backup.restoredAtStart();
    syncSafeArea();
    defer ui.deinit();

    if (test_mode) return runTest();

    var running = true;
    while (running) {
        var ev: sdl.SDL_Event = undefined;
        while (sdl.SDL_PollEvent(&ev)) {
            if (ev.type == sdl.SDL_EVENT_QUIT) running = false;
            try handleEvent(&ev);
        }
        const wait_ms = lv.lv_timer_handler();
        sdl.SDL_Delay(@min(wait_ms, 10));
    }
}

// ---------------------------------------------------------------------------
// UI test (mineta-test)
// Input goes in the way it does on the phone, through the pointer and keypad
// indevs. With MINETA_SHOT=<folder> it saves screenshots (BMP).

const Obj = ?*lv.lv_obj_t;

/// The test's street corner: Kadikoy, Istanbul.
const here_lat = 40.9900;
const here_lng = 29.0260;

/// Finishes LVGL's pending work (layout, async calls, drawing).
fn settle() void {
    _ = lv.lv_timer_handler();
    lv.lv_refr_now(display);
}

/// Lets the app's timers run for a while (map, city build, list wait).
fn run(ms: u32) void {
    var t: u32 = 0;
    while (t < ms) : (t += 20) {
        sdl.SDL_Delay(20);
        settle();
    }
}

fn tapAt(x: i32, y: i32) void {
    mouse_x = x;
    mouse_y = y;
    mouse_down = true;
    lv.lv_indev_read(pointer);
    mouse_down = false;
    lv.lv_indev_read(pointer);
    settle();
    settle();
}

/// Presses and releases the pointer in the middle of an object.
fn tap(obj: Obj) !void {
    if (obj == null) return error.TestObjectMissing;
    lv.lv_obj_scroll_to_view_recursive(obj, false);
    lv.lv_obj_update_layout(lv.lv_screen_active());
    var area: lv.lv_area_t = undefined;
    lv.lv_obj_get_coords(obj, &area);
    tapAt(@divTrunc(area.x1 + area.x2, 2), @divTrunc(area.y1 + area.y2, 2));
}

/// The first label in the tree holding the text.
fn findLabel(root: Obj, text: []const u8) Obj {
    if (lv.lv_obj_is_hidden(root)) return null;
    if (mineta_is_label(root) and std.mem.eql(u8, std.mem.span(lv.lv_label_get_text(root)), text)) return root;
    const n = lv.lv_obj_get_child_count(root);
    var i: u32 = 0;
    while (i < n) : (i += 1) {
        if (findLabel(lv.lv_obj_get_child(root, @intCast(i)), text)) |o| return o;
    }
    return null;
}

/// The first label whose text starts with this.
fn findPrefix(root: Obj, text: []const u8) Obj {
    if (lv.lv_obj_is_hidden(root)) return null;
    if (mineta_is_label(root) and std.mem.startsWith(u8, std.mem.span(lv.lv_label_get_text(root)), text)) return root;
    const n = lv.lv_obj_get_child_count(root);
    var i: u32 = 0;
    while (i < n) : (i += 1) {
        if (findPrefix(lv.lv_obj_get_child(root, @intCast(i)), text)) |o| return o;
    }
    return null;
}

fn onPage(text: []const u8) Obj {
    return findLabel(ui.kit.tabs[ui.kit.active], text);
}

fn tapText(text: []const u8) !void {
    const o = onPage(text) orelse {
        std.debug.print("test: FAIL, not on screen: '{s}'\n", .{text});
        return error.TestTextMissing;
    };
    try tap(o);
}

fn expectOnPage(text: []const u8) !void {
    if (onPage(text) == null) {
        std.debug.print("test: FAIL, not on screen: '{s}'\n", .{text});
        return error.TestTextMissing;
    }
}

fn expectPrefix(text: []const u8) !void {
    if (findPrefix(ui.kit.tabs[ui.kit.active], text) == null) {
        std.debug.print("test: FAIL, nothing on screen starts with: '{s}'\n", .{text});
        return error.TestTextMissing;
    }
}

fn expectNotOnPage(text: []const u8) !void {
    if (onPage(text) != null) {
        std.debug.print("test: FAIL, should not be on screen: '{s}'\n", .{text});
        return error.TestTextPresent;
    }
}

/// The text field right after the label.
fn fieldTa(name: []const u8) !Obj {
    return searchField(ui.kit.tabs[ui.kit.active], name) orelse {
        std.debug.print("test: FAIL, no field: '{s}'\n", .{name});
        return error.TestFieldMissing;
    };
}

fn searchField(root: Obj, name: []const u8) Obj {
    const n = lv.lv_obj_get_child_count(root);
    var i: u32 = 0;
    while (i < n) : (i += 1) {
        const ch = lv.lv_obj_get_child(root, @intCast(i));
        if (mineta_is_label(ch) and std.mem.eql(u8, std.mem.span(lv.lv_label_get_text(ch)), name) and i + 1 < n) {
            const next = lv.lv_obj_get_child(root, @intCast(i + 1));
            if (mineta_is_textarea(next)) return next;
        }
        if (searchField(ch, name)) |o| return o;
    }
    return null;
}

/// Taps the field and types into it, as the on-screen keyboard does.
fn typeInto(ta: Obj, s: []const u8) !void {
    if (ta == null) return error.TestObjectMissing;
    try tap(ta);
    var i: usize = 0;
    while (i < s.len) {
        var end = @min(i + 32, s.len);
        while (end < s.len and (s[end] & 0xC0) == 0x80) end += 1;
        pushText(s[i..end]);
        flushKeys();
        i = end;
    }
    settle();
}

fn replaceText(ta: Obj, s: []const u8) !void {
    lv.lv_textarea_set_text(ta, "");
    try typeInto(ta, s);
}

fn shot(name: []const u8) void {
    const dir = sdl.SDL_getenv("MINETA_SHOT") orelse return;
    settle();
    var buf: [512]u8 = undefined;
    const path = std.fmt.bufPrintSentinel(&buf, "{s}/{s}.bmp", .{ std.mem.span(dir), name }, 0) catch return;
    const surf = sdl.SDL_CreateSurfaceFrom(frame_w, frame_h, sdl.SDL_PIXELFORMAT_XRGB8888, frame.ptr, frame_w * 4) orelse return;
    defer sdl.SDL_DestroySurface(surf);
    _ = sdl.SDL_SaveBMP(surf, path.ptr);
}

fn expectMsg(tab: ui.Tab, want: []const u8) !void {
    const got = ui.currentMsg(tab);
    if (!std.mem.eql(u8, got, want)) {
        std.debug.print("test: FAIL, expected message '{s}', got '{s}'\n", .{ want, got });
        return error.TestFailed;
    }
}

fn expectPage(want: ui.Page) !void {
    if (ui.currentPage() != want) {
        std.debug.print("test: FAIL, expected page {s}, open {s}\n", .{ @tagName(want), @tagName(ui.currentPage()) });
        return error.TestWrongPage;
    }
}

fn check(ok: bool, what: []const u8) !void {
    if (ok) return;
    std.debug.print("test: FAIL, {s}\n", .{what});
    return error.TestFailed;
}

// --- Fake network: Overpass, RainViewer, tiles

var road_answer: []const u8 = "";
var places_answer: []const u8 = "";
var buildings_answer: []const u8 = "";

fn contains(hay: ?[]const u8, needle: []const u8) bool {
    const h = hay orelse return false;
    return std.mem.indexOf(u8, h, needle) != null;
}

fn fakeNet(url: []const u8, body: ?[]const u8) net.FakeResponse {
    if (std.mem.indexOf(u8, url, "tile.openstreetmap.org") != null) return .{ .failed = true };
    if (std.mem.indexOf(u8, url, "weather-maps.json") != null) {
        return .{ .body = "{\"host\":\"https://tilecache.rainviewer.com\",\"radar\":{\"past\":[{\"time\":1,\"path\":\"/v2/radar/1\"},{\"time\":2,\"path\":\"/v2/radar/2\"}]}}" };
    }
    if (std.mem.indexOf(u8, url, "rainviewer.com") != null) return .{ .status = 404 };
    if (contains(body, "is_in")) {
        return .{ .body = "{\"elements\":[{\"type\":\"relation\",\"id\":1,\"bounds\":{\"minlat\":40.8,\"minlon\":27.9,\"maxlat\":41.6,\"maxlon\":29.9},\"tags\":{\"name:en\":\"Istanbul\",\"name\":\"Istanbul (local)\"}}]}" };
    }
    if (contains(body, "island")) return .{ .body = "{\"elements\":[]}" };
    // Every building tile gets the same answer; only the tile holding the
    // corner keeps them (a building belongs to the tile its centre is in).
    if (contains(body, "%22building%22")) return .{ .body = buildings_answer };
    if (contains(body, "around")) return .{ .body = road_answer };
    if (contains(body, "out+center")) {
        // Only the bars and restaurants exist in the test city.
        if (contains(body, "%22bar%22") or contains(body, "%22restaurant%22")) return .{ .body = places_answer };
        return .{ .body = "{\"elements\":[]}" };
    }
    return .{ .failed = true };
}

/// A grid of two-way named residential streets around the corner, 100 m apart.
fn makeRoads(a: std.mem.Allocator) ![]const u8 {
    const size = 11;
    var s: std.ArrayList(u8) = .empty;
    try s.appendSlice(a, "{\"elements\":[");
    var first = true;
    for (0..size) |r| {
        for (0..size) |c| {
            if (!first) try s.append(a, ',');
            first = false;
            const lat = here_lat - 0.005 + @as(f64, @floatFromInt(r)) * 0.001;
            const lng = here_lng - 0.006 + @as(f64, @floatFromInt(c)) * 0.0012;
            try s.print(a, "{{\"type\":\"node\",\"id\":{d},\"lat\":{d:.6},\"lon\":{d:.6}}}", .{ r * 100 + c + 1, lat, lng });
        }
    }
    var way: usize = 5000;
    for (0..size) |r| {
        try s.print(a, ",{{\"type\":\"way\",\"id\":{d},\"nodes\":[", .{way});
        way += 1;
        for (0..size) |c| try s.print(a, "{s}{d}", .{ if (c == 0) "" else ",", r * 100 + c + 1 });
        try s.print(a, "],\"tags\":{{\"highway\":\"residential\",\"name\":\"Row Street {d}\"}}}}", .{r});
    }
    for (0..size) |c| {
        try s.print(a, ",{{\"type\":\"way\",\"id\":{d},\"nodes\":[", .{way});
        way += 1;
        for (0..size) |r| try s.print(a, "{s}{d}", .{ if (r == 0) "" else ",", r * 100 + c + 1 });
        try s.print(a, "],\"tags\":{{\"highway\":\"residential\",\"name\":\"Column Street {d}\"}}}}", .{c});
    }
    try s.appendSlice(a, "]}");
    return s.items;
}

/// Forty blocks of flats around the corner, 20 × 10 m; every fourth has five floors.
fn makeBuildings(a: std.mem.Allocator) ![]const u8 {
    var s: std.ArrayList(u8) = .empty;
    try s.appendSlice(a, "{\"elements\":[");
    for (0..40) |i| {
        if (i > 0) try s.append(a, ',');
        const lat = here_lat + (@as(f64, @floatFromInt(i % 8)) - 3.5) * 0.0003;
        const lng = here_lng + (@as(f64, @floatFromInt(i / 8)) - 2.0) * 0.0004;
        const levels = if (i % 4 == 0) ",\"building:levels\":\"5\"" else "";
        try s.print(a, "{{\"type\":\"way\",\"id\":{d},\"bounds\":{{\"minlat\":{d:.6},\"minlon\":{d:.6},\"maxlat\":{d:.6},\"maxlon\":{d:.6}}},\"tags\":{{\"building\":\"yes\"{s}}}}}", .{ 7000 + i, lat - 0.00005, lng - 0.00012, lat + 0.00005, lng + 0.00012, levels });
    }
    // A garage is nobody's home.
    try s.print(a, ",{{\"type\":\"way\",\"id\":7999,\"bounds\":{{\"minlat\":{d:.6},\"minlon\":{d:.6},\"maxlat\":{d:.6},\"maxlon\":{d:.6}}},\"tags\":{{\"building\":\"garage\"}}}}", .{ here_lat - 0.002, here_lng - 0.002, here_lat - 0.0019, here_lng - 0.0019 });
    try s.appendSlice(a, "]}");
    return s.items;
}

/// Thirty bars open till two, around the corner.
fn makePlaces(a: std.mem.Allocator) ![]const u8 {
    var s: std.ArrayList(u8) = .empty;
    try s.appendSlice(a, "{\"elements\":[");
    for (0..30) |i| {
        if (i > 0) try s.append(a, ',');
        const lat = here_lat + (@as(f64, @floatFromInt(i % 6)) - 2.5) * 0.0004;
        const lng = here_lng + (@as(f64, @floatFromInt(i / 6)) - 2.0) * 0.0005;
        try s.print(a, "{{\"type\":\"node\",\"id\":{d},\"lat\":{d:.6},\"lon\":{d:.6},\"tags\":{{\"opening_hours\":\"Mo-Su 18:00-02:00\"}}}}", .{ 900 + i, lat, lng });
    }
    try s.appendSlice(a, "]}");
    return s.items;
}

fn runTest() !void {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    road_answer = try makeRoads(arena.allocator());
    places_answer = try makePlaces(arena.allocator());
    buildings_answer = try makeBuildings(arena.allocator());

    // Opens on the map, wide over the city, with nothing chosen.
    settle();
    try expectPage(.hotspots);
    try expectOnPage("Tap the map to choose a point, then tap the car icon for the best waiting points there.");
    try check(ui.map.view.zoom == 11, "opens at zoom 11");
    shot("01_open");

    // No point yet: the car and the plus both say so.
    try tap(ui.map.testBestButton());
    try expectMsg(.hotspots, "No point selected. Tap the map to choose one.");
    try tap(ui.map.test_add);
    try expectMsg(.hotspots, "No point selected. Tap the map to choose one.");

    // The first fix puts the map on the driver, at the same zoom, and starts
    // the city: unknown, looked up, then built.
    ui.kit.test_position = .{ .lat = here_lat, .lng = here_lng };
    run(200);
    try check(ui.map.me != null, "the fix arrives");
    try check(@abs(ui.map.view.lat - here_lat) < 1e-9 and ui.map.view.zoom == 11, "first fix centres without zooming");
    try expectMsg(.hotspots, "This city is new to mineta. Its map is being worked out; check back later.");
    ui.city.testRun();
    try check(!ui.city.busy(), "the build ends");
    var tmp = std.heap.ArenaAllocator.init(gpa);
    defer tmp.deinit();
    const c = (try db.cityFind(tmp.allocator(), here_lat, here_lng)) orelse return error.TestNoCity;
    try check(std.mem.eql(u8, c.name, "Istanbul") and c.last_update > 0, "Istanbul built");
    try check(try db.count("select count(*) from poiPlace where category <> 'residents'", .{}) == 60, "60 places stored");
    // The buildings: 40 blocks summed into ~100 m cells; the garage left out.
    try check(try db.count("select count(*) from poiPlace where category = 'residents'", .{}) > 0, "building cells stored");
    try check(try db.count("select count(*) from poiPlace where category = 'residents' and lat < 40.9885", .{}) == 0, "the garage is not counted");
    try check(try db.count("select count(*) from city where buildingsAt = -1", .{}) == 1, "the buildings are all in");

    // Back on the map: the score of where the driver stands, the density painted.
    ui.refresh();
    settle();
    try expectPrefix("current location point score: ");
    try expectNotOnPage("current location point score: 0");
    ui.map.testPaintAll();
    try check(ui.map.paintedHeatTiles() > 0, "density painted");

    // Centre: street level on the driver.
    try tap(ui.map.test_locate);
    try check(ui.map.view.zoom == 16, "centre zooms to 16");
    shot("02_hotspots");

    // A tap picks a point a street away; the lines and the car follow.
    const p = ui.map.screenPoint(here_lat + 0.0008, here_lng + 0.0004);
    tapAt(p.x, p.y);
    try check(ui.map.pick != null, "a point is picked");
    try expectOnPage("Tap the car icon for the best waiting points here, or tap the ring to drop it.");
    try expectPrefix("selected point score: ");

    // Tapping the ring drops it.
    const ring = ui.map.screenPoint(ui.map.pick.?.lat, ui.map.pick.?.lng);
    tapAt(ring.x, ring.y);
    try check(ui.map.pick == null, "the ring drops the point");
    try expectPrefix("current location point score: ");
    tapAt(p.x, p.y);

    // The car: three waiting spots on the grid.
    try tap(ui.map.testBestButton());
    ui.hotspots.testWaitSearch();
    settle();
    try check(ui.map.spots.len == 3, "three spots");
    try expectOnPage("3 waiting points on the map. Tap one to drive there.");
    shot("03_spots");

    // A spot opens the return page; the drive goes to Google Maps.
    const s0 = ui.map.spots[0];
    const sp = ui.map.screenPoint(s0.lat, s0.lng);
    tapAt(sp.x, sp.y);
    try expectPage(.ret);
    try expectOnPage("#1");
    try expectPrefix("Park facing ");
    try expectPrefix("Row Street");
    shot("04_return");
    try tapText("Return listening for calls");
    try check(std.mem.startsWith(u8, ui.kit.last_opened_url, "https://www.google.com/maps/dir/?api=1&destination="), "maps link");
    try check(std.mem.endsWith(u8, ui.kit.last_opened_url, "&travelmode=driving&avoid=highways"), "listening avoids highways");
    try expectPage(.hotspots);
    try check(ui.map.spots.len == 3 and ui.map.pick != null, "the map stands after the return page");

    // Save the picked point.
    try tap(ui.map.test_add);
    try expectPage(.add);
    try tapText("Save");
    try expectMsg(.hotspots, "You have left one or more fields empty.");
    try typeInto(try fieldTa("Location name:"), "Moda corner");
    shot("05_add");
    try tapText("Save");
    settle();
    try check(ui.activeTab() == .favorites, "saving opens Favorites");
    try expectMsg(.favorites, "Location has been saved.");
    try expectOnPage("Moda corner *");
    try expectOnPage("(0.1km-16-23-02)");
    shot("06_favorites");

    // The same name again is refused.
    try tap(ui.tabButton(.hotspots));
    try expectPage(.hotspots);
    try tap(ui.map.test_add);
    try expectPage(.add);
    try typeInto(try fieldTa("Location name:"), "Moda corner");
    try tapText("Save");
    try expectMsg(.hotspots, "You already have a location with this name.");
    _ = ui.back();
    try expectPage(.hotspots);

    // The eye shows the saved pin; a tap on it opens the return page.
    try tap(ui.map.testSavedButton());
    try check(ui.map.saved_visible, "pins shown");
    ui.map.clearPick();
    settle();
    const pin = ui.map.screenPoint(here_lat + 0.0008, here_lng + 0.0004);
    tapAt(pin.x, pin.y - ui.kit.dp(10));
    try expectPage(.ret);
    try expectOnPage("Moda corner");
    _ = ui.back();

    // The radar switch.
    try tap(ui.map.testRainButton());
    try check(ui.rain.on, "rain on");
    run(300);
    try tap(ui.map.testRainButton());
    try check(!ui.rain.on, "rain off");

    // Favorites: share, rename, delete.
    try tap(ui.tabButton(.favorites));
    try expectPage(.favorites);
    try tapText(ui.kit.icon_share);
    try check(std.mem.startsWith(u8, ui.kit.last_shared, "Moda corner\nhttps://www.google.com/maps/search/?api=1&query="), "share text");
    try tapText(ui.kit.icon_pen);
    try expectPage(.rename);
    try tapText("Save");
    try expectMsg(.favorites, "You did not change the record.");
    try replaceText(try fieldTa("Location name:"), "Moda pier");
    try tapText("Save");
    settle();
    try expectPage(.favorites);
    try expectMsg(.favorites, "Location has been renamed.");
    try expectOnPage("Moda pier *");
    // A tap puts the status bar away.
    try tap(ui.kit.msgBar(@intFromEnum(ui.Tab.favorites)));
    try expectMsg(.favorites, "");
    try tapText("Moda pier *");
    try expectPage(.ret);
    try expectOnPage("Moda pier");
    try tapText("Return immediately");
    try check(std.mem.endsWith(u8, ui.kit.last_opened_url, "&travelmode=driving"), "direct return");
    try expectPage(.favorites);
    try tapText(ui.kit.icon_trash);
    try tap(ui.kit.confirm_yes_btn);
    settle();
    try expectMsg(.favorites, "Location has been deleted.");
    try check(try db.count("select count(*) from location", .{}) == 0, "deleted");

    // FAQ.
    try tap(ui.tabButton(.faq));
    try expectOnPage("How does Mineta find the best spots?");
    shot("07_faq");

    // Other opens at the API Log: the failed map tiles are one row a minute
    // with a count; the city build left its info lines.
    try tap(ui.tabButton(.other));
    try expectPage(.other);
    try check(ui.other.section == .api_log, "Other opens at the API log");
    try check(try db.count("select count(*) from apiLog where kind = 'error' and source = 'map tile' and message = 'tile.openstreetmap.org: java.net.UnknownHostException: fake' and count > 1", .{}) >= 1, "tile failures counted per minute");
    try check(try db.count("select count(*) from apiLog where kind = 'error' and source = 'radar' and message = 'tilecache.rainviewer.com HTTP 404: (empty answer)'", .{}) >= 1, "radar 404 logged");
    try check(try db.count("select count(*) from apiLog where kind = 'info' and message = 'Found Istanbul'", .{}) == 1, "city found logged");
    try check(try db.count("select count(*) from apiLog where kind = 'info' and message = 'Istanbul: data refreshed, 60 places stored'", .{}) == 1, "build end logged");
    try check(try db.count("select count(*) from apiLog where kind = 'info' and message = 'Istanbul: buildings done'", .{}) == 1, "buildings end logged");
    try check(try db.count("select count(*) from apiLog where kind = 'info' and message like 'Road data % downloaded, kept for 30 days'", .{}) == 1, "road download logged");
    try check(try db.count("select count(*) from apiLog where kind = 'info' and message like 'Radar index refreshed from %'", .{}) >= 1, "radar refresh logged");

    // More than a page: Newer / Older.
    for (0..25) |i| {
        var buf: [32]u8 = undefined;
        ui.apilog.log(.info, "test", try std.fmt.bufPrint(&buf, "Line {d}", .{i}));
    }
    // The open log draws new lines by itself.
    settle();
    try expectOnPage("Line 24");
    const total = try db.count("select count(*) from apiLog", .{});
    const pages = @divFloor(total + ui.apilog.per_page - 1, ui.apilog.per_page);
    var pbuf: [32]u8 = undefined;
    try expectOnPage(try std.fmt.bufPrint(&pbuf, "Page 1 of {d}", .{pages}));
    try tapText("Older");
    try expectOnPage(try std.fmt.bufPrint(&pbuf, "Page 2 of {d}", .{pages}));
    try tapText("Newer");
    try expectOnPage(try std.fmt.bufPrint(&pbuf, "Page 1 of {d}", .{pages}));
    // The last page shows the start: the city lookup.
    var last_page: usize = 1;
    while (last_page < pages) : (last_page += 1) try tapText("Older");
    try expectPrefix("Looking up the city at ");
    shot("08_api_log");

    // Backup: on a computer there is no file picker, so it only explains.
    try tapText("Backup");
    try expectOnPage("Backups are made on the phone.");
    shot("09_backup");
    try tapText("API Log");
    try check(ui.other.section == .api_log, "back to the API log");

    // Back: from the other tabs to Hotspots, then out.
    try check(ui.back(), "back to hotspots");
    try expectPage(.hotspots);
    try check(!ui.back(), "nothing left to go back to");

    std.debug.print("test: OK\n", .{});
}
