const std = @import("std");
const Scanner = @import("wayland").Scanner;
const session = @import("src/session.zig");

/// ReleaseSafe makes Zig define _FORTIFY_SOURCE, and glibc's fortified
/// headers (poll, open, ...) do not survive translate-c: the `@cImport`s fail
/// with "expected type 'c_int', found 'bool'" or `__open_missing_mode`. The
/// fortify wrappers add nothing here (Zig's own safety checks stay on), so
/// every module that imports C headers switches it off.
fn noFortify(module: *std.Build.Module) void {
    module.addCMacro("_FORTIFY_SOURCE", "0");
}

/// The system libraries every wmaker-wl / wlprefs module draws with.
fn linkGraphics(module: *std.Build.Module, src_dir: std.Build.LazyPath) void {
    const libs = [_][]const u8{
        "wayland-client",
        "xkbcommon",
        "cairo",
        "pango",
        "pangocairo",
        "gobject-2.0",
        "glib-2.0",
    };

    for (libs) |name| {
        module.linkSystemLibrary(name, .{ .use_pkg_config = .force });
    }

    module.addIncludePath(src_dir);
    noFortify(module);
}

/// Cairo and Pango for the Dock's drawing and tests.
fn linkCairo(b: *std.Build, module: *std.Build.Module) void {
    const libs = [_][]const u8{
        "cairo",
        "pango",
        "pangocairo",
        "gobject-2.0",
        "glib-2.0",
    };

    for (libs) |name| {
        module.linkSystemLibrary(name, .{ .use_pkg_config = .force });
    }

    noFortify(module);
    module.addIncludePath(b.path("src"));
    module.addCSourceFile(.{
        .file = b.path("src/wm_text.c"),
        .flags = &.{},
    });
}

/// Build wlprefs as part of the root project.
pub const Wlprefs = struct {
    exe: *std.Build.Step.Compile,
    mod: *std.Build.Module,
    settings: *std.Build.Module,
    actions: *std.Build.Module,
};

pub fn buildWlprefs(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    use_llvm: bool,
) Wlprefs {
    const projectPath = struct {
        fn get(
            bld: *std.Build,
            comptime p: []const u8,
        ) std.Build.LazyPath {
            return bld.path(bld.fmt("wlprefs/{s}", .{p}));
        }
    }.get;

    // ---- protocol bindings ----------------------------------------------

    const scanner = Scanner.create(b, .{});

    scanner.addSystemProtocol("stable/xdg-shell/xdg-shell.xml");

    scanner.generate("wl_compositor", 6);
    scanner.generate("wl_shm", 1);
    scanner.generate("wl_seat", 7);
    scanner.generate("xdg_wm_base", 3);

    const wayland_module = b.createModule(.{
        .root_source_file = scanner.result,
        .target = target,
        .optimize = optimize,
    });

    // ---- dependencies ---------------------------------------------------

    const xkbcommon_module =
        b.dependency("xkbcommon", .{}).module("xkbcommon");

    // ---- library module -------------------------------------------------

    const mod = b.addModule("wlprefs", .{
        .root_source_file = projectPath(b, "src/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });

    mod.addImport("wayland", wayland_module);
    mod.addImport("xkbcommon", xkbcommon_module);

    mod.addAnonymousImport("default_config.lua", .{
        .root_source_file = b.path("src/share/default_config.lua"),
    });
    // icons.zig checks docs/WLPREFS-ICONS.md against its icon table.
    mod.addAnonymousImport("WLPREFS-ICONS.md", .{
        .root_source_file = b.path("docs/WLPREFS-ICONS.md"),
    });

    linkGraphics(mod, projectPath(b, "src"));

    mod.addCSourceFile(.{
        .file = projectPath(b, "src/wm_text.c"),
        .flags = &.{},
    });

    // ---- executable -----------------------------------------------------

    const exe_module = b.createModule(.{
        .root_source_file = projectPath(b, "src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "wlprefs", .module = mod },
            .{ .name = "wayland", .module = wayland_module },
            .{ .name = "xkbcommon", .module = xkbcommon_module },
        },
    });

    linkGraphics(exe_module, projectPath(b, "src"));

    const exe = b.addExecutable(.{
        .name = "wlprefs",
        .root_module = exe_module,
        .use_llvm = use_llvm,
        .use_lld = use_llvm,
    });

    const settings_mod = b.createModule(.{
        .root_source_file = projectPath(b, "src/settings.zig"),
        .target = target,
        .optimize = optimize,
    });

    settings_mod.addAnonymousImport("default_config.lua", .{
        .root_source_file = b.path("src/share/default_config.lua"),
    });

    const actions_mod = b.createModule(.{
        .root_source_file = projectPath(b, "src/actions.zig"),
        .target = target,
        .optimize = optimize,
    });

    return .{
        .exe = exe,
        .mod = mod,
        .settings = settings_mod,
        .actions = actions_mod,
    };
}

/// The login session: wmaker-wl-session, wmaker-wl.desktop, the systemd user
/// units, the portal config, wlprefs.desktop and the themes, into the install
/// prefix (`zig build install -p /usr`, DESTDIR works). The list and the texts
/// are src/session.zig's, which `wmaker-wl --install-session` uses too.
/// `@BINDIR@` becomes the absolute bin directory of the prefix.
pub fn installSession(b: *std.Build) void {
    const prefix = if (std.fs.path.isAbsolute(b.install_prefix))
        b.install_prefix
    else
        b.pathFromRoot(b.install_prefix);
    const layout: session.Layout = .{ .prefix = prefix };
    const bindir = layout.bindir(b.allocator) catch @panic("OOM");

    const files = b.addWriteFiles();
    for (session.items) |item| {
        const text = session.render(b.allocator, item, bindir) catch @panic("OOM");
        const src = files.add(item.file, text);
        const rel = b.fmt("{s}/{s}", .{ layout.subdir(item.place), item.file });
        const install = b.addInstallFileWithDir(src, .prefix, rel);
        b.getInstallStep().dependOn(&install.step);

        // A generated file is not executable.
        if (item.mode & 0o111 != 0) {
            const chmod = b.addSystemCommand(&.{ "chmod", "755" });
            chmod.addArg(b.getInstallPath(.prefix, rel));
            chmod.step.dependOn(&install.step);
            b.getInstallStep().dependOn(&chmod.step);
        }
    }
}

// -------------------------------------------------------------------------
// wmaker-wl -- also builds wlprefs
// -------------------------------------------------------------------------

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    // `zig build` used to mean Debug: no inlining, no vectorising, bounds and
    // overflow checks on every access -- a compositor that is an order of
    // magnitude slower than it has to be (docs/DEBUGGING.md: Debug timings are
    // not representative). The default is now ReleaseSafe: optimised, and a
    // broken invariant still stops with a trace instead of undefined
    // behaviour. `-Doptimize=Debug` for debugging, `-Doptimize=ReleaseFast`
    // to drop the checks as well, `--release=...` works as before.
    const optimize = b.option(
        std.builtin.OptimizeMode,
        "optimize",
        "Prioritize performance, safety, or binary size (default: ReleaseSafe)",
    ) orelse switch (b.release_mode) {
        .off, .any, .safe => std.builtin.OptimizeMode.ReleaseSafe,
        .fast => .ReleaseFast,
        .small => .ReleaseSmall,
    };

    const use_llvm = b.option(
        bool,
        "llvm",
        "Use LLVM backend + lld linker",
    ) orelse true;

    // ---- dependencies ---------------------------------------------------

    const xkbcommon_module =
        b.dependency("xkbcommon", .{}).module("xkbcommon");

    const zlua_dep = b.dependency("zlua", .{
        .target = target,
        .optimize = optimize,
        .lang = .lua54,
    });

    const zlua_module = zlua_dep.module("zlua");
    const pixman_module = b.dependency("pixman", .{}).module("pixman");

    // ---- Wayland protocols ---------------------------------------------

    const scanner = Scanner.create(b, .{});

    scanner.addSystemProtocol("stable/xdg-shell/xdg-shell.xml");
    scanner.addSystemProtocol("stable/tablet/tablet-v2.xml");
    scanner.addSystemProtocol("staging/color-management/color-management-v1.xml");
    scanner.addSystemProtocol("staging/cursor-shape/cursor-shape-v1.xml");
    scanner.addSystemProtocol("unstable/xdg-decoration/xdg-decoration-unstable-v1.xml");
    scanner.addSystemProtocol("stable/linux-dmabuf/linux-dmabuf-v1.xml");
    // protocols.zig: only the ones whose Zig types the zig-wlroots bindings
    // name (content type, xdg-foreign, ext-image-copy-capture). The others
    // (fractional scale, idle, activation, ...) are served by wlroots in C and
    // need no generated types; zig-wayland's scanner also cannot parse
    // presentation-time.xml of wayland-protocols 1.47 (BadDescription).
    scanner.addSystemProtocol("staging/content-type/content-type-v1.xml");
    scanner.addSystemProtocol("unstable/xdg-foreign/xdg-foreign-unstable-v2.xml");
    scanner.addSystemProtocol("staging/ext-image-copy-capture/ext-image-copy-capture-v1.xml");
    scanner.addSystemProtocol("unstable/pointer-constraints/pointer-constraints-unstable-v1.xml");
    scanner.addSystemProtocol("staging/ext-session-lock/ext-session-lock-v1.xml");
    // Not in wayland-protocols: panels, launchers, wallpapers and notification
    // daemons (waybar, fuzzel, wofi, tofi, swaybg, mako, ...) are layer-shell
    // clients. Vendored from wlr-protocols.
    scanner.addCustomProtocol(b.path("protocol/wlr-layer-shell-unstable-v1.xml"));
    // Input of a remote session (RDP, rdp.zig): the zig-wlroots binding of
    // the virtual keyboard manager names these types. (The virtual pointer
    // binding names none, so its XML is only used by the C helper, see
    // addRdpHelper.)
    scanner.addCustomProtocol(b.path("protocol/virtual-keyboard-unstable-v1.xml"));

    // Only what code names: our own (wl.*) or the zig-wlroots bindings we
    // use (checked against zig-wlroots 0.20.1). Protocols that wlroots serves
    // in C and whose Zig types nobody names (viewporter, single-pixel-buffer,
    // xdg-output, primary-selection, wlr-virtual-pointer) need no line here:
    // `wlr.Viewporter.create(...)` and friends take only a `wl.Server`.
    // Kept although our code does not name them: zwp_tablet_manager_v2
    // (wlr.CursorShapeManagerV1's RequestSetShape event names
    // wlr.TabletV2TabletTool) and wp_color_manager_v1 (wlr.Scene has a
    // `?*wlr.ColorManagerV1` field, wlr.Renderer names its enums).
    scanner.generate("wl_compositor", 6);
    scanner.generate("wl_subcompositor", 1);
    scanner.generate("wl_shm", 1);
    scanner.generate("wl_output", 4);
    scanner.generate("wl_seat", 7);
    scanner.generate("wl_data_device_manager", 3);
    scanner.generate("xdg_wm_base", 6);
    scanner.generate("zxdg_decoration_manager_v1", 1);
    scanner.generate("zwp_linux_dmabuf_v1", 4);
    scanner.generate("zwlr_layer_shell_v1", 4);
    scanner.generate("zwp_tablet_manager_v2", 1);
    scanner.generate("wp_content_type_manager_v1", 1);
    scanner.generate("zxdg_exporter_v2", 1);
    scanner.generate("zxdg_importer_v2", 1);
    scanner.generate("ext_image_copy_capture_manager_v1", 1);
    scanner.generate("zwp_pointer_constraints_v1", 1);
    scanner.generate("ext_session_lock_manager_v1", 1);
    scanner.generate("zwp_virtual_keyboard_manager_v1", 1);

    scanner.generate(
        "wp_color_manager_v1",
        b.option(
            u32,
            "color-manager-version",
            "wp_color_manager_v1 version to generate (2 needs wayland-protocols >= 1.44; default 2)",
        ) orelse 2,
    );

    scanner.generate("wp_cursor_shape_manager_v1", 2);

    const wayland_module = b.createModule(.{
        .root_source_file = scanner.result,
        .target = target,
        .optimize = optimize,
    });

    // ---- wlroots module -------------------------------------------------

    const wlroots_module = b.dependency("wlroots", .{}).module("wlroots");

    wlroots_module.addImport("wayland", wayland_module);
    wlroots_module.addImport("xkbcommon", xkbcommon_module);
    wlroots_module.addImport("pixman", pixman_module);
    wlroots_module.resolved_target = target;

    wlroots_module.linkSystemLibrary(
        "wlroots-0.20",
        .{ .use_pkg_config = .force },
    );

    const imports: []const std.Build.Module.Import = &.{
        .{ .name = "wayland", .module = wayland_module },
        .{ .name = "xkbcommon", .module = xkbcommon_module },
        .{ .name = "zlua", .module = zlua_module },
        .{ .name = "wlroots", .module = wlroots_module },
        .{ .name = "pixman", .module = pixman_module },
    };

    // ---- compositor and probe ------------------------------------------

    // One switch for both halves of RDP: the helper process (`wmaker-rdp`, C,
    // FreeRDP 3) and the supervisor in the compositor (rdp.zig). Off: neither
    // is built, and `zig build` needs no FreeRDP. The virtual keyboard/pointer
    // and screen-capture protocols stay either way: wtype, wlrctl and
    // screenshot tools use them as well.
    const rdp = b.option(bool, "rdp", "build the RDP service: wmaker-rdp and its supervisor in wmaker-wl (needs FreeRDP 3, OpenSSL 3, wayland-scanner)") orelse false;
    const build_options = b.addOptions();
    build_options.addOption(bool, "rdp", rdp);

    const exe = addCompositor(
        b,
        imports,
        target,
        optimize,
        use_llvm,
        "wmaker-wl",
        "src/main.zig",
        build_options,
    );

    b.installArtifact(exe);
    installSession(b);

    // The RDP helper is C against FreeRDP 3, which not every machine has:
    // built only on request (`zig build -Drdp=true`). Without it wmaker-wl
    // has a stub for the supervisor and `rdp_toggle` says so in the log.
    if (rdp) {
        b.installArtifact(addRdpHelper(b, target, optimize));
    }

    const probe = addCompositor(
        b,
        imports,
        target,
        optimize,
        use_llvm,
        "wlr-probe",
        "src/probe.zig",
        build_options,
    );

    const probe_step = b.step(
        "probe",
        "Build wlr-probe: can wlroots be used on this machine at all?",
    );

    probe_step.dependOn(&b.addInstallArtifact(probe, .{}).step);

    // ---- run ------------------------------------------------------------

    const run_cmd = b.addRunArtifact(exe);

    if (b.args) |args| {
        run_cmd.addArgs(args);
    }

    const run_step = b.step(
        "run",
        "Run wmaker-wl (nested when a session is already up)",
    );

    run_step.dependOn(&run_cmd.step);

    // ---- wlprefs --------------------------------------------------------

    const wlprefs = buildWlprefs(b, target, optimize, use_llvm);
    b.installArtifact(wlprefs.exe);

    const wlprefs_tests = b.addTest(.{
        .root_module = wlprefs.mod,
        .use_llvm = use_llvm,
        .use_lld = use_llvm,
    });

    const wlprefs_test_step = b.step(
        "test-wlprefs",
        "Run the unit tests of wlprefs",
    );

    wlprefs_test_step.dependOn(&b.addRunArtifact(wlprefs_tests).step);

    // ---- tests ----------------------------------------------------------

    const test_module = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = imports[0..3],
    });

    test_module.linkSystemLibrary(
        "xkbcommon",
        .{ .use_pkg_config = .force },
    );

    linkCairo(b, test_module);
    // cli.zig compares the options in README.md with `--help`.
    test_module.addAnonymousImport("README.md", .{
        .root_source_file = b.path("README.md"),
    });
    test_module.addImport("wlprefs_settings", wlprefs.settings);
    test_module.addImport("wlprefs_actions", wlprefs.actions);

    // `zig build test -Dtest-filter=colours`: only the tests whose name contains
    // the text (to find the one that hangs or fails on a machine).
    const test_filters: []const []const u8 = if (b.option(
        []const u8,
        "test-filter",
        "Run only the unit tests whose name contains this text",
    )) |f| b.dupeStrings(&.{f}) else &.{};

    const tests = b.addTest(.{
        .root_module = test_module,
        .use_llvm = use_llvm,
        .use_lld = use_llvm,
        .filters = test_filters,
        // Zig's own runner, but started plainly (no `--listen` conversation
        // with the build runner): on some machines that conversation stalls
        // for no reason in the tests, while the same binary run directly
        // passes. The run still fails the build on a failing test; the
        // per-test progress goes to stderr.
        .test_runner = .{
            .path = .{ .cwd_relative = b.fmt("{s}/compiler/test_runner.zig", .{b.graph.zig_lib_directory.path orelse "."}) },
            .mode = .simple,
        },
    });

    const run_tests = b.addRunArtifact(tests);

    // ---- benchmark ------------------------------------------------------

    const bench_module = b.createModule(.{
        .root_source_file = b.path("src/bench.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = imports[0..3],
    });

    bench_module.linkSystemLibrary(
        "xkbcommon",
        .{ .use_pkg_config = .force },
    );

    linkCairo(b, bench_module);
    bench_module.addImport("wlprefs_settings", wlprefs.settings);
    bench_module.addImport("wlprefs_actions", wlprefs.actions);

    const bench_exe = b.addExecutable(.{
        .name = "wmaker-bench",
        .root_module = bench_module,
        .use_llvm = use_llvm,
        .use_lld = use_llvm,
    });

    const run_bench = b.addRunArtifact(bench_exe);

    if (b.args) |args| {
        run_bench.addArgs(args);
    }

    const bench_step = b.step(
        "bench",
        "Time the window model on synthetic loads (use -Doptimize=ReleaseFast)",
    );

    bench_step.dependOn(&run_bench.step);

    // ---- example DockApps -----------------------------------------------

    const examples_step = b.step(
        "test-examples",
        "Run the unit tests of the example DockApps (wl-battery, wl-clock)",
    );

    inline for (.{ "wl-battery", "wl-clock" }) |name| {
        const run_example = b.addSystemCommand(&.{ "zig", "build", "test" });
        run_example.setCwd(b.path("examples/" ++ name));
        examples_step.dependOn(&run_example.step);
    }

    const test_step = b.step(
        "test",
        "Run all unit tests: wmaker-wl and wlprefs",
    );

    test_step.dependOn(&run_tests.step);
    test_step.dependOn(wlprefs_test_step);

    const test_all_step = b.step(
        "test-all",
        "Run `test` and the tests of the examples",
    );

    test_all_step.dependOn(test_step);
    test_all_step.dependOn(examples_step);
}

/// Build a compositor executable and link its required system libraries.
fn addCompositor(
    b: *std.Build,
    imports: []const std.Build.Module.Import,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    use_llvm: bool,
    name: []const u8,
    root: []const u8,
    build_options: *std.Build.Step.Options,
) *std.Build.Step.Compile {
    const module = b.createModule(.{
        .root_source_file = b.path(root),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = imports,
    });

    module.linkSystemLibrary(
        "wayland-server",
        .{ .use_pkg_config = .force },
    );

    module.linkSystemLibrary(
        "xkbcommon",
        .{ .use_pkg_config = .force },
    );

    module.linkSystemLibrary(
        "pixman-1",
        .{ .use_pkg_config = .force },
    );

    // libinput.zig calls libinput_device_config_*() directly.
    module.linkSystemLibrary(
        "libinput",
        .{ .use_pkg_config = .force },
    );

    linkCairo(b, module);
    module.addOptions("build_options", build_options);

    module.linkSystemLibrary(
        "wlroots-0.20",
        .{ .use_pkg_config = .force },
    );

    // wm_pixbuf.c defines WLR_USE_UNSTABLE itself; don't define it twice.
    module.addCSourceFile(.{
        .file = b.path("src/wm_pixbuf.c"),
        .flags = &.{},
    });

    return b.addExecutable(.{
        .name = name,
        .root_module = module,
        .use_llvm = use_llvm,
        .use_lld = use_llvm,
    });
}

/// wayland-scanner: the client header and the protocol code of `xml`, added
/// to `module`. `base` is the file name without `.xml` (the header's name).
fn scanProtocol(b: *std.Build, module: *std.Build.Module, xml: std.Build.LazyPath, base: []const u8) void {
    const code = b.addSystemCommand(&.{ "wayland-scanner", "private-code" });
    code.addFileArg(xml);
    const c_file = code.addOutputFileArg(b.fmt("{s}-protocol.c", .{base}));
    const header = b.addSystemCommand(&.{ "wayland-scanner", "client-header" });
    header.addFileArg(xml);
    const h_file = header.addOutputFileArg(b.fmt("{s}-client-protocol.h", .{base}));
    module.addCSourceFile(.{ .file = c_file, .flags = &.{} });
    module.addIncludePath(h_file.dirname());
}

/// wmaker-rdp: src/rdp/wmaker-rdp.c, see docs/RDP.md.
fn addRdpHelper(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
) *std.Build.Step.Compile {
    const module = b.createModule(.{
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    module.addCSourceFile(.{
        .file = b.path("src/rdp/wmaker-rdp.c"),
        .flags = &.{ "-std=gnu11", "-Wall", "-Wextra", "-Wno-unused-parameter" },
    });
    noFortify(module);

    // Protocols: the staging ones come from wayland-protocols, the two for
    // input are vendored (the compositor side uses the same files).
    const pc = std.mem.trim(u8, b.run(&.{ "pkg-config", "--variable=pkgdatadir", "wayland-protocols" }), " \n\r");
    const sys = struct {
        fn xml(bld: *std.Build, dir: []const u8, rel: []const u8) std.Build.LazyPath {
            return .{ .cwd_relative = bld.fmt("{s}/{s}", .{ dir, rel }) };
        }
    }.xml;
    scanProtocol(b, module, sys(b, pc, "staging/ext-foreign-toplevel-list/ext-foreign-toplevel-list-v1.xml"), "ext-foreign-toplevel-list-v1");
    scanProtocol(b, module, sys(b, pc, "staging/ext-image-capture-source/ext-image-capture-source-v1.xml"), "ext-image-capture-source-v1");
    scanProtocol(b, module, sys(b, pc, "staging/ext-image-copy-capture/ext-image-copy-capture-v1.xml"), "ext-image-copy-capture-v1");
    scanProtocol(b, module, b.path("protocol/wlr-virtual-pointer-unstable-v1.xml"), "wlr-virtual-pointer-unstable-v1");
    scanProtocol(b, module, b.path("protocol/virtual-keyboard-unstable-v1.xml"), "virtual-keyboard-unstable-v1");

    const libs = [_][]const u8{ "wayland-client", "xkbcommon", "openssl", "freerdp3", "freerdp-server3", "winpr3" };
    for (libs) |name| {
        module.linkSystemLibrary(name, .{ .use_pkg_config = .force });
    }

    return b.addExecutable(.{ .name = "wmaker-rdp", .root_module = module });
}
