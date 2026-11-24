// SPDX-License-Identifier: GPL-3.0
//
// wl-krb: a Kerberos 5 ticket DockApp for wmaker-wl, built on the wl-battery /
// wl-clock DockApp recipe:
//   1. app_id "dockapp:<n>", <n> being the program's own name.
//   2. No size hint: the compositor proposes one whole Dock tile (`dock_size`,
//      64 px by default); the face is drawn at exactly that size.
// wmaker-wl does the rest (Dock tile, no frame, every workspace).
//
// The tile shows how long the ticket-granting ticket still lives. A click
// opens a menu (an xdg_popup drawn by us, menu.zig) with the tickets and the
// actions renew / new ticket / destroy; those run the user's own kinit and
// kdestroy (job.zig). Optionally the ticket is renewed automatically before
// it runs out.
//
// Put `wl-krb &` in ~/.config/wmaker-wl/autostart.

const std = @import("std");
const posix = std.posix;
const linux = std.os.linux;
const wayland = @import("wayland");
const wl = wayland.client.wl;
const xdg = wayland.client.xdg;
const wp = wayland.client.wp;

const draw = @import("draw.zig");
const face = @import("face.zig");
const job = @import("job.zig");
const krb = @import("krb.zig");
const menu = @import("menu.zig");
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
    _ = @import("menu.zig");
    _ = @import("options.zig");
    _ = @import("scale.zig");
    _ = @import("text.zig");
}

/// linux/input-event-codes.h
const btn_left = 0x110;
const btn_right = 0x111;
const btn_middle = 0x112;
const key_esc = 1;
const key_enter = 28;
const key_space = 57;
const key_kpenter = 96;
const key_up = 103;
const key_down = 108;

/// What the tile showed last (to redraw only when it would change).
const Shown = struct {
    sum: krb.Summary,
    busy: bool,
};

const JobKind = enum { renew, new_ticket, destroy, auto_renew };

const Popup = struct {
    surface: *wl.Surface,
    xdg_surface: *xdg.Surface,
    popup: *xdg.Popup,
    pair: shmbuf.Pair = .{},
    model: menu.Model = .{},
    mt: menu.Metrics = undefined,
    hover: ?usize = null,
    /// The row a button press started on.
    pressed: ?usize = null,
    configured: bool = false,
    dirty: bool = true,
};

const State = struct {
    alloc: std.mem.Allocator = undefined,
    opts: options.Options = .{},
    strings: *const menu.Strings = &menu.de,
    german: bool = true,

    shm: ?*wl.Shm = null,
    compositor: ?*wl.Compositor = null,
    wm_base: ?*xdg.WmBase = null,
    seat: ?*wl.Seat = null,
    cursor_manager: ?*wp.CursorShapeManagerV1 = null,
    pointer: ?*wl.Pointer = null,
    keyboard: ?*wl.Keyboard = null,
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

    job: job.Job = .{},
    job_kind: JobKind = .renew,
    err: [160]u8 = undefined,
    err_len: usize = 0,
    auto_renew: bool = false,
    /// Wall-clock second of the last automatic renewal attempt.
    last_auto: i64 = 0,

    popup: ?Popup = null,
    /// Where the pointer is, and the serial of its last button press (for the popup grab).
    pointer_surface: ?*wl.Surface = null,
    pointer_y: i32 = 0,
    press_serial: u32 = 0,
    /// Set from event callbacks, handled at the top of the loop.
    want_close: bool = false,
    pending: menu.Action = .none,
    open_serial: ?u32 = null,

    running: bool = true,
    configured: bool = false,
    dirty: bool = true,
};

pub fn main(init: std.process.Init) !void {
    var args = init.minimal.args.iterate();
    _ = args.skip(); // program name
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
    state.german = switch (opts.lang) {
        .de => true,
        .en => false,
        .auto => localeIsGerman(),
    };
    state.strings = if (state.german) &menu.de else &menu.en;
    if (opts.demo != null) {
        // Demo: the actions must not touch the real tickets.
        state.opts.renew_cmd = "sleep 1";
        state.opts.kinit_cmd = "sleep 1";
        state.opts.destroy_cmd = "sleep 1";
    }

    // ---- font and picture (also for --snapshot) ---------------------------------
    state.font = text.openDefault(opts.font) catch |err| blk: {
        std.log.warn("no font found ({t}): the tile shows no time and there is no menu; try --font FILE", .{err});
        break :blk null;
    };
    defer if (state.font != null) state.font.?.close();
    loadPicture(&state);
    defer state.pic.deinit(state.alloc);

    if (opts.snapshot != null or opts.snapshot_menu != null) return snapshots(&state);

    const gpa = init.gpa;

    const display = wl.Display.connect(null) catch |err| {
        std.log.err("cannot connect to a Wayland compositor: {t}", .{err});
        std.log.err("(is $WAYLAND_DISPLAY set? are you running inside wmaker-wl?)", .{});
        return err;
    };
    defer display.disconnect();

    installExitSignalHandlers();

    const registry = try display.getRegistry();
    registry.setListener(*State, registryListener, &state);
    if (display.roundtrip() != .SUCCESS) return error.RoundtripFailed;

    _ = state.shm orelse return error.NoWlShm;
    const compositor = state.compositor orelse return error.NoWlCompositor;
    const wm_base = state.wm_base orelse return error.NoXdgWmBase;
    wm_base.setListener(*State, wmBaseListener, &state);
    if (state.seat) |seat| seat.setListener(*State, seatListener, &state);

    defer state.tile.free();
    defer closePopup(&state);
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
// --snapshot / --snapshot-menu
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

fn snapshots(state: *State) !void {
    readCache(state);
    if (state.opts.snapshot) |path| {
        var px: face.Pixels = undefined;
        const cv = face.Canvas.init(&px, state.opts.size);
        state.pic.prepare(state.alloc, cv.m);
        face.render(cv, if (state.font != null) &state.font.? else null, &state.pic, tileView(state));
        writePpm(path, cv.s.px, cv.m.side, cv.m.side) catch |err| {
            std.debug.print("wl-krb: cannot write {s}: {t}\n", .{ path, err });
            std.process.exit(1);
        };
    }
    if (state.opts.snapshot_menu) |path| {
        const f = if (state.font != null) &state.font.? else {
            std.debug.print("wl-krb: no font, cannot draw the menu\n", .{});
            std.process.exit(1);
        };
        f.setSize(state.opts.font_size);
        var model: menu.Model = undefined;
        menu.build(&model, &state.snap, krb.unixNow(), menuOpts(state));
        const mt = menu.measure(&model, f);
        const px = try state.alloc.alloc(u32, @intCast(mt.w * mt.h));
        defer state.alloc.free(px);
        menu.render(draw.Surface.init(px, mt.w, mt.h), &model, &mt, f, menu.step(&model, null, 1));
        writePpm(path, px, mt.w, mt.h) catch |err| {
            std.debug.print("wl-krb: cannot write {s}: {t}\n", .{ path, err });
            std.process.exit(1);
        };
    }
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

fn tileView(state: *const State) face.View {
    return .{
        .sum = state.sum,
        .busy = state.job.running(),
        .labels = .{ .none = state.strings.tile_none, .expired = state.strings.tile_expired },
    };
}

fn menuOpts(state: *const State) menu.BuildOpts {
    return .{
        .strings = state.strings,
        .german = state.german,
        .auto_renew = state.auto_renew,
        .busy = state.job.running(),
        .error_text = state.err[0..state.err_len],
    };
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
        redrawPopup(state);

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

/// Read the cache when it is time (or asked for); auto-renew if wanted.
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
        startJob(state, .auto_renew, state.opts.renew_cmd);
    }
}

fn startJob(state: *State, kind: JobKind, cmd: [:0]const u8) void {
    state.err_len = 0;
    if (state.job.start(cmd)) {
        state.job_kind = kind;
        if (state.opts.verbose) std.debug.print("wl-krb: run {t}: {s}\n", .{ kind, cmd });
    } else {
        setError(state, "cannot start /bin/sh");
    }
}

fn setError(state: *State, msg: []const u8) void {
    const n = @min(msg.len, state.err.len);
    @memcpy(state.err[0..n], msg[0..n]);
    state.err_len = n;
}

fn pollJob(state: *State) void {
    const res = state.job.poll() orelse return;
    if (state.opts.verbose) std.debug.print("wl-krb: job {t} ended, ok={}\n", .{ state.job_kind, res.ok });
    if (!res.ok) {
        if (res.text().len > 0) setError(state, res.text()) else setError(state, "failed");
    }
    state.force = true;
}

/// What event callbacks asked for.
fn handlePending(state: *State) void {
    if (state.want_close) {
        state.want_close = false;
        closePopup(state);
    }
    if (state.open_serial) |serial| {
        state.open_serial = null;
        if (state.popup != null) closePopup(state) else openPopup(state, serial);
    }
    const act = state.pending;
    state.pending = .none;
    switch (act) {
        .none => {},
        .renew => startJob(state, .renew, state.opts.renew_cmd),
        .new_ticket => startJob(state, .new_ticket, state.opts.kinit_cmd),
        .destroy => startJob(state, .destroy, state.opts.destroy_cmd),
        .refresh => state.force = true,
        .toggle_auto => {
            state.auto_renew = !state.auto_renew;
            state.last_auto = 0;
        },
        .quit => state.running = false,
    }
    if (act != .none) state.force = true;
}

// ----------------------------------------------------------------------------
// The tile
// ----------------------------------------------------------------------------

fn redrawTile(state: *State) void {
    const view = tileView(state);
    if (!state.dirty) {
        if (state.shown) |s| {
            if (std.meta.eql(s, Shown{ .sum = view.sum, .busy = view.busy })) return;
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
    state.shown = .{ .sum = view.sum, .busy = view.busy };
    state.dirty = false;
    if (state.opts.verbose) std.debug.print("wl-krb: draw {t} left={d}s\n", .{ view.sum.level, view.sum.left });
}

// ----------------------------------------------------------------------------
// The menu popup
// ----------------------------------------------------------------------------

fn openPopup(state: *State, serial: u32) void {
    const f = if (state.font != null) &state.font.? else return;
    const seat = state.seat orelse return;
    const compositor = state.compositor orelse return;
    const wm_base = state.wm_base orelse return;

    readCache(state); // what the menu shows must be what is true now
    state.next_read = nowMs() + @as(i64, state.opts.interval) * 1000;

    var p: Popup = undefined;
    p = .{ .surface = undefined, .xdg_surface = undefined, .popup = undefined };
    f.setSize(state.opts.font_size);
    menu.build(&p.model, &state.snap, krb.unixNow(), menuOpts(state));
    p.mt = menu.measure(&p.model, f);

    const positioner = wm_base.createPositioner() catch return;
    defer positioner.destroy();
    positioner.setSize(p.mt.w, p.mt.h);
    // The menu's top right corner at the tile's top left; flips to the other
    // side, or slides, when the screen edge is in the way.
    positioner.setAnchorRect(0, 0, state.side, state.side);
    positioner.setAnchor(.top_left);
    positioner.setGravity(.bottom_left);
    positioner.setConstraintAdjustment(.{ .slide_y = true, .flip_x = true, .flip_y = true });

    p.surface = compositor.createSurface() catch return;
    p.xdg_surface = wm_base.getXdgSurface(p.surface) catch {
        p.surface.destroy();
        return;
    };
    p.popup = p.xdg_surface.getPopup(state.xdg_surface, positioner) catch {
        p.xdg_surface.destroy();
        p.surface.destroy();
        return;
    };
    state.popup = p;
    const sp = &state.popup.?;
    sp.xdg_surface.setListener(*State, xdgSurfaceListener, state);
    sp.popup.setListener(*State, popupListener, state);
    sp.popup.grab(seat, serial);
    sp.surface.commit(); // the first commit carries no buffer
    if (state.opts.verbose) std.debug.print("wl-krb: menu open {d}x{d}\n", .{ sp.mt.w, sp.mt.h });
}

fn closePopup(state: *State) void {
    var p = state.popup orelse return;
    state.popup = null;
    p.pair.free();
    p.popup.destroy();
    p.xdg_surface.destroy();
    p.surface.destroy();
    if (state.pointer_surface == p.surface) state.pointer_surface = null;
}

fn redrawPopup(state: *State) void {
    const p = if (state.popup != null) &state.popup.? else return;
    if (!p.configured or !p.dirty) return;
    const f = if (state.font != null) &state.font.? else return;
    const shm = state.shm orelse return;
    p.pair.ensure(shm, p.mt.w, p.mt.h) catch |err| {
        std.log.err("cannot make the menu buffers: {t}", .{err});
        return;
    };
    const idx = p.pair.acquire() orelse return;
    f.setSize(state.opts.font_size);
    menu.render(draw.Surface.init(p.pair.pixelsOf(idx), p.mt.w, p.mt.h), &p.model, &p.mt, f, p.hover);
    p.surface.attach(p.pair.bufs[idx].buffer, 0, 0);
    p.surface.damageBuffer(0, 0, p.mt.w, p.mt.h);
    p.surface.commit();
    p.pair.bufs[idx].busy = true;
    p.dirty = false;
}

fn setHover(state: *State, h: ?usize) void {
    const p = if (state.popup != null) &state.popup.? else return;
    if (p.hover == h) return;
    p.hover = h;
    p.dirty = true;
}

/// Run the action of row `i` (closes the menu).
fn activate(state: *State, i: usize) void {
    const p = if (state.popup != null) &state.popup.? else return;
    const it = p.model.items[i];
    if (!it.selectable()) return;
    state.pending = it.action;
    state.want_close = true;
}

// ----------------------------------------------------------------------------
// SIGINT/SIGTERM: leave the loop cleanly (poll() returns EINTR, the loop
// re-checks the flag).
// ----------------------------------------------------------------------------

var should_exit = std.atomic.Value(bool).init(false);

fn onExitSignal(_: std.os.linux.SIG) callconv(.c) void {
    should_exit.store(true, .monotonic);
}

fn installExitSignalHandlers() void {
    const act: posix.Sigaction = .{
        .handler = .{ .handler = onExitSignal },
        .mask = posix.sigemptyset(),
        .flags = 0, // no SA_RESTART: poll() must see EINTR
    };
    posix.sigaction(.INT, &act, null);
    posix.sigaction(.TERM, &act, null);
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
            if (xdg_surface == state.xdg_surface) {
                state.configured = true;
            } else if (state.popup != null and state.popup.?.xdg_surface == xdg_surface) {
                state.popup.?.configured = true;
                state.popup.?.dirty = true;
            }
        },
    }
}

fn popupListener(_: *xdg.Popup, event: xdg.Popup.Event, state: *State) void {
    switch (event) {
        .configure => {}, // position and size are ours; the xdg_surface.configure follows
        .popup_done => state.want_close = true, // clicked outside, focus lost, ...
        .repositioned => {},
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
            if (caps.capabilities.keyboard and state.keyboard == null) {
                const kb = seat.getKeyboard() catch return;
                state.keyboard = kb;
                kb.setListener(*State, keyboardListener, state);
            }
        },
        else => {},
    }
}

fn pointerListener(_: *wl.Pointer, event: wl.Pointer.Event, state: *State) void {
    switch (event) {
        .enter => |e| {
            state.pointer_surface = e.surface;
            state.pointer_y = e.surface_y.toInt();
            if (state.cursor_device) |dev| dev.setShape(e.serial, .default);
            hoverFromPointer(state);
        },
        .leave => {
            state.pointer_surface = null;
            setHover(state, null);
        },
        .motion => |m| {
            state.pointer_y = m.surface_y.toInt();
            hoverFromPointer(state);
        },
        .button => |b| buttonEvent(state, b.serial, b.button, b.state == .pressed),
        else => {},
    }
}

fn hoverFromPointer(state: *State) void {
    const p = if (state.popup != null) &state.popup.? else return;
    if (state.pointer_surface == p.surface) {
        setHover(state, menu.itemAt(&p.model, &p.mt, state.pointer_y));
    }
}

fn buttonEvent(state: *State, serial: u32, button: u32, pressed: bool) void {
    const on = state.pointer_surface orelse return;

    // ---- on the menu: press picks a row, release on the same row runs it --------
    if (state.popup != null and on == state.popup.?.surface) {
        const p = &state.popup.?;
        if (button != btn_left and button != btn_right) return;
        const row = menu.itemAt(&p.model, &p.mt, state.pointer_y);
        if (pressed) {
            p.pressed = row;
        } else {
            const started = p.pressed;
            p.pressed = null;
            if (row != null and started != null and started.? == row.?) activate(state, row.?);
        }
        return;
    }

    // ---- on the tile ------------------------------------------------------------
    if (on != state.surface or !pressed) return;
    state.press_serial = serial;
    switch (button) {
        btn_left, btn_right => state.open_serial = serial,
        btn_middle => {
            // The quick way: renew right now, no menu.
            state.pending = .renew;
            if (!state.sum.can_renew) state.pending = .refresh;
        },
        else => {},
    }
}

fn keyboardListener(_: *wl.Keyboard, event: wl.Keyboard.Event, state: *State) void {
    switch (event) {
        .keymap => |k| _ = linux.close(k.fd), // we only use fixed evdev codes
        .key => |k| {
            if (k.state != .pressed) return;
            const p = if (state.popup != null) &state.popup.? else return;
            switch (k.key) {
                key_esc => state.want_close = true,
                key_down => setHover(state, menu.step(&p.model, p.hover, 1)),
                key_up => setHover(state, menu.step(&p.model, p.hover, -1)),
                key_enter, key_space, key_kpenter => if (p.hover) |h| activate(state, h),
                else => {},
            }
        },
        else => {},
    }
}
