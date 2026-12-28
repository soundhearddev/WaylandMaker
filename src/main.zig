// SPDX-License-Identifier: GPL-3.0
//
// wmaker-wl: a Wayland compositor on wlroots.
//
//   wmaker-wl                            from a TTY: DRM, libinput, logind/seatd
//   WLR_BACKENDS=wayland wmaker-wl       nested in a running Wayland session
//   zig build run                        the same, from the source tree
//
// A crash here takes the whole session with it; wlroots logs to stderr.

const std = @import("std");
const builtin = @import("builtin");
const log = std.log.scoped(.main);

const wlr = @import("wlroots");
const model = @import("model.zig");
const types = model.types;
const config = model.config;
const action = model.action;
const wm_files = model.wm_files;
const log_mod = model.log;

const boot = @import("boot.zig");
const cli_mod = @import("cli.zig");
const diag = @import("diag.zig");
const keys = @import("keys.zig");
const session = @import("session.zig");
const Server = @import("server.zig").Server;

/// Every message reaches `log_mod.logFn`, which counts warnings and errors for
/// `--check` and prints what the filter (WMAKER_LOG, `--log`) lets through.
pub const std_options: std.Options = .{ .log_level = .debug, .logFn = log_mod.logFn };

/// A panic prints the state of the window manager before the stack trace
/// (diag.zig `crashPanic`), so that the log of a crashed session says what it
/// was doing.
pub const panic = std.debug.FullPanic(diag.crashPanic);

/// Print to stdout (not the log): for the output of options that are meant
/// to be read or piped.
fn stdoutPrint(io: std.Io, comptime fmt: []const u8, args: anytype) !void {
    var buf: [1024]u8 = undefined;
    var fw = std.Io.File.stdout().writer(io, &buf);
    try fw.interface.print(fmt, args);
    try fw.interface.flush();
}

fn usageError(comptime fmt: []const u8, args: anytype) noreturn {
    std.debug.print("wmaker-wl: " ++ fmt ++ "\n\ntry `wmaker-wl --help`\n", args);
    std.process.exit(2);
}

/// Exit statuses of a start that failed, so that the session script (and
/// whoever reads `session.log`) can name the stage: 2 is a usage error, 1 a
/// file that could not be read. Documented in SESSION.md; the script maps
/// them in `after_exit`.
pub const exit_config: u8 = 10; // config.lua could not be loaded
pub const exit_model: u8 = 11; // binds, menu, Dock ... could not be set up
pub const exit_compositor: u8 = 12; // backend, renderer or allocator did not come up
pub const exit_socket: u8 = 13; // no Wayland socket
pub const exit_run: u8 = 14; // the compositor stopped with an error

/// Log why the start failed and leave with the status of that stage. A
/// failed start leaves the session without a screen, so the reason goes to
/// the log and the terminal (stderr) before it ends.
fn fatal(code: u8, comptime fmt: []const u8, args: anytype) noreturn {
    log.err(fmt, args);
    std.process.exit(code);
}

/// The usual causes of a compositor that cannot start, in the words of the
/// error it ended with.
fn compositorHint(err: anyerror) []const u8 {
    return switch (err) {
        error.OutOfMemory => "out of memory",
        error.FileNotFound, error.AccessDenied => "no access to the graphics or input devices (no seat: is seatd or logind running, is the user in the `seat`/`video`/`input` group?)",
        else => "no usable backend: from a TTY it needs a seat session and a GPU; inside another Wayland or X11 session set WLR_BACKENDS=wayland (or x11); see `WLR_DRM_DEVICES` and `WLR_RENDERER` for a machine with several GPUs",
    };
}

/// `wmaker-wl --paths`
fn showPaths(io: std.Io, gpa: std.mem.Allocator) !void {
    var cfg = try config.load(io, gpa);
    defer cfg.deinit();
    var buf: [1024]u8 = undefined;
    var fw = std.Io.File.stdout().writer(io, &buf);
    try wm_files.printPaths(&fw.interface, io, cfg.arena.allocator(), &cfg);
    try fw.interface.flush();
}

/// `wmaker-wl --binds`: every key binding in effect (config.lua on top of the
/// built-in defaults), one `KEYS  command` per line. The same list a session
/// shows on `Super+/`.
fn showBinds(io: std.Io, gpa: std.mem.Allocator) !void {
    var cfg = try config.load(io, gpa);
    defer cfg.deinit();
    var buf: [4096]u8 = undefined;
    var fw = std.Io.File.stdout().writer(io, &buf);
    const w = &fw.interface;
    for (cfg.binds) |b| {
        var combo: [96]u8 = undefined;
        var cw: std.Io.Writer = .fixed(&combo);
        keys.writeCombo(&cw, b.mods, b.keysym) catch {};
        const only: []const u8 = switch (b.layout) {
            .both => "",
            .scrolling => "   [scrolling layout]",
            .classic => "   [classic layout]",
        };
        try w.print("{s:<30} {s}{s}\n", .{ cw.buffered(), b.command, only });
    }
    try w.flush();
}

/// `wmaker-wl --check`: read everything the session would read (config.lua,
/// the key bindings it makes, the root menu, WMWindowAttributes, WMState and
/// the autostart path), say what is wrong with it, and exit with 0 (clean) or
/// 1 (problems), without a display. For dotfile pipelines and a quick look
/// after editing. A broken file is reported and, like in the session, skipped
/// in favour of the next candidate.
fn checkConfig(io: std.Io, gpa: std.mem.Allocator) !void {
    var cfg = try config.load(io, gpa);
    defer cfg.deinit();
    const arena = cfg.arena.allocator();
    _ = try action.parseAll(arena, &cfg);
    _ = try wm_files.load(io, arena, &cfg);
    if (log_mod.problems > 0) {
        std.debug.print("{s}: {d} problem(s), see the messages above\n", .{ cfg.config_file, log_mod.problems });
        std.process.exit(1);
    }
    std.debug.print("{s}: OK\n", .{cfg.config_file});
}

/// `--install-session`, `--uninstall-session`, `--session-status`.
fn runSession(io: std.Io, gpa: std.mem.Allocator, cli: cli_mod.Cli) !void {
    var exe_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const exe: ?[]const u8 = if (std.process.executablePath(io, &exe_buf)) |n| exe_buf[0..n] else |_| null;
    var buf: [1024]u8 = undefined;
    var fw = std.Io.File.stdout().writer(io, &buf);
    const what: session.Action = switch (cli.session.?) {
        .install => .install,
        .uninstall => .uninstall,
        .status => .status,
    };
    const ok = session.run(io, gpa, what, .{
        .prefix = cli.prefix,
        .destdir = cli.destdir,
        .user = cli.user_install,
        .dry_run = cli.dry_run,
    }, exe, &fw.interface) catch false;
    try fw.interface.flush();
    if (!ok) std.process.exit(1);
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;

    config.runner = action.runFromLua;

    var args = init.minimal.args.iterate();
    _ = args.skip(); // argv[0]
    const cli = switch (cli_mod.parseArgs(&args)) {
        .run => |parsed_cli| parsed_cli,
        .help => return stdoutPrint(io, "{s}", .{cli_mod.usage}),
        .version => return stdoutPrint(io, "wmaker-wl {s} (built with zig {s}, wlroots {s})\n", .{ model.version.version, builtin.zig_version_string, wlr.version.str }),
        .unknown => |bad_arg| usageError("unknown argument `{s}`", .{bad_arg}),
        .needs_value => |bad_opt| usageError("{s} needs a value", .{bad_opt}),
        .needs_session => |bad_opt| usageError("{s} goes with --install-session, --uninstall-session or --session-status", .{bad_opt}),
        .conflict => |bad_opt| usageError("{s} cannot be combined with the other options given", .{bad_opt}),
    };
    // Before anything is started: no program of ours may see the socket.
    session.captureNotifySocket();
    // SIGUSR2 reports the end of the environment import (`Server.beginStartup`).
    // It is blocked here, before any thread exists: the graphics stack starts
    // some while the renderer is created, and a thread that inherited the
    // signal unblocked could be handed it and die of its default action. Left
    // pending, it is read from the signalfd of the event loop.
    var usr2 = std.posix.sigemptyset();
    std.posix.sigaddset(&usr2, .USR2);
    std.posix.sigprocmask(std.posix.SIG.BLOCK, &usr2, null);
    config.config_path_override = cli.config_path;
    config.config_dir_override = cli.config_dir;

    // What is logged: WMAKER_LOG first, the option wins over it.
    log_mod.initFromEnv();
    diag.initFromEnv();
    if (cli.log_spec) |spec| log_mod.setSpec(spec) catch |err| usageError("--log `{s}`: {t}", .{ spec, err });

    if (cli.session != null) return runSession(io, gpa, cli);
    if (cli.print_config) return stdoutPrint(io, "{s}", .{config.builtin_text});
    if (cli.show_paths) return showPaths(io, gpa);
    if (cli.show_binds) return showBinds(io, gpa);

    // A file named with --config must exist: silently falling back to the
    // defaults would look like "my config is not loaded".
    if (config.config_path_override) |p| {
        const text = std.Io.Dir.readFileAlloc(std.Io.Dir.cwd(), io, p, gpa, .limited(1 << 20)) catch |err| {
            std.debug.print("wmaker-wl: cannot read {s}: {t}\n", .{ p, err });
            std.process.exit(1);
        };
        gpa.free(text);
    }

    if (cli.check_only) return checkConfig(io, gpa);

    wlr.log.init(.info, null);
    boot.ignoreSigchld();
    log.info("wmaker-wl {s}, wlroots {s}", .{ model.version.version, wlr.version.str });

    // ---- the model ---------------------------------------------------------------
    const wm = try gpa.create(types.WindowManager);
    defer gpa.destroy(wm);
    wm.* = .{
        .gpa = gpa,
        .io = io,
        .probes = true,
        .cfg = config.load(io, gpa) catch |err| fatal(exit_config, "cannot load the config: {t} (check it with `wmaker-wl --check`)", .{err}),
        .obj = undefined,
        .outputs = undefined,
        .windows = undefined,
        .dock_windows = undefined,
        .seats = undefined,
    };
    defer wm.cfg.deinit();
    wm.outputs.init();
    wm.windows.init();
    wm.dock_windows.init();
    wm.seats.init();
    action.global = wm;
    // From here a crash reports the model; not after it is freed.
    diag.watchForCrash(wm);
    defer diag.watchForCrash(null);

    // Bind commands, root menu, window attributes, Dock entries, the look:
    // everything derived from the config. Without this no key bind does
    // anything (`wm.commands` stays empty).
    _ = boot.loadModel(wm) catch |err| {
        fatal(exit_model, "cannot set up the model from {s}: {t}", .{ wm.cfg.config_file, err });
    };
    log.info("config {s}: {d} binds, {d} programs at start", .{ wm.cfg.config_file, wm.cfg.binds.len, wm.cfg.spawn_at_startup.len });

    // `environment` before anything else: the compositor library reads
    // WLR_* and LIBSEAT_BACKEND while it starts, the keyboard reads
    // XKB_DEFAULT_*, and every program we start inherits it.
    boot.applyEnvironment(wm.cfg.environment);

    // ---- the compositor ----------------------------------------------------------
    const server = Server.create(gpa, wm) catch |err|
        fatal(exit_compositor, "cannot start the compositor: {t}: {s}", .{ err, compositorHint(err) });
    defer server.destroy();

    const socket = server.listen() catch |err|
        fatal(exit_socket, "cannot open a Wayland socket: {t} (is XDG_RUNTIME_DIR set and writable?)", .{err});
    defer gpa.free(socket);
    log.info("running on WAYLAND_DISPLAY={s} (config: {s})", .{ socket, wm.cfg.config_file });

    // The socket exists and the session variables are exported. What used to
    // follow here -- the D-Bus / systemd environment import, `spawn_at_startup`
    // and READY=1 -- now starts from `server.run()`, after the backend is up
    // (`Server.beginStartup`): the first frame no longer waits for a shell.
    // Clients that connect before the loop runs wait in the socket's queue.
    defer session.notify("STOPPING=1");

    server.run() catch |err| fatal(exit_run, "the compositor stopped: {t}", .{err});
}
