const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // Android: -Dtarget=aarch64-linux-android.24 -Dndk=<NDK path> and --libc <file>
    // (see android/build_native.sh). The app becomes libmain.so, SDL libSDL3.so.
    const is_android = target.result.abi.isAndroid();
    const android = if (is_android) androidPaths(b, target.result) else null;
    const pic: ?bool = if (is_android) true else null;

    // SDL3 (the allyourcodebase/SDL package)
    const sdl_dep = if (android) |a| b.dependency("sdl", .{
        .target = target,
        .optimize = optimize,
        .linkage = std.builtin.LinkMode.dynamic,
        .include_path = a.include,
        .library_path = a.lib,
    }) else b.dependency("sdl", .{
        .target = target,
        .optimize = optimize,
    });
    if (android) |a| {
        // The SDL package does not link Android's system libraries itself.
        const sdl_lib = sdl_dep.artifact("SDL3");
        // Only files named lib*.so go into an APK and SDL's Java side loads
        // "libSDL3.so"; there must be no version suffix (libSDL3.so.0).
        sdl_lib.version = null;
        sdl_lib.setLibCFile(a.libc_file);
        sdl_lib.link_z_max_page_size = 16384; // Android 15+ 16 KB memory pages
        sdl_lib.root_module.addLibraryPath(a.lib);
        for ([_][]const u8{ "log", "android", "EGL", "GLESv2", "OpenSLES", "dl", "m" }) |name|
            sdl_lib.root_module.linkSystemLibrary(name, .{});
    }

    // LVGL sources
    const lvgl_dep = b.dependency("lvgl", .{});

    const lvgl_lib = b.addLibrary(.{
        .name = "lvgl",
        .linkage = .static,
        .root_module = b.createModule(.{
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .pic = pic,
        }),
    });
    lvgl_lib.root_module.addIncludePath(b.path("lvconf"));
    lvgl_lib.root_module.addIncludePath(lvgl_dep.path(""));
    lvgl_lib.root_module.addCSourceFiles(.{
        .root = lvgl_dep.path(""),
        .files = findLvglSources(b, b.pathJoin(&.{
            lvgl_dep.builder.root.root_dir.path orelse ".",
            lvgl_dep.builder.root.sub_path,
            "src",
        })),
        .flags = &.{ "-std=gnu11", "-DLV_CONF_INCLUDE_SIMPLE", "-Wno-gcc-install-dir-libstdcxx" },
    });

    // C helpers for LVGL fields Zig cannot reach
    lvgl_lib.root_module.addCSourceFile(.{
        .file = b.path("src/lv_helpers.c"),
        .flags = &.{ "-std=gnu11", "-DLV_CONF_INCLUDE_SIMPLE", "-Wno-gcc-install-dir-libstdcxx" },
    });

    // lvgl.h -> Zig (addTranslateC rather than @cImport)
    const lvgl_c = b.addTranslateC(.{
        .root_source_file = lvgl_dep.path("lvgl.h"),
        .target = translateTarget(b, target),
        .optimize = optimize,
    });
    lvgl_c.addIncludePath(b.path("lvconf"));
    lvgl_c.addIncludePath(lvgl_dep.path(""));
    lvgl_c.defineCMacro("LV_CONF_INCLUDE_SIMPLE", null);
    if (android) |a| lvgl_lib.setLibCFile(a.libc_file);

    // SQLite (amalgamation)
    const sqlite_dep = b.dependency("sqlite", .{});
    const sqlite_lib = b.addLibrary(.{
        .name = "sqlite3",
        .linkage = .static,
        .root_module = b.createModule(.{
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .pic = pic,
        }),
    });
    sqlite_lib.root_module.addCSourceFile(.{
        .file = sqlite_dep.path("sqlite3.c"),
        .flags = &.{
            "-DSQLITE_DQS=0",
            "-DSQLITE_THREADSAFE=0",
            "-DSQLITE_OMIT_LOAD_EXTENSION",
            "-DSQLITE_DEFAULT_FOREIGN_KEYS=1",
            "-Wno-gcc-install-dir-libstdcxx",
        },
    });
    sqlite_lib.root_module.addCSourceFile(.{ .file = b.path("src/sqlite_helpers.c"), .flags = &.{"-Wno-gcc-install-dir-libstdcxx"} });
    sqlite_lib.root_module.addIncludePath(sqlite_dep.path(""));

    // time.h + sqlite3.h -> Zig
    const c_mod = b.addTranslateC(.{
        .root_source_file = b.path("src/c.h"),
        .target = translateTarget(b, target),
        .optimize = optimize,
    });
    c_mod.addIncludePath(sqlite_dep.path(""));
    if (android) |a| sqlite_lib.setLibCFile(a.libc_file);
    const c_module = translatedModule(b, c_mod, target, optimize);

    // Logic modules
    const geo_module = b.createModule(.{ .root_source_file = b.path("src/geo.zig"), .target = target, .optimize = optimize });
    const db_module = b.createModule(.{
        .root_source_file = b.path("src/db.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "c", .module = c_module }},
    });
    db_module.linkLibrary(sqlite_lib);
    const poi_module = b.createModule(.{
        .root_source_file = b.path("src/poi.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{ .{ .name = "db", .module = db_module }, .{ .name = "geo", .module = geo_module } },
    });
    const spot_module = b.createModule(.{
        .root_source_file = b.path("src/spot.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{ .{ .name = "poi", .module = poi_module }, .{ .name = "geo", .module = geo_module } },
    });
    const heat_module = b.createModule(.{
        .root_source_file = b.path("src/heat.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{ .{ .name = "poi", .module = poi_module }, .{ .name = "geo", .module = geo_module } },
    });

    // net.zig on its own: its helpers only need libc.
    const net_module = b.createModule(.{
        .root_source_file = b.path("src/net.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });

    const test_step = b.step("test", "Run the unit tests");
    for ([_]*std.Build.Module{ geo_module, db_module, poi_module, spot_module, heat_module, net_module }) |m| {
        test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = m })).step);
    }

    const lvgl_module = translatedModule(b, lvgl_c, target, optimize);
    const sdl_module = if (is_android) blk: {
        const tc = b.addTranslateC(.{
            .root_source_file = b.path("src/sdl_android.h"),
            .target = translateTarget(b, target),
            .optimize = optimize,
        });
        tc.addIncludePath(sdl_dep.builder.dependency("sdl", .{}).path("include"));
        // Android-only SDL functions (SDL_SendAndroidBackButton etc.)
        tc.defineCMacro("__ANDROID__", "1");
        break :blk translatedModule(b, tc, target, optimize);
    } else sdl_dep.module("sdl3");

    // Screens
    const ui_module = b.createModule(.{
        .root_source_file = b.path("src/ui.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "lvgl", .module = lvgl_module },
            .{ .name = "sdl3", .module = sdl_module },
            .{ .name = "db", .module = db_module },
            .{ .name = "geo", .module = geo_module },
            .{ .name = "poi", .module = poi_module },
            .{ .name = "spot", .module = spot_module },
            .{ .name = "heat", .module = heat_module },
        },
    });

    // The version shown in the app is versionName here, the one place it is set
    ui_module.addAnonymousImport("app_gradle", .{ .root_source_file = b.path("android/app/build.gradle") });

    ui_module.addAnonymousImport("font_regular", .{ .root_source_file = b.path("assets/Montserrat-Regular.ttf") });
    ui_module.addAnonymousImport("font_semibold", .{ .root_source_file = b.path("assets/Montserrat-SemiBold.ttf") });
    // Icons: LVGL's LV_SYMBOL_* codes are Font Awesome's
    ui_module.addAnonymousImport("font_icons", .{ .root_source_file = b.path("assets/FontAwesome-Solid-900.ttf") });

    const main_module = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .pic = pic,
        .imports = &.{
            .{ .name = "sdl3", .module = sdl_module },
            .{ .name = "lvgl", .module = lvgl_module },
            .{ .name = "db", .module = db_module },
            .{ .name = "ui", .module = ui_module },
        },
    });
    main_module.linkLibrary(lvgl_lib);
    if (is_android) {
        // linkLibrary writes the shared library's build folder (.zig-cache/...)
        // as RUNPATH; it means nothing on the phone and Android's loader warns
        // about it. Linked as a file, no RUNPATH is added.
        main_module.addObjectFile(sdl_dep.artifact("SDL3").getEmittedBin());
    } else {
        main_module.linkLibrary(sdl_dep.artifact("SDL3"));
    }

    if (android) |a| {
        // SDL's Java side (SDLActivity) loads libSDL3.so and libmain.so, then
        // calls SDL_main in libmain.so.
        main_module.addLibraryPath(a.lib);
        // JNI bridge to the Java side (MinetaActivity)
        main_module.addCSourceFile(.{ .file = b.path("src/android_helpers.c") });
        main_module.addIncludePath(sdl_dep.builder.dependency("sdl", .{}).path("include"));
        for ([_][]const u8{ "log", "android", "m" }) |name| main_module.linkSystemLibrary(name, .{});
        const lib = b.addLibrary(.{ .name = "main", .linkage = .dynamic, .root_module = main_module });
        lib.setLibCFile(a.libc_file);
        // Android 15+ 16 KB memory pages: x86_64 defaults to 4 KB alignment
        lib.link_z_max_page_size = 16384;
        b.installArtifact(lib);
        b.installArtifact(sdl_dep.artifact("SDL3"));
        return;
    }

    // The app is Android only. On a computer only the headless UI test is built.
    const exe = b.addExecutable(.{ .name = "mineta-test", .root_module = main_module });
    b.installArtifact(exe);

    const uitest_cmd = b.addRunArtifact(exe);
    uitest_cmd.step.dependOn(b.getInstallStep());
    const uitest_step = b.step("uitest", "Run the headless UI test");
    uitest_step.dependOn(&uitest_cmd.step);
}

const AndroidPaths = struct {
    include: std.Build.LazyPath,
    arch_include: std.Build.LazyPath,
    lib: std.Build.LazyPath,
    /// The file that points Zig at the NDK's C library (bionic)
    libc_file: std.Build.LazyPath,

};

/// The target C headers are translated for.
///
/// For Android the headers are translated for the desktop (x86_64 Linux)
/// target: Zig's C translator (Aro) adds /usr/include (glibc) on the Android
/// target too, and build.zig has no way to turn that off. x86_64 Linux and
/// aarch64/x86_64 Android share the LP64 data model, so struct layouts and
/// function signatures match; the va_list functions that differ are not used.
/// The resulting Zig file is compiled for the Android target.
fn translateTarget(b: *std.Build, target: std.Build.ResolvedTarget) std.Build.ResolvedTarget {
    return if (target.result.abi.isAndroid()) b.graph.host else target;
}

/// A module from the translated headers, compiled for the real target.
fn translatedModule(b: *std.Build, tc: *std.Build.Step.TranslateC, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) *std.Build.Module {
    if (!target.result.abi.isAndroid()) return tc.createModule();
    return b.createModule(.{ .root_source_file = tc.getOutput(), .target = target, .optimize = optimize });
}

/// The header and library folders of the NDK sysroot (-Dndk=<NDK path>).
fn androidPaths(b: *std.Build, t: std.Target) AndroidPaths {
    const ndk = b.option([]const u8, "ndk", "Android NDK path") orelse @panic("Android needs -Dndk=<NDK path>");
    const sysroot = b.pathJoin(&.{ ndk, "toolchains/llvm/prebuilt/linux-x86_64/sysroot" });
    const triple = switch (t.cpu.arch) {
        .aarch64 => "aarch64-linux-android",
        .x86_64 => "x86_64-linux-android",
        else => @panic("desteklenmeyen Android mimarisi"),
    };
    const api = t.os.version_range.linux.android;
    const include = b.pathJoin(&.{ sysroot, "usr/include" });
    const arch_include = b.fmt("{s}/{s}", .{ include, triple });
    const lib = b.fmt("{s}/usr/lib/{s}/{d}", .{ sysroot, triple, api });
    const libc_txt = b.fmt(
        \\include_dir={s}
        \\sys_include_dir={s}
        \\crt_dir={s}
        \\msvc_lib_dir=
        \\kernel32_lib_dir=
        \\darwin_sdk_dir=
        \\cc_dir={s}
        \\
    , .{ include, arch_include, lib, lib });
    const wf = b.addWriteFiles();
    return .{
        .include = .{ .cwd_relative = include },
        .arch_include = .{ .cwd_relative = arch_include },
        .lib = .{ .cwd_relative = lib },
        .libc_file = wf.add("android-libc.txt", libc_txt),
    };
}

/// Finds every .c file under LVGL's src/.
fn findLvglSources(b: *std.Build, src_dir_path: []const u8) []const []const u8 {
    var dir = std.Io.Dir.cwd().openDir(b.graph.io, src_dir_path, .{ .iterate = true }) catch
        @panic("cannot open LVGL src");
    defer dir.close(b.graph.io);

    var walker = dir.walk(b.graph.arena) catch @panic("OOM");
    defer walker.deinit();

    var list: std.ArrayList([]const u8) = .empty;
    while (walker.next(b.graph.io) catch @panic("cannot walk LVGL src")) |entry| {
        if (entry.kind == .file and std.mem.endsWith(u8, entry.path, ".c")) {
            list.append(b.graph.arena, b.fmt("src/{s}", .{entry.path})) catch @panic("OOM");
        }
    }
    return list.items;
}

