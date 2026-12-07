// SPDX-License-Identifier: GPL-3.0
//
// The password window: a real terminal session in a small NeXT-style window.
// wl-krb runs kinit on a pseudo-terminal (pty.zig), feeds what kinit prints to a
// tiny terminal screen (term.zig) and types your keys to it. Nothing about
// kinit is hard-coded here: its prompt, its errors, a second factor, a
// password change all just work, because it is kinit that asks.
//
// Session = everything except Wayland (testable); the window is below.

const std = @import("std");
const wayland = @import("wayland");
const wl = wayland.client.wl;
const xdg = wayland.client.xdg;

const draw = @import("draw.zig");
const log = @import("log.zig");
const menufile = @import("menufile.zig");
const pty = @import("pty.zig");
const shmbuf = @import("shmbuf.zig");
const term = @import("term.zig");
const text = @import("text.zig");

const c = @cImport({
    @cInclude("xkbcommon/xkbcommon.h");
    @cInclude("poll.h");
    @cInclude("sys/mman.h");
    @cInclude("unistd.h");
    @cInclude("signal.h");
    @cInclude("time.h");
});

// ----------------------------------------------------------------------------
// Keys
// ----------------------------------------------------------------------------

/// What a key press means for the window.
pub const KeyAct = union(enum) {
    none,
    /// Esc: close the window.
    cancel,
    /// Return: Enter on the terminal; "try again" after a failure.
    enter,
    /// Bytes for the terminal.
    bytes: []const u8,
};

// keysyms (xkbcommon-keysyms.h)
const sym_return = 0xff0d;
const sym_kp_enter = 0xff8d;
const sym_escape = 0xff1b;
const sym_backspace = 0xff08;

/// One key press: `sym` and the text it types (UTF-8, "" for keys that type nothing).
/// Typed text goes to the terminal; so do Ctrl+C, Ctrl+D, Ctrl+U and Ctrl+W (what a
/// terminal user expects). Every other control character is dropped.
pub fn classify(sym: u32, typed: []const u8) KeyAct {
    switch (sym) {
        sym_escape => return .cancel,
        sym_return, sym_kp_enter => return .enter,
        sym_backspace => return .{ .bytes = "\x7f" },
        else => {},
    }
    if (typed.len == 0) return .none;
    const b = typed[0];
    if (b < 0x20 or b == 0x7f) {
        return switch (b) {
            0x03, 0x04, 0x15, 0x17 => .{ .bytes = typed[0..1] },
            else => .none,
        };
    }
    return .{ .bytes = typed };
}

/// How many `*` to show after a key, when the terminal does not echo (a password).
/// It follows what the terminal itself got: typed characters, Backspace, line kills.
pub fn starsAfter(n: usize, act: KeyAct) usize {
    switch (act) {
        .bytes => |b| {
            if (b.len == 1 and b[0] == 0x7f) return n -| 1;
            if (b.len == 1 and b[0] < 0x20) return 0; // Ctrl+C / D / U / W
            var chars: usize = 0;
            for (b) |x| {
                if ((x & 0xc0) != 0x80) chars += 1;
            }
            return n + chars;
        },
        .enter => return 0,
        else => return n,
    }
}

// ----------------------------------------------------------------------------
// Session: kinit on a terminal (no Wayland)
// ----------------------------------------------------------------------------

pub const Phase = enum {
    /// kinit runs; keys go to it.
    running,
    /// kinit ended with an error: Enter tries again, Esc closes.
    failed,
    /// kinit ended fine.
    done,
};

pub const retry_hint = "[Enter] try again   [Esc] close";

pub const Session = struct {
    scr: term.Screen = .{},
    pty: pty.Pty = .{},
    phase: Phase = .running,
    stars: usize = 0,
    cancelled: bool = false,
    dirty: bool = true,
    /// "kinit" (the password comes from the terminal; the principal is appended).
    kinit_cmd: []const u8,
    principal: []const u8,

    /// Start kinit on a new terminal (also: try again).
    pub fn start(s: *Session) pty.Error!void {
        var q: [512]u8 = undefined;
        var cmd: [1100:0]u8 = undefined;
        const line = if (s.principal.len > 0)
            std.fmt.bufPrintZ(&cmd, "{s} {s}", .{ s.kinit_cmd, menufile.shq(&q, s.principal) })
        else
            std.fmt.bufPrintZ(&cmd, "{s}", .{s.kinit_cmd});
        const cmdz = line catch return error.OpenFailed;
        log.info("running on a terminal: {s}", .{cmdz});

        if (s.scr.cx != 0) s.scr.feed("\r\n");
        var cl: [200]u8 = undefined;
        s.scr.hint(std.fmt.bufPrint(&cl, "$ kinit {s}", .{s.principal}) catch "$ kinit");
        s.scr.feed("\r\n");
        try s.pty.spawn(cmdz, term.cols, term.rows);
        s.phase = .running;
        s.stars = 0;
        s.dirty = true;
    }

    /// The terminal's file descriptor (-1 when kinit is not running).
    pub fn fd(s: *const Session) c_int {
        return s.pty.fd();
    }

    /// Read what kinit printed; notice when it ended.
    pub fn pump(s: *Session) void {
        if (s.phase != .running) return;
        s.drain();
        if (s.pty.reap()) |ex| {
            s.drain();
            s.pty.closeMaster();
            s.dirty = true;
            if (ex.code == 0) {
                log.info("kinit succeeded", .{});
                s.phase = .done;
            } else {
                log.warn("kinit failed (exit {d})", .{ex.code});
                s.phase = .failed;
                if (s.scr.cx != 0) s.scr.feed("\r\n");
                s.scr.hint(retry_hint);
            }
        }
    }

    fn drain(s: *Session) void {
        var buf: [512]u8 = undefined;
        var rounds: usize = 0;
        while (rounds < 64) : (rounds += 1) {
            switch (s.pty.read(&buf)) {
                .data => |n| {
                    s.scr.feed(buf[0..n]);
                    s.dirty = true;
                },
                else => break,
            }
        }
    }

    pub fn key(s: *Session, act: KeyAct) pty.Error!void {
        switch (act) {
            .none => {},
            .cancel => s.cancelled = true,
            .enter => switch (s.phase) {
                .running => {
                    s.pty.write("\r");
                    s.stars = 0;
                    s.dirty = true;
                },
                .failed => try s.start(),
                .done => {},
            },
            .bytes => |b| if (s.phase == .running) {
                s.pty.write(b);
                s.stars = starsAfter(s.stars, act);
                s.dirty = true;
            },
        }
    }

    /// Stop kinit if it still runs.
    pub fn deinit(s: *Session) void {
        s.pty.stop();
        s.stars = 0;
    }

    pub fn view(s: *const Session) View {
        const quiet = s.phase == .running and s.pty.echoOff();
        return .{ .scr = &s.scr, .cursor = s.phase == .running, .stars = if (quiet) s.stars else 0 };
    }
};

// ----------------------------------------------------------------------------
// Look: a dark screen in a grey NeXT bezel
// ----------------------------------------------------------------------------

const bezel = 7; // grey frame around the screen
const pad = 6; // dark space around the text

pub const Layout = struct {
    w: i32,
    h: i32,
    /// One character cell.
    cw: i32,
    rh: i32,
    ascent: i32,
};

/// The window size follows the monospace font (term.cols x term.rows cells).
pub fn layout(f: *text.Font) Layout {
    f.mono = true;
    f.setSize(13);
    const cw = @max(f.width("M"), 1);
    const rh = f.ascent() + f.descent() + 2;
    return .{
        .cw = cw,
        .rh = rh,
        .ascent = f.ascent(),
        .w = 2 * (bezel + pad) + term.cols * cw,
        .h = 2 * (bezel + pad) + term.rows * rh,
    };
}

const col_bezel: u32 = 0xffaeaeae;
const col_light: u32 = 0xffffffff;
const col_dark: u32 = 0xff555555;
const col_screen: u32 = 0xff141414;
const col_text: u32 = 0xffdcdcdc;
const col_dim: u32 = 0xff8a8a8a;
const col_cursor: u32 = 0xffdcdcdc;

/// What to draw.
pub const View = struct {
    scr: *const term.Screen,
    cursor: bool,
    /// `*` characters after the cursor (the password, which the terminal does not echo).
    stars: usize = 0,
};

pub fn render(s: draw.Surface, f: *text.Font, v: View) void {
    const lay = layout(f);
    draw.fillRect(s, 0, 0, s.w, s.h, col_bezel);
    draw.bevelThick(s, 0, 0, s.w, s.h, 2, col_light, col_dark);

    // The screen: dark, set into the bezel.
    const sx = bezel;
    const sy = bezel;
    const sw = s.w - 2 * bezel;
    const sh = s.h - 2 * bezel;
    draw.fillRect(s, sx, sy, sw, sh, col_screen);
    draw.bevelThick(s, sx - 2, sy - 2, sw + 4, sh + 4, 2, col_dark, col_light);

    const x0 = sx + pad;
    const y0 = sy + pad;
    // Every cell on its own spot: a character the font lacks cannot shift the line.
    for (0..term.rows) |y| {
        const base = y0 + @as(i32, @intCast(y)) * lay.rh + lay.ascent + 1;
        for (v.scr.row(y), 0..) |cell, x| {
            if (cell.cp == ' ') continue;
            var u: [4]u8 = undefined;
            const n = std.unicode.utf8Encode(cell.cp, &u) catch continue;
            _ = f.draw(s, x0 + @as(i32, @intCast(x)) * lay.cw, base, u[0..n], if (cell.dim) col_dim else col_text);
        }
    }

    // The password: one * per typed character, from the cursor on.
    var cx = @min(v.scr.cx, term.cols - 1);
    const cy: i32 = @intCast(v.scr.cy);
    const shown = @min(v.stars, term.cols - 1 - cx);
    for (0..shown) |i| {
        const x = x0 + @as(i32, @intCast(cx + i)) * lay.cw;
        _ = f.draw(s, x, y0 + cy * lay.rh + lay.ascent + 1, "*", col_text);
    }
    cx += shown;
    if (v.cursor) {
        draw.fillRect(s, x0 + @as(i32, @intCast(cx)) * lay.cw, y0 + cy * lay.rh + 1, lay.cw, lay.rh - 1, col_cursor);
    }
}

// ----------------------------------------------------------------------------
// xkbcommon: what a key types
// ----------------------------------------------------------------------------

/// The text typed by evdev key `key` in `state` (UTF-8, may be empty).
pub fn keyText(state: *c.struct_xkb_state, key: u32, buf: []u8) []const u8 {
    const n = c.xkb_state_key_get_utf8(state, key + 8, buf.ptr, buf.len);
    if (n <= 0) return "";
    return buf[0..@min(@as(usize, @intCast(n)), buf.len - 1)];
}

// ----------------------------------------------------------------------------
// The window
// ----------------------------------------------------------------------------

pub const Result = enum { ok, cancelled };

/// Any of these: the window could not be used (the caller falls back to --prompt-cmd).
pub const Error = error{ NoDisplay, NoGlobals, Failed, NoPty };

const State = struct {
    sess: Session,
    font: *text.Font,
    lay: Layout = undefined,

    shm: ?*wl.Shm = null,
    compositor: ?*wl.Compositor = null,
    wm_base: ?*xdg.WmBase = null,
    seat: ?*wl.Seat = null,
    keyboard: ?*wl.Keyboard = null,
    surface: *wl.Surface = undefined,
    pair: shmbuf.Pair = .{},

    xkb_ctx: ?*c.struct_xkb_context = null,
    xkb_keymap: ?*c.struct_xkb_keymap = null,
    xkb_state: ?*c.struct_xkb_state = null,

    got_focus: bool = false,
    configured: bool = false,
    done: bool = false,
    result: Result = .cancelled,
    /// kinit could not be started again: give up on the window.
    fatal: bool = false,

    /// Key repeat (the compositor tells us the rate; we do the repeating).
    rate: i32 = 25,
    delay: i32 = 600,
    rep_key: ?u32 = null,
    rep_next: i64 = 0,
};

fn nowMs() i64 {
    var ts: c.struct_timespec = undefined;
    _ = c.clock_gettime(c.CLOCK_MONOTONIC, &ts);
    return @as(i64, ts.tv_sec) * 1000 + @divTrunc(@as(i64, ts.tv_nsec), 1_000_000);
}

/// Run `kinit_cmd [principal]` on a terminal in a window, until it worked, was
/// cancelled (Esc) or the window was closed. `principal` "" = kinit's default.
/// An error means: no window could be had; nothing was asked.
pub fn run(font: *text.Font, kinit_cmd: []const u8, principal: []const u8) Error!Result {
    var st: State = .{ .sess = .{ .kinit_cmd = kinit_cmd, .principal = principal }, .font = font };
    defer st.sess.deinit();
    // A command that ends at once must not kill us with SIGPIPE when we type to it.
    _ = c.signal(c.SIGPIPE, c.SIG_IGN);
    st.lay = layout(font);

    const display = wl.Display.connect(null) catch {
        log.err("password window: cannot connect to the compositor (is $WAYLAND_DISPLAY set?)", .{});
        return error.NoDisplay;
    };
    defer display.disconnect();
    const registry = display.getRegistry() catch return error.Failed;
    registry.setListener(*State, registryListener, &st);
    if (display.roundtrip() != .SUCCESS) return error.Failed;
    const shm = st.shm orelse return error.NoGlobals;
    const compositor = st.compositor orelse return error.NoGlobals;
    const wm_base = st.wm_base orelse return error.NoGlobals;
    wm_base.setListener(*State, wmBaseListener, &st);
    const seat = st.seat orelse {
        log.err("password window: the compositor has no wl_seat: no keyboard", .{});
        return error.NoGlobals;
    };
    seat.setListener(*State, seatListener, &st);
    st.xkb_ctx = c.xkb_context_new(c.XKB_CONTEXT_NO_FLAGS);
    defer {
        if (st.xkb_state) |s| c.xkb_state_unref(s);
        if (st.xkb_keymap) |k| c.xkb_keymap_unref(k);
        if (st.xkb_ctx) |x| c.xkb_context_unref(x);
    }

    // kinit first: if there is no terminal for it, no window ever shows up.
    st.sess.start() catch |err| {
        log.err("password window: cannot start kinit on a terminal: {t}", .{err});
        return error.NoPty;
    };

    const surface = compositor.createSurface() catch return error.Failed;
    defer surface.destroy();
    st.surface = surface;
    const xdg_surface = wm_base.getXdgSurface(surface) catch return error.Failed;
    defer xdg_surface.destroy();
    xdg_surface.setListener(*State, xdgSurfaceListener, &st);
    const toplevel = xdg_surface.getToplevel() catch return error.Failed;
    defer toplevel.destroy();
    toplevel.setListener(*State, toplevelListener, &st);
    var title: [160:0]u8 = undefined;
    toplevel.setTitle(std.fmt.bufPrintZ(&title, "kinit {s}", .{principal}) catch "kinit");
    toplevel.setAppId("wl-krb-password");
    toplevel.setMinSize(st.lay.w, st.lay.h);
    toplevel.setMaxSize(st.lay.w, st.lay.h);
    surface.commit();
    defer st.pair.free();

    log.info("password window opened (principal '{s}')", .{principal});
    const t0 = nowMs();
    var warned = false;
    while (!st.done) {
        if (st.configured and st.sess.dirty) drawWindow(&st, shm);

        while (!display.prepareRead()) {
            if (display.dispatchPending() != .SUCCESS) return error.Failed;
        }
        if (display.flush() == .AGAIN) {}
        var pfds = [2]c.struct_pollfd{
            .{ .fd = display.getFd(), .events = c.POLLIN, .revents = 0 },
            .{ .fd = -1, .events = c.POLLIN, .revents = 0 },
        };
        var nfds: c.nfds_t = 1;
        if (st.sess.phase == .running and st.sess.fd() >= 0) {
            pfds[1].fd = st.sess.fd();
            nfds = 2;
        }
        const rc = c.poll(&pfds, nfds, waitMs(&st));
        if (rc > 0 and pfds[0].revents & c.POLLIN != 0) {
            if (display.readEvents() != .SUCCESS) return error.Failed;
        } else {
            display.cancelRead();
            if (rc > 0 and pfds[0].revents & (c.POLLERR | c.POLLHUP) != 0) return error.Failed;
        }
        if (display.dispatchPending() != .SUCCESS) return error.Failed;

        st.sess.pump();
        repeatKey(&st);
        if (st.fatal) return error.NoPty;
        if (st.sess.cancelled) {
            st.result = .cancelled;
            st.done = true;
        } else if (st.sess.phase == .done) {
            st.result = .ok;
            st.done = true;
        }
        if (!st.got_focus and !warned and nowMs() - t0 >= 3000) {
            warned = true;
            log.warn("password window: no keyboard focus after 3 s: click into the window", .{});
        }
    }
    log.info("password window closed: {t}", .{st.result});
    return st.result;
}

/// How long poll may sleep: until the next key repeat, at most 100 ms.
fn waitMs(st: *const State) c_int {
    if (st.rep_key == null) return 100;
    return @intCast(std.math.clamp(st.rep_next - nowMs(), 0, 100));
}

fn drawWindow(st: *State, shm: *wl.Shm) void {
    st.pair.ensure(shm, st.lay.w, st.lay.h) catch |err| {
        log.err("password window: cannot make buffers: {t}", .{err});
        st.fatal = true;
        return;
    };
    const idx = st.pair.acquire() orelse return;
    render(draw.Surface.init(st.pair.pixelsOf(idx), st.lay.w, st.lay.h), st.font, st.sess.view());
    st.surface.attach(st.pair.bufs[idx].buffer, 0, 0);
    st.surface.damageBuffer(0, 0, st.lay.w, st.lay.h);
    st.surface.commit();
    st.pair.bufs[idx].busy = true;
    st.sess.dirty = false;
}

/// What evdev key `key` does now (null: no keymap yet).
fn keyAct(st: *State, key: u32, buf: *[16]u8) ?KeyAct {
    const s = st.xkb_state orelse return null;
    return classify(c.xkb_state_key_get_one_sym(s, key + 8), keyText(s, key, buf));
}

fn applyKey(st: *State, act: KeyAct) void {
    st.sess.key(act) catch |err| {
        log.err("password window: cannot start kinit again: {t}", .{err});
        st.fatal = true;
    };
}

/// A held key types again, at the compositor's rate.
fn repeatKey(st: *State) void {
    const key = st.rep_key orelse return;
    const now = nowMs();
    if (now < st.rep_next) return;
    var buf: [16]u8 = undefined;
    if (keyAct(st, key, &buf)) |act| applyKey(st, act);
    const every: i64 = @divTrunc(1000, @max(st.rate, 1));
    st.rep_next = @max(st.rep_next + every, now + 1);
}

// ----------------------------------------------------------------------------
// Wayland listeners
// ----------------------------------------------------------------------------

fn registryListener(registry: *wl.Registry, event: wl.Registry.Event, st: *State) void {
    switch (event) {
        .global => |g| {
            const name = std.mem.span(g.interface);
            const eql = std.mem.eql;
            if (eql(u8, name, std.mem.span(wl.Compositor.interface.name))) {
                st.compositor = registry.bind(g.name, wl.Compositor, @min(g.version, 4)) catch null;
            } else if (eql(u8, name, std.mem.span(wl.Shm.interface.name))) {
                st.shm = registry.bind(g.name, wl.Shm, 1) catch null;
            } else if (eql(u8, name, std.mem.span(xdg.WmBase.interface.name))) {
                st.wm_base = registry.bind(g.name, xdg.WmBase, @min(g.version, 3)) catch null;
            } else if (eql(u8, name, std.mem.span(wl.Seat.interface.name))) {
                if (st.seat == null) st.seat = registry.bind(g.name, wl.Seat, @min(g.version, 5)) catch null;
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

fn xdgSurfaceListener(xdg_surface: *xdg.Surface, event: xdg.Surface.Event, st: *State) void {
    switch (event) {
        .configure => |cfg| {
            xdg_surface.ackConfigure(cfg.serial);
            st.configured = true;
            st.sess.dirty = true;
        },
    }
}

fn toplevelListener(_: *xdg.Toplevel, event: xdg.Toplevel.Event, st: *State) void {
    switch (event) {
        .configure => {},
        .close => {
            st.result = .cancelled;
            st.done = true;
        },
    }
}

fn seatListener(seat: *wl.Seat, event: wl.Seat.Event, st: *State) void {
    switch (event) {
        .capabilities => |caps| {
            if (caps.capabilities.keyboard and st.keyboard == null) {
                const kb = seat.getKeyboard() catch return;
                st.keyboard = kb;
                kb.setListener(*State, keyboardListener, st);
            }
        },
        else => {},
    }
}

fn keyboardListener(_: *wl.Keyboard, event: wl.Keyboard.Event, st: *State) void {
    switch (event) {
        .keymap => |k| {
            defer _ = c.close(k.fd);
            if (st.xkb_ctx == null or k.size == 0) return;
            const map = std.posix.mmap(null, k.size, .{ .READ = true }, .{ .TYPE = .PRIVATE }, k.fd, 0) catch {
                log.err("password window: cannot read the keymap", .{});
                return;
            };
            defer std.posix.munmap(map);
            const keymap = c.xkb_keymap_new_from_string(st.xkb_ctx, map.ptr, c.XKB_KEYMAP_FORMAT_TEXT_V1, c.XKB_KEYMAP_COMPILE_NO_FLAGS) orelse {
                log.err("password window: cannot compile the keymap", .{});
                return;
            };
            if (st.xkb_state) |s| c.xkb_state_unref(s);
            if (st.xkb_keymap) |o| c.xkb_keymap_unref(o);
            st.xkb_keymap = keymap;
            st.xkb_state = c.xkb_state_new(keymap);
        },
        .enter => {
            st.got_focus = true;
            log.debug("password window: has the keyboard focus", .{});
        },
        .leave => {
            st.got_focus = false;
            st.rep_key = null;
        },
        .modifiers => |m| if (st.xkb_state) |s| {
            _ = c.xkb_state_update_mask(s, m.mods_depressed, m.mods_latched, m.mods_locked, 0, 0, m.group);
        },
        .repeat_info => |r| {
            st.rate = r.rate;
            st.delay = r.delay;
        },
        .key => |k| {
            if (k.state != .pressed) {
                if (st.rep_key == k.key) st.rep_key = null;
                return;
            }
            var buf: [16]u8 = undefined;
            const act = keyAct(st, k.key, &buf) orelse return;
            applyKey(st, act);
            st.rep_key = null;
            // Only typing repeats (not Enter, not Esc).
            if (act == .bytes and st.rate > 0) {
                if (st.xkb_keymap) |km| if (c.xkb_keymap_key_repeats(km, k.key + 8) != 0) {
                    st.rep_key = k.key;
                    st.rep_next = nowMs() + st.delay;
                };
            }
        },
    }
}

// ----------------------------------------------------------------------------
// Tests
// ----------------------------------------------------------------------------

test "classify: typing, Backspace, Return, Escape, control characters" {
    try std.testing.expectEqualStrings("p", classify('p', "p").bytes);
    try std.testing.expectEqualStrings("ä", classify(0xe4, "ä").bytes);
    try std.testing.expectEqualStrings("\x7f", classify(sym_backspace, "\x08").bytes);
    try std.testing.expect(classify(sym_return, "\r") == .enter);
    try std.testing.expect(classify(sym_kp_enter, "\r") == .enter);
    try std.testing.expect(classify(sym_escape, "\x1b") == .cancel);
    try std.testing.expect(classify(0xffe1, "") == .none); // Shift
    try std.testing.expect(classify(0xff51, "\x1b") == .none); // a control char that is not wanted
    try std.testing.expect(classify(0xff09, "\t") == .none); // Tab
    // Ctrl+C, Ctrl+D, Ctrl+U, Ctrl+W go to the terminal, like in a real one.
    try std.testing.expectEqualStrings("\x03", classify('c', "\x03").bytes);
    try std.testing.expectEqualStrings("\x04", classify('d', "\x04").bytes);
    try std.testing.expectEqualStrings("\x15", classify('u', "\x15").bytes);
    try std.testing.expectEqualStrings("\x17", classify('w', "\x17").bytes);
}

test "starsAfter follows typing, Backspace and line kills" {
    var n: usize = 0;
    n = starsAfter(n, .{ .bytes = "a" });
    n = starsAfter(n, .{ .bytes = "ä" });
    n = starsAfter(n, .{ .bytes = "€" });
    try std.testing.expectEqual(@as(usize, 3), n);
    n = starsAfter(n, .{ .bytes = "\x7f" });
    try std.testing.expectEqual(@as(usize, 2), n);
    n = starsAfter(0, .{ .bytes = "\x7f" });
    try std.testing.expectEqual(@as(usize, 0), n); // nothing to delete
    try std.testing.expectEqual(@as(usize, 0), starsAfter(5, .{ .bytes = "\x15" }));
    try std.testing.expectEqual(@as(usize, 0), starsAfter(5, .enter));
    try std.testing.expectEqual(@as(usize, 5), starsAfter(5, .none));
}

fn screenHas(s: *const Session, needle: []const u8) bool {
    var b: [term.cols * 4]u8 = undefined;
    for (0..term.rows) |y| {
        if (std.mem.indexOf(u8, s.scr.rowText(y, &b), needle) != null) return true;
    }
    return false;
}

fn waitUntil(s: *Session, comptime what: enum { text, phase }, arg: anytype) bool {
    var i: usize = 0;
    while (i < 600) : (i += 1) {
        s.pump();
        const hit = switch (what) {
            .text => screenHas(s, arg),
            .phase => s.phase == arg,
        };
        if (hit) return true;
        const ts: c.struct_timespec = .{ .tv_sec = 0, .tv_nsec = 5_000_000 };
        _ = c.nanosleep(&ts, null);
    }
    return false;
}

/// The terminal has gone quiet (echo off): a password prompt is up and typing is safe.
fn waitEchoOff(s: *Session) bool {
    var i: usize = 0;
    while (i < 600) : (i += 1) {
        s.pump();
        if (s.pty.echoOff()) return true;
        const ts: c.struct_timespec = .{ .tv_sec = 0, .tv_nsec = 5_000_000 };
        _ = c.nanosleep(&ts, null);
    }
    return false;
}

/// A kinit that acts like the real one: asks without echo, then prints its error.
const fake_kinit =
    "sh -c 'stty -echo; printf \"Password for %s: \" \"$1\"; read pw; echo; stty echo; " ++
    "[ \"$pw\" = good ] && exit 0; echo \"kinit: Preauthentication failed\" >&2; exit 1' kinit";

test "a whole login: wrong password, error on screen, try again, right password" {
    var s: Session = .{ .kinit_cmd = fake_kinit, .principal = "alice@X" };
    s.start() catch return error.SkipZigTest;
    defer s.deinit();

    try std.testing.expect(waitUntil(&s, .text, "Password for alice@X:"));
    for ("bad") |ch| try s.key(.{ .bytes = &[1]u8{ch} });
    try std.testing.expectEqual(@as(usize, 3), s.view().stars); // the terminal does not echo: we show *
    try s.key(.enter);
    try std.testing.expect(waitUntil(&s, .phase, Phase.failed));
    try std.testing.expect(screenHas(&s, "Preauthentication failed"));
    try std.testing.expect(screenHas(&s, retry_hint));
    try std.testing.expect(!screenHas(&s, "bad")); // never shown
    try std.testing.expectEqual(@as(usize, 0), s.view().stars);

    // Typing does nothing now; Enter starts kinit again on the same screen.
    try s.key(.{ .bytes = "x" });
    try std.testing.expectEqual(@as(usize, 0), s.stars);
    try s.key(.enter);
    try std.testing.expectEqual(Phase.running, s.phase);
    try std.testing.expect(waitEchoOff(&s)); // the old prompt is still on screen: wait for the new terminal
    try std.testing.expect(waitUntil(&s, .text, "Password for alice@X:"));
    for ("good") |ch| try s.key(.{ .bytes = &[1]u8{ch} });
    try s.key(.enter);
    try std.testing.expect(waitUntil(&s, .phase, Phase.done));
    try std.testing.expect(!s.cancelled);
}

test "Backspace edits what kinit receives" {
    var s: Session = .{ .kinit_cmd = fake_kinit, .principal = "alice@X" };
    s.start() catch return error.SkipZigTest;
    defer s.deinit();
    try std.testing.expect(waitUntil(&s, .text, "Password for alice@X:"));
    for ("goox") |ch| try s.key(.{ .bytes = &[1]u8{ch} });
    try s.key(.{ .bytes = "\x7f" });
    try s.key(.{ .bytes = "\x7f" });
    try s.key(.{ .bytes = "o" });
    try s.key(.{ .bytes = "d" });
    try std.testing.expectEqual(@as(usize, 4), s.stars);
    try s.key(.enter);
    try std.testing.expect(waitUntil(&s, .phase, Phase.done));
}

test "a command that does not exist shows the shell's message and offers a retry" {
    var s: Session = .{ .kinit_cmd = "no-such-kinit-wl-krb", .principal = "alice@X" };
    s.start() catch return error.SkipZigTest;
    defer s.deinit();
    try std.testing.expect(waitUntil(&s, .phase, Phase.failed));
    try std.testing.expect(screenHas(&s, "not found"));
    try std.testing.expect(screenHas(&s, retry_hint));
}

test "Ctrl+C reaches kinit (it ends), Esc only marks the window cancelled" {
    var s: Session = .{ .kinit_cmd = "echo ready; sleep 30", .principal = "" };
    s.start() catch return error.SkipZigTest;
    defer s.deinit();
    try std.testing.expect(waitUntil(&s, .text, "ready")); // it has its terminal now
    try s.key(.{ .bytes = "\x03" });
    try std.testing.expect(waitUntil(&s, .phase, Phase.failed));
    try s.key(.cancel);
    try std.testing.expect(s.cancelled);
}

test "an interactive program with echo gets its echo back on screen, no stars" {
    var s: Session = .{ .kinit_cmd = "sh -c 'printf \"Token: \"; read t; echo \"ok $t\"' kinit", .principal = "" };
    s.start() catch return error.SkipZigTest;
    defer s.deinit();
    try std.testing.expect(waitUntil(&s, .text, "Token:"));
    try s.key(.{ .bytes = "7" });
    try s.key(.{ .bytes = "1" });
    try std.testing.expectEqual(@as(usize, 0), s.view().stars); // echo is on: the terminal shows it
    try std.testing.expect(waitUntil(&s, .text, "Token: 71"));
    try s.key(.enter);
    try std.testing.expect(waitUntil(&s, .text, "ok 71"));
}

test "layout and render: opaque, dark screen in a bezel, stars and cursor stay inside" {
    var font = try text.Font.open();
    defer font.close();
    const lay = layout(&font);
    try std.testing.expect(lay.w > 400 and lay.w < 700 and lay.h > 80 and lay.h < 200);
    const px = try std.testing.allocator.alloc(u32, @intCast(lay.w * lay.h));
    defer std.testing.allocator.free(px);
    const s = draw.Surface.init(px, lay.w, lay.h);

    var scr: term.Screen = .{};
    scr.hint("$ kinit a-very-long-principal-name-that-will-not-fit-into-the-window@EXAMPLE.ORG\r\n");
    scr.feed("Password for a-very-long-principal-name@EXAMPLE.ORG: ");
    render(s, &font, .{ .scr = &scr, .cursor = true, .stars = 500 });
    for (px) |p| try std.testing.expectEqual(@as(u32, 0xff), p >> 24);
    // The bezel is grey, the screen dark.
    try std.testing.expectEqual(col_bezel, s.get(bezel - 4, @divFloor(lay.h, 2)));
    try std.testing.expectEqual(col_screen, s.get(lay.w - bezel - 2, lay.h - bezel - 2));
}

test "render: a character the font lacks does not move the rest of the line" {
    var font = try text.Font.open();
    defer font.close();
    const lay = layout(&font);
    const a = try std.testing.allocator.alloc(u32, @intCast(lay.w * lay.h));
    defer std.testing.allocator.free(a);
    const b = try std.testing.allocator.alloc(u32, @intCast(lay.w * lay.h));
    defer std.testing.allocator.free(b);
    var s1: term.Screen = .{};
    var s2: term.Screen = .{};
    s1.feed("ab\u{4e2d}cd"); // a CJK character: not in the font
    s2.feed("ab?cd");
    render(draw.Surface.init(a, lay.w, lay.h), &font, .{ .scr = &s1, .cursor = false });
    render(draw.Surface.init(b, lay.w, lay.h), &font, .{ .scr = &s2, .cursor = false });
    // "d" is in the same place in both: compare the column of cell 4.
    const x0 = bezel + pad + 4 * lay.cw;
    var same = true;
    var y: i32 = bezel + pad;
    while (y < bezel + pad + lay.rh) : (y += 1) {
        var x: i32 = x0;
        while (x < x0 + lay.cw) : (x += 1) {
            if (a[@intCast(y * lay.w + x)] != b[@intCast(y * lay.w + x)]) same = false;
        }
    }
    try std.testing.expect(same);
}

test "xkbcommon: the layout decides what a key types" {
    const ctx = c.xkb_context_new(c.XKB_CONTEXT_NO_FLAGS) orelse return error.SkipZigTest;
    defer c.xkb_context_unref(ctx);
    var names: c.struct_xkb_rule_names = .{ .rules = null, .model = null, .layout = "de", .variant = null, .options = null };
    const km = c.xkb_keymap_new_from_names(ctx, &names, c.XKB_KEYMAP_COMPILE_NO_FLAGS) orelse return error.SkipZigTest;
    defer c.xkb_keymap_unref(km);
    const state = c.xkb_state_new(km) orelse return error.SkipZigTest;
    defer c.xkb_state_unref(state);
    var buf: [16]u8 = undefined;
    // evdev KEY_Y = 21: "z" on a German keyboard; KEY_A = 30.
    try std.testing.expectEqualStrings("z", keyText(state, 21, &buf));
    try std.testing.expectEqualStrings("a", keyText(state, 30, &buf));
    // Shift (evdev 42) held: "A"
    _ = c.xkb_state_update_key(state, 42 + 8, c.XKB_KEY_DOWN);
    try std.testing.expectEqualStrings("A", keyText(state, 30, &buf));
}
