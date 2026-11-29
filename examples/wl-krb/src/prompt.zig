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
    secret: bool = false,

    pub fn slice(f: *const Field) []const u8 {
        return f.buf[0..f.len];
    }

    pub fn set(f: *Field, s: []const u8) void {
        f.len = 0;
        f.insert(s);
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

pub const Which = enum { principal, password };

pub const Form = struct {
    principal: Field = .{},
    password: Field = .{ .secret = true },
    focus: Which = .password,
    message: [160]u8 = undefined,
    message_len: usize = 0,
    message_bad: bool = false,
    /// kinit is running: the form is locked.
    busy: bool = false,

    pub fn field(f: *Form, w: Which) *Field {
        return if (w == .principal) &f.principal else &f.password;
    }

    pub fn setMessage(f: *Form, s: []const u8, bad: bool) void {
        const n = @min(s.len, f.message.len);
        @memcpy(f.message[0..n], s[0..n]);
        f.message_len = n;
        f.message_bad = bad;
    }
};

pub const Outcome = enum { none, redraw, submit, cancel };

// keysyms (xkbcommon-keysyms.h)
const sym_return = 0xff0d;
const sym_kp_enter = 0xff8d;
const sym_escape = 0xff1b;
const sym_backspace = 0xff08;
const sym_tab = 0xff09;
const sym_iso_left_tab = 0xfe20;

/// One key press: `sym` and the text it types ("" for keys that type nothing).
pub fn handleKey(f: *Form, sym: u32, typed: []const u8) Outcome {
    if (sym == sym_escape) return .cancel; // allowed while busy: closes the window
    if (f.busy) return .none;
    switch (sym) {
        sym_return, sym_kp_enter => {
            if (f.focus == .principal) {
                f.focus = .password;
                return .redraw;
            }
            return .submit;
        },
        sym_tab, sym_iso_left_tab => {
            f.focus = if (f.focus == .principal) .password else .principal;
            return .redraw;
        },
        sym_backspace => {
            f.field(f.focus).backspace();
            return .redraw;
        },
        else => {},
    }
    // Control characters (and DEL) are not text.
    if (typed.len == 0 or typed[0] < 0x20 or typed[0] == 0x7f) return .none;
    f.field(f.focus).insert(typed);
    return .redraw;
}

// ----------------------------------------------------------------------------
// Look
// ----------------------------------------------------------------------------

pub const win_w = 360;
pub const win_h = 176;
const margin = 14;
const field_h = 26;

const Rect = struct {
    x: i32,
    y: i32,
    w: i32,
    h: i32,

    fn has(r: Rect, px: i32, py: i32) bool {
        return px >= r.x and py >= r.y and px < r.x + r.w and py < r.y + r.h;
    }
};

const r_principal: Rect = .{ .x = margin, .y = 28, .w = win_w - 2 * margin, .h = field_h };
const r_password: Rect = .{ .x = margin, .y = 78, .w = win_w - 2 * margin, .h = field_h };
const r_cancel: Rect = .{ .x = win_w - margin - 164, .y = win_h - margin - 28, .w = 76, .h = 28 };
const r_ok: Rect = .{ .x = win_w - margin - 80, .y = win_h - margin - 28, .w = 80, .h = 28 };

pub const Hit = enum { none, principal, password, ok, cancel };

pub fn hit(x: i32, y: i32) Hit {
    if (r_principal.has(x, y)) return .principal;
    if (r_password.has(x, y)) return .password;
    if (r_ok.has(x, y)) return .ok;
    if (r_cancel.has(x, y)) return .cancel;
    return .none;
}

const col_bg: u32 = 0xffbebebe;
const col_light: u32 = 0xffffffff;
const col_dark: u32 = 0xff6a6a6a;
const col_black: u32 = 0xff000000;
const col_field: u32 = 0xffffffff;
const col_dim: u32 = 0xff4a4a4a;
const col_bad: u32 = 0xff9c1010;

fn drawField(s: draw.Surface, f: *text.Font, r: Rect, fld: *const Field, focused: bool, cursor: bool) void {
    draw.fillRect(s, r.x, r.y, r.w, r.h, col_field);
    draw.bevel(s, r.x - 1, r.y - 1, r.w + 2, r.h + 2, col_dark, col_light);
    if (focused) draw.bevel(s, r.x, r.y, r.w, r.h, col_black, col_black);
    const pad = 6;
    const inner = r.w - 2 * pad;
    const base = r.y + @divFloor(r.h + f.digitHeight(), 2);
    var end_x = r.x + pad;
    if (fld.secret) {
        // One disc per character; when there are too many, the last ones.
        const step = 11;
        const fit: usize = @intCast(@max(@divFloor(inner, step), 1));
        const n = fld.chars();
        const shown = @min(n, fit);
        for (0..shown) |i| {
            const cx: f32 = @floatFromInt(r.x + pad + 4 + @as(i32, @intCast(i)) * step);
            draw.fillRing(s, cx, @floatFromInt(r.y + @divFloor(r.h, 2)), 3.4, 0, col_black, 1);
        }
        end_x = r.x + pad + @as(i32, @intCast(shown)) * step;
    } else {
        // The end of the text, if it is too long for the field.
        var str = fld.slice();
        while (str.len > 0 and f.width(str) > inner) str = str[(std.unicode.utf8ByteSequenceLength(str[0]) catch 1)..];
        end_x += f.draw(s, r.x + pad, base, str, col_black);
    }
    if (focused and cursor) draw.fillRect(s, end_x + 1, r.y + 5, 1, r.h - 10, col_black);
}

fn drawButton(s: draw.Surface, f: *text.Font, r: Rect, label: []const u8, default: bool, disabled: bool) void {
    draw.fillRect(s, r.x, r.y, r.w, r.h, col_bg);
    draw.bevel(s, r.x, r.y, r.w, r.h, col_light, col_dark);
    draw.bevel(s, r.x + 1, r.y + 1, r.w - 2, r.h - 2, col_light, col_dark);
    if (default) draw.bevel(s, r.x - 1, r.y - 1, r.w + 2, r.h + 2, col_black, col_black);
    const w = f.width(label);
    const base = r.y + @divFloor(r.h + f.digitHeight(), 2);
    _ = f.draw(s, r.x + @divFloor(r.w - w, 2), base, label, if (disabled) col_dark else col_black);
}

pub fn render(s: draw.Surface, f: *text.Font, form: *const Form, cursor_on: bool) void {
    f.setSize(13);
    draw.fillRect(s, 0, 0, s.w, s.h, col_bg);
    const asc = f.ascent();
    _ = f.draw(s, margin, r_principal.y - 8, "Principal", col_black);
    _ = f.draw(s, margin, r_password.y - 8, "Password", col_black);
    drawField(s, f, r_principal, &form.principal, form.focus == .principal and !form.busy, cursor_on);
    drawField(s, f, r_password, &form.password, form.focus == .password and !form.busy, cursor_on);

    // Message line: an error, "asking ...", or the key hints.
    const msg_y = r_password.y + field_h + 6 + asc;
    if (form.message_len > 0) {
        // Cut to the window width, with an ellipsis.
        var m: []const u8 = form.message[0..form.message_len];
        const room = win_w - 2 * margin;
        const color = if (form.message_bad) col_bad else col_dim;
        if (f.width(m) <= room) {
            _ = f.draw(s, margin, msg_y, m, color);
        } else {
            while (m.len > 0 and f.width(m) + f.width("…") > room) m = m[0 .. m.len - 1];
            const w = f.draw(s, margin, msg_y, m, color);
            _ = f.draw(s, margin + w, msg_y, "…", color);
        }
    } else {
        _ = f.draw(s, margin, msg_y, "Enter = OK   Tab = next field   Esc = cancel", col_dim);
    }
    drawButton(s, f, r_cancel, "Cancel", false, false);
    drawButton(s, f, r_ok, "OK", true, form.busy);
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
    pointer: ?*wl.Pointer = null,
    surface: *wl.Surface = undefined,
    pair: shmbuf.Pair = .{},

    xkb_ctx: ?*c.struct_xkb_context = null,
    xkb_keymap: ?*c.struct_xkb_keymap = null,
    xkb_state: ?*c.struct_xkb_state = null,

    pointer_x: i32 = 0,
    pointer_y: i32 = 0,
    got_focus: bool = false,
    configured: bool = false,
    dirty: bool = true,
    cursor_on: bool = true,
    done: bool = false,
    result: Result = .cancelled,

    job: job.Job = .{},
    asked_for_focus: bool = false,
};

/// Ask for a password and run `kinit_cmd [principal]` with it. `principal` is
/// what the principal field starts with. Blocks until done or cancelled.
pub fn run(font: *text.Font, kinit_cmd: []const u8, principal: []const u8) error{ NoDisplay, NoGlobals, Failed }!Result {
    var st: State = .{ .kinit_cmd = kinit_cmd, .font = font };
    defer st.form.password.wipe();
    // A command that ends at once must not kill us with SIGPIPE when we hand it the password.
    _ = c.signal(c.SIGPIPE, c.SIG_IGN);

    st.form.principal.set(principal);
    st.form.focus = if (principal.len > 0) .password else .principal;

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
    toplevel.setTitle("Kerberos password");
    toplevel.setAppId("wl-krb-password");
    toplevel.setMinSize(win_w, win_h);
    toplevel.setMaxSize(win_w, win_h);
    surface.commit();
    defer st.pair.free();
    defer if (st.job.running()) st.job.abandon();

    log.info("password window opened (principal '{s}')", .{principal});
    var blink: u32 = 0;
    while (!st.done) {
        if (st.configured and st.dirty) draw_(&st, shm);
        if (st.job.running()) finishJob(&st);

        while (!display.prepareRead()) {
            if (display.dispatchPending() != .SUCCESS) return error.Failed;
        }
        if (display.flush() == .AGAIN) {}
        var pfd = [1]c.struct_pollfd{.{ .fd = display.getFd(), .events = c.POLLIN, .revents = 0 }};
        const rc = c.poll(&pfd, 1, 250);
        if (rc > 0 and pfd[0].revents & c.POLLIN != 0) {
            if (display.readEvents() != .SUCCESS) return error.Failed;
        } else {
            display.cancelRead();
            if (rc > 0 and pfd[0].revents & (c.POLLERR | c.POLLHUP) != 0) return error.Failed;
        }
        if (display.dispatchPending() != .SUCCESS) return error.Failed;

        blink += 1; // every 250 ms
        if (blink % 2 == 0) {
            st.cursor_on = !st.cursor_on;
            st.dirty = true;
        }
        if (!st.got_focus and blink == 12 and !st.asked_for_focus) {
            st.asked_for_focus = true;
            log.warn("password window: no keyboard focus after 3 s: click into the window", .{});
        }
    }
    log.info("password window closed: {t}", .{st.result});
    return st.result;
}

fn draw_(st: *State, shm: *wl.Shm) void {
    st.pair.ensure(shm, win_w, win_h) catch |err| {
        log.err("password window: cannot make buffers: {t}", .{err});
        st.done = true;
        return;
    };
    const idx = st.pair.acquire() orelse return;
    render(draw.Surface.init(st.pair.pixelsOf(idx), win_w, win_h), st.font, &st.form, st.cursor_on);
    st.surface.attach(st.pair.bufs[idx].buffer, 0, 0);
    st.surface.damageBuffer(0, 0, win_w, win_h);
    st.surface.commit();
    st.pair.bufs[idx].busy = true;
    st.dirty = false;
}

fn submit(st: *State) void {
    const f = &st.form;
    if (f.busy) return;
    if (f.password.len == 0) {
        f.setMessage("Type the password first.", true);
        f.focus = .password;
        st.dirty = true;
        return;
    }
    var q: [512]u8 = undefined;
    var cmd: [1024:0]u8 = undefined;
    const line = if (f.principal.len > 0)
        std.fmt.bufPrintZ(&cmd, "{s} {s}", .{ st.kinit_cmd, menufile.shq(&q, f.principal.slice()) })
    else
        std.fmt.bufPrintZ(&cmd, "{s}", .{st.kinit_cmd});
    const cmdz = line catch {
        f.setMessage("The command is too long.", true);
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
        f.setMessage("Cannot start the command.", true);
        log.err("password window: cannot start '{s}'", .{cmdz});
    } else {
        f.busy = true;
        f.setMessage("Asking the KDC ...", false);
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
    const m = if (res.text().len > 0) res.text() else std.fmt.bufPrint(&msg, "kinit failed (exit {d})", .{res.code}) catch "kinit failed";
    f.setMessage(m, true);
    f.focus = .password;
}

fn click(st: *State, h: Hit) void {
    switch (h) {
        .principal => if (!st.form.busy) {
            st.form.focus = .principal;
            st.dirty = true;
        },
        .password => if (!st.form.busy) {
            st.form.focus = .password;
            st.dirty = true;
        },
        .ok => submit(st),
        .cancel => {
            st.result = .cancelled;
            st.done = true;
        },
        .none => {},
    }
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
            if (caps.capabilities.pointer and st.pointer == null) {
                const p = seat.getPointer() catch return;
                st.pointer = p;
                p.setListener(*State, pointerListener, st);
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
                    st.dirty = true;
                    st.cursor_on = true;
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

fn pointerListener(_: *wl.Pointer, event: wl.Pointer.Event, st: *State) void {
    switch (event) {
        .enter => |e| {
            st.pointer_x = e.surface_x.toInt();
            st.pointer_y = e.surface_y.toInt();
        },
        .motion => |m| {
            st.pointer_x = m.surface_x.toInt();
            st.pointer_y = m.surface_y.toInt();
        },
        .button => |b| if (b.state == .pressed and b.button == 0x110) click(st, hit(st.pointer_x, st.pointer_y)),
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

test "handleKey: typing, Tab, Return, Escape, control characters" {
    var f: Form = .{};
    f.principal.set("alice");
    try std.testing.expectEqual(Which.password, f.focus);
    try std.testing.expectEqual(Outcome.redraw, handleKey(&f, 'p', "p"));
    try std.testing.expectEqual(Outcome.redraw, handleKey(&f, 'w', "w"));
    try std.testing.expectEqualStrings("pw", f.password.slice());
    try std.testing.expectEqual(Outcome.none, handleKey(&f, 0xff51, "\x1b")); // a control char types nothing
    try std.testing.expectEqual(Outcome.none, handleKey(&f, 0xffe1, "")); // Shift
    try std.testing.expectEqual(Outcome.redraw, handleKey(&f, sym_backspace, "\x08"));
    try std.testing.expectEqualStrings("p", f.password.slice());
    try std.testing.expectEqual(Outcome.redraw, handleKey(&f, sym_tab, "\t"));
    try std.testing.expectEqual(Which.principal, f.focus);
    try std.testing.expectEqual(Outcome.redraw, handleKey(&f, sym_return, "\r")); // Return in principal: on to password
    try std.testing.expectEqual(Which.password, f.focus);
    try std.testing.expectEqual(Outcome.submit, handleKey(&f, sym_return, "\r"));
    f.busy = true;
    try std.testing.expectEqual(Outcome.none, handleKey(&f, 'x', "x")); // locked while kinit runs
    try std.testing.expectEqual(Outcome.cancel, handleKey(&f, sym_escape, "\x1b"));
}

test "hit: fields and buttons" {
    try std.testing.expectEqual(Hit.principal, hit(r_principal.x + 3, r_principal.y + 3));
    try std.testing.expectEqual(Hit.password, hit(r_password.x + 3, r_password.y + 3));
    try std.testing.expectEqual(Hit.ok, hit(r_ok.x + 3, r_ok.y + 3));
    try std.testing.expectEqual(Hit.cancel, hit(r_cancel.x + 3, r_cancel.y + 3));
    try std.testing.expectEqual(Hit.none, hit(0, 0));
}

test "render: opaque, shows the fields, long input does not overflow" {
    var font = try text.Font.open();
    defer font.close();
    var px: [win_w * win_h]u32 = undefined;
    const s = draw.Surface.init(&px, win_w, win_h);
    var f: Form = .{};
    f.principal.set("a-very-long-principal-name-that-will-not-fit-into-the-field@EXAMPLE.ORG");
    f.password.insert("0123456789012345678901234567890123456789");
    f.setMessage("kinit: Preauthentication failed", true);
    render(s, &font, &f, true);
    for (px) |p| try std.testing.expectEqual(@as(u32, 0xff), p >> 24);
    // A disc is drawn for the first password character.
    try std.testing.expect(s.get(r_password.x + 10, r_password.y + 13) != col_field);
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
