// SPDX-License-Identifier: GPL-3.0
//
// wlprefs settings layer: read, edit and write wmaker-wl's config.lua.
//
// Deliberately free of Wayland and cairo, so it can be tested in isolation.
// It mirrors src/config.zig of the compositor rule for rule (what counts as
// a valid value, the ranges), because "what wlprefs shows" has to be exactly
// "what the compositor will use". It does not run the Lua script: it reads
// the lines of the shape `key = literal` and `theme("name")` (lualine.zig),
// and a value that is computed (`gap = base * 2`) is left alone.
//
// SAVING NEVER REGENERATES THE FILE. `render()` takes the text that is on
// disk and changes only the lines of keys the user actually changed:
//
//   * every other byte stays: comments, blank lines, `bind`/`unbind`, loops
//     and helpers, keys this program does not know, the user's own
//     formatting, CRLF endings;
//   * a changed key keeps its position, indentation and trailing comment;
//   * a key that is not in the file yet is appended at the end, but only if
//     it differs from the default (a minimal config stays minimal);
//   * a value wlprefs cannot represent (e.g. `mouse_mod = "Super+Mod5"`, or
//     a computed one) is never touched unless the user changes it.
//
// "Changed" is decided against `base`, the settings as they were when the
// file was read. Because the caller re-reads the file right before saving
// (window.zig), an edit made to the file by hand in the meantime survives
// as long as the GUI did not change that same key.

const std = @import("std");

pub const max_workspaces = 16;

/// wmaker-wl's own default config, embedded at build time (build.zig). The
/// defaults below are *this file*, not a copy of it: a default changed in
/// the compositor changes here with the next build.
pub const default_config_text = @embedFile("default_config.lua");

pub const CenterMode = enum { on_overflow, always, never };
pub const NewWindowMode = enum { new_column, stack };
/// `window_layout`: every window floats (like Window Maker), or the strip of columns.
pub const WindowLayout = enum { scrolling, classic };
/// `window_placement` (the classic layout; Window Maker's WindowPlacement).
pub const WindowPlacement = enum { auto, smart, cascade, random, center, manual };
/// `drag_maximized_window` (Window Maker's DragMaximizedWindow).
pub const DragMaximized = enum { move, restore_geometry, unmaximize, no_move };
pub const TitleJustify = enum { left, center, right };

/// The colour keys (`#rrggbb` in the file, a number here).
pub const colour_keys = .{
    "border_focused",       "border_unfocused",     "border_floating",
    "title_focused_back",   "title_focused_text",   "title_pfocused_back",
    "title_pfocused_text",  "title_unfocused_back", "title_unfocused_text",
    "resizebar_back",
};
/// The font keys (Pango descriptions).
pub const font_keys = .{ "font_menu_title", "font_menu", "font_dock", "font_window_title" };
/// Allowed `dock_size` (the same range as config.zig).
pub const min_dock_size: i32 = 16;
pub const max_dock_size: i32 = 256;

pub const DockEdge = enum { left, right };
pub const ClipCorner = enum { top_left, top_right, bottom_left, bottom_right };
pub const SubmenuAlign = enum { right, left };

/// `mouse_mod`: any combination of the four common modifiers. `raw` marks a
/// value the GUI cannot show faithfully (Mod3/Mod5, or something that does
/// not parse): the line is then left alone unless the user edits it.
pub const MouseMods = struct {
    super: bool = true,
    alt: bool = false,
    ctrl: bool = false,
    shift: bool = false,
    raw: bool = false,

    pub fn any(m: MouseMods) bool {
        return m.super or m.alt or m.ctrl or m.shift;
    }

    /// Same tokens as config.zig's parseMods. null if nothing valid.
    pub fn parse(s: []const u8) ?MouseMods {
        var m: MouseMods = .{ .super = false };
        var seen = false;
        var it = std.mem.tokenizeScalar(u8, s, '+');
        while (it.next()) |tok| {
            const t = std.mem.trim(u8, tok, " \t");
            if (t.len == 0) continue;
            seen = true;
            const eq = std.ascii.eqlIgnoreCase;
            if (eq(t, "super") or eq(t, "mod4") or eq(t, "logo")) {
                m.super = true;
            } else if (eq(t, "shift")) {
                m.shift = true;
            } else if (eq(t, "ctrl") or eq(t, "control")) {
                m.ctrl = true;
            } else if (eq(t, "alt") or eq(t, "mod1")) {
                m.alt = true;
            } else if (eq(t, "mod3") or eq(t, "mod5") or eq(t, "altgr")) {
                m.raw = true; // valid for the compositor, not for this GUI
            } else return null;
        }
        return if (seen) m else null;
    }

    pub fn format(m: MouseMods, out: []u8) ?[]const u8 {
        if (m.raw or !m.any()) return null;
        var w: std.Io.Writer = .fixed(out);
        var first = true;
        inline for (.{ .{ "Super", "super" }, .{ "Ctrl", "ctrl" }, .{ "Alt", "alt" }, .{ "Shift", "shift" } }) |p| {
            if (@field(m, p[1])) {
                if (!first) w.writeByte('+') catch return null;
                w.writeAll(p[0]) catch return null;
                first = false;
            }
        }
        return w.buffered();
    }
};

/// A small inline text buffer: no allocator, suitable for a GUI field.
pub const Text = struct {
    pub const capacity = 256;
    buf: [capacity]u8 = undefined,
    len: usize = 0,
    /// The caret: a byte index, 0..len. Not part of the value.
    pos: usize = 0,

    pub fn set(t: *Text, s: []const u8) void {
        t.len = @min(s.len, t.buf.len);
        @memcpy(t.buf[0..t.len], s[0..t.len]);
        t.pos = t.len;
    }

    pub fn get(t: *const Text) []const u8 {
        return t.buf[0..t.len];
    }

    /// Typing at the caret. Refuses what a config line cannot hold: control
    /// characters. Quotes and backslashes are fine: they are escaped when the
    /// value is written as a Lua string.
    pub fn append(t: *Text, ch: u8) void {
        if (t.len >= t.buf.len) return;
        if (ch < 0x20 or ch == 0x7f) return;
        const p = @min(t.pos, t.len);
        std.mem.copyBackwards(u8, t.buf[p + 1 .. t.len + 1], t.buf[p..t.len]);
        t.buf[p] = ch;
        t.len += 1;
        t.pos = p + 1;
    }

    /// Backspace: the character before the caret.
    pub fn backspace(t: *Text) void {
        const p = @min(t.pos, t.len);
        if (p == 0) return;
        std.mem.copyForwards(u8, t.buf[p - 1 .. t.len - 1], t.buf[p..t.len]);
        t.len -= 1;
        t.pos = p - 1;
    }

    /// Delete: the character at the caret.
    pub fn delete(t: *Text) void {
        const p = @min(t.pos, t.len);
        if (p >= t.len) return;
        std.mem.copyForwards(u8, t.buf[p .. t.len - 1], t.buf[p + 1 .. t.len]);
        t.len -= 1;
    }

    pub fn left(t: *Text) void {
        if (t.pos > 0) t.pos = @min(t.pos, t.len) - 1;
    }

    pub fn right(t: *Text) void {
        if (t.pos < t.len) t.pos += 1;
    }

    pub fn home(t: *Text) void {
        t.pos = 0;
    }

    pub fn end(t: *Text) void {
        t.pos = t.len;
    }

    pub fn clear(t: *Text) void {
        t.len = 0;
        t.pos = 0;
    }
};

/// A theme name is a file name (config.zig has the same rule).
pub fn validThemeName(name: []const u8) bool {
    if (name.len == 0 or name.len > 64 or name[0] == '.') return false;
    for (name) |ch| {
        if (!std.ascii.isAlphanumeric(ch) and ch != '_' and ch != '-' and ch != '.') return false;
    }
    return std.mem.indexOf(u8, name, "..") == null;
}

/// Every key edited by wlprefs.
/// Why wlprefs cannot show the value that config.lua gives a key.
pub const Odd = enum(u8) {
    none,
    /// Not a literal but an expression, a call or a variable
    /// (`gap = base * 2`): the compositor computes it, this window cannot.
    computed,
    /// A literal of the wrong kind for the key (`gap = "12"`, `dock_edge = 3`):
    /// the compositor refuses it and keeps the default.
    wrong_type,
};

pub const Settings = struct {
    /// Per key (index in `keys`): what the file does that this window cannot
    /// show. Such a line is shown with the default and left alone by `render`
    /// -- unless the user changes that key in the window, which replaces the
    /// line by the chosen value.
    odd: [keys.len]Odd = [_]Odd{.none} ** keys.len,

    // ---- layout
    gap: i32 = 8,
    outer_gap: i32 = 8,
    default_column_width: f64 = 0.5,
    /// As typed: "0.333, 0.5, 0.667, 1.0".
    width_presets: Text = .{},
    width_step: f64 = 0.1,
    min_window_size: i32 = 120,
    center_focused_column: CenterMode = .on_overflow,
    new_window: NewWindowMode = .new_column,
    focus_new_windows: bool = true,
    window_layout: WindowLayout = .classic,
    window_placement: WindowPlacement = .auto,
    classic_border: bool = false,
    /// Pixels beside a title bar or resize bar that still grab it.
    grab_margin: i32 = 6,
    window_snapping: bool = false,
    snap_top_maximizes: bool = false,
    drag_maximized_window: DragMaximized = .move,
    move_half_maximized_between_screens: bool = false,
    alternative_half_maximized: bool = false,

    // ---- Window Maker's window frame
    titlebar: bool = true,
    resizebar: bool = true,
    title_justify: TitleJustify = .center,
    title_clearance: i32 = 0,
    title_min_height: i32 = 0,
    title_max_height: i32 = 10000,
    title_focused_back: u32 = 0x000000,
    title_focused_text: u32 = 0xffffff,
    title_pfocused_back: u32 = 0x666666,
    title_pfocused_text: u32 = 0xffffff,
    title_unfocused_back: u32 = 0xaaaaaa,
    title_unfocused_text: u32 = 0x000000,
    resizebar_back: u32 = 0xaaaaaa,
    font_window_title: Text = .{},

    // ---- fonts (Pango descriptions)
    font_menu_title: Text = .{},
    font_menu: Text = .{},
    font_dock: Text = .{},

    // ---- menus
    menu_submenu_align: SubmenuAlign = .right,

    // ---- look
    border_width: i32 = 2,
    border_focused: u32 = 0xd8a657,
    border_unfocused: u32 = 0x3c3836,
    border_floating: u32 = 0x7daea3,

    // ---- workspaces
    workspace_count: u32 = 4,
    workspace_wrap: bool = true,
    clip_scroll_workspaces: bool = true,
    /// As typed: "Main, Web, Code". An empty entry means "no name".
    workspace_names: Text = .{},

    // ---- floating / mouse
    drag_threshold: i32 = 24,
    floating_size: f64 = 0.6,
    focus_follows_mouse: bool = false,
    mouse_mod: MouseMods = .{},

    // ---- animations (the spring / easing settings stay in config.lua)
    animations: bool = true,

    // ---- programs (one line each, as in the file)
    terminal: Text = .{},
    launcher: Text = .{},
    browser: Text = .{},

    // ---- compatibility / session
    enable_wmaker_compat: bool = false,
    enable_autostart: bool = true,
    enable_dockapps: bool = true,

    // ---- keyboard / theme
    /// -1: bindings follow the active layout ("current"); 0..3: pinned.
    bind_layout: i32 = -1,
    /// Theme name ("" = none). `theme("NAME")` reads Themes/NAME.lua.
    theme: Text = .{},

    // ---- Dock and Clip
    dock_enabled: bool = true,
    /// Edge length of a Dock/Clip tile in px (config.zig: dock_size, 16..256).
    dock_size: i32 = 64,
    dock_edge: DockEdge = .right,
    dock_offset: i32 = 0,
    dock_on_top: bool = true,
    dock_reserve_space: bool = true,
    clip_enabled: bool = true,
    clip_corner: ClipCorner = .top_left,
    clip_on_top: bool = true,
    clip_collapsed: bool = false,
    dock_auto_raise: bool = false,
    dock_single_click: bool = false,
    dock_save_state: bool = true,
    clip_auto_collapse: bool = false,
    clip_auto_raise: bool = false,

    /// The compositor's defaults: wmaker-wl's shipped default_config.lua.
    pub fn init() Settings {
        var s: Settings = .{};
        parse(&s, default_config_text);
        return s;
    }
};

// ----------------------------------------------------------------------------
// Parsing: the rules of config.zig, for one line at a time (lualine.zig)
// ----------------------------------------------------------------------------

const lualine = @import("lualine.zig");

/// Lua has real booleans: `true` and `false`, nothing else.
pub fn parseBool(s: []const u8) ?bool {
    if (std.mem.eql(u8, s, "true")) return true;
    if (std.mem.eql(u8, s, "false")) return false;
    return null;
}

fn parseColour(value: []const u8) ?u32 {
    var v = std.mem.trimStart(u8, value, "#");
    if (std.mem.startsWith(u8, v, "0x")) v = v[2..];
    return std.fmt.parseInt(u32, v, 16) catch null;
}

/// A Pango font description the compositor accepts (config.validFont).
pub fn validFont(text: []const u8) bool {
    if (text.len == 0 or text.len > 63) return false;
    for (text) |ch| if (ch < 0x20 or ch == 0x7f) return false;
    return true;
}

/// Is `text` a list the compositor accepts for width_presets: at least one
/// number, each in (0, 1]?
pub fn validPresets(text: []const u8) bool {
    var n: usize = 0;
    var it = std.mem.tokenizeAny(u8, text, ", \t");
    while (it.next()) |tok| {
        const f = std.fmt.parseFloat(f64, tok) catch return false;
        if (!(f > 0 and f <= 1)) return false;
        n += 1;
    }
    return n > 0;
}

fn isCommandKey(key: []const u8) bool {
    inline for (.{ "terminal", "launcher", "browser" }) |k| if (std.mem.eql(u8, key, k)) return true;
    return false;
}

/// `bind`, `theme`, ... are functions in a config: `theme = "x"` would only
/// replace the function, so it is not the setting.
fn isFunctionName(key: []const u8) bool {
    inline for (.{ "theme", "bind", "unbind", "include" }) |k| if (std.mem.eql(u8, key, k)) return true;
    return false;
}

/// A number the way Lua writes them: digits, `.`, `-`, `0x..`. An
/// expression (`4 * 2`, `base + 1`) is not one.
fn isNumberLiteral(v: []const u8) bool {
    if (v.len == 0) return false;
    if (!(std.ascii.isDigit(v[0]) or v[0] == '-' or v[0] == '.')) return false;
    for (v) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '.' and ch != '-' and ch != '+') return false;
    return true;
}

/// The text a Lua literal stands for, in the plain form `apply` takes:
/// `"foot -e htop"` -> foot -e htop, `{ 0.5, 1 }` -> 0.5, 1, `true` -> true.
/// null for anything that is not such a literal (an expression, a call, ...):
/// the compositor computes something this window cannot show. The result
/// is in `out` or in `lit`.
fn plainValue(key: []const u8, lit: []const u8, out: []u8) ?[]const u8 {
    var fba = std.heap.FixedBufferAllocator.init(out);
    const a = fba.allocator();
    const v = std.mem.trim(u8, lit, " \t");
    if (v.len == 0) return null;
    switch (v[0]) {
        '"', '\'', '[' => return (lualine.unquote(a, v) catch return null),
        '{' => return tablePlain(a, key, v),
        else => {},
    }
    if (std.mem.eql(u8, v, "true") or std.mem.eql(u8, v, "false")) return v;
    if (!isNumberLiteral(v)) return null;
    // A colour written as a plain number is decimal to Lua, while `apply`
    // reads colours as hex: say it the hex way.
    if (isColourKey(key) and !std.mem.startsWith(u8, v, "0x")) {
        const n = std.fmt.parseInt(u32, v, 10) catch return null;
        return std.fmt.allocPrint(a, "0x{x}", .{n}) catch null;
    }
    return v;
}

/// `{ "Main", "", "Web" }` -> `Main, , Web`; for a program the items are
/// words of a command line: `{ "foot", "-e", "htop -d 5" }` -> `foot -e "htop -d 5"`.
fn tablePlain(a: std.mem.Allocator, key: []const u8, v: []const u8) ?[]const u8 {
    if (v[v.len - 1] != '}') return null;
    const inner = v[1 .. v.len - 1];
    const command = isCommandKey(key);
    var out: std.ArrayList(u8) = .empty;
    var n_items: usize = 0;
    var start: usize = 0;
    var quote: u8 = 0;
    var j: usize = 0;
    while (j <= inner.len) : (j += 1) {
        if (j < inner.len) {
            const ch = inner[j];
            if (quote != 0) {
                if (ch == '\\') {
                    j += 1;
                } else if (ch == quote) quote = 0;
                continue;
            }
            if (ch == '"' or ch == '\'') {
                quote = ch;
                continue;
            }
            if (ch != ',') continue;
        } else if (quote != 0) return null;

        const item = std.mem.trim(u8, inner[start..j], " \t");
        start = j + 1;
        if (item.len == 0) {
            if (j == inner.len) break; // a trailing comma
            return null;
        }
        const text: []const u8 = switch (item[0]) {
            '"', '\'' => (lualine.unquote(a, item) catch return null) orelse return null,
            else => if (isNumberLiteral(item)) item else return null,
        };
        if (n_items > 0) out.appendSlice(a, if (command) " " else ", ") catch return null;
        n_items += 1;
        if (command and (text.len == 0 or std.mem.indexOfAny(u8, text, " \t") != null)) {
            if (std.mem.indexOfScalar(u8, text, '"') != null) return null; // no escapes in a command line
            out.append(a, '"') catch return null;
            out.appendSlice(a, text) catch return null;
            out.append(a, '"') catch return null;
        } else out.appendSlice(a, text) catch return null;
    }
    return out.items;
}

/// Apply one `key = value` pair; `value` in the plain form of plainValue.
/// Invalid values are ignored, exactly as the compositor refuses them (it
/// then keeps the earlier/default value).
pub fn apply(s: *Settings, key: []const u8, value: []const u8) void {
    const eql = std.mem.eql;

    if (eql(u8, key, "dock_size")) {
        const v = std.fmt.parseInt(i32, value, 10) catch return;
        if (v >= min_dock_size and v <= max_dock_size) s.dock_size = v;
        return;
    }
    inline for (.{ "gap", "outer_gap", "border_width", "min_window_size", "drag_threshold", "dock_offset", "grab_margin", "title_clearance", "title_min_height", "title_max_height" }) |name| {
        if (eql(u8, key, name)) {
            const v = std.fmt.parseInt(i32, value, 10) catch return;
            if (v >= 0) @field(s, name) = v;
            return;
        }
    }
    inline for (.{ "default_column_width", "width_step", "floating_size" }) |name| {
        if (eql(u8, key, name)) {
            const v = std.fmt.parseFloat(f64, value) catch return;
            if (v > 0 and v <= 1) @field(s, name) = v;
            return;
        }
    }
    inline for (colour_keys) |name| {
        if (eql(u8, key, name)) {
            if (parseColour(value)) |c| @field(s, name) = c;
            return;
        }
    }
    inline for (bool_keys) |name| {
        if (eql(u8, key, name)) {
            if (parseBool(value)) |b| @field(s, name) = b;
            return;
        }
    }
    inline for (.{ "terminal", "launcher", "browser" }) |name| {
        if (eql(u8, key, name)) {
            // The compositor rejects an empty command and keeps the old one.
            if (value.len > 0) @field(s, name).set(value);
            return;
        }
    }

    inline for (font_keys) |name| {
        if (eql(u8, key, name)) {
            // The compositor refuses an invalid font and keeps the old one.
            if (validFont(value)) @field(s, name).set(value);
            return;
        }
    }

    if (eql(u8, key, "width_presets")) {
        if (validPresets(value)) s.width_presets.set(value);
    } else if (eql(u8, key, "workspace_names")) {
        s.workspace_names.set(value);
    } else if (eql(u8, key, "workspace_count")) {
        const v = std.fmt.parseInt(u32, value, 10) catch return;
        if (v >= 1 and v <= max_workspaces) s.workspace_count = v;
    } else if (eql(u8, key, "center_focused_column")) {
        if (std.meta.stringToEnum(CenterMode, value)) |m| s.center_focused_column = m;
    } else if (eql(u8, key, "new_window")) {
        if (std.meta.stringToEnum(NewWindowMode, value)) |m| s.new_window = m;
    } else if (eql(u8, key, "window_layout")) {
        if (std.meta.stringToEnum(WindowLayout, value)) |m| s.window_layout = m;
    } else if (eql(u8, key, "window_placement")) {
        if (std.meta.stringToEnum(WindowPlacement, value)) |m| s.window_placement = m;
    } else if (eql(u8, key, "drag_maximized_window")) {
        if (std.meta.stringToEnum(DragMaximized, value)) |m| s.drag_maximized_window = m;
    } else if (eql(u8, key, "title_justify")) {
        if (std.meta.stringToEnum(TitleJustify, value)) |m| s.title_justify = m;
    } else if (eql(u8, key, "bind_layout")) {
        if (eql(u8, value, "current") or eql(u8, value, "active")) {
            s.bind_layout = -1;
        } else if (std.fmt.parseInt(i32, value, 10)) |n| {
            if (n >= 0 and n < 4) s.bind_layout = n;
        } else |_| {}
    } else if (eql(u8, key, "theme")) {
        // An invalid name is ignored by the compositor (a warning): keep it
        // out of the GUI state too.
        if (validThemeName(value)) s.theme.set(value);
    } else if (eql(u8, key, "dock_edge")) {
        if (std.meta.stringToEnum(DockEdge, value)) |m| s.dock_edge = m;
    } else if (eql(u8, key, "clip_corner")) {
        if (std.meta.stringToEnum(ClipCorner, value)) |m| s.clip_corner = m;
    } else if (eql(u8, key, "mouse_mod")) {
        if (MouseMods.parse(value)) |m| {
            s.mouse_mod = m;
        } else {
            // The compositor keeps its default; the GUI must not "fix" it.
            s.mouse_mod.raw = true;
        }
    }
}

const bool_keys = .{
    "focus_follows_mouse",    "enable_wmaker_compat", "enable_autostart",   "enable_dockapps",
    "dock_enabled",           "dock_on_top",          "dock_reserve_space", "clip_enabled",
    "clip_on_top",            "clip_collapsed",       "focus_new_windows",  "workspace_wrap",
    "clip_scroll_workspaces", "dock_auto_raise",      "dock_single_click",  "dock_save_state",
    "clip_auto_collapse",     "clip_auto_raise",      "animations",         "classic_border",
    "titlebar",               "resizebar",            "window_snapping",    "snap_top_maximizes",
    "move_half_maximized_between_screens",            "alternative_half_maximized",
};

const number_keys = .{
    "gap",       "outer_gap",            "border_width", "min_window_size", "drag_threshold",  "dock_offset",
    "dock_size", "default_column_width", "width_step",   "floating_size",   "workspace_count", "grab_margin",
    "title_clearance", "title_min_height", "title_max_height",
};

/// One line of the file that carries a setting.
const Line = struct {
    key: []const u8,
    /// The literal as written (`"nord"`, `{ 0.5, 1 }`, `8`).
    value: []const u8,
    /// Where the comment starts in the raw line (raw.len if none).
    comment: usize,
    /// `theme("nord")` instead of `key = value`.
    is_call: bool = false,
};

fn splitLine(lex: *lualine.Lexer, raw: []const u8) ?Line {
    const c = lualine.code(lex, raw) orelse return null;
    if (lualine.assignment(c.body)) |a| {
        if (isFunctionName(a.key)) return null;
        return .{ .key = a.key, .value = a.value, .comment = c.comment };
    }
    if (lualine.call(c.body)) |cl| {
        if (cl.n == 1 and std.mem.eql(u8, cl.name, "theme")) {
            return .{ .key = "theme", .value = cl.args[0], .comment = c.comment, .is_call = true };
        }
    }
    return null;
}

pub fn parse(s: *Settings, text: []const u8) void {
    var lex: lualine.Lexer = .{};
    var buf: [1024]u8 = undefined;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const l = splitLine(&lex, raw) orelse continue;
        const idx = keyIndex(l.key);

        // What kind of literal is it, and may this key have one of that kind?
        const kind = literalKind(l.value);
        if (kind) |k| {
            if (!kindAllowed(l.key, k)) {
                if (idx) |i| s.odd[i] = .wrong_type;
                continue;
            }
        }
        const v = plainValue(l.key, l.value, &buf) orelse {
            // Something computed: the GUI cannot show it, and must not "fix" it.
            if (std.mem.eql(u8, l.key, "mouse_mod")) {
                s.mouse_mod.raw = true;
            } else if (idx) |i| s.odd[i] = .computed;
            continue;
        };
        // A later line that is a plain literal again takes over from an
        // earlier odd one: the last assignment is the one that counts.
        if (idx) |i| s.odd[i] = .none;
        apply(s, l.key, v);
    }
}

/// The kinds of Lua literal wlprefs tells apart.
const Kind = enum { number, boolean, string, table };

/// What the literal text `v` is, or null if it is not a literal (an
/// expression, a variable, a call).
fn literalKind(v: []const u8) ?Kind {
    const t = std.mem.trim(u8, v, " \t");
    if (t.len == 0) return null;
    switch (t[0]) {
        '"', '\'' => return .string,
        '[' => return if (lualine.literalLen(t) != null) .string else null,
        '{' => return .table,
        else => {},
    }
    if (std.mem.eql(u8, t, "true") or std.mem.eql(u8, t, "false")) return .boolean;
    if (isNumberLiteral(t)) return .number;
    return null;
}

/// May `key` be given a literal of kind `k`? What the compositor's
/// config.zig takes: a number for the numeric keys (a numeric STRING is
/// refused), a boolean for the switches, a string for names and enums, ...
/// Keys wlprefs does not know accept anything.
fn kindAllowed(key: []const u8, k: Kind) bool {
    const eql = std.mem.eql;
    inline for (number_keys) |n| if (eql(u8, key, n)) return k == .number;
    inline for (bool_keys) |n| if (eql(u8, key, n)) return k == .boolean;
    inline for (colour_keys ++ .{"bind_layout"}) |n| {
        if (eql(u8, key, n)) return k == .number or k == .string;
    }
    inline for (.{ "terminal", "launcher", "browser" }) |n| {
        if (eql(u8, key, n)) return k == .string or k == .table;
    }
    inline for (font_keys ++ .{ "theme", "center_focused_column", "new_window", "dock_edge", "clip_corner", "menu_submenu_align", "window_layout", "window_placement", "title_justify", "drag_maximized_window" }) |n| {
        if (eql(u8, key, n)) return k == .string;
    }
    inline for (.{ "width_presets", "workspace_names" }) |n| {
        if (eql(u8, key, n)) return k == .table;
    }
    return true;
}

/// How many keys the file sets in a way this window cannot show.
pub fn oddCount(s: *const Settings) usize {
    var n: usize = 0;
    for (s.odd) |o| {
        if (o != .none) n += 1;
    }
    return n;
}

/// A line for the status area about the keys of `page` that the file sets
/// in a way this window cannot show (null if there are none), e.g.
/// `gap (computed): shown with the default; changing it here replaces the line`.
pub fn oddNote(s: *const Settings, page: []const []const u8, buf: []u8) ?[:0]const u8 {
    var w: std.Io.Writer = .fixed(buf);
    var any = false;
    for (page) |name| {
        const i = keyIndex(name) orelse continue;
        const why = switch (s.odd[i]) {
            .none => continue,
            .computed => "computed",
            .wrong_type => "wrong type",
        };
        if (any) w.writeAll(", ") catch break;
        w.print("{s} ({s})", .{ name, why }) catch break;
        any = true;
    }
    if (!any) return null;
    w.writeAll(": shown with the default; changing it here replaces the line") catch {};
    const text = w.buffered();
    if (text.len >= buf.len) return null;
    buf[text.len] = 0;
    return buf[0..text.len :0];
}

// ----------------------------------------------------------------------------
// Validation: what we refuse to write
// ----------------------------------------------------------------------------

pub const Problem = struct {
    key: []const u8,
    message: []const u8,
};

fn commandProblem(key: []const u8, label: []const u8, t: *const Text, storage: *[96]u8) ?Problem {
    const v = std.mem.trim(u8, t.get(), " \t");
    if (v.len == 0) {
        return .{ .key = key, .message = std.fmt.bufPrint(storage, "{s}: must not be empty", .{label}) catch "must not be empty" };
    }
    return null;
}

/// The first reason the current settings cannot be saved faithfully, or
/// null. `storage` backs the returned message.
pub fn problem(s: *const Settings, storage: *[96]u8) ?Problem {
    if (commandProblem("terminal", "Terminal", &s.terminal, storage)) |p| return p;
    if (commandProblem("launcher", "Launcher", &s.launcher, storage)) |p| return p;
    if (commandProblem("browser", "Browser", &s.browser, storage)) |p| return p;
    inline for (.{
        .{ "font_menu_title", "Menu title font", &s.font_menu_title },
        .{ "font_menu", "Menu font", &s.font_menu },
        .{ "font_dock", "Clip font", &s.font_dock },
        .{ "font_window_title", "Window title font", &s.font_window_title },
    }) |f| {
        if (!validFont(std.mem.trim(u8, f[2].get(), " \t"))) {
            return .{ .key = f[0], .message = std.fmt.bufPrint(storage, "{s}: e.g. \"Sans 10\" (1-63 characters)", .{f[1]}) catch "invalid font" };
        }
    }
    if (!validPresets(s.width_presets.get())) {
        return .{ .key = "width_presets", .message = "Presets: numbers between 0 and 1, separated by commas" };
    }
    if (!s.mouse_mod.raw and !s.mouse_mod.any()) {
        return .{ .key = "mouse_mod", .message = "Mouse: select at least one modifier" };
    }
    const th = std.mem.trim(u8, s.theme.get(), " \t");
    if (th.len > 0 and !validThemeName(th)) {
        return .{ .key = "theme", .message = "Theme: letters, digits, - _ . only (a file name)" };
    }
    return null;
}

// ----------------------------------------------------------------------------
// Formatting + rendering
// ----------------------------------------------------------------------------

/// The value of `key` in plain text (no `#` before a colour, no quotes: the
/// form `apply` takes). render() turns it into a Lua literal. null for keys this
/// layer does not know, and for values it must not write.
pub fn format(s: *const Settings, key: []const u8, out: []u8) ?[]const u8 {
    const eql = std.mem.eql;

    inline for (.{ "gap", "outer_gap", "border_width", "min_window_size", "drag_threshold", "dock_offset", "dock_size", "grab_margin", "title_clearance", "title_min_height", "title_max_height" }) |name| {
        if (eql(u8, key, name)) return std.fmt.bufPrint(out, "{d}", .{@field(s, name)}) catch null;
    }
    inline for (.{ "default_column_width", "width_step", "floating_size" }) |name| {
        if (eql(u8, key, name)) return std.fmt.bufPrint(out, "{d:.3}", .{@field(s, name)}) catch null;
    }
    inline for (colour_keys) |name| {
        if (eql(u8, key, name)) return std.fmt.bufPrint(out, "{x:0>6}", .{@field(s, name)}) catch null;
    }
    inline for (bool_keys) |name| {
        if (eql(u8, key, name)) return if (@field(s, name)) "true" else "false";
    }
    inline for (.{ "terminal", "launcher", "browser" }) |name| {
        if (eql(u8, key, name)) return std.mem.trim(u8, @field(s, name).get(), " \t");
    }
    inline for (font_keys) |name| {
        if (eql(u8, key, name)) return std.mem.trim(u8, @field(s, name).get(), " \t");
    }
    if (eql(u8, key, "menu_submenu_align")) return @tagName(s.menu_submenu_align);
    if (eql(u8, key, "width_presets")) return std.mem.trim(u8, s.width_presets.get(), " \t");
    if (eql(u8, key, "workspace_names")) return std.mem.trim(u8, s.workspace_names.get(), " \t");
    if (eql(u8, key, "workspace_count")) return std.fmt.bufPrint(out, "{d}", .{s.workspace_count}) catch null;
    if (eql(u8, key, "center_focused_column")) return @tagName(s.center_focused_column);
    if (eql(u8, key, "new_window")) return @tagName(s.new_window);
    if (eql(u8, key, "window_layout")) return @tagName(s.window_layout);
    if (eql(u8, key, "window_placement")) return @tagName(s.window_placement);
    if (eql(u8, key, "drag_maximized_window")) return @tagName(s.drag_maximized_window);
    if (eql(u8, key, "title_justify")) return @tagName(s.title_justify);
    if (eql(u8, key, "bind_layout")) {
        if (s.bind_layout < 0) return "current";
        return std.fmt.bufPrint(out, "{d}", .{s.bind_layout}) catch null;
    }
    if (eql(u8, key, "theme")) return std.mem.trim(u8, s.theme.get(), " \t");
    if (eql(u8, key, "dock_edge")) return @tagName(s.dock_edge);
    if (eql(u8, key, "clip_corner")) return @tagName(s.clip_corner);
    if (eql(u8, key, "mouse_mod")) return s.mouse_mod.format(out);
    return null;
}

/// All keys written by the GUI (the order is the order of appending).
pub const keys = [_][]const u8{
    "gap",                 "outer_gap",            "default_column_width",   "width_presets",
    "width_step",          "min_window_size",      "center_focused_column",  "new_window",
    "border_width",        "border_focused",       "border_unfocused",       "border_floating",
    "workspace_count",     "workspace_names",      "drag_threshold",         "floating_size",
    "focus_follows_mouse", "mouse_mod",            "terminal",               "launcher",
    "browser",             "enable_wmaker_compat", "enable_autostart",       "enable_dockapps",
    "bind_layout",         "theme",                "dock_enabled",           "dock_size",
    "dock_edge",           "dock_offset",          "dock_on_top",            "dock_reserve_space",
    "clip_enabled",        "clip_corner",          "clip_on_top",            "clip_collapsed",
    "focus_new_windows",   "workspace_wrap",       "clip_scroll_workspaces", "dock_auto_raise",
    "dock_single_click",   "dock_save_state",      "clip_auto_collapse",     "clip_auto_raise",
    "font_menu_title",     "font_menu",            "font_dock",              "animations",
    "window_layout",       "window_placement",     "classic_border",         "grab_margin",
    "titlebar",            "resizebar",            "title_justify",          "title_clearance",
    "title_min_height",    "title_max_height",     "title_focused_back",     "title_focused_text",
    "title_pfocused_back", "title_pfocused_text",  "title_unfocused_back",   "title_unfocused_text",
    "resizebar_back",      "font_window_title",    "window_snapping",        "snap_top_maximizes",
    "drag_maximized_window", "move_half_maximized_between_screens", "alternative_half_maximized",
};

pub fn keyIndex(key: []const u8) ?usize {
    for (keys, 0..) |name, i| if (std.mem.eql(u8, name, key)) return i;
    return null;
}

/// Do `a` and `b` hold the same value for `key`? (Compared as written.)
pub fn sameValue(a: *const Settings, b: *const Settings, key: []const u8) bool {
    var x: [64]u8 = undefined;
    var y: [64]u8 = undefined;
    const fa = format(a, key, &x);
    const fb = format(b, key, &y);
    if (fa == null or fb == null) return (fa == null) == (fb == null);
    return std.mem.eql(u8, fa.?, fb.?);
}

/// How many keys differ.
pub fn changedCount(a: *const Settings, b: *const Settings) usize {
    var n: usize = 0;
    for (keys) |k| {
        if (!sameValue(a, b, k)) n += 1;
    }
    return n;
}

/// The new file content: `original` with the keys that differ between `s`
/// and `base` changed in place. See the top of this file for the rules.
/// The result belongs to the caller (`gpa`).
pub fn render(
    gpa: std.mem.Allocator,
    original: []const u8,
    s: *const Settings,
    base: *const Settings,
) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);

    var seen = [_]bool{false} ** keys.len;
    var vbuf: [64]u8 = undefined;
    var lex: lualine.Lexer = .{};

    var lines = std.mem.splitScalar(u8, original, '\n');
    var first = true;
    while (lines.next()) |raw| {
        if (!first) try out.append(gpa, '\n');
        first = false;

        const l = splitLine(&lex, raw) orelse {
            try out.appendSlice(gpa, raw);
            continue;
        };
        const idx = keyIndex(l.key) orelse {
            try out.appendSlice(gpa, raw);
            continue;
        };
        seen[idx] = true;

        const name = keys[idx];
        // A key the file gives something the GUI could not read (an
        // expression, a wrong kind) has the default in `s` and `base`, so
        // `sameValue` below keeps the line byte for byte -- until the user
        // changes that key here: then the value they chose replaces it.
        // Untouched by the user, or a value we must not write: byte-identical.
        const new_v = format(s, name, &vbuf) orelse {
            try out.appendSlice(gpa, raw);
            continue;
        };
        if (sameValue(s, base, name)) {
            try out.appendSlice(gpa, raw);
            continue;
        }

        // Indentation, after a byte order mark if the file starts with one:
        // both stay as they are when the line is rewritten.
        const bom: usize = if (std.mem.startsWith(u8, raw, "\xEF\xBB\xBF")) 3 else 0;
        const indent_len = bom + (raw.len - bom - std.mem.trimStart(u8, raw[bom..], " \t").len);

        // `theme("")` is an error for the compositor; clearing the theme
        // comments the line out instead.
        if (new_v.len == 0 and isRemovable(name)) {
            try out.appendSlice(gpa, raw[0..indent_len]);
            try out.appendSlice(gpa, "-- ");
            try out.appendSlice(gpa, raw[indent_len..]);
            continue;
        }

        // Rewrite the line: indentation, the statement, then the old comment.
        try out.appendSlice(gpa, raw[0..indent_len]);
        try appendStatement(&out, gpa, name, new_v, l.value, l.is_call);

        if (l.comment < raw.len) {
            try out.appendSlice(gpa, "  ");
            try out.appendSlice(gpa, raw[l.comment..]); // includes a trailing \r
        } else if (raw.len > 0 and raw[raw.len - 1] == '\r') {
            try out.append(gpa, '\r'); // keep CRLF files CRLF
        }
    }

    // Keys that are not in the file: append the ones that differ from the
    // default, so saving never bloats a minimal config.
    const def = Settings.init();
    var header_done = false;
    for (keys, 0..) |name, i| {
        if (seen[i]) continue;
        const new_v = format(s, name, &vbuf) orelse continue;
        if (sameValue(s, &def, name)) continue;
        if (!header_done) {
            if (out.items.len > 0 and out.items[out.items.len - 1] != '\n') try out.append(gpa, '\n');
            try out.appendSlice(gpa, "\n-- ---- set by wlprefs ----\n");
            header_done = true;
        }
        try appendStatement(&out, gpa, name, new_v, "", std.mem.eql(u8, name, "theme"));
        try out.append(gpa, '\n');
    }

    return out.toOwnedSlice(gpa);
}

/// `name = literal`, or `theme("name")`.
fn appendStatement(
    out: *std.ArrayList(u8),
    gpa: std.mem.Allocator,
    name: []const u8,
    plain: []const u8,
    old: []const u8,
    is_call: bool,
) !void {
    if (is_call) {
        try out.appendSlice(gpa, name);
        try out.append(gpa, '(');
        try lualine.appendQuoted(out, gpa, plain);
        try out.append(gpa, ')');
        return;
    }
    try out.appendSlice(gpa, name);
    try out.appendSlice(gpa, " = ");
    try appendLiteral(out, gpa, name, plain, old);
}

/// `plain` (the form `format` gives) as the Lua literal for key `name`.
/// `old` is the literal that was there before, if any: a colour written as a
/// number stays a number.
fn appendLiteral(
    out: *std.ArrayList(u8),
    gpa: std.mem.Allocator,
    name: []const u8,
    plain: []const u8,
    old: []const u8,
) !void {
    const eql = std.mem.eql;
    if (isColourKey(name)) {
        const was_number = old.len > 0 and old[0] != '"' and old[0] != '\'' and old[0] != '[';
        try out.appendSlice(gpa, if (was_number) "0x" else "\"#");
        try out.appendSlice(gpa, plain);
        if (!was_number) try out.append(gpa, '"');
        return;
    }
    inline for (number_keys ++ bool_keys) |k| {
        if (eql(u8, name, k)) return out.appendSlice(gpa, plain);
    }
    if (eql(u8, name, "bind_layout")) {
        if (std.fmt.parseInt(u32, plain, 10)) |_| {
            return out.appendSlice(gpa, plain);
        } else |_| {
            return lualine.appendQuoted(out, gpa, plain);
        }
    }
    if (eql(u8, name, "width_presets")) {
        try out.appendSlice(gpa, "{ ");
        var it = std.mem.tokenizeAny(u8, plain, ", \t");
        var first = true;
        while (it.next()) |t| {
            if (!first) try out.appendSlice(gpa, ", ");
            first = false;
            try out.appendSlice(gpa, t);
        }
        try out.appendSlice(gpa, " }");
        return;
    }
    if (eql(u8, name, "workspace_names")) {
        if (std.mem.trim(u8, plain, " \t").len == 0) return out.appendSlice(gpa, "{}");
        try out.appendSlice(gpa, "{ ");
        var it = std.mem.splitScalar(u8, plain, ',');
        var first = true;
        while (it.next()) |t| {
            if (!first) try out.appendSlice(gpa, ", ");
            first = false;
            try lualine.appendQuoted(out, gpa, std.mem.trim(u8, t, " \t"));
        }
        try out.appendSlice(gpa, " }");
        return;
    }
    // Everything else is a string: enums, fonts, mouse_mod, programs.
    try lualine.appendQuoted(out, gpa, plain);
}

/// Keys whose empty value means "not set": they cannot be written as `key =`.
fn isRemovable(name: []const u8) bool {
    return std.mem.eql(u8, name, "theme");
}

fn isColourKey(name: []const u8) bool {
    inline for (colour_keys) |k| if (std.mem.eql(u8, name, k)) return true;
    return false;
}

/// After a save: `base` is now what the file says (`new_base`). Everything
/// the user did not change keeps following the file, so a value edited by
/// hand in the meantime shows up instead of being shown stale.
pub fn rebase(cur: *Settings, old_base: *const Settings, new_base: *const Settings) void {
    var buf: [64]u8 = undefined;
    cur.odd = new_base.odd;
    for (keys) |k| {
        if (!sameValue(cur, old_base, k)) continue; // the user's change: keep
        if (sameValue(cur, new_base, k)) continue;
        if (format(new_base, k, &buf)) |v| apply(cur, k, v);
    }
    // `raw` mouse_mod has no text form; follow the file for that too.
    if (sameValue(cur, old_base, "mouse_mod") and new_base.mouse_mod.raw) cur.mouse_mod = new_base.mouse_mod;
}

// ----------------------------------------------------------------------------
// Tests
// ----------------------------------------------------------------------------

const testing = std.testing;

test "defaults are the compositor's shipped default_config.lua" {
    const d = Settings.init();
    try testing.expectEqualStrings("alacritty", d.terminal.get());
    try testing.expectEqualStrings("fuzzel", d.launcher.get());
    try testing.expectEqualStrings("firefox", d.browser.get());
    try testing.expect(validPresets(d.width_presets.get()));
    try testing.expectEqual(@as(i32, 8), d.gap);
    try testing.expectEqual(DockEdge.right, d.dock_edge);
    try testing.expectEqual(ClipCorner.top_left, d.clip_corner);
    try testing.expect(d.dock_enabled and d.clip_enabled and d.dock_on_top and d.dock_reserve_space);
    try testing.expect(!d.clip_collapsed);
    try testing.expectEqual(@as(usize, 0), d.workspace_names.len);
    // The colours of the shipped file are strings like "#d8a657".
    try testing.expectEqual(@as(u32, 0xd8a657), d.border_focused);
}

test "the struct's own defaults agree with the shipped file (except the text fields)" {
    // The struct defaults only matter for a key the shipped file does not
    // set; this catches the two drifting apart.
    const from_file = Settings.init();
    const plain: Settings = .{};
    for (keys) |k| {
        if (std.mem.eql(u8, k, "terminal") or std.mem.eql(u8, k, "launcher") or
            std.mem.eql(u8, k, "browser") or std.mem.eql(u8, k, "width_presets") or
            std.mem.eql(u8, k, "font_menu_title") or std.mem.eql(u8, k, "font_menu") or
            std.mem.eql(u8, k, "font_dock") or std.mem.eql(u8, k, "font_window_title")) continue;
        if (!sameValue(&from_file, &plain, k)) {
            std.debug.print("default differs for `{s}`\n", .{k});
            return error.DefaultsDiverged;
        }
    }
}

test "every key has a text form, and the key list has no duplicates" {
    var s = Settings.init();
    var buf: [64]u8 = undefined;
    for (keys, 0..) |k, i| {
        try testing.expect(format(&s, k, &buf) != null);
        for (keys[i + 1 ..]) |other| try testing.expect(!std.mem.eql(u8, k, other));
    }
}

test "parse follows config.zig, including what it ignores" {
    var s = Settings.init();
    parse(&s,
        \\gap = 12   -- comment
        \\border_focused = "#ff0000"
        \\focus_follows_mouse = true
        \\center_focused_column = "always"
        \\terminal = "foot -e htop"
        \\mouse_mod = "Alt"
        \\workspace_count = 99
        \\dock_edge = "left"
        \\clip_corner = "bottom_right"
        \\dock_offset = -4
        \\dock_size = 8
        \\clip_corner = "middle"
        \\
    );
    try testing.expectEqual(@as(i32, 12), s.gap);
    try testing.expectEqual(@as(u32, 0xff0000), s.border_focused);
    try testing.expect(s.focus_follows_mouse);
    try testing.expectEqual(CenterMode.always, s.center_focused_column);
    try testing.expectEqualStrings("foot -e htop", s.terminal.get());
    try testing.expect(s.mouse_mod.alt and !s.mouse_mod.super);
    try testing.expectEqual(@as(u32, 4), s.workspace_count); // 99: ignored
    try testing.expectEqual(DockEdge.left, s.dock_edge);
    try testing.expectEqual(@as(i32, 0), s.dock_offset); // -4: ignored
    try testing.expectEqual(@as(i32, 64), s.dock_size); // 8: below 16, ignored
    try testing.expectEqual(ClipCorner.bottom_right, s.clip_corner); // "middle": ignored
}

test "colours: strings with or without #, and plain numbers" {
    var s = Settings.init();
    parse(&s,
        \\border_focused = "#112233"
        \\border_unfocused = 0x445566
        \\border_floating = "778899"
    );
    try testing.expectEqual(@as(u32, 0x112233), s.border_focused);
    try testing.expectEqual(@as(u32, 0x445566), s.border_unfocused);
    try testing.expectEqual(@as(u32, 0x778899), s.border_floating);
    // A decimal number is decimal to Lua, whatever it looks like in hex.
    parse(&s, "border_focused = 255\n");
    try testing.expectEqual(@as(u32, 0xff), s.border_focused);
}

test "strings are read exactly: escapes, single quotes, long brackets" {
    var s = Settings.init();
    parse(&s, "terminal = \"foot -e \\\"htop -d 5\\\"\"\n");
    try testing.expectEqualStrings("foot -e \"htop -d 5\"", s.terminal.get());
    parse(&s, "launcher = [[sh -c \"x --y\"]]\nbrowser = 'my-browser'\n");
    try testing.expectEqualStrings("sh -c \"x --y\"", s.launcher.get());
    try testing.expectEqualStrings("my-browser", s.browser.get());
    // `--` inside a string is not a comment.
    parse(&s, "terminal = \"foot --server\"   -- real comment\n");
    try testing.expectEqualStrings("foot --server", s.terminal.get());
}

test "tables: presets, names, and programs as an argv" {
    var s = Settings.init();
    parse(&s,
        \\width_presets = { 0.25, 0.5 }
        \\workspace_names = { "Main", "", "Web", }
        \\launcher = { "wofi", "--show", "drun" }
        \\browser = { "my browser", "--private" }
    );
    try testing.expectEqualStrings("0.25, 0.5", s.width_presets.get());
    try testing.expectEqualStrings("Main, , Web", s.workspace_names.get());
    try testing.expectEqualStrings("wofi --show drun", s.launcher.get());
    try testing.expectEqualStrings("\"my browser\" --private", s.browser.get());
}

test "what is computed is left alone: expressions are not literals" {
    var s = Settings.init();
    parse(&s,
        \\gap = 4 * 2 + 1
        \\terminal = os.getenv("TERMINAL") or "foot"
        \\mouse_mod = pick()
        \\--[[
        \\outer_gap = 99
        \\]]
        \\border_width = 3; outer_gap = 77
    );
    try testing.expectEqual(@as(i32, 8), s.gap);
    try testing.expectEqualStrings("alacritty", s.terminal.get());
    try testing.expect(s.mouse_mod.raw); // the GUI must not "fix" a computed mouse_mod
    try testing.expectEqual(@as(i32, 8), s.outer_gap); // block comment, and two statements
    try testing.expectEqual(@as(i32, 2), s.border_width);
}

test "assigning to `theme` or `bind` is not a setting" {
    var s = Settings.init();
    parse(&s, "theme = \"nord\"\n");
    try testing.expectEqual(@as(usize, 0), s.theme.len);
    parse(&s, "theme(\"nord\")\n");
    try testing.expectEqualStrings("nord", s.theme.get());
}

test "mouse_mod: combinations, order, and values the GUI cannot show" {
    var m = MouseMods.parse("Super+Shift").?;
    try testing.expect(m.super and m.shift and !m.alt and !m.ctrl and !m.raw);
    var buf: [32]u8 = undefined;
    try testing.expectEqualStrings("Super+Shift", m.format(&buf).?);
    m.alt = true;
    m.ctrl = true;
    try testing.expectEqualStrings("Super+Ctrl+Alt+Shift", m.format(&buf).?);
    try testing.expect(MouseMods.parse("mod4").?.super);
    try testing.expect(MouseMods.parse("Super+Mod5").?.raw);
    try testing.expect(MouseMods.parse("nonsense") == null);
    try testing.expect(MouseMods.parse("") == null);
    // Nothing selected, or raw: no text form, so nothing gets written.
    try testing.expect((MouseMods{ .super = false }).format(&buf) == null);
    try testing.expect((MouseMods{ .raw = true }).format(&buf) == null);
}

test "render replaces only modified lines and preserves comments" {
    const gpa = testing.allocator;
    const original =
        \\-- my config
        \\gap = 8                          -- between windows
        \\outer_gap = 8
        \\bind("Super+q", "close")
        \\unknown_thing = 5
        \\focus_follows_mouse = false
        \\
    ;
    var base = Settings.init();
    parse(&base, original);
    var s = base;
    s.gap = 20;
    s.focus_follows_mouse = true;

    const out = try render(gpa, original, &s, &base);
    defer gpa.free(out);
    try testing.expectEqualStrings(
        \\-- my config
        \\gap = 20  -- between windows
        \\outer_gap = 8
        \\bind("Super+q", "close")
        \\unknown_thing = 5
        \\focus_follows_mouse = true
        \\
    , out);
}

test "render leaves loops, helpers and multi-line code alone" {
    const gpa = testing.allocator;
    const original =
        \\local base = 4
        \\for i = 1, 3 do bind("Super+" .. i, "workspace " .. i) end
        \\--[[ gap = 1
        \\gap = 2 ]]
        \\gap = 8
        \\
    ;
    var base = Settings.init();
    parse(&base, original);
    var s = base;
    s.gap = 9;
    const out = try render(gpa, original, &s, &base);
    defer gpa.free(out);
    try testing.expectEqualStrings(
        \\local base = 4
        \\for i = 1, 3 do bind("Super+" .. i, "workspace " .. i) end
        \\--[[ gap = 1
        \\gap = 2 ]]
        \\gap = 9
        \\
    , out);
}

test "render without changes is byte-identical" {
    const gpa = testing.allocator;
    const original = "gap = 8 -- x\r\nfoo\n\n  border_width = 3\n";
    var base = Settings.init();
    parse(&base, original);
    const out = try render(gpa, original, &base, &base);
    defer gpa.free(out);
    try testing.expectEqualStrings(original, out);
}

test "render keeps CRLF line endings on rewritten lines" {
    const gpa = testing.allocator;
    const original = "gap = 8\r\nouter_gap = 8\r\n";
    var base = Settings.init();
    parse(&base, original);
    var s = base;
    s.gap = 9;
    const out = try render(gpa, original, &s, &base);
    defer gpa.free(out);
    try testing.expectEqualStrings("gap = 9\r\nouter_gap = 8\r\n", out);
}

test "render keeps a colour written as a number a number, and writes \"#rrggbb\" otherwise" {
    const gpa = testing.allocator;
    const original = "border_focused = \"#112233\"\nborder_unfocused = 0x445566\n";
    var base = Settings.init();
    parse(&base, original);
    var s = base;
    s.border_focused = 0xaabbcc;
    s.border_unfocused = 0x010203;
    const out = try render(gpa, original, &s, &base);
    defer gpa.free(out);
    try testing.expectEqualStrings("border_focused = \"#aabbcc\"\nborder_unfocused = 0x010203\n", out);
    var back = Settings.init();
    parse(&back, out);
    try testing.expectEqual(@as(u32, 0xaabbcc), back.border_focused);
    try testing.expectEqual(@as(u32, 0x010203), back.border_unfocused);
}

test "render appends missing keys that differ from the default, only those" {
    const gpa = testing.allocator;
    const original = "gap = 8\n";
    var base = Settings.init();
    parse(&base, original);
    var s = base;
    s.border_focused = 0x112233;
    s.workspace_count = 6;
    s.dock_edge = .left;
    s.gap = 8; // same -> nothing
    const out = try render(gpa, original, &s, &base);
    defer gpa.free(out);
    try testing.expect(std.mem.indexOf(u8, out, "border_focused = \"#112233\"\n") != null);
    try testing.expect(std.mem.indexOf(u8, out, "workspace_count = 6\n") != null);
    try testing.expect(std.mem.indexOf(u8, out, "dock_edge = \"left\"\n") != null);
    try testing.expect(std.mem.indexOf(u8, out, "outer_gap") == null);
    try testing.expect(std.mem.startsWith(u8, out, "gap = 8\n"));
}

test "render: a commented-out example line does not count as the key being set" {
    const gpa = testing.allocator;
    const original = "-- workspace_names = { \"Main\", \"Web\" }\ngap = 8\n";
    var base = Settings.init();
    parse(&base, original);
    var s = base;
    s.workspace_names.set("Main, Web");
    const out = try render(gpa, original, &s, &base);
    defer gpa.free(out);
    // The comment is untouched and a real line is appended.
    try testing.expect(std.mem.startsWith(u8, out, "-- workspace_names = { \"Main\", \"Web\" }\ngap = 8\n"));
    try testing.expect(std.mem.indexOf(u8, out, "\nworkspace_names = { \"Main\", \"Web\" }\n") != null);
}

test "render writes Lua: quoted strings, tables, escapes -- and reads it back" {
    const gpa = testing.allocator;
    const base = Settings.init();
    var s = base;
    s.terminal.set("foot -e \"htop -d 5\"");
    s.width_presets.set("0.25, 0.5, 1");
    s.workspace_names.set("Main, , Web");
    s.bind_layout = 2;
    s.font_menu.set("Serif 12");
    const out = try render(gpa, "", &s, &base);
    defer gpa.free(out);
    try testing.expect(std.mem.indexOf(u8, out, "terminal = \"foot -e \\\"htop -d 5\\\"\"\n") != null);
    try testing.expect(std.mem.indexOf(u8, out, "width_presets = { 0.25, 0.5, 1 }\n") != null);
    try testing.expect(std.mem.indexOf(u8, out, "workspace_names = { \"Main\", \"\", \"Web\" }\n") != null);
    try testing.expect(std.mem.indexOf(u8, out, "bind_layout = 2\n") != null);
    var back = Settings.init();
    parse(&back, out);
    try testing.expectEqual(@as(usize, 0), changedCount(&s, &back));
}

test "render round-trip: the written file parses back to the GUI values" {
    const gpa = testing.allocator;
    const base = Settings.init();
    var s = base;
    s.gap = 3;
    s.border_focused = 0xabcdef;
    s.new_window = .stack;
    s.mouse_mod = .{ .super = true, .shift = true };
    s.default_column_width = 0.667;
    s.terminal.set("foot");
    s.workspace_names.set("Main, , Web");
    s.width_presets.set("0.25, 0.5, 1");
    s.dock_offset = 120;
    s.dock_size = 96;
    s.dock_on_top = false;
    s.clip_corner = .bottom_left;
    s.clip_collapsed = true;
    const out = try render(gpa, "", &s, &base);
    defer gpa.free(out);
    var back = Settings.init();
    parse(&back, out);
    try testing.expectEqual(@as(usize, 0), changedCount(&s, &back));
}

test "an unrecognised mouse_mod is never overwritten" {
    const gpa = testing.allocator;
    const original = "mouse_mod = \"Super+Mod5\"\nmouse_mod_x = 1\n";
    var base = Settings.init();
    parse(&base, original);
    try testing.expect(base.mouse_mod.raw);
    const out = try render(gpa, original, &base, &base);
    defer gpa.free(out);
    try testing.expectEqualStrings(original, out);
    // Even with other changes made, that line stays.
    var s = base;
    s.gap = 9;
    const out2 = try render(gpa, original, &s, &base);
    defer gpa.free(out2);
    try testing.expect(std.mem.startsWith(u8, out2, "mouse_mod = \"Super+Mod5\"\n"));
}

test "an invalid or computed value is left alone unless the user changes that key" {
    const gpa = testing.allocator;
    const original = "gap = banana\nouter_gap = 8\nborder_width = 2 + 1\n";
    var base = Settings.init();
    parse(&base, original);
    try testing.expectEqual(@as(i32, 8), base.gap); // default kept, like the compositor
    var s = base;
    s.outer_gap = 10;
    const out = try render(gpa, original, &s, &base);
    defer gpa.free(out);
    try testing.expectEqualStrings("gap = banana\nouter_gap = 10\nborder_width = 2 + 1\n", out);
    // Changing the computed one replaces the expression by the value.
    s = base;
    s.border_width = 5;
    const out2 = try render(gpa, original, &s, &base);
    defer gpa.free(out2);
    try testing.expectEqualStrings("gap = banana\nouter_gap = 8\nborder_width = 5\n", out2);
}

test "values of the wrong kind and computed ones are tracked, and shown as the default" {
    var s = Settings.init();
    parse(&s,
        \\gap = "12"
        \\outer_gap = base * 2
        \\border_width = 4
        \\dock_edge = 3
        \\focus_new_windows = 1
        \\terminal = { "foot", "-e", "htop" }
        \\border_focused = 0xd8a657
        \\workspace_names = "Main"
    );
    const gap = keyIndex("gap").?;
    try testing.expectEqual(Odd.wrong_type, s.odd[gap]);
    try testing.expectEqual(@as(i32, 8), s.gap); // not 12: the compositor refuses a string
    try testing.expectEqual(Odd.computed, s.odd[keyIndex("outer_gap").?]);
    try testing.expectEqual(Odd.none, s.odd[keyIndex("border_width").?]);
    try testing.expectEqual(@as(i32, 4), s.border_width);
    try testing.expectEqual(Odd.wrong_type, s.odd[keyIndex("dock_edge").?]);
    try testing.expectEqual(Odd.wrong_type, s.odd[keyIndex("focus_new_windows").?]);
    // These kinds are fine for their keys.
    try testing.expectEqual(Odd.none, s.odd[keyIndex("terminal").?]);
    try testing.expectEqual(Odd.none, s.odd[keyIndex("border_focused").?]);
    // A table is not a name list given as a string.
    try testing.expectEqual(Odd.wrong_type, s.odd[keyIndex("workspace_names").?]);
    try testing.expectEqual(@as(usize, 5), oddCount(&s));

    // A later plain line for the same key takes over.
    parse(&s, "gap = 12\n");
    try testing.expectEqual(Odd.none, s.odd[gap]);
    try testing.expectEqual(@as(i32, 12), s.gap);

    var buf: [200]u8 = undefined;
    const note = oddNote(&s, &.{ "gap", "outer_gap", "dock_edge" }, &buf).?;
    try testing.expect(std.mem.startsWith(u8, note, "outer_gap (computed), dock_edge (wrong type): "));
    try testing.expect(oddNote(&s, &.{ "gap", "border_width" }, &buf) == null);
}

test "a line of the wrong kind is replaced when the user changes that key, else kept" {
    const gpa = testing.allocator;
    const original = "gap = \"12\"\nouter_gap = 8\n";
    var base = Settings.init();
    parse(&base, original);
    var s = base;
    s.outer_gap = 10;
    const kept = try render(gpa, original, &s, &base);
    defer gpa.free(kept);
    try testing.expectEqualStrings("gap = \"12\"\nouter_gap = 10\n", kept);
    s = base;
    s.gap = 9;
    const fixed = try render(gpa, original, &s, &base);
    defer gpa.free(fixed);
    try testing.expectEqualStrings("gap = 9\nouter_gap = 8\n", fixed);
}

test "a multi-line string is not read as settings" {
    const text =
        \\notes = [[
        \\gap = 99
        \\terminal = "evil"
        \\]]
        \\gap = 7
    ;
    var s = Settings.init();
    parse(&s, text);
    try testing.expectEqual(@as(i32, 7), s.gap);
    try testing.expect(!std.mem.eql(u8, s.terminal.get(), "evil"));
    // ... and render does not rewrite what is inside it.
    var changed = s;
    changed.gap = 5;
    const out = try render(testing.allocator, text, &changed, &s);
    defer testing.allocator.free(out);
    try testing.expectEqualStrings("notes = [[\ngap = 99\nterminal = \"evil\"\n]]\ngap = 5", out);
}

test "a key that appears twice: both lines follow the change (the last one wins anyway)" {
    const gpa = testing.allocator;
    const original = "gap = 4\ngap = 6\n";
    var base = Settings.init();
    parse(&base, original);
    try testing.expectEqual(@as(i32, 6), base.gap);
    var s = base;
    s.gap = 7;
    const out = try render(gpa, original, &s, &base);
    defer gpa.free(out);
    try testing.expectEqualStrings("gap = 7\ngap = 7\n", out);
}

test "an edit made to the file in the meantime survives a save of other keys" {
    const gpa = testing.allocator;
    // The GUI was opened on this ...
    const opened = "gap = 8\nouter_gap = 8\n";
    var base = Settings.init();
    parse(&base, opened);
    var s = base;
    s.gap = 12; // ... and the user changed `gap` only ...

    // ... while someone edited `outer_gap` and added a bind by hand.
    const on_disk_now = "gap = 8\nouter_gap = 30\nbind(\"Super+x\", \"close\")\n";
    const out = try render(gpa, on_disk_now, &s, &base);
    defer gpa.free(out);
    try testing.expectEqualStrings("gap = 12\nouter_gap = 30\nbind(\"Super+x\", \"close\")\n", out);

    // And afterwards the GUI shows the file's value for the key it didn't touch.
    var new_base = Settings.init();
    parse(&new_base, out);
    var shown = s;
    rebase(&shown, &base, &new_base);
    try testing.expectEqual(@as(i32, 12), shown.gap);
    try testing.expectEqual(@as(i32, 30), shown.outer_gap);
}

test "text fields refuse control characters, and never overflow" {
    var t: Text = .{};
    // Everything printable is fine: the writer quotes what needs quoting.
    for ("foot --x # y \"q\" \\") |ch| t.append(ch);
    try testing.expectEqualStrings("foot --x # y \"q\" \\", t.get());
    t.clear();
    t.append('a');
    t.append('\n');
    t.append(0x7f);
    try testing.expectEqualStrings("a", t.get());
    // Full: further typing is ignored, never overflows.
    for (0..400) |_| t.append('x');
    try testing.expectEqual(t.buf.len, t.len);
}

test "problem(): what blocks a save" {
    var st: [96]u8 = undefined;
    var s = Settings.init();
    try testing.expect(problem(&s, &st) == null);

    s.terminal.set("   ");
    try testing.expectEqualStrings("terminal", problem(&s, &st).?.key);
    // Quotes are fine now: they are escaped when written.
    s.terminal.set("\"my term\" --x");
    try testing.expect(problem(&s, &st) == null);
    s.terminal.set("foot -e \"htop -d 5\"");
    try testing.expect(problem(&s, &st) == null);

    s.width_presets.set("0.5, 2");
    try testing.expectEqualStrings("width_presets", problem(&s, &st).?.key);
    s.width_presets.set("");
    try testing.expect(problem(&s, &st) != null);
    s.width_presets.set("0.5 1.0");
    try testing.expect(problem(&s, &st) == null);

    s.mouse_mod = .{ .super = false };
    try testing.expectEqualStrings("mouse_mod", problem(&s, &st).?.key);
    s.mouse_mod = .{ .raw = true, .super = false }; // not ours to judge
    try testing.expect(problem(&s, &st) == null);
}

test "validPresets" {
    try testing.expect(validPresets("0.333, 0.5, 0.667, 1.0"));
    try testing.expect(validPresets("1"));
    try testing.expect(!validPresets(""));
    try testing.expect(!validPresets(" , "));
    try testing.expect(!validPresets("0"));
    try testing.expect(!validPresets("1.5"));
    try testing.expect(!validPresets("half"));
}

test "changedCount counts keys, not bytes" {
    const a = Settings.init();
    var b = a;
    try testing.expectEqual(@as(usize, 0), changedCount(&a, &b));
    b.gap += 1;
    b.dock_edge = .left;
    b.terminal.set("foot");
    try testing.expectEqual(@as(usize, 3), changedCount(&a, &b));
}

test "bind_layout: current, pinned, invalid" {
    var s = Settings.init();
    try testing.expectEqual(@as(i32, -1), s.bind_layout);
    parse(&s, "bind_layout = 1\n");
    try testing.expectEqual(@as(i32, 1), s.bind_layout);
    parse(&s, "bind_layout = \"current\"\n");
    try testing.expectEqual(@as(i32, -1), s.bind_layout);
    parse(&s, "bind_layout = 2\nbind_layout = 9\nbind_layout = \"de\"\n");
    try testing.expectEqual(@as(i32, 2), s.bind_layout);

    var buf: [16]u8 = undefined;
    try testing.expectEqualStrings("2", format(&s, "bind_layout", &buf).?);
    s.bind_layout = -1;
    try testing.expectEqualStrings("current", format(&s, "bind_layout", &buf).?);
}

test "theme: written, validated, and clearing it comments the line out" {
    const gpa = testing.allocator;
    var base = Settings.init();
    var s = base;
    s.theme.set("nord");
    var out = try render(gpa, "gap = 8\n", &s, &base);
    try testing.expect(std.mem.indexOf(u8, out, "theme(\"nord\")\n") != null);
    gpa.free(out);

    // The file has a theme, the user clears the field.
    const original = "theme(\"nord\")   -- my look\ngap = 8\n";
    base = Settings.init();
    parse(&base, original);
    try testing.expectEqualStrings("nord", base.theme.get());
    s = base;
    s.theme.clear();
    out = try render(gpa, original, &s, &base);
    defer gpa.free(out);
    try testing.expectEqualStrings("-- theme(\"nord\")   -- my look\ngap = 8\n", out);
    var back = Settings.init();
    parse(&back, out);
    try testing.expectEqual(@as(usize, 0), back.theme.len);

    // Changing it rewrites the call in place.
    s = base;
    s.theme.set("gruvbox");
    const out2 = try render(gpa, original, &s, &base);
    defer gpa.free(out2);
    try testing.expectEqualStrings("theme(\"gruvbox\")  -- my look\ngap = 8\n", out2);

    // A name that is not a file name is refused before it is written.
    var st: [96]u8 = undefined;
    s.theme.set("../etc");
    try testing.expectEqualStrings("theme", problem(&s, &st).?.key);
    s.theme.set("my theme");
    try testing.expect(problem(&s, &st) != null);
    s.theme.set("good-theme_2");
    try testing.expect(problem(&s, &st) == null);
}

test "Text caret: insert in the middle, backspace, delete, movement" {
    var t: Text = .{};
    for ("hello") |ch| t.append(ch);
    try testing.expectEqualStrings("hello", t.get());
    try testing.expectEqual(@as(usize, 5), t.pos);

    t.left();
    t.left();
    t.append('X'); // hel|lo -> helXlo
    try testing.expectEqualStrings("helXlo", t.get());
    try testing.expectEqual(@as(usize, 4), t.pos);

    t.backspace(); // removes X
    try testing.expectEqualStrings("hello", t.get());
    t.delete(); // removes the l after the caret
    try testing.expectEqualStrings("helo", t.get());

    t.home();
    t.backspace(); // nothing before the caret
    t.left(); // and nowhere to go
    try testing.expectEqualStrings("helo", t.get());
    t.end();
    t.delete(); // nothing after
    t.right();
    try testing.expectEqualStrings("helo", t.get());
    try testing.expectEqual(@as(usize, 4), t.pos);

    // A '#' is just a character now (a comment in Lua is `--`).
    t.set("a b");
    t.home();
    t.append('#');
    try testing.expectEqualStrings("#a b", t.get());
}

test "Text: set puts the caret at the end; a full field takes no more in the middle either" {
    var t: Text = .{};
    t.set("abc");
    try testing.expectEqual(@as(usize, 3), t.pos);
    for (0..400) |_| t.append('x');
    try testing.expectEqual(Text.capacity, t.len);
    t.home();
    t.append('y'); // full: refused, nothing shifted off the end
    try testing.expectEqual(Text.capacity, t.len);
    try testing.expectEqual(@as(u8, 'a'), t.get()[0]);
}

test "the switches and fonts that were added later: parse, render, read back" {
    const gpa = testing.allocator;
    var s = Settings.init();
    try testing.expect(s.focus_new_windows and s.workspace_wrap and s.clip_scroll_workspaces and s.dock_save_state);
    try testing.expect(!s.dock_auto_raise and !s.dock_single_click and !s.clip_auto_collapse and !s.clip_auto_raise);
    try testing.expectEqualStrings("Sans Bold 9", s.font_menu_title.get()); // default_config.lua
    try testing.expectEqualStrings("Sans 9", s.font_menu.get()); // default_config.lua
    try testing.expectEqualStrings("Sans 8", s.font_dock.get());

    const base = s;
    s.focus_new_windows = false;
    s.workspace_wrap = false;
    s.clip_scroll_workspaces = false;
    s.dock_auto_raise = true;
    s.dock_single_click = true;
    s.dock_save_state = false;
    s.clip_auto_collapse = true;
    s.clip_auto_raise = true;
    s.font_menu.set("Serif 12");
    try testing.expectEqual(@as(usize, 9), changedCount(&s, &base));

    const out = try render(gpa, "", &s, &base);
    defer gpa.free(out);
    try testing.expect(std.mem.indexOf(u8, out, "focus_new_windows = false\n") != null);
    try testing.expect(std.mem.indexOf(u8, out, "dock_auto_raise = true\n") != null);
    try testing.expect(std.mem.indexOf(u8, out, "font_menu = \"Serif 12\"\n") != null);
    var back = Settings.init();
    parse(&back, out);
    try testing.expectEqual(@as(usize, 0), changedCount(&s, &back));

    // An invalid font is refused, like the compositor does.
    parse(&back, "font_dock = \"\"\n");
    try testing.expectEqualStrings("Sans 8", back.font_dock.get());
}
