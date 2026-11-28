// SPDX-License-Identifier: GPL-3.0
//
// The menu that is open: the root menu (right click on the empty desktop,
// `menu_root`) or the window list (middle click, `menu_windows`). Pure model,
// no wlroots: menu_scene.zig draws it and feeds it the pointer and the keys;
// this file knows the levels (a menu and each submenu that is open), where
// they lie, which row is lit, and what a click or a key asks for (`Effect`).
//
// The look and the arithmetic are Window Maker's, ported from the river-era
// ui (attic/ui.zig): a title bar of 22 px, rows of 20 px, a submenu opening
// at the row that asked for it, a menu taller than its output scrolling.
//
// What it adds on top of that:
//
//   * `OPEN_MENU` entries are expanded when their row is first shown, not when
//     the menu opens: opening the root menu never reads a directory.
//   * The keyboard: Up/Down step over the rows (without opening submenus on
//     the way), Right/Enter open a submenu and light its first row, Left
//     closes it, Home/End/PageUp/PageDown jump, a letter jumps to the next
//     row that starts with it.
//   * Press, drag and release on a row acts (as Window Maker does), once the
//     pointer has moved after the menu opened.
//   * Rows can be ticked (`checked`) and separated (`SEPARATOR`).
//   * `openCustom`: a menu made of `SpecItem`s, for the Dock's tile menus
//     (dock_menu.zig). Choosing a row gives `Effect.custom` with its id.

const std = @import("std");
const Allocator = std.mem.Allocator;

const gfx = @import("gfx.zig");
const fsmenu = @import("fsmenu.zig");
const types = @import("types.zig");
const wm_menu = @import("wm_menu.zig");

// ---- metrics ------------------------------------------------------------------
//
// Window Maker's menus are as high as their font: a row is the font's height
// plus a few pixels, the title bar likewise. The same here, so a bigger
// `font_menu` gives a bigger menu and nothing is cut or lost in empty space
// (the old fixed 22/20 px only fitted one size). The font heights come from
// gfx.measureText, which caches them.

/// Height of the text of `font`.
fn fontH(font: [:0]const u8) i32 {
    return @max(gfx.measureText("Ag", font).h, 1);
}

/// The height of the title bar.
pub fn titleH() i32 {
    return fontH(gfx.fonts.menuTitle()) + 6;
}

/// The height of a row.
pub fn itemH() i32 {
    return fontH(gfx.fonts.menuItem()) + 4;
}

/// The space left and right of a label (the tick of a checked row is drawn
/// in the left one).
pub fn padX() i32 {
    return @max(8, @divTrunc(fontH(gfx.fonts.menuItem()), 2));
}

/// The room of the arrow of a submenu row.
pub fn arrowW() i32 {
    return @divTrunc(itemH() * 7, 10);
}

/// Where the text of a row (or of the title) starts, so that it sits in the
/// middle of the bar.
pub fn textY(bar_h: i32, font: [:0]const u8) i32 {
    return @max(0, @divTrunc(bar_h - fontH(font), 2));
}

/// Space kept free above and below a menu that is taller than the output.
const menu_margin: i32 = 4;
/// A level shows at most this many rows; more is a broken menu file.
const max_rows: usize = 500;
/// Cap for one label: a single absurd string must not make a huge buffer.
const max_label_bytes: usize = 256;
/// How deep OPEN_MENU may nest (a menu file that opens a menu file ...).
const max_expand_depth: u8 = 4;
/// The pointer has to move this far (in pixels, |dx| + |dy|) from where the
/// menu opened before a button release counts as "let go on a row".
const drag_slack: u32 = 8;
/// Rows a mouse wheel notch scrolls a long menu.
pub const wheel_rows: i32 = 3;

pub const Kind = union(enum) {
    exec: []const u8,
    shexec: []const u8,
    builtin: wm_menu.Builtin,
    /// Index into `Menu.levels`; built together with its parent.
    submenu: usize,
    /// An `OPEN_MENU` that has not been expanded yet. The first time the row
    /// is shown it becomes a `submenu` (or, if there is nothing to show, a
    /// disabled `none`).
    lazy: Lazy,
    focus_window: *types.Window,
    goto_workspace: u32,
    /// A row of a `SpecItem` menu: its id.
    custom: u32,
    /// A line between two groups of rows.
    separator,
    none,
};

/// The source of an `OPEN_MENU` row, kept until the row is shown.
pub const Lazy = struct {
    spec: []const u8,
    title: []const u8,
};

pub const Row = struct {
    label: [:0]const u8,
    shortcut: ?[:0]const u8 = null,
    enabled: bool = true,
    /// Drawn with a mark in front of the label.
    checked: bool = false,
    kind: Kind,

    pub fn isSub(r: Row) bool {
        return switch (r.kind) {
            .submenu, .lazy => true,
            else => false,
        };
    }
};

/// One row of a menu that does not come from a menu file (`Menu.openCustom`).
pub const SpecItem = struct {
    label: []const u8 = "",
    /// Handed back in `Effect.custom` when the row is chosen.
    id: u32 = 0,
    enabled: bool = true,
    checked: bool = false,
    separator: bool = false,
    /// Not empty: the row opens a submenu of these rows, titled with `label`.
    sub: []const SpecItem = &.{},
    /// Not empty: the row runs this command (`shell`: through /bin/sh) and
    /// gives `Effect.exec` / `Effect.shexec`, not `Effect.custom`. A menu a
    /// DockApp brings along is made of such rows.
    run: []const u8 = "",
    shell: bool = false,
    /// A second text at the right of the row.
    shortcut: []const u8 = "",
};

pub const Level = struct {
    title: [:0]const u8,
    rows: []Row,
    /// The level and row that opened this one.
    parent: ?usize = null,
    parent_row: usize = 0,
    /// Global top-left; set when the level is opened.
    x: i32 = 0,
    y: i32 = 0,
    w: i32 = 0,
    h: i32 = 0,
    hover: ?usize = null,
    /// A level taller than its output shows `visible` rows from row `scroll`.
    scroll: usize = 0,
    visible: usize = 0,
    open: bool = false,
    /// Needs drawing again.
    dirty: bool = true,
    /// How many `OPEN_MENU` expansions lie between this level and the root.
    depth: u8 = 0,
};

/// What a click or a key asks the compositor to do. The menu has closed
/// itself already where that is meant (`close` is the other way to say so).
pub const Effect = union(enum) {
    none,
    close,
    exec: []const u8,
    shexec: []const u8,
    builtin: wm_menu.Builtin,
    focus_window: *types.Window,
    goto_workspace: u32,
    /// The id of a `SpecItem` row.
    custom: u32,
};

pub const Key = union(enum) {
    up,
    down,
    left,
    right,
    enter,
    escape,
    home,
    end,
    page_up,
    page_down,
    /// A letter or digit typed (lower case): jump to the next row that
    /// starts with it.
    char: u8,
};

pub const Menu = struct {
    gpa: Allocator,
    /// Everything of the open menu (labels, rows, copies of EXEC lines).
    arena: std.heap.ArenaAllocator,
    levels: std.ArrayList(Level) = .empty,
    /// The output the menu opened on (global rectangle): where it may lie.
    bounds: types.Rect = .{},
    /// `menu_submenu_align = left`: the left side is tried first.
    left_first: bool = false,
    /// What `OPEN_MENU` rows are built with when they are first shown; null
    /// for a menu that has none (`openCustom`).
    wm: ?*types.WindowManager = null,
    /// Where the menu opened, and whether the pointer has moved away from
    /// there since (a button released on a row then acts).
    open_x: i32 = 0,
    open_y: i32 = 0,
    dragged: bool = false,

    pub fn init(gpa: Allocator) Menu {
        return .{ .gpa = gpa, .arena = .init(gpa) };
    }

    pub fn deinit(m: *Menu) void {
        m.levels.deinit(m.gpa);
        m.arena.deinit();
    }

    pub fn isOpen(m: *const Menu) bool {
        return m.levels.items.len > 0 and m.levels.items[0].open;
    }

    /// Forget the open menu.
    pub fn close(m: *Menu) void {
        m.levels.clearRetainingCapacity();
        _ = m.arena.reset(.retain_capacity);
        m.wm = null;
        m.dragged = false;
    }

    // ---- opening ---------------------------------------------------------------

    /// The root menu at the pointer (global x, y) on `bounds`'s output.
    pub fn openRoot(m: *Menu, wm: *types.WindowManager, bounds: types.Rect, x: i32, y: i32) !void {
        const root = wm.root_menu orelse return error.NoMenu;
        m.close();
        errdefer m.close();
        m.left_first = wm.cfg.menu_submenu_align == .left;
        m.wm = wm;
        const top = try m.buildLevel(wm, root, 0);
        m.show(top, bounds, x, y);
    }

    /// The window list at the pointer.
    pub fn openWindows(m: *Menu, wm: *types.WindowManager, bounds: types.Rect, x: i32, y: i32) !void {
        m.close();
        errdefer m.close();
        m.left_first = wm.cfg.menu_submenu_align == .left;
        m.wm = wm;
        const top = try m.buildWindowLevel(wm);
        m.show(top, bounds, x, y);
    }

    /// A menu of `items` at the pointer (the Dock's tile menus). The rows and
    /// their labels are copied: `items` may go away at once.
    pub fn openCustom(
        m: *Menu,
        bounds: types.Rect,
        left_first: bool,
        x: i32,
        y: i32,
        title: []const u8,
        items: []const SpecItem,
    ) !void {
        m.close();
        errdefer m.close();
        m.left_first = left_first;
        const top = try m.buildSpecLevel(title, items);
        m.show(top, bounds, x, y);
    }

    fn show(m: *Menu, top: usize, bounds: types.Rect, x: i32, y: i32) void {
        m.bounds = bounds;
        m.open_x = x;
        m.open_y = y;
        m.dragged = false;
        const lvl = &m.levels.items[top];
        fitToBounds(lvl, bounds);
        // Window Maker puts the title bar's middle at the pointer.
        lvl.x = x - @divTrunc(lvl.w, 2);
        lvl.y = y - @divTrunc(titleH(), 2);
        clampToBounds(lvl, bounds);
        lvl.open = true;
        lvl.dirty = true;
    }

    // ---- building the levels ---------------------------------------------------

    fn a(m: *Menu) Allocator {
        return m.arena.allocator();
    }

    fn zdup(m: *Menu, s: []const u8) ![:0]const u8 {
        return m.a().dupeZ(u8, clipUtf8(s, max_label_bytes));
    }

    fn buildLevel(m: *Menu, wm: *types.WindowManager, menu: *const wm_menu.Menu, depth: u8) Allocator.Error!usize {
        const me = m.levels.items.len;
        // Reserve our slot first so that children get larger indices.
        try m.levels.append(m.gpa, undefined);

        var rows: std.ArrayList(Row) = .empty;
        for (menu.items) |it| {
            if (rows.items.len >= max_rows) break;
            const label = try m.zdup(it.label);
            const shortcut: ?[:0]const u8 = if (it.shortcut) |s| try m.zdup(s) else null;
            switch (it.action) {
                .submenu => |sub| {
                    const child = try m.buildLevel(wm, sub, depth);
                    try rows.append(m.a(), .{ .label = label, .kind = .{ .submenu = child } });
                },
                .exec => |c| try rows.append(m.a(), .{ .label = label, .shortcut = shortcut, .checked = it.checked, .kind = .{ .exec = try m.a().dupe(u8, c) } }),
                .shexec => |c| try rows.append(m.a(), .{ .label = label, .shortcut = shortcut, .checked = it.checked, .kind = .{ .shexec = try m.a().dupe(u8, c) } }),
                .builtin => |b| switch (b) {
                    .workspace_menu => {
                        const child = try m.buildWorkspaceLevel(wm);
                        try rows.append(m.a(), .{ .label = label, .kind = .{ .submenu = child } });
                    },
                    .windows_menu => {
                        const child = try m.buildWindowLevel(wm);
                        try rows.append(m.a(), .{ .label = label, .kind = .{ .submenu = child } });
                    },
                    .info_panel, .legal_panel => {
                        const child = try m.buildTextLevel(wm, b);
                        try rows.append(m.a(), .{ .label = label, .kind = .{ .submenu = child } });
                    },
                    else => try rows.append(m.a(), .{ .label = label, .shortcut = shortcut, .enabled = it.enabled(), .kind = .{ .builtin = b } }),
                },
                // Not read now: a directory is listed when its row is shown, so
                // opening the menu never touches the disk (see `childOf`).
                .open_menu => |spec| {
                    if (depth < max_expand_depth) {
                        try rows.append(m.a(), .{ .label = label, .kind = .{ .lazy = .{
                            .spec = try m.a().dupe(u8, spec),
                            .title = try m.a().dupe(u8, clipUtf8(it.label, max_label_bytes)),
                        } } });
                    } else {
                        try rows.append(m.a(), .{ .label = label, .enabled = false, .kind = .none });
                    }
                },
                .separator => try rows.append(m.a(), .{ .label = "", .enabled = false, .kind = .separator }),
                .label => try rows.append(m.a(), .{ .label = label, .shortcut = shortcut, .enabled = false, .kind = .none }),
                .unknown => try rows.append(m.a(), .{ .label = label, .enabled = false, .kind = .none }),
            }
        }
        m.levels.items[me] = .{ .title = try m.zdup(menu.title), .rows = try rows.toOwnedSlice(m.a()), .depth = depth };
        measure(&m.levels.items[me]);
        return me;
    }

    /// A level for a `SpecItem` menu (submenus are built with it).
    fn buildSpecLevel(m: *Menu, title: []const u8, items: []const SpecItem) Allocator.Error!usize {
        const me = m.levels.items.len;
        try m.levels.append(m.gpa, undefined);
        var rows: std.ArrayList(Row) = .empty;
        for (items) |it| {
            if (rows.items.len >= max_rows) break;
            if (it.separator) {
                try rows.append(m.a(), .{ .label = "", .enabled = false, .kind = .separator });
                continue;
            }
            const label = try m.zdup(it.label);
            const shortcut: ?[:0]const u8 = if (it.shortcut.len > 0) try m.zdup(it.shortcut) else null;
            if (it.sub.len > 0) {
                const child = try m.buildSpecLevel(it.label, it.sub);
                try rows.append(m.a(), .{ .label = label, .enabled = it.enabled, .kind = .{ .submenu = child } });
            } else if (it.run.len > 0) {
                const cmd = try m.a().dupe(u8, it.run);
                try rows.append(m.a(), .{
                    .label = label,
                    .shortcut = shortcut,
                    .enabled = it.enabled,
                    .checked = it.checked,
                    .kind = if (it.shell) .{ .shexec = cmd } else .{ .exec = cmd },
                });
            } else {
                try rows.append(m.a(), .{ .label = label, .shortcut = shortcut, .enabled = it.enabled, .checked = it.checked, .kind = .{ .custom = it.id } });
            }
        }
        m.levels.items[me] = .{ .title = try m.zdup(title), .rows = try rows.toOwnedSlice(m.a()) };
        measure(&m.levels.items[me]);
        return me;
    }

    /// The level that row `idx` of level `li` opens, built now if it is an
    /// `OPEN_MENU` that was not expanded yet. Null: the row opens nothing (a
    /// row that turns out to have nothing behind it becomes disabled).
    fn childOf(m: *Menu, li: usize, idx: usize) ?usize {
        // `rows` lives in the arena: the pointer stays good when `levels`
        // grows below.
        const row = &m.levels.items[li].rows[idx];
        switch (row.kind) {
            .submenu => |c| return c,
            .lazy => |lz| {
                const depth = m.levels.items[li].depth + 1;
                const mark = m.levels.items.len;
                const built: ?usize = blk: {
                    const wm = m.wm orelse break :blk null;
                    const sub = fsmenu.expand(m.a(), lz.spec, lz.title) orelse break :blk null;
                    break :blk m.buildLevel(wm, sub, depth) catch null;
                };
                if (built) |c| {
                    row.kind = .{ .submenu = c };
                    return c;
                }
                // Out of memory half way leaves slots that were never filled.
                m.levels.shrinkRetainingCapacity(mark);
                row.enabled = false;
                row.kind = .none;
                m.levels.items[li].dirty = true;
                return null;
            },
            else => return null,
        }
    }

    fn buildWorkspaceLevel(m: *Menu, wm: *types.WindowManager) Allocator.Error!usize {
        const me = m.levels.items.len;
        try m.levels.append(m.gpa, undefined);
        var rows: std.ArrayList(Row) = .empty;
        if (wm.outputs.first()) |out| {
            const names = types.workspaceNames(wm, out);
            var i: u32 = 0;
            while (i < out.workspace_count) : (i += 1) {
                const mark: []const u8 = if (i == out.active) "* " else "  ";
                const label = if (i < names.len and names[i].len > 0)
                    try std.fmt.allocPrintSentinel(m.a(), "{s}{d}: {s}", .{ mark, i + 1, clipUtf8(names[i], 64) }, 0)
                else
                    try std.fmt.allocPrintSentinel(m.a(), "{s}Workspace {d}", .{ mark, i + 1 }, 0);
                try rows.append(m.a(), .{ .label = label, .kind = .{ .goto_workspace = i } });
            }
        }
        m.levels.items[me] = .{ .title = "Workspaces", .rows = try rows.toOwnedSlice(m.a()) };
        measure(&m.levels.items[me]);
        return me;
    }

    /// The Info and Legal panels: read-only lines, closed like any menu.
    fn buildTextLevel(m: *Menu, wm: *types.WindowManager, which: wm_menu.Builtin) Allocator.Error!usize {
        const me = m.levels.items.len;
        try m.levels.append(m.gpa, undefined);
        var rows: std.ArrayList(Row) = .empty;
        const lines: []const []const u8 = switch (which) {
            .info_panel => &.{
                "wmaker-wl",
                "A Window Maker style window manager",
                "and Wayland compositor (wlroots).",
                "",
                "Configuration:",
            },
            else => &.{
                "wmaker-wl is free software,",
                "licensed under the GNU GPL,",
                "version 3.",
                "It comes with no warranty.",
                "",
                "Modelled on Window Maker (GPL),",
                "by Alfredo K. Kojima, Dan Pascu et al.",
            },
        };
        for (lines) |l| try rows.append(m.a(), .{ .label = try m.zdup(l), .enabled = false, .kind = .none });
        if (which == .info_panel) {
            const cfg_line = try std.fmt.allocPrint(m.a(), "  {s}", .{clipUtf8(wm.cfg.config_file, 70)});
            try rows.append(m.a(), .{ .label = try m.zdup(cfg_line), .enabled = false, .kind = .none });
        }
        m.levels.items[me] = .{
            .title = if (which == .info_panel) "Info" else "Legal",
            .rows = try rows.toOwnedSlice(m.a()),
        };
        measure(&m.levels.items[me]);
        return me;
    }

    fn buildWindowLevel(m: *Menu, wm: *types.WindowManager) Allocator.Error!usize {
        const me = m.levels.items.len;
        try m.levels.append(m.gpa, undefined);
        var rows: std.ArrayList(Row) = .empty;
        var it = wm.windows.first();
        while (it) |w| : (it = types.nextWindow(w, wm)) {
            if (rows.items.len >= max_rows) break;
            if (w.closed or (w.workspace == null and !w.minimized)) continue;
            // Window Maker's SkipWindowList (DockApps have it by default).
            if (w.attrs.is("skip_window_list")) continue;
            const title = w.title orelse w.app_id orelse "(untitled)";
            // A minimized window is shown in brackets, like Window Maker shows
            // miniwindows; choosing it brings it back.
            const label = if (w.minimized)
                try std.fmt.allocPrintSentinel(m.a(), "({s})", .{clipUtf8(title, max_label_bytes - 4)}, 0)
            else
                try std.fmt.allocPrintSentinel(m.a(), "[{d}] {s}", .{ w.workspace.?.index + 1, clipUtf8(title, max_label_bytes - 8) }, 0);
            try rows.append(m.a(), .{ .label = label, .kind = .{ .focus_window = w } });
        }
        if (rows.items.len == 0) try rows.append(m.a(), .{ .label = "(no windows)", .enabled = false, .kind = .none });
        m.levels.items[me] = .{ .title = "Windows", .rows = try rows.toOwnedSlice(m.a()) };
        measure(&m.levels.items[me]);
        return me;
    }

    // ---- input -----------------------------------------------------------------

    /// The topmost open level under a global point.
    pub fn levelAt(m: *const Menu, x: i32, y: i32) ?usize {
        var i = m.levels.items.len;
        while (i > 0) {
            i -= 1;
            const l = m.levels.items[i];
            if (!l.open) continue;
            if (x >= l.x and x < l.x + l.w and y >= l.y and y < l.y + l.h) return i;
        }
        return null;
    }

    /// The pointer moved. Returns whether anything has to be drawn again.
    pub fn pointerMotion(m: *Menu, x: i32, y: i32) bool {
        if (!m.dragged and @abs(x - m.open_x) + @abs(y - m.open_y) >= drag_slack) m.dragged = true;
        const li = m.levelAt(x, y) orelse return false;
        const lvl = &m.levels.items[li];
        const row = rowAt(lvl, y - lvl.y);
        // Over the title bar or a disabled row: the lit row stays as it was.
        if (row == null) return false;
        return m.setHover(li, row, true);
    }

    /// A button went up at a global point. After a drag (the pointer moved
    /// since the menu opened) that is a choice, as in Window Maker: press the
    /// button on the desktop, move to a row, let go. Without a drag it is
    /// the end of the click that opened the menu and does nothing.
    pub fn release(m: *Menu, x: i32, y: i32) Effect {
        if (!m.dragged) return .none;
        const li = m.levelAt(x, y) orelse return .none;
        const lvl = &m.levels.items[li];
        const row = rowAt(lvl, y - lvl.y) orelse return .none;
        return m.activate(li, row);
    }

    /// A button went down at a global point. A click outside every level
    /// closes the menu.
    pub fn click(m: *Menu, x: i32, y: i32, button_left_or_right: bool) Effect {
        const li = m.levelAt(x, y) orelse {
            m.close();
            return .close;
        };
        if (!button_left_or_right) return .none;
        const lvl = &m.levels.items[li];
        const row = rowAt(lvl, y - lvl.y) orelse return .none;
        return m.activate(li, row);
    }

    pub fn key(m: *Menu, k: Key) Effect {
        const li = m.deepestOpen() orelse return .none;
        switch (k) {
            .escape => {
                m.close();
                return .close;
            },
            .up => m.stepHover(li, -1),
            .down => m.stepHover(li, 1),
            .home => m.hoverEdge(li, true),
            .end => m.hoverEdge(li, false),
            .page_up => m.stepPage(li, -1),
            .page_down => m.stepPage(li, 1),
            .left => if (m.levels.items[li].parent != null) m.closeLevel(li),
            // Right only goes into a submenu: it must not run a plain row.
            .right => if (m.levels.items[li].hover) |i| {
                if (m.levels.items[li].rows[i].isSub()) m.openByKey(li, i);
            },
            .enter => if (m.levels.items[li].hover) |i| {
                if (!m.levels.items[li].rows[i].enabled) return .none;
                if (m.levels.items[li].rows[i].isSub()) {
                    m.openByKey(li, i);
                    return .none;
                }
                return m.activate(li, i);
            },
            .char => |c| m.jumpTo(li, c),
        }
        return .none;
    }

    /// The wheel over a level scrolls it, if it scrolls. True: draw again.
    pub fn scroll(m: *Menu, x: i32, y: i32, rows: i32) bool {
        const li = m.levelAt(x, y) orelse return false;
        const lvl = &m.levels.items[li];
        const n = shown(lvl);
        if (n >= lvl.rows.len) return false;
        const max: i32 = @intCast(lvl.rows.len - n);
        const next: i32 = std.math.clamp(@as(i32, @intCast(lvl.scroll)) + rows, 0, max);
        if (next == lvl.scroll) return false;
        lvl.scroll = @intCast(next);
        lvl.dirty = true;
        // The row under the pointer is another one now.
        m.closeChildrenOf(li);
        lvl.hover = rowAt(lvl, y - lvl.y);
        if (lvl.hover) |h| _ = m.openRow(li, h);
        return true;
    }

    fn deepestOpen(m: *const Menu) ?usize {
        var best: ?usize = null;
        for (m.levels.items, 0..) |l, i| if (l.open) {
            best = i;
        };
        return best;
    }

    /// Light row `idx` (or none). `open_sub`: if it is a submenu row, open it
    /// (the pointer does; the keyboard does not, or it could never step past
    /// a submenu row).
    fn setHover(m: *Menu, li: usize, idx: ?usize, open_sub: bool) bool {
        if (m.levels.items[li].hover == idx) return false;
        m.levels.items[li].hover = idx;
        m.levels.items[li].dirty = true;
        // Hovering another row closes what this level had opened.
        m.closeChildrenOf(li);
        if (open_sub) if (idx) |i| {
            _ = m.openRow(li, i);
        };
        return true;
    }

    /// Open the submenu of a row, if it has one. True if it is open now.
    fn openRow(m: *Menu, li: usize, row: usize) bool {
        if (!m.levels.items[li].rows[row].isSub()) return false;
        const child = m.childOf(li, row) orelse return false;
        m.openChild(li, row, child);
        return true;
    }

    /// Right or Enter on a submenu row: open it and light its first row.
    fn openByKey(m: *Menu, li: usize, row: usize) void {
        m.closeChildrenOf(li);
        if (!m.openRow(li, row)) return;
        if (m.childOf(li, row)) |child| m.stepHover(child, 1);
    }

    fn stepHover(m: *Menu, li: usize, dir: i32) void {
        const lvl = &m.levels.items[li];
        const n: i32 = @intCast(lvl.rows.len);
        if (n == 0) return;
        var i: i32 = if (lvl.hover) |h| @intCast(h) else if (dir > 0) -1 else n;
        var tries: i32 = 0;
        while (tries < n) : (tries += 1) {
            i = @mod(i + dir, n);
            if (lvl.rows[@intCast(i)].enabled) {
                ensureVisible(lvl, @intCast(i));
                _ = m.setHover(li, @intCast(i), false);
                return;
            }
        }
    }

    /// Home / End: the first or the last row that can be chosen.
    fn hoverEdge(m: *Menu, li: usize, first: bool) void {
        const lvl = &m.levels.items[li];
        const n = lvl.rows.len;
        var k: usize = 0;
        while (k < n) : (k += 1) {
            const i = if (first) k else n - 1 - k;
            if (!lvl.rows[i].enabled) continue;
            ensureVisible(lvl, i);
            _ = m.setHover(li, i, false);
            return;
        }
    }

    /// PageUp / PageDown: a screenful of rows, without wrapping round.
    fn stepPage(m: *Menu, li: usize, dir: i32) void {
        const lvl = &m.levels.items[li];
        const n: i32 = @intCast(lvl.rows.len);
        if (n == 0) return;
        const cur: i32 = if (lvl.hover) |h| @intCast(h) else {
            m.hoverEdge(li, dir > 0);
            return;
        };
        const page: i32 = @max(1, @as(i32, @intCast(shown(lvl))) - 1);
        var target = std.math.clamp(cur + dir * page, 0, n - 1);
        // Land on a row that can be chosen: look back towards where we were.
        while (target != cur and !lvl.rows[@intCast(target)].enabled) target -= dir;
        if (target == cur) return;
        ensureVisible(lvl, @intCast(target));
        _ = m.setHover(li, @intCast(target), false);
    }

    /// A letter typed: the next row (after the lit one, wrapping) whose label
    /// starts with it.
    fn jumpTo(m: *Menu, li: usize, c: u8) void {
        const lvl = &m.levels.items[li];
        const n = lvl.rows.len;
        if (n == 0) return;
        const start: usize = if (lvl.hover) |h| h + 1 else 0;
        var k: usize = 0;
        while (k < n) : (k += 1) {
            const i = (start + k) % n;
            const r = lvl.rows[i];
            if (!r.enabled or firstChar(r.label) != c) continue;
            ensureVisible(lvl, i);
            _ = m.setHover(li, i, false);
            return;
        }
    }

    fn closeChildrenOf(m: *Menu, li: usize) void {
        for (m.levels.items, 0..) |*l, i| {
            if (l.open and l.parent != null and l.parent.? == li) m.closeLevel(i);
        }
    }

    fn closeLevel(m: *Menu, li: usize) void {
        const lvl = &m.levels.items[li];
        if (!lvl.open) return;
        m.closeChildrenOf(li);
        lvl.open = false;
        lvl.hover = null;
    }

    fn openChild(m: *Menu, parent: usize, row: usize, child: usize) void {
        const pl = m.levels.items[parent];
        var cl = &m.levels.items[child];
        cl.parent = parent;
        cl.parent_row = row;
        cl.hover = null;
        cl.dirty = true;
        const right_x = pl.x + pl.w - 2;
        const left_x = pl.x - cl.w + 2;
        cl.y = pl.y + @as(i32, @intCast(row -| pl.scroll)) * itemH();
        fitToBounds(cl, m.bounds);
        // `menu_submenu_align` is the side tried first; flip to the other one
        // when the submenu would leave the output on that side.
        if (m.left_first) {
            cl.x = left_x;
            if (cl.x < m.bounds.x) cl.x = right_x;
        } else {
            cl.x = right_x;
            if (cl.x + cl.w > m.bounds.right()) cl.x = left_x;
        }
        clampToBounds(cl, m.bounds);
        cl.open = true;
    }

    fn activate(m: *Menu, li: usize, idx: usize) Effect {
        const row = m.levels.items[li].rows[idx];
        if (!row.enabled) return .none;
        const effect: Effect = switch (row.kind) {
            .submenu, .lazy => {
                m.closeChildrenOf(li);
                _ = m.openRow(li, idx);
                return .none;
            },
            .exec => |c| .{ .exec = c },
            .shexec => |c| .{ .shexec = c },
            .focus_window => |w| .{ .focus_window = w },
            .goto_workspace => |i| .{ .goto_workspace = i },
            .custom => |id| .{ .custom = id },
            .builtin => |b| .{ .builtin = b },
            .separator, .none => return .none,
        };
        // The effect's strings live in the arena: copy what the caller needs
        // before it calls `close` (the compositor runs it first, then closes).
        return effect;
    }

    /// Mark every level drawn.
    pub fn clean(m: *Menu) void {
        for (m.levels.items) |*l| l.dirty = false;
    }
};

// ---- geometry ----------------------------------------------------------------

pub fn measure(lvl: *Level) void {
    var w: i32 = gfx.measureText(lvl.title, gfx.fonts.menuTitle()).w + 2 * padX();
    for (lvl.rows) |r| {
        var rw = gfx.measureText(r.label, gfx.fonts.menuItem()).w + 2 * padX();
        if (r.shortcut) |s| rw += gfx.measureText(s, gfx.fonts.menuItem()).w + 2 * padX();
        if (r.isSub()) rw += arrowW();
        w = @max(w, rw);
    }
    lvl.w = w;
    lvl.h = titleH() + @as(i32, @intCast(lvl.rows.len)) * itemH() + 2;
    lvl.visible = lvl.rows.len;
    lvl.scroll = 0;
}

/// How many rows are on screen.
pub fn shown(lvl: *const Level) usize {
    return if (lvl.visible == 0) lvl.rows.len else @min(lvl.visible, lvl.rows.len);
}

/// A level taller than its output is cut to what fits and scrolls.
pub fn fitToBounds(lvl: *Level, bounds: types.Rect) void {
    const natural = titleH() + @as(i32, @intCast(lvl.rows.len)) * itemH() + 2;
    const room = bounds.h - 2 * menu_margin;
    if (bounds.h <= 0 or natural <= room) {
        lvl.h = natural;
        lvl.visible = lvl.rows.len;
        lvl.scroll = 0;
        return;
    }
    const fit: usize = @intCast(@max(1, @divTrunc(room - titleH() - 2, itemH())));
    lvl.visible = @min(fit, lvl.rows.len);
    lvl.h = titleH() + @as(i32, @intCast(lvl.visible)) * itemH() + 2;
    lvl.scroll = @min(lvl.scroll, lvl.rows.len - lvl.visible);
}

pub fn clampToBounds(lvl: *Level, r: types.Rect) void {
    lvl.x = std.math.clamp(lvl.x, r.x, @max(r.x, r.right() - lvl.w));
    lvl.y = std.math.clamp(lvl.y, r.y, @max(r.y, r.bottom() - lvl.h));
}

/// Scroll just enough that row `idx` is on screen.
fn ensureVisible(lvl: *Level, idx: usize) void {
    const n = shown(lvl);
    if (n == 0) return;
    if (idx < lvl.scroll) {
        lvl.scroll = idx;
    } else if (idx >= lvl.scroll + n) {
        lvl.scroll = idx + 1 - n;
    }
    lvl.dirty = true;
}

/// The enabled row at a y inside the level (0 = its top edge).
pub fn rowAt(lvl: *const Level, y: i32) ?usize {
    if (y < titleH()) return null;
    const k: usize = @intCast(@divTrunc(y - titleH(), itemH()));
    if (k >= shown(lvl)) return null;
    const i = lvl.scroll + k;
    if (i >= lvl.rows.len) return null;
    if (!lvl.rows[i].enabled) return null;
    return i;
}

/// At most `max` bytes of `s`, cut on a character boundary.
fn clipUtf8(s: []const u8, max: usize) []const u8 {
    if (s.len <= max) return s;
    var n = max;
    while (n > 0 and (s[n] & 0xc0) == 0x80) n -= 1;
    return s[0..n];
}

/// The letter a row is found by when typing: the first letter or digit of its
/// label, lower case (a leading `[3] ` of the window list is skipped).
fn firstChar(label: []const u8) u8 {
    var s = label;
    if (s.len > 0 and s[0] == '[') {
        if (std.mem.indexOf(u8, s, "] ")) |e| s = s[e + 2 ..];
    }
    for (s) |ch| if (std.ascii.isAlphanumeric(ch)) return std.ascii.toLower(ch);
    return 0;
}

// ---- tests ---------------------------------------------------------------------

fn testLevel(rows: []Row) Level {
    var l: Level = .{ .title = "Applications", .rows = rows };
    measure(&l);
    return l;
}

test "menu layout: height follows the row count, width follows the text" {
    var rows = [_]Row{
        .{ .label = "Terminal", .kind = .none },
        .{ .label = "A much longer entry than the others", .kind = .none },
    };
    const l = testLevel(&rows);
    try std.testing.expectEqual(titleH() + 2 * itemH() + 2, l.h);
    try std.testing.expect(l.w > 2 * padX());
}

test "rowAt maps y to rows, skips the title and disabled rows" {
    var rows = [_]Row{
        .{ .label = "one", .kind = .none },
        .{ .label = "two", .enabled = false, .kind = .none },
        .{ .label = "three", .kind = .none },
    };
    const l = testLevel(&rows);
    try std.testing.expectEqual(@as(?usize, null), rowAt(&l, 5));
    try std.testing.expectEqual(@as(?usize, 0), rowAt(&l, titleH() + 1));
    try std.testing.expectEqual(@as(?usize, null), rowAt(&l, titleH() + itemH() + 1));
    try std.testing.expectEqual(@as(?usize, 2), rowAt(&l, titleH() + 2 * itemH() + 1));
    try std.testing.expectEqual(@as(?usize, null), rowAt(&l, titleH() + 3 * itemH() + 1));
}

test "clampToBounds keeps a level on its output" {
    var rows = [_]Row{.{ .label = "x", .kind = .none }};
    var l = testLevel(&rows);
    const out: types.Rect = .{ .x = 0, .y = 0, .w = 800, .h = 600 };
    l.x = 790;
    l.y = 590;
    clampToBounds(&l, out);
    try std.testing.expect(l.x + l.w <= 800);
    try std.testing.expect(l.y + l.h <= 600);
    l.x = -50;
    l.y = -50;
    clampToBounds(&l, out);
    try std.testing.expectEqual(@as(i32, 0), l.x);
    try std.testing.expectEqual(@as(i32, 0), l.y);
}

test "a level taller than its output is cut and scrolls" {
    var rows: [100]Row = undefined;
    for (&rows) |*r| r.* = .{ .label = "row", .kind = .none };
    var l = testLevel(&rows);
    fitToBounds(&l, .{ .x = 0, .y = 0, .w = 800, .h = 300 });
    try std.testing.expect(l.visible < 100);
    try std.testing.expect(l.h <= 300);
    ensureVisible(&l, 99);
    try std.testing.expectEqual(@as(usize, 100 - l.visible), l.scroll);
    ensureVisible(&l, 0);
    try std.testing.expectEqual(@as(usize, 0), l.scroll);
}

test "keys step over disabled rows, wrap, and escape closes" {
    var m = Menu.init(std.testing.allocator);
    defer m.deinit();
    var rows = [_]Row{
        .{ .label = "a", .kind = .none },
        .{ .label = "b", .enabled = false, .kind = .none },
        .{ .label = "c", .kind = .{ .builtin = .exit } },
    };
    try m.levels.append(m.gpa, testLevel(&rows));
    m.levels.items[0].open = true;
    _ = m.key(.down);
    try std.testing.expectEqual(@as(?usize, 0), m.levels.items[0].hover);
    _ = m.key(.down);
    try std.testing.expectEqual(@as(?usize, 2), m.levels.items[0].hover);
    _ = m.key(.down);
    try std.testing.expectEqual(@as(?usize, 0), m.levels.items[0].hover);
    _ = m.key(.up);
    try std.testing.expectEqual(@as(?usize, 2), m.levels.items[0].hover);
    switch (m.key(.enter)) {
        .builtin => |b| try std.testing.expectEqual(wm_menu.Builtin.exit, b),
        else => return error.TestUnexpectedResult,
    }
    try std.testing.expectEqual(Effect.close, m.key(.escape));
    try std.testing.expect(!m.isOpen());
}

test "a click outside closes, a click on a row acts, hover opens a submenu" {
    var m = Menu.init(std.testing.allocator);
    defer m.deinit();
    var child_rows = [_]Row{.{ .label = "child", .kind = .{ .builtin = .exit } }};
    var rows = [_]Row{
        .{ .label = "plain", .kind = .{ .builtin = .refresh } },
        .{ .label = "more", .kind = .{ .submenu = 1 } },
    };
    var top = testLevel(&rows);
    top.x = 100;
    top.y = 100;
    top.open = true;
    var child = testLevel(&child_rows);
    child.title = "More";
    m.bounds = .{ .x = 0, .y = 0, .w = 1000, .h = 800 };
    try m.levels.append(m.gpa, top);
    try m.levels.append(m.gpa, child);

    // Hovering the submenu row opens the child next to it.
    try std.testing.expect(m.pointerMotion(110, 100 + titleH() + itemH() + 2));
    try std.testing.expect(m.levels.items[1].open);
    try std.testing.expectEqual(m.levels.items[0].x + m.levels.items[0].w - 2, m.levels.items[1].x);
    // Hovering the other row closes it again.
    try std.testing.expect(m.pointerMotion(110, 100 + titleH() + 2));
    try std.testing.expect(!m.levels.items[1].open);

    // A click on a row asks for its action; the title bar does nothing.
    switch (m.click(110, 100 + titleH() + 2, true)) {
        .builtin => |b| try std.testing.expectEqual(wm_menu.Builtin.refresh, b),
        else => return error.TestUnexpectedResult,
    }
    try std.testing.expectEqual(Effect.none, m.click(110, 105, true));
    // A click away from every level closes the menu.
    try std.testing.expectEqual(Effect.close, m.click(900, 700, true));
    try std.testing.expect(!m.isOpen());
}

const test_bounds: types.Rect = .{ .x = 0, .y = 0, .w = 1000, .h = 800 };

test "arrow keys step over a submenu row without opening it; Right opens it and lights its first row" {
    var m = Menu.init(std.testing.allocator);
    defer m.deinit();
    const more = [_]SpecItem{
        .{ .label = "inner one", .id = 11 },
        .{ .label = "inner two", .id = 12 },
    };
    const items = [_]SpecItem{
        .{ .label = "plain", .id = 1 },
        .{ .label = "more", .sub = &more },
        .{ .label = "last", .id = 3 },
    };
    try m.openCustom(test_bounds, false, 100, 100, "Menu", &items);

    _ = m.key(.down);
    _ = m.key(.down);
    // The submenu row is lit, and its submenu is not open: a third Down goes on.
    try std.testing.expectEqual(@as(?usize, 1), m.levels.items[0].hover);
    try std.testing.expect(!m.levels.items[1].open);
    _ = m.key(.down);
    try std.testing.expectEqual(@as(?usize, 2), m.levels.items[0].hover);
    // Right on a plain row does nothing at all (it must not run the row).
    try std.testing.expectEqual(Effect.none, m.key(.right));
    _ = m.key(.up);
    // Right on the submenu row opens it and lights its first row.
    try std.testing.expectEqual(Effect.none, m.key(.right));
    try std.testing.expect(m.levels.items[1].open);
    try std.testing.expectEqual(@as(?usize, 0), m.levels.items[1].hover);
    // Down now steps inside the submenu; Enter chooses; Left would close it.
    _ = m.key(.down);
    switch (m.key(.enter)) {
        .custom => |id| try std.testing.expectEqual(@as(u32, 12), id),
        else => return error.TestUnexpectedResult,
    }
    _ = m.key(.left);
    try std.testing.expect(!m.levels.items[1].open);
}

test "Home, End, PageDown and letters jump over separators and disabled rows" {
    var m = Menu.init(std.testing.allocator);
    defer m.deinit();
    const items = [_]SpecItem{
        .{ .label = "Alpha", .id = 1 },
        .{ .separator = true },
        .{ .label = "Beta", .id = 2, .enabled = false },
        .{ .label = "Gamma", .id = 3 },
        .{ .label = "[2] gnu window", .id = 4 },
        .{ .label = "Delta", .id = 5 },
    };
    try m.openCustom(test_bounds, false, 50, 50, "Menu", &items);
    const top = &m.levels.items[0];

    _ = m.key(.end);
    try std.testing.expectEqual(@as(?usize, 5), top.hover);
    _ = m.key(.home);
    try std.testing.expectEqual(@as(?usize, 0), top.hover);
    // `g` finds Gamma first, then the window line (its `[2] ` is skipped), then wraps.
    _ = m.key(.{ .char = 'g' });
    try std.testing.expectEqual(@as(?usize, 3), top.hover);
    _ = m.key(.{ .char = 'g' });
    try std.testing.expectEqual(@as(?usize, 4), top.hover);
    _ = m.key(.{ .char = 'g' });
    try std.testing.expectEqual(@as(?usize, 3), top.hover);
    // `b` is a disabled row: the lit row stays.
    _ = m.key(.{ .char = 'b' });
    try std.testing.expectEqual(@as(?usize, 3), top.hover);
    // The separator is never lit, from either side.
    _ = m.key(.home);
    _ = m.key(.down);
    try std.testing.expectEqual(@as(?usize, 3), top.hover);
    _ = m.key(.page_down);
    try std.testing.expectEqual(@as(?usize, 5), top.hover);
    _ = m.key(.page_up);
    try std.testing.expectEqual(@as(?usize, 0), top.hover);
}

test "a custom menu: ticks, ids, and a click gives the id of the row" {
    var m = Menu.init(std.testing.allocator);
    defer m.deinit();
    const items = [_]SpecItem{
        .{ .label = "Normal", .id = 10 },
        .{ .label = "Keep on Top", .id = 12, .checked = true },
        .{ .separator = true },
        .{ .label = "Remove", .id = 99, .enabled = false },
    };
    try m.openCustom(test_bounds, false, 400, 300, "Dock", &items);
    const top = m.levels.items[0];
    try std.testing.expect(top.rows[1].checked);
    try std.testing.expect(!top.rows[0].checked);
    try std.testing.expect(top.rows[2].kind == .separator);
    try std.testing.expectEqualStrings("Dock", top.title);

    // The separator and the disabled row cannot be hit.
    try std.testing.expectEqual(@as(?usize, null), rowAt(&top, titleH() + 2 * itemH() + 1));
    try std.testing.expectEqual(@as(?usize, null), rowAt(&top, titleH() + 3 * itemH() + 1));
    switch (m.click(top.x + 5, top.y + titleH() + itemH() + 1, true)) {
        .custom => |id| try std.testing.expectEqual(@as(u32, 12), id),
        else => return error.TestUnexpectedResult,
    }
}

test "a button released on a row acts only after the pointer moved" {
    var m = Menu.init(std.testing.allocator);
    defer m.deinit();
    const items = [_]SpecItem{
        .{ .label = "one", .id = 1 },
        .{ .label = "two", .id = 2 },
    };
    try m.openCustom(test_bounds, false, 400, 300, "Menu", &items);
    const top = m.levels.items[0];
    const row_x = top.x + 5;
    const row_y = top.y + titleH() + 1;

    // The release of the click that opened the menu: nothing happens.
    try std.testing.expectEqual(Effect.none, m.release(row_x, row_y));
    // Jitter of a few pixels around the opening point is not a drag either.
    _ = m.pointerMotion(400 + 3, 300 + 2);
    try std.testing.expectEqual(Effect.none, m.release(row_x, row_y));
    // Moved on to the second row, then let go there: that row is chosen.
    _ = m.pointerMotion(row_x + 20, row_y + itemH() + 10);
    switch (m.release(row_x + 20, row_y + itemH() + 10)) {
        .custom => |id| try std.testing.expectEqual(@as(u32, 2), id),
        else => return error.TestUnexpectedResult,
    }
}

test "Enter on a disabled row and Right on a menu without lit row do nothing" {
    var m = Menu.init(std.testing.allocator);
    defer m.deinit();
    const items = [_]SpecItem{.{ .label = "off", .id = 1, .enabled = false }};
    try m.openCustom(test_bounds, false, 10, 10, "Menu", &items);
    try std.testing.expectEqual(Effect.none, m.key(.enter));
    try std.testing.expectEqual(Effect.none, m.key(.right));
    try std.testing.expectEqual(Effect.none, m.key(.down));
    try std.testing.expectEqual(@as(?usize, null), m.levels.items[0].hover);
}

test "rows and title bar are as high as their fonts" {
    const small_rows = itemH();
    const small_title = titleH();
    const small_pad = padX();
    gfx.fonts.set("Sans Bold 24", "Sans 24", "Sans 8");
    defer gfx.fonts.set("Sans Bold 9", "Sans 9", "Sans 8");
    try std.testing.expect(itemH() > small_rows);
    try std.testing.expect(titleH() > small_title);
    try std.testing.expect(padX() >= small_pad);
    // A row is its text plus a margin: nothing is cut, nothing wasted.
    try std.testing.expectEqual(gfx.measureText("Ag", gfx.fonts.menuItem()).h + 4, itemH());
    try std.testing.expect(textY(itemH(), gfx.fonts.menuItem()) >= 0);
}
