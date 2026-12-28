// SPDX-License-Identifier: GPL-3.0
//
// The settings pages of wlprefs. Each page maps a WPrefs.app section onto
// the config.lua keys wmaker-wl really has (docs/WMPREFS.md). A section
// without a counterpart says so and says why, instead of showing controls
// that would do nothing.
//
// Structure: a page is ONE function that is run twice per interaction -- once
// with mode = .paint to draw it, once with mode = .click to find out what was
// hit. Drawing and hit areas are the same code, so they cannot drift apart.

const std = @import("std");
const gfx = @import("gfx.zig");
const settings = @import("settings.zig");
const icons = @import("icons.zig");
const binds = @import("binds.zig");
const themes = @import("themes.zig");
const Settings = settings.Settings;

const face = gfx.Color.rgb(0xaeaeae);
const black = gfx.Color.rgb(0x000000);
const white = gfx.Color.rgb(0xffffff);
const dim = gfx.Color.rgb(0x505050);
const font = "Sans 10";
const font_small = "Sans 7";

pub const Mode = enum { paint, click };

/// What effect a click had.
pub const Result = struct {
    /// A value was changed -> redraw + the Save button lights up.
    changed: bool = false,
    /// A text field gained focus.
    focus: ?*settings.Text = null,
    /// The click did something that needs a redraw but changes no setting
    /// (scrolling a list).
    redraw: bool = false,
    /// A button of the key binding editor was pressed.
    bind: ?BindCmd = null,
};

/// What the Keyboard Shortcuts page asks the window to do.
pub const BindCmd = union(enum) {
    select: usize,
    add,
    edit,
    remove,
    ok,
    cancel,
    /// The next key chord typed becomes the combination.
    record,
};

/// The state of the key binding editor, owned by the window.
pub const BindUi = struct {
    sel: ?usize = null,
    editing: bool = false,
    /// Which entry is being edited; null = a new one.
    edit_index: ?usize = null,
    keys: settings.Text = .{},
    action: settings.Text = .{},
    /// The window layout the binding is for.
    layout: binds.Layout = .both,
    /// Waiting for a key chord.
    recording: bool = false,
    /// Why OK was refused (shown in the editor).
    message: [96:0]u8 = [_:0]u8{0} ** 96,

    pub fn setMessage(b: *BindUi, msg: []const u8) void {
        const n = @min(msg.len, b.message.len - 1);
        @memcpy(b.message[0..n], msg[0..n]);
        b.message[n] = 0;
    }
};

pub const max_fields = 8;

/// Context for a single pass over a page.
pub const Ctx = struct {
    mode: Mode,
    cv: ?*gfx.Canvas = null,
    /// Click position (only mode == .click).
    cx: i32 = 0,
    cy: i32 = 0,
    /// The text field that has the keyboard (for its cursor).
    focused: ?*settings.Text = null,
    icons: ?*const icons.Set = null,
    res: Result = .{},
    /// The text fields of the page in drawing order: Tab walks through them.
    fields: [max_fields]*settings.Text = undefined,
    nfields: usize = 0,

    fn hit(c: *const Ctx, x: i32, y: i32, w: i32, h: i32) bool {
        return c.mode == .click and c.cx >= x and c.cx < x + w and c.cy >= y and c.cy < y + h;
    }

    // ---- labels ---------------------------------------------------------

    /// WMFrame with a title: groove border starting half a line down, the
    /// title interrupting the top edge.
    pub fn frame(c: *Ctx, x: i32, y: i32, w: i32, h: i32, title: ?[:0]const u8) void {
        const cv = c.cv orelse return;
        const top: i32 = if (title != null) 7 else 0;
        cv.relief(x, y + top, w, h - top, .groove);
        if (title) |t| {
            const size = gfx.measureText(t, font);
            cv.fillRect(x + 8, y, size.w + 6, size.h, face);
            cv.drawText(t, x + 11, y, font, black);
        }
    }

    pub fn label(c: *Ctx, x: i32, y: i32, text: [:0]const u8) void {
        const cv = c.cv orelse return;
        cv.drawText(text, x, y, font, black);
    }

    pub fn hint(c: *Ctx, x: i32, y: i32, text: [:0]const u8) void {
        const cv = c.cv orelse return;
        cv.drawText(text, x, y, font, dim);
    }

    // ---- checkbox (WMCreateSwitchButton) --------------------------------

    pub fn checkbox(c: *Ctx, x: i32, y: i32, text: [:0]const u8, v: *bool) void {
        const box: i32 = 14;
        if (c.cv) |cv| {
            cv.fillRect(x, y, box, box, face);
            cv.relief(x, y, box, box, .sunken);
            if (v.*) cv.fillRect(x + 4, y + 4, box - 8, box - 8, black);
            cv.drawText(text, x + box + 8, y - 1, font, black);
        }
        const w = box + 8 + (if (c.mode == .click) gfx.measureText(text, font).w else 0);
        if (c.hit(x, y, w, box)) {
            v.* = !v.*;
            c.res.changed = true;
        }
    }

    // ---- radio ------------------------------------------------------------

    pub fn radio(c: *Ctx, x: i32, y: i32, text: [:0]const u8, selected: bool) bool {
        const r: i32 = 7;
        if (c.cv) |cv| {
            cv.fillRect(x, y, 2 * r, 2 * r, face);
            cv.relief(x, y, 2 * r, 2 * r, .sunken);
            if (selected) cv.fillCircle(x + r, y + r, 3, black);
            cv.drawText(text, x + 2 * r + 8, y - 1, font, black);
        }
        const w = 2 * r + 8 + (if (c.mode == .click) gfx.measureText(text, font).w else 0);
        if (c.hit(x, y, w, 2 * r)) {
            c.res.changed = true;
            return true;
        }
        return false;
    }

    // ---- a radio made of a picture (WBTOnOff image buttons) ---------------

    /// A 48x48 button showing icon `id` -- or, when no icon has been
    /// provided, the marked fallback -- pushed in when selected, with its
    /// text label under it.
    pub fn iconRadio(c: *Ctx, x: i32, y: i32, id: icons.Id, selected: bool) bool {
        const sp = icons.spec(id);
        const pad: i32 = 2;
        const bw = sp.w + 2 * pad;
        const bh = sp.h + 2 * pad;
        if (c.cv) |cv| {
            cv.fillRect(x, y, bw, bh, face);
            cv.relief(x, y, bw, bh, if (selected) .pushed else .raised);
            const off: i32 = if (selected) 1 else 0;
            if (c.icons) |set| {
                icons.draw(cv, set, id, x + pad + off, y + pad + off);
            } else {
                icons.drawFallback(cv, id, x + pad + off, y + pad + off);
            }
            const t = gfx.measureText(sp.label, font_small);
            cv.drawText(sp.label, x + @divTrunc(bw - t.w, 2), y + bh + 2, font_small, if (selected) black else dim);
        }
        if (c.hit(x, y, bw, bh)) {
            c.res.changed = true;
            return true;
        }
        return false;
    }

    // ---- stepper: [-] value [+] -----------------------------------------

    fn stepBtn(c: *Ctx, x: i32, y: i32, sym: [:0]const u8) bool {
        const s: i32 = 20;
        if (c.cv) |cv| {
            cv.fillRect(x, y, s, s, face);
            cv.relief(x, y, s, s, .raised);
            cv.drawTextCentered(sym, x + @divTrunc(s, 2), y + 2, font, black);
        }
        return c.hit(x, y, s, s);
    }

    /// Integer stepper; the label gets `lw` px.
    pub fn stepIntW(c: *Ctx, x: i32, y: i32, lw: i32, text: [:0]const u8, v: anytype, lo: i64, hi: i64, step: i64) void {
        c.label(x, y + 2, text);
        const bx = x + lw;
        if (c.stepBtn(bx, y, "-")) {
            v.* = @intCast(@max(lo, @as(i64, v.*) - step));
            c.res.changed = true;
        }
        if (c.cv) |cv| {
            var buf: [24:0]u8 = undefined;
            const s = std.fmt.bufPrintZ(&buf, "{d}", .{v.*}) catch "?";
            cv.fillRect(bx + 22, y, 52, 20, face);
            cv.relief(bx + 22, y, 52, 20, .sunken);
            cv.drawTextCentered(s, bx + 22 + 26, y + 2, font, black);
        }
        if (c.stepBtn(bx + 76, y, "+")) {
            v.* = @intCast(@min(hi, @as(i64, v.*) + step));
            c.res.changed = true;
        }
    }

    pub fn stepInt(c: *Ctx, x: i32, y: i32, text: [:0]const u8, v: anytype, lo: i64, hi: i64, step: i64) void {
        c.stepIntW(x, y, 190, text, v, lo, hi, step);
    }

    /// Fraction stepper (0.05..1.0), displayed as a percentage.
    pub fn stepFrac(c: *Ctx, x: i32, y: i32, text: [:0]const u8, v: *f64, step: f64) void {
        c.label(x, y + 2, text);
        const bx = x + 190;
        if (c.stepBtn(bx, y, "-")) {
            v.* = @max(0.05, @round((v.* - step) * 1000) / 1000);
            c.res.changed = true;
        }
        if (c.cv) |cv| {
            var buf: [24:0]u8 = undefined;
            const s = std.fmt.bufPrintZ(&buf, "{d:.0} %", .{v.* * 100}) catch "?";
            cv.fillRect(bx + 22, y, 52, 20, face);
            cv.relief(bx + 22, y, 52, 20, .sunken);
            cv.drawTextCentered(s, bx + 22 + 26, y + 2, font, black);
        }
        if (c.stepBtn(bx + 76, y, "+")) {
            v.* = @min(1.0, @round((v.* + step) * 1000) / 1000);
            c.res.changed = true;
        }
    }

    // ---- colour: preview + R/G/B steppers ----------------------------------

    pub fn colour(c: *Ctx, x: i32, y: i32, text: [:0]const u8, v: *u32) void {
        c.label(x, y + 2, text);
        const bx = x + 150;
        if (c.cv) |cv| {
            cv.fillRect(bx, y, 44, 20, gfx.Color.rgb(v.*));
            cv.relief(bx, y, 44, 20, .sunken);
        }
        const names = [_][:0]const u8{ "R", "G", "B" };
        inline for (names, 0..) |n, i| {
            const shift: u5 = @intCast(16 - 8 * i);
            const px = bx + 56 + @as(i32, @intCast(i)) * 96;
            c.label(px, y + 2, n);
            var ch: i64 = (v.* >> shift) & 0xff;
            if (c.stepBtn(px + 12, y, "-")) {
                ch = @max(0, ch - 16);
                v.* = (v.* & ~(@as(u32, 0xff) << shift)) | (@as(u32, @intCast(ch)) << shift);
                c.res.changed = true;
            }
            if (c.stepBtn(px + 34, y, "+")) {
                ch = @min(255, ch + 16);
                v.* = (v.* & ~(@as(u32, 0xff) << shift)) | (@as(u32, @intCast(ch)) << shift);
                c.res.changed = true;
            }
        }
        if (c.cv) |cv| {
            var buf: [16:0]u8 = undefined;
            const s = std.fmt.bufPrintZ(&buf, "#{x:0>6}", .{v.*}) catch "?";
            cv.drawText(s, bx + 56 + 3 * 96 - 6, y + 2, font, dim);
        }
    }

    // ---- text field ---------------------------------------------------------

    /// Where the visible part of `t` starts: the caret stays in view, so a
    /// long value scrolls and the end being typed at is what you see.
    fn visibleStart(t: *const settings.Text, fw: i32) usize {
        var buf: [settings.Text.capacity + 1:0]u8 = undefined;
        const n = @min(t.len, buf.len - 1);
        @memcpy(buf[0..n], t.get()[0..n]);
        buf[n] = 0;
        const caret = @min(t.pos, n);
        buf[caret] = 0; // measure up to the caret only
        var start: usize = 0;
        while (start < caret) {
            if (gfx.measureText(buf[start..caret :0], font).w <= fw - 14) break;
            start += 1;
        }
        return start;
    }

    pub fn textField(c: *Ctx, x: i32, y: i32, w: i32, text: [:0]const u8, t: *settings.Text) void {
        c.label(x, y + 4, text);
        const fx = x + 110;
        const fw = w - 110;
        if (c.nfields < max_fields) {
            c.fields[c.nfields] = t;
            c.nfields += 1;
        }
        const start = visibleStart(t, fw);
        if (c.cv) |cv| {
            cv.fillRect(fx, y, fw, 24, white);
            cv.relief(fx, y, fw, 24, .sunken);
            var buf: [settings.Text.capacity + 1:0]u8 = undefined;
            const n = @min(t.len, buf.len - 1);
            @memcpy(buf[0..n], t.get()[0..n]);
            buf[n] = 0;
            // Cut what does not fit on the right as well (the caret is always
            // inside what is kept, see visibleStart).
            var stop: usize = n;
            while (stop > start) {
                const saved = buf[stop];
                buf[stop] = 0;
                const wide = gfx.measureText(buf[start..stop :0], font).w;
                buf[stop] = saved;
                if (wide <= fw - 12) break;
                stop -= 1;
            }
            buf[stop] = 0;
            cv.drawText(buf[start..stop :0], fx + 5, y + 4, font, black);
            if (c.focused == t) {
                const caret = @min(t.pos, n);
                var tmp: [settings.Text.capacity + 1:0]u8 = undefined;
                @memcpy(tmp[0 .. caret - start], buf[start..caret]);
                tmp[caret - start] = 0;
                const tw = gfx.measureText(tmp[0 .. caret - start :0], font).w;
                cv.fillRect(fx + 5 + tw, y + 4, 1, 15, black);
            }
        }
        if (c.hit(fx, y, fw, 24)) {
            c.res.focus = t;
            // Put the caret where the click was.
            var tmp: [settings.Text.capacity + 1:0]u8 = undefined;
            const n = @min(t.len, tmp.len - 1);
            var i: usize = start;
            var pos: usize = n;
            while (i < n) : (i += 1) {
                @memcpy(tmp[0 .. i + 1 - start], t.get()[start .. i + 1]);
                tmp[i + 1 - start] = 0;
                const wid = gfx.measureText(tmp[0 .. i + 1 - start :0], font).w;
                if (fx + 5 + wid > c.cx) {
                    pos = i;
                    break;
                }
            }
            t.pos = pos;
        }
    }

    /// A push button. true when clicked.
    pub fn button(c: *Ctx, x: i32, y: i32, w: i32, text: [:0]const u8, enabled: bool) bool {
        if (c.cv) |cv| {
            cv.fillRect(x, y, w, 22, face);
            cv.relief(x, y, w, 22, .raised);
            cv.drawTextCentered(text, x + @divTrunc(w, 2), y + 3, font, if (enabled) black else dim);
        }
        return enabled and c.hit(x, y, w, 22);
    }

    /// A row of tabs over a page that has more than fits. `w` is shared out
    /// equally. true when the click chose another tab: the page function
    /// returns then, so the click does not reach the new tab's widgets.
    pub fn tabs(c: *Ctx, x: i32, y: i32, w: i32, labels: []const [:0]const u8, sel: *u8) bool {
        const h: i32 = 22;
        const n: i32 = @intCast(labels.len);
        const tw = @divTrunc(w, n);
        var changed = false;
        for (labels, 0..) |t, i| {
            const tx = x + @as(i32, @intCast(i)) * tw;
            const active = sel.* == i;
            if (c.cv) |cv| {
                cv.fillRect(tx, y, tw, h, face);
                cv.relief(tx, y, tw, h, if (active) .pushed else .raised);
                cv.drawTextCentered(t, tx + @divTrunc(tw, 2), y + 3, font, if (active) black else dim);
            }
            if (!active and c.hit(tx, y, tw, h)) {
                sel.* = @intCast(i);
                c.res.redraw = true;
                changed = true;
            }
        }
        return changed;
    }
};

// ---------------------------------------------------------------------------
// Pages. Origin (ox, oy) = top-left of the content box, about 520 x 231 px.
// ---------------------------------------------------------------------------

pub fn focus(c: *Ctx, ox: i32, oy: i32, s: *Settings) void {
    c.frame(ox + 20, oy + 10, 480, 126, "Focus");
    c.checkbox(ox + 40, oy + 34, "Focus follows mouse (sloppy focus)", &s.focus_follows_mouse);
    c.hint(ox + 40, oy + 54, "Focus changes as soon as the mouse pointer enters a window.");
    c.hint(ox + 40, oy + 70, "Off: focus only via click or keyboard shortcut.");
    c.checkbox(ox + 40, oy + 96, "New windows take the focus", &s.focus_new_windows);
    c.hint(ox + 40, oy + 114, "Off: a new window opens in the background.");

    c.frame(ox + 20, oy + 144, 480, 88, "Scrolling");
    c.label(ox + 40, oy + 168, "Center focused column:");
    var m = s.center_focused_column;
    if (c.radio(ox + 40, oy + 192, "on overflow", m == .on_overflow)) m = .on_overflow;
    if (c.radio(ox + 190, oy + 192, "always", m == .always)) m = .always;
    if (c.radio(ox + 300, oy + 192, "never", m == .never)) m = .never;
    s.center_focused_column = m;
}

/// Window Handling: three tabs. The layout and where a classic window opens;
/// what only the strip has; Window Maker's title bar.
pub fn windowHandling(c: *Ctx, ox: i32, oy: i32, s: *Settings, tab: *u8) void {
    if (c.tabs(ox + 20, oy + 2, 480, &.{ "Layout", "Scrolling", "Title Bars", "Maximize" }, tab)) return;
    switch (tab.*) {
        0 => {
            c.frame(ox + 20, oy + 32, 480, 62, "Window layout");
            var wl = s.window_layout;
            if (c.radio(ox + 40, oy + 54, "classic: every window floats, like Window Maker", wl == .classic)) wl = .classic;
            if (c.radio(ox + 40, oy + 74, "scrolling: a strip of columns (niri style)", wl == .scrolling)) wl = .scrolling;
            s.window_layout = wl;

            c.frame(ox + 20, oy + 100, 480, 110, "Classic layout");
            c.label(ox + 40, oy + 120, "New windows open:");
            var wp = s.window_placement;
            if (c.radio(ox + 40, oy + 142, "automatic", wp == .auto)) wp = .auto;
            if (c.radio(ox + 190, oy + 142, "smart", wp == .smart)) wp = .smart;
            if (c.radio(ox + 330, oy + 142, "cascade", wp == .cascade)) wp = .cascade;
            if (c.radio(ox + 40, oy + 162, "random", wp == .random)) wp = .random;
            if (c.radio(ox + 190, oy + 162, "centered", wp == .center)) wp = .center;
            if (c.radio(ox + 330, oy + 162, "manual", wp == .manual)) wp = .manual;
            s.window_placement = wp;
            c.checkbox(ox + 40, oy + 186, "Draw a border around windows", &s.classic_border);
            c.hint(ox + 20, oy + 214, "Keys can be bound for one layout: Keyboard Shortcuts, \"Active in\".");
        },
        1 => {
            c.frame(ox + 20, oy + 32, 480, 76, "New Windows");
            c.label(ox + 40, oy + 52, "Placement:");
            var nw = s.new_window;
            if (c.radio(ox + 40, oy + 72, "new column on right", nw == .new_column)) nw = .new_column;
            if (c.radio(ox + 250, oy + 72, "stack in column", nw == .stack)) nw = .stack;
            s.new_window = nw;
            c.checkbox(ox + 40, oy + 92, "Animate windows (opening, moving)", &s.animations);

            c.frame(ox + 20, oy + 114, 480, 100, "Gaps & Sizes");
            c.stepInt(ox + 40, oy + 136, "Gap between windows:", &s.gap, 0, 64, 1);
            c.stepInt(ox + 40, oy + 162, "Gap to screen edge:", &s.outer_gap, 0, 64, 1);
            c.stepInt(ox + 40, oy + 188, "Minimum window size (px):", &s.min_window_size, 40, 600, 10);
        },
        2 => {
            c.frame(ox + 20, oy + 32, 480, 100, "Window frame");
            c.checkbox(ox + 40, oy + 54, "Title bar on every window (miniaturize and close buttons)", &s.titlebar);
            c.checkbox(ox + 40, oy + 76, "Resize bar under floating windows", &s.resizebar);
            c.label(ox + 40, oy + 100, "Title text:");
            var tj = s.title_justify;
            if (c.radio(ox + 130, oy + 101, "left", tj == .left)) tj = .left;
            if (c.radio(ox + 220, oy + 101, "center", tj == .center)) tj = .center;
            if (c.radio(ox + 330, oy + 101, "right", tj == .right)) tj = .right;
            s.title_justify = tj;

            c.frame(ox + 20, oy + 138, 480, 76, "Sizes (px)");
            c.stepIntW(ox + 34, oy + 160, 100, "Clearance:", &s.title_clearance, 0, 32, 1);
            c.stepIntW(ox + 264, oy + 160, 100, "Min height:", &s.title_min_height, 0, 200, 1);
            c.stepIntW(ox + 34, oy + 184, 100, "Max height:", &s.title_max_height, 0, 10000, 50);
            c.stepIntW(ox + 264, oy + 184, 100, "Grab margin:", &s.grab_margin, 0, 32, 1);
        },
        else => {
            c.frame(ox + 20, oy + 32, 480, 106, "Dragging a maximized window");
            var dm = s.drag_maximized_window;
            if (c.radio(ox + 40, oy + 54, "move it, it stays maximized", dm == .move)) dm = .move;
            if (c.radio(ox + 40, oy + 74, "give it its old size again", dm == .restore_geometry)) dm = .restore_geometry;
            if (c.radio(ox + 40, oy + 94, "keep the size, no longer maximized", dm == .unmaximize)) dm = .unmaximize;
            if (c.radio(ox + 40, oy + 114, "do not move it", dm == .no_move)) dm = .no_move;
            s.drag_maximized_window = dm;

            c.frame(ox + 20, oy + 144, 480, 70, "Half maximized windows");
            c.checkbox(ox + 40, oy + 166, "Same half again: move to the next monitor", &s.move_half_maximized_between_screens);
            c.checkbox(ox + 40, oy + 188, "Combine halves and quarters (alternative)", &s.alternative_half_maximized);
        },
    }
}

pub fn workspace(c: *Ctx, ox: i32, oy: i32, s: *Settings) void {
    c.frame(ox + 14, oy + 6, 492, 116, "Workspaces");
    c.stepInt(ox + 34, oy + 28, "Number of workspaces:", &s.workspace_count, 1, settings.max_workspaces, 1);
    c.textField(ox + 34, oy + 54, 452, "Names:", &s.workspace_names);
    c.hint(ox + 34, oy + 82, "Comma separated; shown in the Clip and the menu. Empty = no name.");
    c.checkbox(ox + 34, oy + 98, "Next on the last workspace wraps around to the first", &s.workspace_wrap);

    c.frame(ox + 14, oy + 128, 492, 104, "Columns");
    c.stepFrac(ox + 34, oy + 150, "Default width:", &s.default_column_width, 0.05);
    c.stepFrac(ox + 34, oy + 176, "Step size (Wider / Narrower):", &s.width_step, 0.05);
    c.textField(ox + 34, oy + 202, 452, "Presets:", &s.width_presets);
}

pub const theme_rows = 4;
const theme_row_h = 16;

/// One line of the theme list: "(none)", an installed theme, or the theme
/// the file names that is not installed (so what is selected is always visible).
const ThemeRow = struct {
    label: []const u8,
    /// null for "(none)" and for a theme that is not installed.
    colours: ?[3]u32 = null,
    missing: bool = false,
};

fn themeRowCount(s: *const Settings, list: *const themes.List) usize {
    const cur = std.mem.trim(u8, s.theme.get(), " \t");
    const extra: usize = if (cur.len > 0 and list.find(cur) == null) 1 else 0;
    return 1 + list.len + extra;
}

fn themeRow(s: *const Settings, list: *const themes.List, i: usize) ThemeRow {
    if (i == 0) return .{ .label = "(none)" };
    if (i - 1 < list.len) {
        const t = &list.items[i - 1];
        return .{ .label = t.name(), .colours = .{ t.focused, t.unfocused, t.floating } };
    }
    return .{ .label = std.mem.trim(u8, s.theme.get(), " \t"), .missing = true };
}

/// How far the theme list can scroll.
pub fn themeMaxScroll(n: usize) i32 {
    if (n <= theme_rows) return 0;
    return @intCast(n - theme_rows);
}

pub fn appearance(c: *Ctx, ox: i32, oy: i32, s: *Settings, list: *const themes.List, scroll: *i32, tab: *u8) void {
    if (c.tabs(ox + 14, oy + 2, 492, &.{ "Window Border", "Title Bar", "Theme" }, tab)) return;
    switch (tab.*) {
        0 => {
            c.frame(ox + 14, oy + 32, 492, 126, "Window Frame");
            c.stepInt(ox + 34, oy + 54, "Border width (px):", &s.border_width, 0, 16, 1);
            c.colour(ox + 34, oy + 80, "Focused:", &s.border_focused);
            c.colour(ox + 34, oy + 106, "Unfocused:", &s.border_unfocused);
            c.colour(ox + 34, oy + 132, "Floating:", &s.border_floating);

            // The three frames as they look with the colours above (live preview).
            c.frame(ox + 14, oy + 164, 492, 52, "Preview");
            if (c.cv) |cv| {
                const names = [_][:0]const u8{ "focused", "unfocused", "floating" };
                const cols = [_]u32{ s.border_focused, s.border_unfocused, s.border_floating };
                const bw: i32 = @max(1, @min(4, s.border_width));
                for (cols, 0..) |col, i| {
                    const px = ox + 34 + @as(i32, @intCast(i)) * 152;
                    const py = oy + 184;
                    cv.fillRect(px, py, 140, 24, gfx.Color.rgb(col));
                    cv.fillRect(px + bw, py + bw, 140 - 2 * bw, 24 - 2 * bw, gfx.Color.rgb(0x282828));
                    cv.drawTextCentered(names[i], px + 70, py + 5, font_small, gfx.Color.rgb(0xd4d4d4));
                }
            }
        },
        1 => {
            // Window Maker's FTitleBack/FTitleColor, PTitleBack/PTitleColor,
            // UTitleBack/UTitleColor and ResizebarBack.
            c.frame(ox + 14, oy + 32, 492, 190, "Title bar (owner: the window whose dialog has the focus)");
            c.colour(ox + 34, oy + 54, "Focused back:", &s.title_focused_back);
            c.colour(ox + 34, oy + 78, "Focused text:", &s.title_focused_text);
            c.colour(ox + 34, oy + 102, "Owner back:", &s.title_pfocused_back);
            c.colour(ox + 34, oy + 126, "Owner text:", &s.title_pfocused_text);
            c.colour(ox + 34, oy + 150, "Unfocused back:", &s.title_unfocused_back);
            c.colour(ox + 34, oy + 174, "Unfocused text:", &s.title_unfocused_text);
            c.colour(ox + 34, oy + 198, "Resize bar:", &s.resizebar_back);
        },
        else => appearanceTheme(c, ox, oy, s, list, scroll),
    }
}

fn appearanceTheme(c: *Ctx, ox: i32, oy: i32, s: *Settings, list: *const themes.List, scroll: *i32) void {
    // ---- Theme: the installed themes, one click to choose --------------------
    c.frame(ox + 14, oy + 32, 492, 100, "Theme");
    const lx = ox + 30;
    const ly = oy + 58;
    const lw = 300;
    const lh = theme_rows * theme_row_h + 4;
    const n = themeRowCount(s, list);
    scroll.* = std.math.clamp(scroll.*, 0, themeMaxScroll(n));

    const cur = std.mem.trim(u8, s.theme.get(), " \t");
    if (c.cv) |cv| {
        cv.fillRect(lx, ly, lw, lh, white);
        cv.relief(lx, ly, lw, lh, .sunken);
        var i: usize = 0;
        while (i < theme_rows) : (i += 1) {
            const idx: usize = @as(usize, @intCast(scroll.*)) + i;
            if (idx >= n) break;
            const row = themeRow(s, list, idx);
            const y = ly + 2 + @as(i32, @intCast(i)) * theme_row_h;
            const selected = if (idx == 0) cur.len == 0 else std.mem.eql(u8, row.label, cur);
            if (selected) cv.fillRect(lx + 2, y, lw - 4, theme_row_h, gfx.Color.rgb(0x3a3a6a));
            const fg = if (selected) white else if (row.missing) dim else black;
            var nb: [72]u8 = undefined;
            cv.drawText(clipText(&nb, row.label, 30), lx + 6, y, font, fg);
            if (row.missing) cv.drawText("(not installed)", lx + lw - 100, y, font_small, fg);
            if (row.colours) |cols| {
                for (cols, 0..) |col, k| {
                    const sx = lx + lw - 62 + @as(i32, @intCast(k)) * 18;
                    cv.fillRect(sx, y + 2, 14, 12, gfx.Color.rgb(col));
                    cv.relief(sx, y + 2, 14, 12, .sunken);
                }
            }
        }
    }
    if (c.hit(lx, ly, lw, lh)) {
        const row: usize = @intCast(@divTrunc(c.cy - ly - 2, theme_row_h));
        const idx = @as(usize, @intCast(scroll.*)) + row;
        if (row < theme_rows and idx < n) {
            const picked = themeRow(s, list, idx);
            if (idx == 0) {
                s.theme.clear();
            } else if (!picked.missing) {
                s.theme.set(picked.label);
            }
            c.res.changed = true;
        }
    }

    const bx = lx + lw + 4;
    if (c.stepBtn(bx, ly, "^") and scroll.* > 0) {
        scroll.* -= 1;
        c.res.redraw = true;
    }
    if (c.stepBtn(bx, ly + lh - 20, "v") and scroll.* < themeMaxScroll(n)) {
        scroll.* += 1;
        c.res.redraw = true;
    }

    // The three frames as they look with the colours above (live preview).
    if (c.cv) |cv| {
        const names = [_][:0]const u8{ "focused", "unfocused", "floating" };
        const cols = [_]u32{ s.border_focused, s.border_unfocused, s.border_floating };
        const bw: i32 = @max(1, @min(4, s.border_width));
        for (cols, 0..) |col, i| {
            const py = ly + @as(i32, @intCast(i)) * 22;
            const px = ox + 374;
            cv.fillRect(px, py, 116, 20, gfx.Color.rgb(col));
            cv.fillRect(px + bw, py + bw, 116 - 2 * bw, 20 - 2 * bw, gfx.Color.rgb(0x282828));
            cv.drawTextCentered(names[i], px + 58, py + 3, font_small, gfx.Color.rgb(0xd4d4d4));
        }
    }
    if (c.cv) |cv| {
        cv.drawText("Themes/NAME.lua. A colour set below theme() in config.lua wins.", ox + 92, oy + 41, font_small, dim);
    }
}


pub fn mouse(c: *Ctx, ox: i32, oy: i32, s: *Settings) void {
    c.frame(ox + 20, oy + 14, 480, 108, "Mouse Modifier");
    c.label(ox + 40, oy + 38, "Move (left button) / resize (right button) while holding:");
    if (s.mouse_mod.raw) {
        c.hint(ox + 40, oy + 70, "A custom value in config.lua (e.g. with Mod3/Mod5).");
        c.hint(ox + 40, oy + 90, "It is kept exactly as it is and will not be overwritten.");
    } else {
        c.checkbox(ox + 40, oy + 66, "Super", &s.mouse_mod.super);
        c.checkbox(ox + 140, oy + 66, "Alt", &s.mouse_mod.alt);
        c.checkbox(ox + 220, oy + 66, "Ctrl", &s.mouse_mod.ctrl);
        c.checkbox(ox + 310, oy + 66, "Shift", &s.mouse_mod.shift);
        if (!s.mouse_mod.any()) c.hint(ox + 40, oy + 92, "Select at least one modifier.");
    }

    c.frame(ox + 20, oy + 134, 480, 106, "Floating Windows");
    c.stepInt(ox + 40, oy + 158, "Drag threshold to float (px):", &s.drag_threshold, 0, 200, 4);
    c.stepFrac(ox + 40, oy + 188, "New floating window size:", &s.floating_size, 0.05);
    c.checkbox(ox + 40, oy + 216, "Snap to screen edges", &s.window_snapping);
    c.checkbox(ox + 270, oy + 216, "Top edge maximizes", &s.snap_top_maximizes);
}

/// WPrefs' "Miscellaneous Ergonomic Preferences" holds the default
/// applications in wmaker-wl.
pub fn ergonomic(c: *Ctx, ox: i32, oy: i32, s: *Settings) void {
    c.frame(ox + 20, oy + 14, 480, 132, "Default Applications");
    c.textField(ox + 40, oy + 40, 440, "Terminal:", &s.terminal);
    c.textField(ox + 40, oy + 72, 440, "Launcher:", &s.launcher);
    c.textField(ox + 40, oy + 104, 440, "Browser:", &s.browser);
    c.hint(ox + 40, oy + 158, "A program and its arguments, separated by spaces (no shell).");
    c.hint(ox + 40, oy + 176, "Started by the spawn_terminal / spawn_launcher / spawn_browser keys.");
}

/// Dock and Clip.
pub fn docks(c: *Ctx, ox: i32, oy: i32, s: *Settings) void {
    // ---- Dock ---------------------------------------------------------------
    c.frame(ox + 12, oy + 6, 252, 226, "Dock");
    c.checkbox(ox + 28, oy + 28, "Show the Dock", &s.dock_enabled);
    c.label(ox + 28, oy + 50, "Edge of the screen:");
    var e = s.dock_edge;
    if (c.iconRadio(ox + 48, oy + 70, .dock_left, e == .left)) e = .left;
    if (c.iconRadio(ox + 136, oy + 70, .dock_right, e == .right)) e = .right;
    s.dock_edge = e;
    c.stepIntW(ox + 28, oy + 144, 130, "From the top (px):", &s.dock_offset, 0, 4000, 10);
    c.stepIntW(ox + 28, oy + 168, 130, "Tile size (px):", &s.dock_size, settings.min_dock_size, settings.max_dock_size, 8);
    c.checkbox(ox + 28, oy + 194, "Keep on top of windows", &s.dock_on_top);
    c.checkbox(ox + 28, oy + 214, "Keep windows out from under it", &s.dock_reserve_space);

    // ---- Clip ---------------------------------------------------------------
    c.frame(ox + 272, oy + 6, 238, 226, "Clip");
    c.checkbox(ox + 288, oy + 28, "Show the Clip", &s.clip_enabled);
    c.label(ox + 288, oy + 50, "Corner of the screen:");
    var k = s.clip_corner;
    if (c.iconRadio(ox + 282, oy + 70, .clip_top_left, k == .top_left)) k = .top_left;
    if (c.iconRadio(ox + 336, oy + 70, .clip_top_right, k == .top_right)) k = .top_right;
    if (c.iconRadio(ox + 390, oy + 70, .clip_bottom_left, k == .bottom_left)) k = .bottom_left;
    if (c.iconRadio(ox + 444, oy + 70, .clip_bottom_right, k == .bottom_right)) k = .bottom_right;
    s.clip_corner = k;
    c.checkbox(ox + 288, oy + 160, "Keep on top of windows", &s.clip_on_top);
    c.checkbox(ox + 288, oy + 184, "Start collapsed", &s.clip_collapsed);
}

/// WPrefs' "Other Configurations": session and compatibility switches, and
/// the behaviour switches of the Dock and the Clip that did not fit on the
/// Docks page.
pub fn configurations(c: *Ctx, ox: i32, oy: i32, s: *Settings) void {
    c.frame(ox + 20, oy + 8, 480, 126, "Session & Compatibility");
    c.checkbox(ox + 40, oy + 32, "Start the DockApps marked autolaunch on launch", &s.enable_dockapps);
    c.checkbox(ox + 40, oy + 54, "Run the autostart script on launch", &s.enable_autostart);
    c.checkbox(ox + 40, oy + 76, "Also read Window Maker's files (~/GNUstep/...)", &s.enable_wmaker_compat);
    c.hint(ox + 40, oy + 100, "Files in ~/.config/wmaker-wl always take precedence over those.");
    c.hint(ox + 40, oy + 116, "Autostart and autolaunch only run when wmaker-wl starts.");

    c.frame(ox + 20, oy + 142, 480, 90, "Dock & Clip behaviour");
    c.checkbox(ox + 40, oy + 166, "Dock: raise under pointer", &s.dock_auto_raise);
    c.checkbox(ox + 40, oy + 188, "Dock: one click starts", &s.dock_single_click);
    c.checkbox(ox + 40, oy + 210, "Dock: remember tiles", &s.dock_save_state);
    c.checkbox(ox + 250, oy + 166, "Clip: fold when pointer leaves", &s.clip_auto_collapse);
    c.checkbox(ox + 250, oy + 188, "Clip: raise under pointer", &s.clip_auto_raise);
    c.checkbox(ox + 250, oy + 210, "Clip: wheel switches workspace", &s.clip_scroll_workspaces);
}

/// Fonts: the Pango descriptions the compositor draws window titles, menus and
/// the Clip with.
pub fn fonts(c: *Ctx, ox: i32, oy: i32, s: *Settings) void {
    c.frame(ox + 20, oy + 10, 480, 164, "Fonts");
    c.textField(ox + 40, oy + 34, 440, "Window title:", &s.font_window_title);
    c.textField(ox + 40, oy + 66, 440, "Menu title:", &s.font_menu_title);
    c.textField(ox + 40, oy + 98, 440, "Menu rows:", &s.font_menu);
    c.textField(ox + 40, oy + 130, 440, "Clip:", &s.font_dock);
    c.hint(ox + 40, oy + 184, "A Pango font description, e.g. \"Sans Bold 10\" or \"Serif 12\".");
    c.hint(ox + 40, oy + 202, "An unknown family falls back to the default font.");
}

/// A section that has no counterpart (yet): the reason, not dead controls.
pub fn unavailable(c: *Ctx, ox: i32, oy: i32, headline: [:0]const u8, text: [:0]const u8) void {
    c.frame(ox + 20, oy + 14, 480, 200, null);
    c.label(ox + 40, oy + 34, headline);
    c.hint(ox + 40, oy + 66, text);
}

// ---- Keyboard shortcuts: the list, and an editor for one entry ----------------

pub const bind_rows = 8;
const bind_row_h = 17;

/// How far the list can scroll.
pub fn bindMaxScroll(n: usize) i32 {
    if (n <= bind_rows) return 0;
    return @intCast(n - bind_rows);
}

fn clipText(buf: []u8, s: []const u8, max_chars: usize) [:0]const u8 {
    var end = @min(s.len, max_chars);
    // Never cut a UTF-8 sequence in half.
    while (end > 0 and end < s.len and (s[end] & 0xC0) == 0x80) end -= 1;
    const cut = end < s.len;
    const keep = if (cut and end >= 3) end - 3 else end;
    const n = @min(keep, buf.len - 4);
    @memcpy(buf[0..n], s[0..n]);
    var len = n;
    if (cut) {
        @memcpy(buf[len..][0..3], "...");
        len += 3;
    }
    buf[len] = 0;
    return buf[0..len :0];
}

pub fn shortcuts(
    c: *Ctx,
    ox: i32,
    oy: i32,
    list: []const binds.Entry,
    computed: usize,
    scroll: *i32,
    ui: *BindUi,
    s: *Settings,
) void {
    if (ui.editing) {
        bindEditor(c, ox, oy, ui);
        return;
    }

    c.hint(ox + 20, oy + 4, "* = from your config.lua. A tag at the right: the binding is for that window layout only.");

    const lx = ox + 20;
    const ly = oy + 22;
    const lw = 458;
    const lh = bind_rows * bind_row_h + 4;
    const max_scroll = bindMaxScroll(list.len);
    scroll.* = std.math.clamp(scroll.*, 0, max_scroll);

    if (c.cv) |cv| {
        cv.fillRect(lx, ly, lw, lh, white);
        cv.relief(lx, ly, lw, lh, .sunken);
        var i: usize = 0;
        while (i < bind_rows) : (i += 1) {
            const idx: usize = @as(usize, @intCast(scroll.*)) + i;
            if (idx >= list.len) break;
            const e = list[idx];
            const y = ly + 2 + @as(i32, @intCast(i)) * bind_row_h;
            const selected = ui.sel != null and ui.sel.? == idx;
            if (selected) cv.fillRect(lx + 2, y, lw - 4, bind_row_h, gfx.Color.rgb(0x3a3a6a));
            const fg = if (selected) white else black;
            var b1: [64]u8 = undefined;
            var b2: [96]u8 = undefined;
            if (e.user) cv.drawText("*", lx + 4, y, font, fg);
            cv.drawText(clipText(&b1, e.combo, 24), lx + 16, y, font, fg);
            cv.drawText(clipText(&b2, e.action, 36), lx + 200, y, font, if (selected) white else if (e.user) black else dim);
            // The layout the binding is limited to (nothing: active in both).
            if (e.layout != .both) {
                const tag = e.layout.label();
                const t = gfx.measureText(tag, font_small);
                cv.drawText(tag, lx + lw - 8 - t.w, y + 2, font_small, if (selected) white else dim);
            }
        }
        if (list.len == 0) cv.drawText("(no key bindings)", lx + 16, ly + 4, font, dim);
    }

    // Click on a row selects it.
    if (c.hit(lx, ly, lw, lh)) {
        const row: usize = @intCast(@divTrunc(c.cy - ly - 2, bind_row_h));
        const idx = @as(usize, @intCast(scroll.*)) + row;
        if (row < bind_rows and idx < list.len) c.res.bind = .{ .select = idx };
    }

    // Scroll buttons.
    const bx = lx + lw + 4;
    if (c.stepBtn(bx, ly, "^") and scroll.* > 0) {
        scroll.* -= 1;
        c.res.redraw = true;
    }
    if (c.stepBtn(bx, ly + lh - 20, "v") and scroll.* < max_scroll) {
        scroll.* += 1;
        c.res.redraw = true;
    }
    if (c.cv) |cv| {
        if (list.len > bind_rows) {
            var buf: [32:0]u8 = undefined;
            const t = std.fmt.bufPrintZ(&buf, "{d}/{d}", .{ scroll.* + 1, list.len }) catch "";
            cv.drawText(t, bx - 4, ly + 28, font_small, dim);
        }
    }

    // Buttons under the list.
    const by = ly + lh + 6;
    const has_sel = ui.sel != null and ui.sel.? < list.len;
    if (c.button(lx, by, 74, "Add...", true)) c.res.bind = .add;
    if (c.button(lx + 82, by, 74, "Edit...", has_sel)) c.res.bind = .edit;
    if (c.button(lx + 164, by, 74, "Remove", has_sel)) c.res.bind = .remove;

    // Which layout the keys are translated with.
    const ry = by + 32;
    c.label(lx, ry, "Keys follow:");
    var bl = s.bind_layout;
    if (c.radio(lx + 100, ry + 1, "the active layout", bl == -1)) bl = -1;
    inline for (.{ 0, 1, 2, 3 }) |n| {
        const label = switch (n) {
            0 => "layout 1",
            1 => "2",
            2 => "3",
            else => "4",
        };
        const rx: i32 = lx + 270 + (if (n == 0) 0 else 92 + (n - 1) * 40);
        if (c.radio(rx, ry + 1, label, bl == n)) bl = n;
    }
    s.bind_layout = bl;

    // Binds made by code the list cannot read: they work, they just are not here.
    if (computed > 0) {
        if (c.cv) |cv| {
            var buf: [112:0]u8 = undefined;
            const t = std.fmt.bufPrintZ(
                &buf,
                "{d} line{s} in config.lua make{s} more binds (loops, computed keys): not listed here, kept as they are.",
                .{ computed, if (computed == 1) "" else "s", if (computed == 1) "s" else "" },
            ) catch "";
            cv.drawText(t, lx, ry + 24, font_small, dim);
        }
    }
}

fn bindEditor(c: *Ctx, ox: i32, oy: i32, ui: *BindUi) void {
    c.frame(ox + 20, oy + 8, 478, 220, if (ui.edit_index == null) "New key binding" else "Edit key binding");

    // The keys: a field you can type in, or fill by pressing the keys.
    c.textField(ox + 36, oy + 34, 340, "Keys:", &ui.keys);
    if (c.button(ox + 384, oy + 34, 100, if (ui.recording) "Press keys..." else "Record", true)) {
        c.res.bind = .record;
    }
    c.hint(ox + 36, oy + 62, "e.g. Super+Shift+q, Ctrl+Alt+Delete, Super+ü (Record fills this in)");

    c.textField(ox + 36, oy + 90, 448, "Action:", &ui.action);
    c.hint(ox + 36, oy + 118, "close, focus_left, minimize, workspace 2, spawn foot -e htop, shell ... (docs/WMPREFS.md)");

    // Window Maker has one layout; wmaker-wl has two, and a key can mean something in each.
    c.label(ox + 36, oy + 144, "Active in:");
    var l = ui.layout;
    if (c.radio(ox + 120, oy + 145, "both layouts", l == .both)) l = .both;
    if (c.radio(ox + 246, oy + 145, "scrolling only", l == .scrolling)) l = .scrolling;
    if (c.radio(ox + 376, oy + 145, "classic only", l == .classic)) l = .classic;
    ui.layout = l;

    if (ui.message[0] != 0) {
        if (c.cv) |cv| cv.drawText(&ui.message, ox + 36, oy + 170, font, gfx.Color.rgb(0x8a1010));
    }
    if (c.button(ox + 330, oy + 196, 74, "OK", true)) c.res.bind = .ok;
    if (c.button(ox + 410, oy + 196, 74, "Cancel", true)) c.res.bind = .cancel;
}
