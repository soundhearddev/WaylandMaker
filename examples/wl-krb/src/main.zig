// SPDX-License-Identifier: GPL-3.0
//
// wl-krb: a Kerberos 5 ticket DockApp for wmaker-wl, built on the wl-battery /
// wl-clock DockApp recipe:
//   1. app_id "dockapp:<n>", <n> being the program's own name.
//   2. No size hint: the compositor proposes one whole Dock tile (`dock_size`,
//      64 px by default); the face is drawn at exactly that size.
// wmaker-wl does the rest (Dock tile, no frame, every workspace).
//
// The tile shows how long the ticket-granting ticket still lives. The menu is
// wmaker-wl's: a right click on the tile opens the compositor's tile menu, which
// shows the rows of `dockapp-menus/<n>.menu` above its own entries. wl-krb
// writes that file (menufile.zig) and keeps it current; the menu's commands run
// the user's own kinit / kdestroy and then poke wl-krb with SIGUSR1 / SIGUSR2.
// Optionally the ticket is renewed automatically before it runs out.
//
// Put `wl-krb &` in ~/.config/wmaker-wl/autostart.

const std = @import("std");
const posix = std.posix;
const linux = std.os.linux;
const wayland = @import("wayland");
const wl = wayland.client.wl;
const xdg = wayland.client.xdg;
const wp = wayland.client.wp;

const face = @import("face.zig");
const job = @import("job.zig");
const krb = @import("krb.zig");
const menufile = @import("menufile.zig");
const options = @import("options.zig");
const scale = @import("scale.zig");
const shmbuf = @import("shmbuf.zig");
const text = @import("text.zig");

const c = @cImport({
    @cInclude("stdio.h");
    @cInclude("stdlib.h");
    @cInclude("poll.h");
});

test {
    _ = @import("draw.zig");
    _ = @import("face.zig");
    _ = @import("icon.zig");
    _ = @import("job.zig");
    _ = @import("krb.zig");
    _ = @import("menufile.zig");
    _ = @import("options.zig");
    _ = @import("scale.zig");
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
    strings: *const menufile.Strings = &menufile.de,
    german: bool = true,
    /// The program's own file name, for `pkill -x` in the menu.
    exe: []const u8 = "wl-krb",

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

    font: ?text.Font = null,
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
    // `pkill -x` matches the kernel's 15-character process name.
    const base = std.fs.path.basename(argv0);
    state.exe = base[0..@min(base.len, 15)];
    state.german = switch (opts.lang) {
        .de => true,
        .en => false,
        .auto => localeIsGerman(),
    };
    state.strings = if (state.german) &menufile.de else &menufile.en;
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

    // ---- font and picture (also for --snapshot) ---------------------------------
    state.font = text.openDefault(opts.font) catch |err| blk: {
        std.log.warn("no font found ({t}): the tile shows no time; try --font FILE", .{err});
        break :blk null;
    };
    defer if (state.font != null) state.font.?.close();
    loadPicture(&state);
    defer state.pic.deinit(state.alloc);

    if (opts.print_menu) {
        readCache(&state);
        buildMenu(&state);
        std.debug.print("{s}", .{state.menu_text.slice()});
        return;
    }
    if (opts.snapshot != null) return snapshot(&state);

    const gpa = init.gpa;

    const display = wl.Display.connect(null) catch |err| {
        std.log.err("cannot connect to a Wayland compositor: {t}", .{err});
        std.log.err("(is $WAYLAND_DISPLAY set? are you running inside wmaker-wl?)", .{});
        return err;
    };
    defer display.disconnect();

    installSignalHandlers();

    const registry = try display.getRegistry();
    registry.setListener(*State, registryListener, &state);
    if (display.roundtrip() != .SUCCESS) return error.RoundtripFailed;

    _ = state.shm orelse return error.NoWlShm;
    const compositor = state.compositor orelse return error.NoWlCompositor;
    const wm_base = state.wm_base orelse return error.NoXdgWmBase;
    wm_base.setListener(*State, wmBaseListener, &state);
    if (state.seat) |seat| seat.setListener(*State, seatListener, &state);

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

    try runLoop(display, &state);
}

fn localeIsGerman() bool {
    for ([_][:0]const u8{ "LC_ALL", "LC_MESSAGES", "LANG" }) |name| {
        if (c.getenv(name.ptr)) |v| {
            const s = std.mem.span(v);
            if (s.len == 0) continue;
            return std.mem.startsWith(u8, s, "de");
        }
    }
    return false;
}

// ----------------------------------------------------------------------------
// The tile picture: --image, ~/.config/wl-krb/icon.png, /usr/share/wl-krb/icon.png
// ----------------------------------------------------------------------------

fn loadPicture(state: *State) void {
    if (state.opts.image) |p| {
        state.pic.load(state.alloc, p) catch |err| std.log.warn("cannot read {s}: {t} (using the placeholder)", .{ p, err });
        return;
    }
    var buf: [512]u8 = undefined;
    if (c.getenv("XDG_CONFIG_HOME")) |x| {
        if (std.fmt.bufPrintZ(&buf, "{s}/wl-krb/icon.png", .{std.mem.span(x)})) |p| {
            if (state.pic.load(state.alloc, p)) |_| return else |_| {}
        } else |_| {}
    } else if (c.getenv("HOME")) |h| {
        if (std.fmt.bufPrintZ(&buf, "{s}/.config/wl-krb/icon.png", .{std.mem.span(h)})) |p| {
            if (state.pic.load(state.alloc, p)) |_| return else |_| {}
        } else |_| {}
    }
    for ([_][:0]const u8{ "/usr/local/share/wl-krb/icon.png", "/usr/share/wl-krb/icon.png" }) |p| {
        if (state.pic.load(state.alloc, p)) |_| return else |_| {}
    }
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
        .labels = .{ .none = state.strings.tile_none, .expired = state.strings.tile_expired },
    };
}

fn buildMenu(state: *State) void {
    menufile.build(&state.menu_text, &state.snap, krb.unixNow(), .{
        .name = state.opts.name,
        .strings = state.strings,
        .german = state.german,
        .auto_renew = state.auto_renew,
        .error_text = state.err[0..state.err_len],
        .renew_cmd = state.opts.renew_cmd,
        .kinit_cmd = state.opts.kinit_cmd,
        .destroy_cmd = state.opts.destroy_cmd,
        .exe = state.exe,
    });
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
        state.menu_written = true;
        if (state.opts.verbose) std.debug.print("wl-krb: wrote {s}/{s}.menu\n", .{ dir, state.opts.name });
    } else {
        state.menu_written = false;
        std.log.warn("cannot write the menu file in {s}", .{dir});
    }
}

fn snapshot(state: *State) !void {
    readCache(state);
    const path = state.opts.snapshot.?;
    var px: face.Pixels = undefined;
    const cv = face.Canvas.init(&px, state.opts.size);
    state.pic.prepare(state.alloc, cv.m);
    face.render(cv, if (state.font != null) &state.font.? else null, &state.pic, tileView(state));
    writePpm(path, cv.s.px, cv.m.side, cv.m.side) catch |err| {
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
            if (state.opts.verbose) std.debug.print("wl-krb: auto-renew: {s}\n", .{state.opts.renew_cmd});
        } else {
            setError(state, "cannot start /bin/sh");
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
    if (state.opts.verbose) std.debug.print("wl-krb: auto-renew ended, ok={}\n", .{res.ok});
    if (!res.ok) setError(state, if (res.text().len > 0) res.text() else "failed");
    state.force = true;
}

/// What event callbacks and signals asked for.
fn handlePending(state: *State) void {
    if (poke.swap(false, .monotonic)) state.force = true; // SIGUSR1
    if (toggle.swap(false, .monotonic)) { // SIGUSR2
        state.auto_renew = !state.auto_renew;
        state.last_auto = 0;
        state.force = true;
    }
    if (state.want_renew) {
        state.want_renew = false;
        // A click on the tile: renew now if that can work, else just look again.
        if (state.sum.can_renew and !state.job.running()) {
            state.err_len = 0;
            if (!state.job.start(state.opts.renew_cmd)) setError(state, "cannot start /bin/sh");
        }
        state.force = true;
    }
    if (state.want_refresh) {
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
        std.log.err("cannot make the {d}x{d} buffers: {t}", .{ state.side, state.side, err });
        return;
    };
    // Both buffers with the compositor: wait for a `release` (the loop wakes
    // up for it) instead of drawing into memory it is still reading.
    const idx = state.tile.acquire() orelse return;

    const cv = face.Canvas.init(state.tile.pixelsOf(idx), state.side);
    state.pic.prepare(state.alloc, cv.m);
    face.render(cv, if (state.font != null) &state.font.? else null, &state.pic, view);

    state.surface.attach(state.tile.bufs[idx].buffer, 0, 0);
    state.surface.damageBuffer(0, 0, state.side, state.side);
    state.surface.commit();
    state.tile.bufs[idx].busy = true;
    state.shown = .{ .sum = view.sum };
    state.dirty = false;
    if (state.opts.verbose) std.debug.print("wl-krb: draw {t} left={d}s\n", .{ view.sum.level, view.sum.left });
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
                    std.log.err("bind wl_compositor: {t}", .{err});
                    return;
                };
            } else if (eql(u8, name, std.mem.span(wl.Shm.interface.name))) {
                state.shm = registry.bind(g.name, wl.Shm, 1) catch |err| {
                    std.log.err("bind wl_shm: {t}", .{err});
                    return;
                };
            } else if (eql(u8, name, std.mem.span(xdg.WmBase.interface.name))) {
                state.wm_base = registry.bind(g.name, xdg.WmBase, @min(g.version, 3)) catch |err| {
                    std.log.err("bind xdg_wm_base: {t}", .{err});
                    return;
                };
            } else if (eql(u8, name, std.mem.span(wl.Seat.interface.name))) {
                if (state.seat == null) {
                    state.seat = registry.bind(g.name, wl.Seat, @min(g.version, 5)) catch |err| {
                        std.log.err("bind wl_seat: {t}", .{err});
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
                state.side = side;
                state.dirty = true;
            }
        },
        .close => state.running = false,
    }
}

fn seatListener(seat: *wl.Seat, event: wl.Seat.Event, state: *State) void {
    switch (event) {
        .capabilities => |caps| {
            if (caps.capabilities.pointer and state.pointer == null) {
                const pointer = seat.getPointer() catch |err| {
                    std.log.err("wl_seat.get_pointer: {t}", .{err});
                    return;
                };
                state.pointer = pointer;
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
