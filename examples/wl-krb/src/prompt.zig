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

/// A place on the terminal screen.
pub const Pos = struct { x: usize, y: usize };

pub const Session = struct {
    scr: term.Screen = .{},
    pty: pty.Pty = .{},
    phase: Phase = .running,
    stars: usize = 0,
    /// Where the cursor was at the first key of this line: what is left of it is
    /// the prompt, what is right of it was typed (only matters while echo is on).
    input: ?Pos = null,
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

        // One field, not a log: every try starts on an empty screen.
        s.scr = .{};
        s.input = null;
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
                    s.input = null;
                    s.dirty = true;
                },
                .failed => try s.start(),
                .done => {},
            },
            .bytes => |b| if (s.phase == .running) {
                if (s.input == null) s.input = .{ .x = s.scr.cx, .y = s.scr.cy };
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
        return compose(&s.scr, s.phase, quiet, if (quiet) s.stars else 0, s.input, s.principal);
    }
};

// ----------------------------------------------------------------------------
// Look: one label, one field, a NeXT frame
// ----------------------------------------------------------------------------

const width = 360;
const pad = 14;
const font_px = 13;
const gap = 6;

pub const Layout = struct {
    w: i32,
    h: i32,
    /// Height of a line of text.
    rh: i32,
    ascent: i32,
    field: struct { x: i32, y: i32, w: i32, h: i32 },
};

pub fn layout(f: *text.Font) Layout {
    f.mono = false;
    f.setSize(font_px);
    const rh = f.ascent() + f.descent() + 3;
    const fy = pad + 2 * rh + gap;
    const fh = rh + 8;
    return .{
        .w = width,
        .h = fy + fh + pad,
        .rh = rh,
        .ascent = f.ascent(),
        .field = .{ .x = pad, .y = fy, .w = width - 2 * pad, .h = fh },
    };
}

const col_back: u32 = 0xffaeaeae;
const col_light: u32 = 0xffffffff;
const col_dark: u32 = 0xff555555;
const col_black: u32 = 0xff000000;
const col_field: u32 = 0xffffffff;
const col_error: u32 = 0xff8c1010;

pub const Line = struct {
    buf: [term.rows * term.cols * 4]u8 = undefined,
    len: usize = 0,

    pub fn slice(l: *const Line) []const u8 {
        return l.buf[0..l.len];
    }

    fn set(l: *Line, s: []const u8) void {
        l.len = @min(s.len, l.buf.len);
        @memmove(l.buf[0..l.len], s[0..l.len]); // may be a piece of itself
    }
};

/// What to draw.
pub const View = struct {
    /// What kinit said before the prompt (e.g. "Password expired..."), usually empty.
    note: Line = .{},
    /// The prompt, or the error after a failure.
    label: Line = .{},
    /// Typed text that the terminal echoes.
    input: Line = .{},
    /// `*` characters (the password, which the terminal does not echo).
    stars: usize = 0,
    cursor: bool = false,
    failed: bool = false,
};

fn rowUsed(scr: *const term.Screen, y: usize) usize {
    var n: usize = term.cols;
    while (n > 0 and scr.row(y)[n - 1].cp == ' ') n -= 1;
    return n;
}

/// First row of the (possibly wrapped) line that ends in row `y`.
fn lineStart(scr: *const term.Screen, y: usize) usize {
    var s = y;
    while (s > 0 and rowUsed(scr, s - 1) == term.cols) s -= 1;
    return s;
}

/// The cells from `from` up to (not including) `to`, without trailing blanks.
fn cellsText(scr: *const term.Screen, from: Pos, to: Pos, out: *Line) void {
    out.len = 0;
    var y = from.y;
    while (y <= to.y) : (y += 1) {
        const first = if (y == from.y) from.x else 0;
        const end = if (y == to.y) to.x else term.cols;
        var x = first;
        while (x < end) : (x += 1) {
            if (out.len + 4 > out.buf.len) break;
            out.len += std.unicode.utf8Encode(scr.row(y)[x].cp, out.buf[out.len..]) catch 0;
        }
    }
    while (out.len > 0 and out.buf[out.len - 1] == ' ') out.len -= 1;
}

/// The last row at or above `y` that has text.
fn lastText(scr: *const term.Screen, y: usize) ?usize {
    var i = y + 1;
    while (i > 0) {
        i -= 1;
        if (rowUsed(scr, i) > 0) return i;
    }
    return null;
}

/// Turn the terminal screen into label, field and (rarely) a note.
pub fn compose(scr: *const term.Screen, phase: Phase, quiet: bool, stars: usize, input: ?Pos, principal: []const u8) View {
    var v: View = .{ .stars = stars, .cursor = phase == .running, .failed = phase == .failed };
    const bottom: usize = if (phase == .failed) term.rows - 1 else scr.cy;
    const last = lastText(scr, bottom);

    if (last) |y| {
        const start = lineStart(scr, y);
        const end: Pos = .{ .x = rowUsed(scr, y), .y = y };
        const split = if (phase == .running and !quiet) input else null;
        if (split != null and split.?.y == scr.cy and y == scr.cy) {
            const at = split.?;
            cellsText(scr, .{ .x = 0, .y = lineStart(scr, at.y) }, at, &v.label);
            cellsText(scr, at, .{ .x = scr.cx, .y = scr.cy }, &v.input);
        } else {
            cellsText(scr, .{ .x = 0, .y = start }, end, &v.label);
        }
        if (phase == .running and start > 0) {
            if (lastText(scr, start - 1)) |p| {
                cellsText(scr, .{ .x = 0, .y = lineStart(scr, p) }, .{ .x = rowUsed(scr, p), .y = p }, &v.note);
                // An older prompt is not worth repeating.
                if (std.mem.endsWith(u8, v.note.slice(), ":")) v.note.len = 0;
            }
        }
    }

    if (phase == .failed) {
        // One short line: without "kinit: " and the tail every message has.
        var s: []const u8 = v.label.slice();
        if (std.mem.startsWith(u8, s, "kinit: ")) s = s["kinit: ".len..];
        const tail = " while getting initial credentials";
        if (std.mem.endsWith(u8, s, tail)) s = s[0 .. s.len - tail.len];
        // Nothing but the prompt: kinit said nothing.
        if (s.len == 0 or std.mem.endsWith(u8, s, ":")) s = "kinit failed";
        v.label.set(s);
    } else if (v.label.len == 0) {
        var b: [200]u8 = undefined;
        v.label.set(std.fmt.bufPrint(&b, "kinit {s}", .{principal}) catch "kinit");
    }
    return v;
}

/// Draw `s` in one line of at most `room` pixels, cut with "…".
fn drawLine(sf: draw.Surface, f: *text.Font, x: i32, base: i32, room: i32, s: []const u8, color: u32) void {
    if (f.width(s) <= room) {
        _ = f.draw(sf, x, base, s, color);
        return;
    }
    const dots = "…";
    var n = s.len;
    while (n > 0) {
        n -= 1;
        while (n > 0 and (s[n] & 0xc0) == 0x80) n -= 1;
        if (f.width(s[0..n]) + f.width(dots) <= room) break;
    }
    const w = f.draw(sf, x, base, s[0..n], color);
    _ = f.draw(sf, x + w, base, dots, color);
}

pub fn render(s: draw.Surface, f: *text.Font, v: View) void {
    const lay = layout(f);
    draw.fillRect(s, 0, 0, s.w, s.h, col_back);
    draw.bevelThick(s, 1, 1, s.w - 2, s.h - 2, 2, col_light, col_dark);
    // The black outline of a NeXT panel.
    draw.fillRect(s, 0, 0, s.w, 1, col_black);
    draw.fillRect(s, 0, s.h - 1, s.w, 1, col_black);
    draw.fillRect(s, 0, 0, 1, s.h, col_black);
    draw.fillRect(s, s.w - 1, 0, 1, s.h, col_black);

    const room = lay.w - 2 * pad;
    drawLine(s, f, pad, pad + lay.ascent, room, v.note.slice(), col_dark);
    drawLine(s, f, pad, pad + lay.rh + lay.ascent, room, v.label.slice(), if (v.failed) col_error else col_black);

    const b = lay.field;
    draw.fillRect(s, b.x, b.y, b.w, b.h, col_field);
    draw.bevelThick(s, b.x, b.y, b.w, b.h, 2, col_dark, col_light);

    const x0 = b.x + 6;
    const inner = b.w - 14; // margins and the cursor
    const base = b.y + 4 + lay.ascent + 1;
    var pen = x0;
    if (v.stars > 0) {
        const star = @max(f.width("*"), 1);
        const shown = @min(v.stars, @as(usize, @intCast(@divFloor(inner, star))));
        for (0..shown) |_| pen += f.draw(s, pen, base, "*", col_black);
    } else {
        // Keep the end of long input in view.
        var t = v.input.slice();
        while (t.len > 0 and f.width(t) > inner) {
            var n: usize = 1;
            while (n < t.len and (t[n] & 0xc0) == 0x80) n += 1;
            t = t[n..];
        }
        pen += f.draw(s, pen, base, t, col_black);
    }
    if (v.cursor) draw.fillRect(s, pen + 1, b.y + 4, 1, b.h - 8, col_black);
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
    const after = s.view();
    try std.testing.expectEqualStrings("Preauthentication failed", after.label.slice());
    try std.testing.expect(!screenHas(&s, "bad")); // never shown
    try std.testing.expectEqual(@as(usize, 0), s.view().stars);

    // Typing does nothing now; Enter starts kinit again.
    try s.key(.{ .bytes = "x" });
    try std.testing.expectEqual(@as(usize, 0), s.stars);
    try s.key(.enter);
    try std.testing.expectEqual(Phase.running, s.phase);
    try std.testing.expect(waitEchoOff(&s));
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
    const v = s.view();
    try std.testing.expect(std.mem.indexOf(u8, v.label.slice(), "not found") != null);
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
    const typed = s.view();
    try std.testing.expectEqualStrings("Token:", typed.label.slice());
    try std.testing.expectEqualStrings("71", typed.input.slice());
    try s.key(.enter);
    try std.testing.expect(waitUntil(&s, .text, "ok 71"));
}

test "compose: prompt as label, note before it, short error" {
    var scr: term.Screen = .{};
    var v = compose(&scr, .running, true, 0, null, "alice@X");
    try std.testing.expectEqualStrings("kinit alice@X", v.label.slice());
    scr.feed("Password expired.  You must change it now.\r\nEnter new password: ");
    v = compose(&scr, .running, true, 3, null, "alice@X");
    try std.testing.expectEqualStrings("Enter new password:", v.label.slice());
    try std.testing.expectEqualStrings("Password expired.  You must change it now.", v.note.slice());
    scr.feed("\r\nkinit: Password incorrect while getting initial credentials\r\n");
    v = compose(&scr, .failed, false, 0, null, "alice@X");
    try std.testing.expectEqualStrings("Password incorrect", v.label.slice());
    try std.testing.expect(v.failed and !v.cursor);
}

test "compose: a prompt wider than the terminal is joined" {
    var scr: term.Screen = .{};
    const long = "Password for " ++ "a" ** 70 ++ "@EXAMPLE.ORG:";
    scr.feed(long);
    const v = compose(&scr, .running, true, 0, null, "");
    try std.testing.expectEqualStrings(long, v.label.slice());
}

test "layout and render: opaque, grey panel, long texts stay inside" {
    var font = try text.Font.open();
    defer font.close();
    const lay = layout(&font);
    try std.testing.expect(lay.w == width and lay.h > 70 and lay.h < 140);
    const px = try std.testing.allocator.alloc(u32, @intCast(lay.w * lay.h));
    defer std.testing.allocator.free(px);
    const s = draw.Surface.init(px, lay.w, lay.h);

    var v: View = .{ .stars = 500, .cursor = true };
    v.label.set("Password for " ++ "a-very-long-name" ** 6);
    render(s, &font, v);
    for (px) |p| try std.testing.expectEqual(@as(u32, 0xff), p >> 24);
    try std.testing.expectEqual(col_black, s.get(0, 0));
    try std.testing.expectEqual(col_back, s.get(lay.w - 6, 6));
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
