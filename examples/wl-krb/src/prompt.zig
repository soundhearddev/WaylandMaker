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

pub const Form = struct {
    /// Who the password is for ("" = kinit's default principal).
    principal: []const u8 = "",
    password: Field = .{},
    /// What replaces the prompt line: an error, "Asking the KDC ...".
    message: [160]u8 = undefined,
    message_len: usize = 0,
    /// kinit is running: the form is locked.
    busy: bool = false,

    pub fn setMessage(f: *Form, s: []const u8) void {
        const n = @min(s.len, f.message.len);
        @memcpy(f.message[0..n], s[0..n]);
        f.message_len = n;
    }

    /// The line above the field.
    pub fn line(f: *const Form, buf: []u8) []const u8 {
        if (f.message_len > 0) return f.message[0..f.message_len];
        if (f.principal.len == 0) return "Password:";
        return std.fmt.bufPrint(buf, "Password for {s}:", .{f.principal}) catch "Password:";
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
// Look: a strict Window Maker / NeXT panel, nothing else
// ----------------------------------------------------------------------------

pub const win_w = 340;
pub const win_h = 68;
const margin = 12;
const field_y = 32;
const field_h = 24;

const col_bg: u32 = 0xffaeaeae;
const col_light: u32 = 0xffffffff;
const col_dark: u32 = 0xff555555;
const col_black: u32 = 0xff000000;
const col_field: u32 = 0xffffffff;

pub fn render(s: draw.Surface, f: *text.Font, form: *const Form) void {
    f.bold = false;
    f.setSize(13);
    draw.fillRect(s, 0, 0, s.w, s.h, col_bg);
    draw.bevelThick(s, 0, 0, s.w, s.h, 2, col_light, col_dark);

    // The line above the field, cut to the window width.
    var lb: [220]u8 = undefined;
    var m: []const u8 = form.line(&lb);
    const room = win_w - 2 * margin;
    const base = margin + f.ascent();
    if (f.width(m) <= room) {
        _ = f.draw(s, margin, base, m, col_black);
    } else {
        while (m.len > 0 and f.width(m) + f.width("...") > room) m = m[0 .. m.len - 1];
        const w = f.draw(s, margin, base, m, col_black);
        _ = f.draw(s, margin + w, base, "...", col_black);
    }

    // The field: a recessed white box; one asterisk per character, the last ones if too many.
    const fx: i32 = margin;
    const fw: i32 = win_w - 2 * margin;
    draw.fillRect(s, fx, field_y, fw, field_h, col_field);
    draw.bevelThick(s, fx - 2, field_y - 2, fw + 4, field_h + 4, 2, col_dark, col_light);
    const star = f.width("*");
    const step = @max(star + 2, 1);
    const fit: usize = @intCast(@max(@divFloor(fw - 12, step), 1));
    const shown = @min(form.password.chars(), fit);
    const text_base = field_y + @divFloor(field_h + f.digitHeight(), 2) + 2;
    var x: i32 = fx + 6;
    for (0..shown) |_| {
        _ = f.draw(s, x, text_base, "*", col_black);
        x += step;
    }
    if (!form.busy) draw.fillRect(s, x + 1, field_y + 4, 1, field_h - 8, col_black);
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
    toplevel.setTitle("Kerberos");
    toplevel.setAppId("wl-krb-password");
    toplevel.setMinSize(win_w, win_h);
    toplevel.setMaxSize(win_w, win_h);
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
    st.pair.ensure(shm, win_w, win_h) catch |err| {
        log.err("password window: cannot make buffers: {t}", .{err});
        st.done = true;
        return;
    };
    const idx = st.pair.acquire() orelse return;
    render(draw.Surface.init(st.pair.pixelsOf(idx), win_w, win_h), st.font, &st.form);
    st.surface.attach(st.pair.bufs[idx].buffer, 0, 0);
    st.surface.damageBuffer(0, 0, win_w, win_h);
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
        f.setMessage("The command is too long.");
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
    if (!started) {
        f.setMessage("Cannot start the command.");
        log.err("password window: cannot start '{s}'", .{cmdz});
    } else {
        f.busy = true;
        f.setMessage("Asking the KDC ...");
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
    f.setMessage(if (res.text().len > 0) res.text() else std.fmt.bufPrint(&msg, "kinit failed (exit {d})", .{res.code}) catch "kinit failed");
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
                .redraw => {
                    // Typing after an error: the prompt line comes back.
                    if (st.form.message_len > 0 and !st.form.busy) st.form.message_len = 0;
                    st.dirty = true;
                },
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

test "Form.line: prompt, no principal, message replaces it" {
    var b: [220]u8 = undefined;
    var f: Form = .{ .principal = "alice@EXAMPLE.ORG" };
    try std.testing.expectEqualStrings("Password for alice@EXAMPLE.ORG:", f.line(&b));
    f.principal = "";
    try std.testing.expectEqualStrings("Password:", f.line(&b));
    f.setMessage("kinit: Preauthentication failed");
    try std.testing.expectEqualStrings("kinit: Preauthentication failed", f.line(&b));
}

test "render: opaque; long principal, long message and long password do not overflow" {
    var font = try text.Font.open();
    defer font.close();
    var px: [win_w * win_h]u32 = undefined;
    const s = draw.Surface.init(&px, win_w, win_h);
    var f: Form = .{ .principal = "a-very-long-principal-name-that-will-not-fit-into-the-window@EXAMPLE.ORG" };
    f.password.insert("0123456789012345678901234567890123456789012345678901234567890123456789");
    render(s, &font, &f);
    for (px) |p| try std.testing.expectEqual(@as(u32, 0xff), p >> 24);
    f.setMessage("kinit: Preauthentication failed while getting initial credentials, please try again later");
    render(s, &font, &f);
    // The field is white inside, with the frame around it.
    try std.testing.expectEqual(col_field, s.get(win_w - margin - 3, field_y + 2));
    try std.testing.expectEqual(col_dark, s.get(margin - 2, field_y + 5));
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
