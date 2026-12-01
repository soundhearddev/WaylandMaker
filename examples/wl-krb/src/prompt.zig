// SPDX-License-Identifier: GPL-3.0

const std = @import("std");
const wayland = @import("wayland");
const wl = wayland.client.wl;
const xdg = wayland.client.xdg;

const draw = @import("draw.zig");
const job = @import("job.zig");
const log = @import("log.zig");
const menufile = @import("menufile.zig");
const shmbuf = @import("shmbuf.zig");
const text = @import("text.zig");

const c = @cImport({
    @cInclude("xkbcommon/xkbcommon.h");
    @cInclude("poll.h");
    @cInclude("sys/mman.h");
    @cInclude("unistd.h");
    @cInclude("signal.h");
});

// ----------------------------------------------------------------------------
// The form (pure: no Wayland)
// ----------------------------------------------------------------------------

pub const Field = struct {
    buf: [256]u8 = undefined,
    len: usize = 0,

    pub fn slice(f: *const Field) []const u8 {
        return f.buf[0..f.len];
    }

    pub fn insert(f: *Field, s: []const u8) void {
        if (f.len + s.len > f.buf.len) return;
        @memcpy(f.buf[f.len..][0..s.len], s);
        f.len += s.len;
    }

    /// Remove the last character (UTF-8 aware).
    pub fn backspace(f: *Field) void {
        if (f.len == 0) return;
        f.len -= 1;
        while (f.len > 0 and (f.buf[f.len] & 0xc0) == 0x80) f.len -= 1;
    }

    pub fn wipe(f: *Field) void {
        std.crypto.secureZero(u8, &f.buf);
        f.len = 0;
    }

    /// How many characters (not bytes) are in it.
    pub fn chars(f: *const Field) usize {
        var n: usize = 0;
        for (f.slice()) |b| {
            if ((b & 0xc0) != 0x80) n += 1;
        }
        return n;
    }
};

/// The terminal's lines so far (the live prompt line is not in here).
pub const max_hist = 12;
const hist_cap = 160;

pub const Form = struct {
    /// Who the password is for ("" = kinit's default principal).
    principal: []const u8 = "",
    password: Field = .{},
    hist: [max_hist][hist_cap]u8 = undefined,
    hist_len: [max_hist]u8 = @splat(0),
    hist_n: usize = 0,
    /// kinit is running: no prompt, no typing.
    busy: bool = false,

    /// Add a finished line (the oldest one drops out when it is full).
    pub fn push(f: *Form, s: []const u8) void {
        if (f.hist_n == max_hist) {
            for (1..max_hist) |i| {
                f.hist[i - 1] = f.hist[i];
                f.hist_len[i - 1] = f.hist_len[i];
            }
            f.hist_n -= 1;
        }
        const n = @min(s.len, hist_cap);
        @memcpy(f.hist[f.hist_n][0..n], s[0..n]);
        f.hist_len[f.hist_n] = @intCast(n);
        f.hist_n += 1;
    }

    pub fn line(f: *const Form, i: usize) []const u8 {
        return f.hist[i][0..f.hist_len[i]];
    }

    /// "Password for alice@EXAMPLE.ORG: "
    pub fn prompt(f: *const Form, buf: []u8) []const u8 {
        if (f.principal.len == 0) return "Password: ";
        return std.fmt.bufPrint(buf, "Password for {s}: ", .{f.principal}) catch "Password: ";
    }

    /// The command line a real terminal would show.
    pub fn command(f: *const Form, buf: []u8) []const u8 {
        if (f.principal.len == 0) return "$ kinit";
        return std.fmt.bufPrint(buf, "$ kinit {s}", .{f.principal}) catch "$ kinit";
    }
};

pub const Outcome = enum { none, redraw, submit, cancel };

// keysyms (xkbcommon-keysyms.h)
const sym_return = 0xff0d;
const sym_kp_enter = 0xff8d;
const sym_escape = 0xff1b;
const sym_backspace = 0xff08;

/// One key press: `sym` and the text it types ("" for keys that type nothing).
pub fn handleKey(f: *Form, sym: u32, typed: []const u8) Outcome {
    if (sym == sym_escape) return .cancel; // allowed while busy: closes the window
    if (f.busy) return .none;
    switch (sym) {
        sym_return, sym_kp_enter => return .submit,
        sym_backspace => {
            f.password.backspace();
            return .redraw;
        },
        else => {},
    }
    // Control characters (and DEL) are not text.
    if (typed.len == 0 or typed[0] < 0x20 or typed[0] == 0x7f) return .none;
    f.password.insert(typed);
    return .redraw;
}

// ----------------------------------------------------------------------------
// Look: a dark screen in a grey NeXT bezel
// ----------------------------------------------------------------------------

pub const cols = 46;
pub const rows = 3;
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

/// The window size follows the monospace font (cols x rows cells).
pub fn layout(f: *text.Font) Layout {
    f.mono = true;
    f.setSize(13);
    const cw = @max(f.width("M"), 1);
    const rh = f.ascent() + f.descent() + 2;
    return .{
        .cw = cw,
        .rh = rh,
        .ascent = f.ascent(),
        .w = 2 * (bezel + pad) + cols * cw,
        .h = 2 * (bezel + pad) + rows * rh,
    };
}

const col_bezel: u32 = 0xffaeaeae;
const col_light: u32 = 0xffffffff;
const col_dark: u32 = 0xff555555;
const col_screen: u32 = 0xff141414;
const col_text: u32 = 0xffdcdcdc;
const col_dim: u32 = 0xff8a8a8a;
const col_cursor: u32 = 0xffdcdcdc;

/// `s` cut to `max` characters, with an ellipsis if it was longer.
fn cutCols(buf: []u8, s: []const u8, max: usize) []const u8 {
    var n: usize = 0;
    var i: usize = 0;
    while (i < s.len) : (n += 1) {
        const l = std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
        if (n == max) break;
        i += @min(l, s.len - i);
    }
    if (i >= s.len) return s;
    // Too long: keep max-1 characters and the ellipsis.
    var keep: usize = 0;
    var k: usize = 0;
    while (k < max - 1 and keep < s.len) : (k += 1) keep += @min(std.unicode.utf8ByteSequenceLength(s[keep]) catch 1, s.len - keep);
    const ell = "…";
    if (keep + ell.len > buf.len) return s[0..keep];
    @memcpy(buf[0..keep], s[0..keep]);
    @memcpy(buf[keep..][0..ell.len], ell);
    return buf[0 .. keep + ell.len];
}

pub fn render(s: draw.Surface, f: *text.Font, form: *const Form) void {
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

    // All lines: the history, then the live prompt line (with one * per typed character).
    var pb: [200]u8 = undefined;
    var live: [200 + 128]u8 = undefined;
    var n_live: usize = 0;
    if (!form.busy) {
        const pr = form.prompt(&pb);
        @memcpy(live[0..pr.len], pr);
        n_live = pr.len;
        const stars = @min(form.password.chars(), live.len - n_live);
        @memset(live[n_live..][0..stars], '*');
        n_live += stars;
    }
    const total = form.hist_n + @as(usize, if (form.busy) 0 else 1);
    const first = if (total > rows) total - rows else 0;

    const x0 = sx + pad;
    const y0 = sy + pad;
    var cut: [4 * 200]u8 = undefined;
    var row: i32 = 0;
    var i = first;
    while (i < total) : (i += 1) {
        const is_live = i == form.hist_n;
        const str: []const u8 = if (is_live) live[0..n_live] else form.line(i);
        const shown = cutCols(&cut, str, cols);
        const color = if (std.mem.startsWith(u8, shown, "$ ")) col_dim else col_text;
        _ = f.draw(s, x0, y0 + row * lay.rh + lay.ascent + 1, shown, color);
        if (is_live) {
            // The block cursor after the last character.
            var chars: i32 = 0;
            for (shown) |b| {
                if ((b & 0xc0) != 0x80) chars += 1;
            }
            const cx = x0 + @min(chars, cols - 1) * lay.cw;
            draw.fillRect(s, cx, y0 + row * lay.rh + 1, lay.cw, lay.rh - 1, col_cursor);
        }
        row += 1;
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

const State = struct {
    form: Form = .{},
    kinit_cmd: []const u8,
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
    dirty: bool = true,
    done: bool = false,
    result: Result = .cancelled,

    job: job.Job = .{},
};

/// Ask for a password and run `kinit_cmd [principal]` with it. Blocks until it
/// worked or the window was cancelled / closed. `principal` "" = kinit's default.
pub fn run(font: *text.Font, kinit_cmd: []const u8, principal: []const u8) error{ NoDisplay, NoGlobals, Failed }!Result {
    var st: State = .{ .kinit_cmd = kinit_cmd, .font = font };
    defer st.form.password.wipe();
    // A command that ends at once must not kill us with SIGPIPE when we hand it the password.
    _ = c.signal(c.SIGPIPE, c.SIG_IGN);
    st.form.principal = principal;
    st.lay = layout(font);
    var cb: [200]u8 = undefined;
    st.form.push(st.form.command(&cb));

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
    if (st.seat) |seat| seat.setListener(*State, seatListener, &st) else log.warn("password window: the compositor has no wl_seat: no keyboard", .{});
    st.xkb_ctx = c.xkb_context_new(c.XKB_CONTEXT_NO_FLAGS);
    defer {
        if (st.xkb_state) |s| c.xkb_state_unref(s);
        if (st.xkb_keymap) |k| c.xkb_keymap_unref(k);
        if (st.xkb_ctx) |x| c.xkb_context_unref(x);
    }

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
    defer if (st.job.running()) st.job.abandon();

    log.info("password window opened (principal '{s}')", .{principal});
    var waited_ms: u32 = 0;
    var warned = false;
    while (!st.done) {
        if (st.configured and st.dirty) drawWindow(&st, shm);
        if (st.job.running()) finishJob(&st);

        while (!display.prepareRead()) {
            if (display.dispatchPending() != .SUCCESS) return error.Failed;
        }
        if (display.flush() == .AGAIN) {}
        var pfd = [1]c.struct_pollfd{.{ .fd = display.getFd(), .events = c.POLLIN, .revents = 0 }};
        const rc = c.poll(&pfd, 1, 100);
        if (rc > 0 and pfd[0].revents & c.POLLIN != 0) {
            if (display.readEvents() != .SUCCESS) return error.Failed;
        } else {
            display.cancelRead();
            if (rc > 0 and pfd[0].revents & (c.POLLERR | c.POLLHUP) != 0) return error.Failed;
        }
        if (display.dispatchPending() != .SUCCESS) return error.Failed;

        waited_ms += 100;
        if (!st.got_focus and !warned and waited_ms >= 3000) {
            warned = true;
            log.warn("password window: no keyboard focus after 3 s: click into the window", .{});
        }
    }
    log.info("password window closed: {t}", .{st.result});
    return st.result;
}

fn drawWindow(st: *State, shm: *wl.Shm) void {
    st.pair.ensure(shm, st.lay.w, st.lay.h) catch |err| {
        log.err("password window: cannot make buffers: {t}", .{err});
        st.done = true;
        return;
    };
    const idx = st.pair.acquire() orelse return;
    render(draw.Surface.init(st.pair.pixelsOf(idx), st.lay.w, st.lay.h), st.font, &st.form);
    st.surface.attach(st.pair.bufs[idx].buffer, 0, 0);
    st.surface.damageBuffer(0, 0, st.lay.w, st.lay.h);
    st.surface.commit();
    st.pair.bufs[idx].busy = true;
    st.dirty = false;
}

fn submit(st: *State) void {
    const f = &st.form;
    if (f.busy) return;
    if (f.password.len == 0) return; // nothing typed yet
    var q: [512]u8 = undefined;
    var cmd: [1024:0]u8 = undefined;
    const line = if (f.principal.len > 0)
        std.fmt.bufPrintZ(&cmd, "{s} {s}", .{ st.kinit_cmd, menufile.shq(&q, f.principal) })
    else
        std.fmt.bufPrintZ(&cmd, "{s}", .{st.kinit_cmd});
    const cmdz = line catch {
        f.push("wl-krb: the command is too long");
        st.dirty = true;
        return;
    };
    // The password goes on kinit's stdin (plus a newline); it is not logged.
    var input: [258]u8 = undefined;
    @memcpy(input[0..f.password.len], f.password.slice());
    input[f.password.len] = '\n';
    log.info("running: {s}", .{cmdz});
    const started = st.job.startInput(cmdz, input[0 .. f.password.len + 1]);
    std.crypto.secureZero(u8, &input);
    f.password.wipe();
    // Like a terminal after Enter: the prompt line stays (nothing echoed), then kinit's output.
    var pb: [200]u8 = undefined;
    f.push(f.prompt(&pb));
    if (!started) {
        f.push("wl-krb: cannot start the command");
        log.err("password window: cannot start '{s}'", .{cmdz});
    } else {
        f.busy = true;
    }
    st.dirty = true;
}

fn finishJob(st: *State) void {
    const res = st.job.poll() orelse return;
    const f = &st.form;
    f.busy = false;
    st.dirty = true;
    if (res.ok) {
        log.info("kinit succeeded", .{});
        st.result = .ok;
        st.done = true;
        return;
    }
    log.warn("kinit failed (exit {d}){s}{s}", .{ res.code, if (res.text().len > 0) ": " else "", res.text() });
    var msg: [160]u8 = undefined;
    f.push(if (res.text().len > 0) res.text() else std.fmt.bufPrint(&msg, "kinit: failed (exit {d})", .{res.code}) catch "kinit: failed");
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
            st.dirty = true;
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
        .leave => st.got_focus = false,
        .modifiers => |m| if (st.xkb_state) |s| {
            _ = c.xkb_state_update_mask(s, m.mods_depressed, m.mods_latched, m.mods_locked, 0, 0, m.group);
        },
        .key => |k| {
            if (k.state != .pressed) return;
            const s = st.xkb_state orelse return;
            var buf: [16]u8 = undefined;
            const sym = c.xkb_state_key_get_one_sym(s, k.key + 8);
            const typed = keyText(s, k.key, &buf);
            switch (handleKey(&st.form, sym, typed)) {
                .none => {},
                .redraw => st.dirty = true,
                .submit => submit(st),
                .cancel => {
                    st.result = .cancelled;
                    st.done = true;
                },
            }
        },
        else => {},
    }
}

// ----------------------------------------------------------------------------
// Tests
// ----------------------------------------------------------------------------

test "Field: UTF-8 aware backspace, wipe, limits" {
    var f: Field = .{};
    f.insert("ab");
    f.insert("ä");
    f.insert("€");
    try std.testing.expectEqual(@as(usize, 4), f.chars());
    f.backspace();
    f.backspace();
    try std.testing.expectEqualStrings("ab", f.slice());
    f.backspace();
    f.backspace();
    f.backspace(); // empty: nothing happens
    try std.testing.expectEqual(@as(usize, 0), f.len);
    f.insert("secret");
    f.wipe();
    try std.testing.expectEqual(@as(usize, 0), f.len);
    for (f.buf) |b| try std.testing.expectEqual(@as(u8, 0), b);
    var big: [300]u8 = @splat('x');
    f.insert(&big); // does not fit: ignored
    try std.testing.expectEqual(@as(usize, 0), f.len);
}

test "handleKey: typing, Backspace, Return, Escape, control characters" {
    var f: Form = .{ .principal = "alice" };
    try std.testing.expectEqual(Outcome.redraw, handleKey(&f, 'p', "p"));
    try std.testing.expectEqual(Outcome.redraw, handleKey(&f, 'w', "w"));
    try std.testing.expectEqualStrings("pw", f.password.slice());
    try std.testing.expectEqual(Outcome.none, handleKey(&f, 0xff51, "\x1b")); // a control char types nothing
    try std.testing.expectEqual(Outcome.none, handleKey(&f, 0xffe1, "")); // Shift
    try std.testing.expectEqual(Outcome.none, handleKey(&f, 0xff09, "\t")); // Tab: there is only one field
    try std.testing.expectEqual(Outcome.redraw, handleKey(&f, sym_backspace, "\x08"));
    try std.testing.expectEqualStrings("p", f.password.slice());
    try std.testing.expectEqual(Outcome.submit, handleKey(&f, sym_return, "\r"));
    try std.testing.expectEqual(Outcome.submit, handleKey(&f, sym_kp_enter, "\r"));
    f.busy = true;
    try std.testing.expectEqual(Outcome.none, handleKey(&f, 'x', "x")); // locked while kinit runs
    try std.testing.expectEqual(Outcome.none, handleKey(&f, sym_return, "\r"));
    try std.testing.expectEqual(Outcome.cancel, handleKey(&f, sym_escape, "\x1b"));
}

test "Form: command line, prompt, history scrolls" {
    var b: [200]u8 = undefined;
    var f: Form = .{ .principal = "alice@EXAMPLE.ORG" };
    try std.testing.expectEqualStrings("$ kinit alice@EXAMPLE.ORG", f.command(&b));
    try std.testing.expectEqualStrings("Password for alice@EXAMPLE.ORG: ", f.prompt(&b));
    f.principal = "";
    try std.testing.expectEqualStrings("$ kinit", f.command(&b));
    try std.testing.expectEqualStrings("Password: ", f.prompt(&b));
    for (0..max_hist + 3) |i| {
        var l: [16]u8 = undefined;
        f.push(std.fmt.bufPrint(&l, "line {d}", .{i}) catch unreachable);
    }
    try std.testing.expectEqual(@as(usize, max_hist), f.hist_n);
    try std.testing.expectEqualStrings("line 3", f.line(0)); // the oldest three dropped out
    try std.testing.expectEqualStrings("line 14", f.line(max_hist - 1));
}

test "cutCols: ellipsis only when too long, UTF-8 safe" {
    var b: [64]u8 = undefined;
    try std.testing.expectEqualStrings("short", cutCols(&b, "short", 10));
    try std.testing.expectEqualStrings("exactly10!", cutCols(&b, "exactly10!", 10));
    try std.testing.expectEqualStrings("123456789…", cutCols(&b, "1234567890123", 10));
    try std.testing.expectEqualStrings("ääää…", cutCols(&b, "ääääääää", 5));
}

test "layout and render: opaque, dark screen in a bezel, long lines and passwords do not overflow" {
    var font = try text.Font.open();
    defer font.close();
    const lay = layout(&font);
    try std.testing.expect(lay.w > 300 and lay.w < 500 and lay.h > 60 and lay.h < 140);
    const px = try std.testing.allocator.alloc(u32, @intCast(lay.w * lay.h));
    defer std.testing.allocator.free(px);
    const s = draw.Surface.init(px, lay.w, lay.h);

    var f: Form = .{ .principal = "a-very-long-principal-name-that-will-not-fit-into-the-window@EXAMPLE.ORG" };
    var cmdb: [200]u8 = undefined;
    f.push(f.command(&cmdb));
    f.password.insert("0123456789012345678901234567890123456789012345678901234567890123456789");
    render(s, &font, &f);
    for (px) |p| try std.testing.expectEqual(@as(u32, 0xff), p >> 24);
    f.push("kinit: Preauthentication failed while getting initial credentials, try again later");
    f.busy = true;
    render(s, &font, &f);
    // The bezel is grey, the screen dark.
    try std.testing.expectEqual(col_bezel, s.get(bezel - 4, @divFloor(lay.h, 2)));
    try std.testing.expectEqual(col_screen, s.get(lay.w - bezel - 2, lay.h - bezel - 2));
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
