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
    // ---- pictures: data/*.png -> constants, at build time ----------------------
    // A small tool (runs on the build machine, needs libpng) decodes the PNGs,
    // crops them and writes them as a Zig file. The program itself then has no
    // PNG decoder and decodes nothing at run time. The order here is the order
    // of `Pic` in src/pictures.zig; replace a PNG in data/ and rebuild.
    const pictures = [_]struct { name: []const u8, file: []const u8 }{
        .{ .name = "full", .file = "data/battery-full.png" },
        .{ .name = "good", .file = "data/battery-good.png" },
        .{ .name = "low", .file = "data/battery-low.png" },
        .{ .name = "caution", .file = "data/battery-caution.png" },
        .{ .name = "empty", .file = "data/battery-empty.png" },
        .{ .name = "none", .file = "data/battery.png" }, // no battery
        .{ .name = "charging", .file = "data/charging.png" }, // the bolt
    };
    const bake_module = b.createModule(.{
        .root_source_file = b.path("tools/bake.zig"),
        .target = b.graph.host,
        .optimize = .ReleaseSafe,
        .link_libc = true,
    });
    bake_module.addCMacro("_FORTIFY_SOURCE", "0");
    bake_module.linkSystemLibrary("libpng", .{});
    const bake = b.addExecutable(.{
        .name = "bake",
        .root_module = bake_module,
        .use_llvm = true,
    });
    const run_bake = b.addRunArtifact(bake);
    const pictures_zig = run_bake.addOutputFileArg("pictures_data.zig");
    for (pictures) |pic| {
        run_bake.addArg(pic.name);
        run_bake.addFileArg(b.path(pic.file));
    }

    const exe_module = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true, // fopen, opendir, poll, netlink
        .single_threaded = true,
        .strip = optimize != .Debug,
    });
    // glibc's fortified poll() is an inline function translate-c cannot handle in release modes.
    exe_module.addCMacro("_FORTIFY_SOURCE", "0");
    exe_module.addImport("wayland", wayland_module);
    exe_module.linkSystemLibrary("wayland-client", .{});
    exe_module.linkSystemLibrary("freetype2", .{}); // the tile's text
    // Built in, nothing to find at run time: the pictures (baked above) and the
    // font (Ubuntu Bold, see data/FONT-LICENSE.txt).
    exe_module.addAnonymousImport("pictures_data", .{ .root_source_file = pictures_zig });
    exe_module.addAnonymousImport("font_ttf", .{ .root_source_file = b.path("data/font.ttf") });

    const exe = b.addExecutable(.{
        .name = "wl-battery",
        .root_module = exe_module,
        .use_llvm = true,
    });
    b.installArtifact(exe);

    // The .desktop file names the icon `wl-battery`: the tile shows data/battery.png
    // while the DockApp is not running.
    b.installFile("data/wl-battery.desktop", "share/applications/wl-battery.desktop");
    b.installFile("data/battery.png", "share/icons/hicolor/64x64/apps/wl-battery.png");

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    if (b.args) |args| run_cmd.addArgs(args);
    const run_step = b.step("run", "Run wl-battery (inside a Wayland session; extra arguments go to wl-battery)");
    run_step.dependOn(&run_cmd.step);

    // ---- tests ----------------------------------------------------------
    const tests = b.addTest(.{
        .root_module = exe_module,
        .use_llvm = true,
    });
    const test_step = b.step("test", "Run the unit tests (no compositor needed)");
    test_step.dependOn(&b.addRunArtifact(tests).step);
}
