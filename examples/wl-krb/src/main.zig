// SPDX-License-Identifier: GPL-3.0

const std = @import("std");
const posix = std.posix;
const linux = std.os.linux;
const wayland = @import("wayland");
const wl = wayland.client.wl;
const xdg = wayland.client.xdg;
const wp = wayland.client.wp;

const action = @import("action.zig");
const draw = @import("draw.zig");
const face = @import("face.zig");
const job = @import("job.zig");
const krb = @import("krb.zig");
const log = @import("log.zig");
const menufile = @import("menufile.zig");
const options = @import("options.zig");
const prompt = @import("prompt.zig");
const scale = @import("scale.zig");
const shmbuf = @import("shmbuf.zig");
const term = @import("term.zig");
const text = @import("text.zig");

const c = @cImport({
    @cInclude("stdio.h");
    @cInclude("stdlib.h");
    @cInclude("poll.h");
    @cInclude("unistd.h");
});

test {
    _ = @import("draw.zig");
    _ = @import("face.zig");
    _ = @import("icon.zig");
    _ = @import("job.zig");
    _ = @import("action.zig");
    _ = @import("askpass.zig");
    _ = @import("krb.zig");
    _ = @import("log.zig");
    _ = @import("menufile.zig");
    _ = @import("options.zig");
    _ = @import("prompt.zig");
    _ = @import("pty.zig");
    _ = @import("scale.zig");
    _ = @import("term.zig");
    _ = @import("text.zig");
}

/// linux/input-event-codes.h
const btn_left = 0x110;
const btn_middle = 0x112;

/// What the tile showed last (to redraw only when it would change).
const Shown = struct {
    sum: krb.Summary,
};

const State = struct {
    alloc: std.mem.Allocator = undefined,
    opts: options.Options = .{},
    /// The program's own file name, the process name the menu entries look for.
    exe: []const u8 = "wl-krb",
    /// Its full path, for the menu entries (`<exe_path> --action ...`).
    exe_path_buf: [512]u8 = undefined,
    exe_path: []const u8 = "wl-krb",
    /// What was last logged about the tickets (to log changes only).
    logged_level: ?krb.Level = null,
    logged_status: ?krb.Snapshot.Status = null,
    logged_principal: [64]u8 = undefined,
    logged_principal_len: usize = 0,

    shm: ?*wl.Shm = null,
    compositor: ?*wl.Compositor = null,
    wm_base: ?*xdg.WmBase = null,
    seat: ?*wl.Seat = null,
    cursor_manager: ?*wp.CursorShapeManagerV1 = null,
    pointer: ?*wl.Pointer = null,
    cursor_device: ?*wp.CursorShapeDeviceV1 = null,

    surface: *wl.Surface = undefined,
    xdg_surface: *xdg.Surface = undefined,
    toplevel: *xdg.Toplevel = undefined,

    tile: shmbuf.Pair = .{},
    /// The side the compositor proposed (xdg_toplevel.configure).
    side: i32 = face.tile,

    font: text.Font = undefined,
    pic: face.Picture = .{},

    snap: krb.Snapshot = .{},
    sum: krb.Summary = .{},
    shown: ?Shown = null,
    /// Monotonic ms of the next cache read; 0 = read at once.
    next_read: i64 = 0,
    force: bool = false,

    /// Automatic renewal runs `kinit -R` as a background job.
    job: job.Job = .{},
    err: [160]u8 = undefined,
    err_len: usize = 0,
    auto_renew: bool = false,
    /// Wall-clock second of the last automatic renewal attempt.
    last_auto: i64 = 0,

    /// The menu file as last written.
    menu_text: menufile.Text = .{},
    menu_written: bool = false,
    menu_dir_buf: [512]u8 = undefined,
    menu_dir: ?[]const u8 = null,

    /// Set from event callbacks, handled at the top of the loop.
    want_renew: bool = false,
    want_refresh: bool = false,

    running: bool = true,
    configured: bool = false,
    dirty: bool = true,
};

pub fn main(init: std.process.Init) !void {
    var args = init.minimal.args.iterate();
    const argv0 = args.next() orelse "wl-krb";
    const opts = options.parse(&args) catch |err| switch (err) {
        error.HelpRequested => {
            std.debug.print("{s}", .{options.usage});
            return;
        },
        else => {
            std.debug.print("wl-krb: {t}\n\n{s}", .{ err, options.usage });
            std.process.exit(2);
        },
    };

    var state: State = .{ .alloc = init.gpa, .opts = opts, .auto_renew = opts.auto_renew };
    // The kernel's process name is the first 15 characters.
    const base = std.fs.path.basename(argv0);
    state.exe = base[0..@min(base.len, 15)];
    const n = c.readlink("/proc/self/exe", &state.exe_path_buf, state.exe_path_buf.len);
    if (n > 0) state.exe_path = state.exe_path_buf[0..@intCast(n)];
    if (opts.demo != null) {
        // Demo: the actions must not touch the real tickets.
        state.opts.renew_cmd = "sleep 1";
        state.opts.kinit_cmd = "sleep 1";
        state.opts.destroy_cmd = "sleep 1";
    }
    if (opts.menu_dir) |d| {
        state.menu_dir = d;
    } else {
        state.menu_dir = menufile.defaultDir(&state.menu_dir_buf);
    }

    // A menu entry: do it, log it, notify, poke the running wl-krb.
    if (opts.action) |a| {
        log.init(opts.verbose, "action");
        std.process.exit(action.run(a, state.opts, state.exe));
    }
    const logging = !opts.print_menu and opts.snapshot == null and opts.snapshot_prompt == null;
    if (logging) log.init(opts.verbose, "daemon");

    // ---- font and picture: both built in (data/font.ttf, data/icon.png) ------------
    state.font = text.Font.open() catch |err| {
        std.debug.print("wl-krb: cannot start FreeType: {t}\n", .{err});
        std.process.exit(1);
    };
    defer state.font.close();
    state.pic.load(state.alloc) catch |err| log.warn("data/icon.png is not a usable PNG: {t} (no picture)", .{err});
    defer state.pic.deinit(state.alloc);

    if (opts.print_menu) {
        readCache(&state);
        buildMenu(&state);
        std.debug.print("{s}", .{state.menu_text.slice()});
        return;
    }
    if (opts.snapshot != null) return snapshot(&state);
    if (opts.snapshot_prompt) |path| return snapshotPrompt(&state, path);

    const gpa = init.gpa;

    log.info("start: name={s} interval={d}s auto-renew={s} exe={s}", .{
        opts.name, opts.interval, if (state.auto_renew) "on" else "off", state.exe_path,
    });
    log.info("log file: {s}", .{if (log.filePath().len > 0) log.filePath() else "(none: cannot open one)"});
    log.info("menu file: {s}/{s}.menu{s}", .{ state.menu_dir orelse "(none)", opts.name, if (opts.menu_file) "" else " (disabled by --no-menu-file)" });
    if (opts.demo != null) log.warn("DEMO mode: made-up tickets, the menu actions do nothing real", .{});

    const display = wl.Display.connect(null) catch |err| {
        log.err("cannot connect to a Wayland compositor: {t} (is $WAYLAND_DISPLAY set? are you running inside wmaker-wl?)", .{err});
        return err;
    };
    defer display.disconnect();
    log.info("connected to the compositor", .{});

    installSignalHandlers();

    const registry = try display.getRegistry();
    registry.setListener(*State, registryListener, &state);
    if (display.roundtrip() != .SUCCESS) return error.RoundtripFailed;

    _ = state.shm orelse return error.NoWlShm;
    const compositor = state.compositor orelse return error.NoWlCompositor;
    const wm_base = state.wm_base orelse return error.NoXdgWmBase;
    wm_base.setListener(*State, wmBaseListener, &state);
    if (state.seat) |seat| seat.setListener(*State, seatListener, &state) else log.warn("the compositor offers no wl_seat: clicks on the tile will not work", .{});

    defer state.tile.free();
    defer state.job.abandon();

    // ---- the window -------------------------------------------------------------
    const surface = try compositor.createSurface();
    defer surface.destroy();
    state.surface = surface;

    const xdg_surface = try wm_base.getXdgSurface(surface);
    defer xdg_surface.destroy();
    state.xdg_surface = xdg_surface;
    xdg_surface.setListener(*State, xdgSurfaceListener, &state);

    const toplevel = try xdg_surface.getToplevel();
    defer toplevel.destroy();
    state.toplevel = toplevel;
    toplevel.setListener(*State, toplevelListener, &state);

    // ---- the tag that makes this a DockApp ---------------------------------------
    const app_id = try std.fmt.allocPrintSentinel(gpa, "dockapp:{s}", .{opts.name}, 0);
    defer gpa.free(app_id);
    toplevel.setAppId(app_id.ptr);
    toplevel.setTitle("Kerberos");
    // No min/max size: a DockApp without a size hint is proposed one whole Dock tile.

    surface.commit();

    // An xdg_surface must not get a buffer before its first configure.
    while (!state.configured and state.running) {
        if (should_exit.load(.monotonic)) return;
        const err = display.dispatch();
        if (err == .INTR) continue;
        if (err != .SUCCESS) return error.DispatchFailed;
    }

    log.info("window configured: tile {d}x{d}, app_id dockapp:{s}", .{ state.side, state.side, opts.name });
    runLoop(display, &state) catch |err| {
        log.err("event loop ended: {t}", .{err});
        return err;
    };
    log.info("stopped", .{});
}

// ----------------------------------------------------------------------------
// Tickets, tile view, menu file
// ----------------------------------------------------------------------------

fn readCache(state: *State) void {
    if (state.opts.demo) |level| {
        state.snap = krb.demo(level, krb.unixNow());
    } else {
        krb.read(&state.snap);
    }
    state.sum = krb.summarize(&state.snap, krb.unixNow());
    // The tile shows minutes: do not redraw for every second that passes.
    state.sum.left -= @mod(state.sum.left, 60);
    state.sum.renew_left -= @mod(state.sum.renew_left, 60);
}

fn tileView(state: *const State) face.View {
    return .{
        .sum = state.sum,
        .busy = false,
        .labels = .{ .none = menufile.en.tile_none, .expired = menufile.en.tile_expired },
    };
}

fn buildMenu(state: *State) void {
    menufile.build(&state.menu_text, &state.snap, krb.unixNow(), .{
        .name = state.opts.name,
        .auto_renew = state.auto_renew,
        .error_text = state.err[0..state.err_len],
        .renew_cmd = state.opts.renew_cmd,
        .kinit_cmd = state.opts.kinit_cmd,
        .destroy_cmd = state.opts.destroy_cmd,
        .principal = state.opts.principal,
        .login_cmd = state.opts.login_cmd,
        .prompt_cmd = state.opts.prompt_cmd,
        .exe = state.exe,
        .exe_path = state.exe_path,
    });
}

var menu_fail_logged = false;

/// Log what the tickets look like when that changed (not on every read).
fn logTickets(state: *State) void {
    const sum = state.sum;
    const principal = state.snap.principal.slice();
    const same_principal = std.mem.eql(u8, principal, state.logged_principal[0..state.logged_principal_len]);
    if (state.logged_level == sum.level and state.logged_status == state.snap.status and same_principal) return;
    const n = @min(principal.len, state.logged_principal.len);
    @memcpy(state.logged_principal[0..n], principal[0..n]);
    state.logged_principal_len = n;
    state.logged_level = sum.level;
    state.logged_status = state.snap.status;

    var lb: [16]u8 = undefined;
    switch (state.snap.status) {
        .failed => log.warn("tickets: cannot run klist (not in PATH? package krb5): no ticket information", .{}),
        .no_cache => log.info("tickets: no credential cache", .{}),
        .ok => log.info("tickets: {s} cache={s} state={t} left={s} renewable={s} service-tickets={d}", .{
            principal,
            state.snap.cache.slice(),
            sum.level,
            krb.fmtLeft(&lb, sum.left),
            if (sum.can_renew) "yes" else "no",
            state.snap.n -| (if (krb.mainCred(&state.snap)) |m| @as(usize, if (m.tgt) 1 else 0) else 0),
        }),
    }
}

/// Rewrite the menu file if what it says changed.
fn syncMenu(state: *State) void {
    if (!state.opts.menu_file) return;
    const dir = state.menu_dir orelse return;
    var fresh: menufile.Text = .{};
    std.mem.swap(menufile.Text, &fresh, &state.menu_text); // `fresh` = the old text
    buildMenu(state);
    if (state.menu_written and std.mem.eql(u8, fresh.slice(), state.menu_text.slice())) return;
    if (menufile.write(dir, state.opts.name, state.menu_text.slice())) {
        if (!state.menu_written) log.info("menu file written: {s}/{s}.menu (right click the tile to see it)", .{ dir, state.opts.name }) else log.debug("menu file updated", .{});
        state.menu_written = true;
    } else {
        if (state.menu_written or !menu_fail_logged) log.err("cannot write the menu file in {s}: no menu rows for the tile", .{dir});
        menu_fail_logged = true;
        state.menu_written = false;
    }
}

fn snapshot(state: *State) !void {
    readCache(state);
    const path = state.opts.snapshot.?;
    var px: face.Pixels = undefined;
    const cv = face.Canvas.init(&px, state.opts.size);
    state.pic.prepare(state.alloc, cv.m);
    face.render(cv, &state.font, &state.pic, tileView(state));
    writePpm(path, cv.s.px, cv.m.side, cv.m.side) catch |err| {
        std.debug.print("wl-krb: cannot write {s}: {t}\n", .{ path, err });
        std.process.exit(1);
    };
}

fn snapshotPrompt(state: *State, path: [:0]const u8) !void {
    const lay = prompt.layout(&state.font);
    const px = try state.alloc.alloc(u32, @intCast(lay.w * lay.h));
    defer state.alloc.free(px);
    // What a login looks like; `-n error` (the name) shows the failed one.
    var scr: term.Screen = .{};
    scr.hint("$ kinit alice@EXAMPLE.ORG\r\n");
    scr.feed("Password for alice@EXAMPLE.ORG: \r\n");
    const failed = std.mem.eql(u8, state.opts.name, "error");
    if (failed) {
        scr.feed("kinit: Preauthentication failed while getting initial credentials\r\n");
        scr.hint(prompt.retry_hint);
    } else {
        scr.cx = 0;
        scr.cy = 1;
        scr.feed("Password for alice@EXAMPLE.ORG: ");
    }
    prompt.render(draw.Surface.init(px, lay.w, lay.h), &state.font, .{ .scr = &scr, .cursor = !failed, .stars = if (failed) 0 else 7 });
    writePpm(path, px, lay.w, lay.h) catch |err| {
        std.debug.print("wl-krb: cannot write {s}: {t}\n", .{ path, err });
        std.process.exit(1);
    };
}

/// Binary PPM (P6), no alpha. libc stdio on purpose: free of the std.Io plumbing.
fn writePpm(path: [:0]const u8, px: []const u32, w: i32, h: i32) !void {
    const f = c.fopen(path.ptr, "wb") orelse return error.OpenFailed;
    defer _ = c.fclose(f);
    if (c.fprintf(f, "P6\n%d %d\n255\n", @as(c_int, w), @as(c_int, h)) < 0) return error.WriteFailed;
    for (px[0..@intCast(w * h)]) |p| {
        const rgb = [3]u8{ @truncate(p >> 16), @truncate(p >> 8), @truncate(p) };
        if (c.fwrite(&rgb, 1, 3, f) != 3) return error.WriteFailed;
    }
}

// ----------------------------------------------------------------------------
// The loop: handle what happened, draw if something changed, sleep.
// ----------------------------------------------------------------------------

fn runLoop(display: *wl.Display, state: *State) !void {
    while (state.running and !should_exit.load(.monotonic)) {
        handlePending(state);
        pollJob(state);
        tick(state);
        redrawTile(state);

        // The documented libwayland pattern for a poll()-based loop: nothing
        // may be left in the default queue when we go to sleep.
        while (!display.prepareRead()) {
            if (display.dispatchPending() != .SUCCESS) return error.DispatchFailed;
        }
        const flushed = display.flush();
        if (flushed != .SUCCESS and flushed != .AGAIN) {
            display.cancelRead();
            return error.FlushFailed;
        }

        var pfd = [1]c.struct_pollfd{.{
            .fd = display.getFd(),
            .events = @intCast(c.POLLIN | (if (flushed == .AGAIN) c.POLLOUT else 0)),
            .revents = 0,
        }};
        const rc = c.poll(&pfd, 1, msUntilWake(state));

        if (rc > 0 and pfd[0].revents & c.POLLIN != 0) {
            if (display.readEvents() != .SUCCESS) return error.DispatchFailed;
        } else {
            display.cancelRead();
            // The compositor went away.
            if (rc > 0 and pfd[0].revents & (c.POLLERR | c.POLLHUP) != 0) return;
        }
        if (display.dispatchPending() != .SUCCESS) return error.DispatchFailed;
    }
}

fn nowMs() i64 {
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(linux.CLOCK.MONOTONIC, &ts);
    return @as(i64, @intCast(ts.sec)) * 1000 + @divTrunc(@as(i64, @intCast(ts.nsec)), 1_000_000);
}

fn msUntilWake(state: *const State) c_int {
    var wait = state.next_read - nowMs();
    if (state.job.running()) wait = @min(wait, 200); // look after the child often
    return @intCast(std.math.clamp(wait, 1, @as(i64, state.opts.interval) * 1000));
}

/// Read the cache when it is time (or asked for); auto-renew if wanted;
/// keep the menu file current.
fn tick(state: *State) void {
    const t = nowMs();
    if (!state.force and t < state.next_read) return;
    readCache(state);
    logTickets(state);
    state.next_read = t + @as(i64, state.opts.interval) * 1000;
    state.force = false;

    // Automatic renewal: once, then not again for five minutes if it fails.
    if (state.auto_renew and !state.job.running() and state.sum.can_renew and
        state.sum.left < @as(i64, state.opts.renew_before_min) * 60 and
        krb.unixNow() - state.last_auto > 300)
    {
        state.last_auto = krb.unixNow();
        state.err_len = 0;
        if (state.job.start(state.opts.renew_cmd)) {
            log.info("auto-renew: less than {d} min left, running: {s}", .{ state.opts.renew_before_min, state.opts.renew_cmd });
        } else {
            setError(state, "cannot start /bin/sh");
            log.err("auto-renew: cannot start /bin/sh", .{});
        }
    }
    syncMenu(state);
}

fn setError(state: *State, msg: []const u8) void {
    const n = @min(msg.len, state.err.len);
    @memcpy(state.err[0..n], msg[0..n]);
    state.err_len = n;
}

fn pollJob(state: *State) void {
    const res = state.job.poll() orelse return;
    if (res.ok) {
        log.info("background job ended: ok", .{});
    } else {
        log.warn("background job failed (exit {d}){s}{s}", .{ res.code, if (res.text().len > 0) ": " else "", res.text() });
        setError(state, if (res.text().len > 0) res.text() else "failed");
    }
    state.force = true;
}

/// What event callbacks and signals asked for.
fn handlePending(state: *State) void {
    if (poke.swap(false, .monotonic)) { // SIGUSR1
        log.info("SIGUSR1 (from the menu): reading the tickets now", .{});
        state.force = true;
    }
    if (toggle.swap(false, .monotonic)) { // SIGUSR2
        state.auto_renew = !state.auto_renew;
        log.info("SIGUSR2 (from the menu): automatic renewal is now {s}", .{if (state.auto_renew) "on" else "off"});
        state.last_auto = 0;
        state.force = true;
    }
    if (state.want_renew) {
        state.want_renew = false;
        // A click on the tile: renew now if that can work, else just look again.
        if (state.sum.can_renew and !state.job.running()) {
            state.err_len = 0;
            log.info("click on the tile: renewing, running: {s}", .{state.opts.renew_cmd});
            if (!state.job.start(state.opts.renew_cmd)) {
                setError(state, "cannot start /bin/sh");
                log.err("cannot start /bin/sh", .{});
            }
        } else if (!state.job.running() and (state.sum.level == .none or state.sum.level == .expired)) {
            // No usable ticket: a click asks for a new one (the password window).
            var q: [512]u8 = undefined;
            var cmd: [640:0]u8 = undefined;
            if (std.fmt.bufPrintZ(&cmd, "{s} --action new", .{menufile.shq(&q, state.exe_path)})) |line| {
                log.info("click on the tile: no ticket, opening the password window", .{});
                if (!state.job.start(line)) log.err("cannot start the password window", .{});
            } else |_| {}
        } else {
            log.info("click on the tile: nothing to renew ({s}), reading the tickets again", .{if (state.job.running()) "a job is running" else "the ticket is not renewable"});
        }
        state.force = true;
    }
    if (state.want_refresh) {
        log.info("middle click on the tile: reading the tickets again", .{});
        state.want_refresh = false;
        state.force = true;
    }
}

// ----------------------------------------------------------------------------
// The tile
// ----------------------------------------------------------------------------

fn redrawTile(state: *State) void {
    const view = tileView(state);
    if (!state.dirty) {
        if (state.shown) |s| {
            if (std.meta.eql(s, Shown{ .sum = view.sum })) return;
        }
    }
    const shm = state.shm orelse return;
    state.tile.ensure(shm, state.side, state.side) catch |err| {
        log.err("cannot make the {d}x{d} buffers: {t}", .{ state.side, state.side, err });
        return;
    };
    // Both buffers with the compositor: wait for a `release` (the loop wakes
    // up for it) instead of drawing into memory it is still reading.
    const idx = state.tile.acquire() orelse return;

    const cv = face.Canvas.init(state.tile.pixelsOf(idx), state.side);
    state.pic.prepare(state.alloc, cv.m);
    face.render(cv, &state.font, &state.pic, view);

    state.surface.attach(state.tile.bufs[idx].buffer, 0, 0);
    state.surface.damageBuffer(0, 0, state.side, state.side);
    state.surface.commit();
    state.tile.bufs[idx].busy = true;
    state.shown = .{ .sum = view.sum };
    state.dirty = false;
    log.debug("tile drawn: {t}, {d}s left", .{ view.sum.level, view.sum.left });
}

// ----------------------------------------------------------------------------
// Signals. SIGINT/SIGTERM: leave the loop cleanly; SIGUSR1/2: from the menu.
// poll() returns EINTR (no SA_RESTART), the loop re-checks the flags.
// ----------------------------------------------------------------------------

var should_exit = std.atomic.Value(bool).init(false);
var poke = std.atomic.Value(bool).init(false);
var toggle = std.atomic.Value(bool).init(false);

fn onExitSignal(_: std.os.linux.SIG) callconv(.c) void {
    should_exit.store(true, .monotonic);
}

fn onPoke(_: std.os.linux.SIG) callconv(.c) void {
    poke.store(true, .monotonic);
}

fn onToggle(_: std.os.linux.SIG) callconv(.c) void {
    toggle.store(true, .monotonic);
}

fn installSignalHandlers() void {
    inline for (.{ .{ posix.SIG.INT, onExitSignal }, .{ posix.SIG.TERM, onExitSignal }, .{ posix.SIG.USR1, onPoke }, .{ posix.SIG.USR2, onToggle } }) |p| {
        const act: posix.Sigaction = .{
            .handler = .{ .handler = p[1] },
            .mask = posix.sigemptyset(),
            .flags = 0, // no SA_RESTART: poll() must see EINTR
        };
        posix.sigaction(p[0], &act, null);
    }
}

// ----------------------------------------------------------------------------
// Wayland listeners
// ----------------------------------------------------------------------------

fn registryListener(registry: *wl.Registry, event: wl.Registry.Event, state: *State) void {
    switch (event) {
        .global => |g| {
            const name = std.mem.span(g.interface);
            const eql = std.mem.eql;

            if (eql(u8, name, std.mem.span(wl.Compositor.interface.name))) {
                state.compositor = registry.bind(g.name, wl.Compositor, @min(g.version, 4)) catch |err| {
                    log.err("bind wl_compositor: {t}", .{err});
                    return;
                };
            } else if (eql(u8, name, std.mem.span(wl.Shm.interface.name))) {
                state.shm = registry.bind(g.name, wl.Shm, 1) catch |err| {
                    log.err("bind wl_shm: {t}", .{err});
                    return;
                };
            } else if (eql(u8, name, std.mem.span(xdg.WmBase.interface.name))) {
                state.wm_base = registry.bind(g.name, xdg.WmBase, @min(g.version, 3)) catch |err| {
                    log.err("bind xdg_wm_base: {t}", .{err});
                    return;
                };
            } else if (eql(u8, name, std.mem.span(wl.Seat.interface.name))) {
                if (state.seat == null) {
                    state.seat = registry.bind(g.name, wl.Seat, @min(g.version, 5)) catch |err| {
                        log.err("bind wl_seat: {t}", .{err});
                        return;
                    };
                }
            } else if (eql(u8, name, std.mem.span(wp.CursorShapeManagerV1.interface.name))) {
                state.cursor_manager = registry.bind(g.name, wp.CursorShapeManagerV1, 1) catch null;
            }
        },
        else => {},
    }
}

fn wmBaseListener(wm_base: *xdg.WmBase, event: xdg.WmBase.Event, _: *State) void {
    switch (event) {
        .ping => |p| wm_base.pong(p.serial),
    }
}

fn xdgSurfaceListener(xdg_surface: *xdg.Surface, event: xdg.Surface.Event, state: *State) void {
    switch (event) {
        .configure => |cfg| {
            xdg_surface.ackConfigure(cfg.serial);
            state.configured = true;
        },
    }
}

fn toplevelListener(_: *xdg.Toplevel, event: xdg.Toplevel.Event, state: *State) void {
    switch (event) {
        .configure => |cfg| {
            const side = scale.proposedSide(cfg.width, cfg.height, face.native);
            if (side != state.side) {
                log.info("the compositor proposes a {d}x{d} tile", .{ side, side });
                state.side = side;
                state.dirty = true;
            }
        },
        .close => {
            log.info("the compositor asked the window to close", .{});
            state.running = false;
        },
    }
}

fn seatListener(seat: *wl.Seat, event: wl.Seat.Event, state: *State) void {
    switch (event) {
        .capabilities => |caps| {
            if (caps.capabilities.pointer and state.pointer == null) {
                const pointer = seat.getPointer() catch |err| {
                    log.err("wl_seat.get_pointer: {t}", .{err});
                    return;
                };
                state.pointer = pointer;
                log.debug("pointer found: clicks on the tile work (left = renew, middle = read again)", .{});
                pointer.setListener(*State, pointerListener, state);
                if (state.cursor_manager) |mgr| state.cursor_device = mgr.getPointer(pointer) catch null;
            }
        },
        else => {},
    }
}

/// Only the left and middle click arrive here: the right click on a DockApp tile
/// is the compositor's (its menu).
fn pointerListener(_: *wl.Pointer, event: wl.Pointer.Event, state: *State) void {
    switch (event) {
        .enter => |e| if (state.cursor_device) |dev| dev.setShape(e.serial, .default),
        .button => |b| if (b.state == .pressed) switch (b.button) {
            btn_left => state.want_renew = true,
            btn_middle => state.want_refresh = true,
            else => {},
        },
        else => {},
    }
}
