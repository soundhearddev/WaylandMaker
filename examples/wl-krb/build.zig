const std = @import("std");
const Scanner = @import("wayland").Scanner;

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // ---- protocol bindings ------------------------------------------------
    const scanner = Scanner.create(b, .{});
    scanner.addSystemProtocol("stable/xdg-shell/xdg-shell.xml");
    scanner.addSystemProtocol("staging/cursor-shape/cursor-shape-v1.xml");
    // cursor-shape mentions zwp_tablet_tool_v2; the scanner needs its definition.
    scanner.addSystemProtocol("stable/tablet/tablet-v2.xml");

    scanner.generate("wl_compositor", 4);
    scanner.generate("wl_shm", 1);
    scanner.generate("wl_seat", 5);
    scanner.generate("xdg_wm_base", 3);
    scanner.generate("wp_cursor_shape_manager_v1", 1);

    const wayland_module = b.createModule(.{
        .root_source_file = scanner.result,
        .target = target,
        .optimize = optimize,
    });

    // ---- executable ---------------------------------------------------
    const exe_module = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true, // poll, posix_spawn, time, ...
        .single_threaded = true,
        .strip = optimize != .Debug,
    });
    // glibc's fortified poll() is an inline function translate-c cannot handle in release modes.
    exe_module.addCMacro("_FORTIFY_SOURCE", "0");
    exe_module.addImport("wayland", wayland_module);
    exe_module.linkSystemLibrary("wayland-client", .{});
    exe_module.linkSystemLibrary("krb5", .{}); // ticket cache reading (MIT Kerberos 5)
    exe_module.linkSystemLibrary("freetype2", .{}); // menu / tile text
    exe_module.linkSystemLibrary("libpng", .{}); // the tile picture (data/wl-krb.png or --image)

    const exe = b.addExecutable(.{
        .name = "wl-krb",
        .root_module = exe_module,
        .use_llvm = true,
    });
    b.installArtifact(exe);

    b.installFile("data/wl-krb.desktop", "share/applications/wl-krb.desktop");
    // data/wl-krb.png is the launcher icon (a picture of the tile). The picture INSIDE
    // the tile is a different thing: drop a NeXTSTEP-style PNG into
    // ~/.config/wl-krb/icon.png, or share/wl-krb/icon.png, or use --image.
    b.installFile("data/wl-krb.png", "share/icons/hicolor/64x64/apps/wl-krb.png");

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    if (b.args) |args| run_cmd.addArgs(args);
    const run_step = b.step("run", "Run wl-krb (inside a Wayland session; extra arguments go to wl-krb)");
    run_step.dependOn(&run_cmd.step);

    // ---- tests ----------------------------------------------------------
    const tests = b.addTest(.{
        .root_module = exe_module,
        .use_llvm = true,
    });
    const test_step = b.step("test", "Run the unit tests (no compositor needed)");
    test_step.dependOn(&b.addRunArtifact(tests).step);
}
