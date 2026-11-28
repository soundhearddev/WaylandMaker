// SPDX-License-Identifier: GPL-3.0
//
// The menus of the Dock's tiles: what a right click on a tile of the Dock, the
// Clip or a Drawer offers, and what each entry does to the model. No
// wlroots, no drawing: dock_scene.zig opens the menu (`menu_model.openCustom`)
// from `build` and carries out what `run` says is left to do.
//
// After Window Maker's dock menus, with what this compositor can do:
//
//   a tile        Show, Launch / New instance, Move Icon To (Clip only), Keep
//                 Icon (a DockApp that runs without an entry), Start at login,
//                 Lock, Close (Kill for a DockApp), Remove icon
//   a minimized   Restore, Close
//   window's tile
//   the Dock      Position (Normal / Auto raise & lower / Keep on Top),
//                 Add a drawer
//   the Clip      Position, Collapse / Expand, Autocollapse
//   a Drawer      Collapse / Expand, Remove drawer
//
// A DockApp can bring its own menu (`DockApp.menu`, or a file
// `dockapp-menus/<name>.menu` in the config directory): the rows of a menu file
// in the format of the root menu, shown above the standard entries of its
// tile. `menuPath` says which file, `itemsFromMenu` turns what was read into
// rows; the reading is dock_scene.zig's.
//
// A menu names what it is about with a `What` (a slot index, or the dock the
// main tile belongs to). The model can change while the menu is open (a
// reload builds a new one); `run` checks with `valid` first and does nothing
// for a tile that is not there any more.

const std = @import("std");
const Allocator = std.mem.Allocator;

const dock_model = @import("dock_model.zig");
const dockapp = @import("dockapp.zig");
const menu_model = @import("menu_model.zig");
const wdock = @import("wm_dock.zig");
const wm_menu = @import("wm_menu.zig");

const SpecItem = menu_model.SpecItem;
const Level = dock_model.Level;

/// More workspaces than this are not offered in "Move Icon To".
pub const max_workspaces: u32 = 64;

/// What the click was on, as dock_input reports it.
pub const Target = struct {
    dock: *wdock.Dock,
    icon: *wdock.Icon,
};

pub const What = union(enum) {
    /// A tile: its slot index (stable while the model lives).
    app: usize,
    /// The main tile of the Dock, of a Clip, of a Drawer.
    dock: *wdock.Dock,
    clip: *wdock.Dock,
    drawer: *wdock.Dock,
};

/// What a click on `t` is about. Null: a tile the model does not know.
pub fn classify(m: *const dock_model.Model, t: Target) ?What {
    if (t.icon.main) return switch (t.dock.kind) {
        .dock => .{ .dock = t.dock },
        .clip => .{ .clip = t.dock },
        .drawer => .{ .drawer = t.dock },
    };
    for (m.slots.items, 0..) |s, i| {
        if (s.alive and s.gi == t.icon) return .{ .app = i };
    }
    return null;
}

/// Is what the menu was made for still there?
pub fn valid(m: *const dock_model.Model, what: What) bool {
    return switch (what) {
        .app => |i| m.slot(i) != null,
        .dock => |d| m.scr.dock == d,
        .clip => |d| isClip(m, d),
        .drawer => |d| m.drawerIndex(d) != null,
    };
}

fn isClip(m: *const dock_model.Model, d: *const wdock.Dock) bool {
    for (m.scr.clips.items) |c| if (c == d) return true;
    return false;
}

// ----------------------------------------------------------------------------
// Commands
// ----------------------------------------------------------------------------

pub const Cmd = union(enum) {
    launch,
    show,
    close,
    keep_icon,
    remove_icon,
    autolaunch,
    lock,
    /// Dock or Clip: where it lies in relation to the windows.
    level: Level,
    add_drawer,
    remove_drawer,
    collapse,
    autocollapse,
    /// "Move Icon To": a workspace, or null for all of them.
    move_to: ?u32,

    const move_all_id: u32 = 40;
    const move_base: u32 = 100;

    /// The number a menu row carries.
    pub fn id(c: Cmd) u32 {
        return switch (c) {
            .launch => 1,
            .show => 2,
            .close => 3,
            .keep_icon => 4,
            .remove_icon => 5,
            .autolaunch => 6,
            .lock => 7,
            .add_drawer => 8,
            .remove_drawer => 9,
            .collapse => 10,
            .autocollapse => 11,
            .level => |l| switch (l) {
                .normal => 20,
                .auto => 21,
                .top => 22,
            },
            .move_to => |ws| if (ws) |n| move_base + n else move_all_id,
        };
    }

    pub fn fromId(n: u32) ?Cmd {
        return switch (n) {
            1 => .launch,
            2 => .show,
            3 => .close,
            4 => .keep_icon,
            5 => .remove_icon,
            6 => .autolaunch,
            7 => .lock,
            8 => .add_drawer,
            9 => .remove_drawer,
            10 => .collapse,
            11 => .autocollapse,
            20 => .{ .level = .normal },
            21 => .{ .level = .auto },
            22 => .{ .level = .top },
            move_all_id => .{ .move_to = null },
            else => if (n >= move_base and n - move_base < max_workspaces)
                .{ .move_to = n - move_base }
            else
                null,
        };
    }
};

// ----------------------------------------------------------------------------
// Building the menu
// ----------------------------------------------------------------------------

pub const Built = struct {
    title: []const u8,
    items: []const SpecItem,
};

/// The levels the Dock and the Clip have now (config.lua's switches).
pub const Levels = struct {
    dock: Level,
    clip: Level,
};

fn entry(label: []const u8, cmd: Cmd) SpecItem {
    return .{ .label = label, .id = cmd.id() };
}

fn positionItems(a: Allocator, current: Level) Allocator.Error![]const SpecItem {
    const out = try a.alloc(SpecItem, 3);
    const all = [_]Level{ .normal, .auto, .top };
    for (all, 0..) |l, i| {
        out[i] = .{ .label = l.label(), .id = (Cmd{ .level = l }).id(), .checked = current == l };
    }
    return out;
}

/// Could "Add a drawer" find room? (What `Model.addDrawer` needs.)
fn canAddDrawer(m: *const dock_model.Model) bool {
    const dock = m.scr.dock orelse return false;
    if (m.scr.drawers.items.len >= dock_model.max_drawers) return false;
    if (dock.icon_count + m.scr.drawers.items.len >= dock.icons.len) return false;
    return m.dockFreeRow() != null;
}

/// The rows of the menu for `what`. Everything is allocated from `a`; the
/// menu copies it, so `a` can be freed as soon as `openCustom` has returned.
pub fn build(
    a: Allocator,
    m: *const dock_model.Model,
    what: What,
    levels: Levels,
    /// The DockApp's own rows (`itemsFromMenu`), shown first; empty for none.
    extra: []const SpecItem,
) Allocator.Error!Built {
    var list: std.ArrayList(SpecItem) = .empty;
    switch (what) {
        .app => |idx| {
            const s = m.slot(idx) orelse return .{ .title = "", .items = &.{} };
            const app = s.app;
            if (app.mini_window != 0) {
                try list.append(a, entry("Restore", .show));
                try list.append(a, entry("Close", .close));
                return .{ .title = app.name, .items = try list.toOwnedSlice(a) };
            }
            const running = s.running or s.hosted;
            if (extra.len > 0) {
                try list.appendSlice(a, extra);
                try list.append(a, .{ .separator = true });
            }
            var show = entry("Show", .show);
            show.enabled = s.running;
            try list.append(a, show);
            var launch = entry(if (running) "New instance" else "Launch", .launch);
            launch.enabled = app.command.len > 0;
            try list.append(a, launch);
            try list.append(a, .{ .separator = true });

            if (app.place == .clip) {
                const n = @min(m.workspace_count, max_workspaces);
                const subs = try a.alloc(SpecItem, n + 1);
                subs[0] = .{ .label = "All workspaces", .id = (Cmd{ .move_to = null }).id(), .checked = app.workspace == null };
                for (0..n) |w| {
                    const ws: u32 = @intCast(w);
                    const label = if (m.workspaceName(ws)) |name|
                        try std.fmt.allocPrint(a, "{d}: {s}", .{ w + 1, name })
                    else
                        try std.fmt.allocPrint(a, "Workspace {d}", .{w + 1});
                    subs[w + 1] = .{
                        .label = label,
                        .id = (Cmd{ .move_to = ws }).id(),
                        .checked = if (app.workspace) |cur| cur == ws else false,
                    };
                }
                try list.append(a, .{ .label = "Move Icon To", .sub = subs });
            }
            if (app.attached) {
                try list.append(a, entry("Keep Icon", .keep_icon));
            } else {
                var login = entry("Start at login", .autolaunch);
                login.checked = app.autolaunch;
                try list.append(a, login);
                var lock = entry("Lock", .lock);
                lock.checked = app.locked;
                try list.append(a, lock);
            }
            try list.append(a, .{ .separator = true });
            // A DockApp is ended ("Kill", as in Window Maker); a program with
            // windows of its own is asked to close its first window.
            var close = entry(if (s.hosted or app.attached) "Kill" else "Close", .close);
            close.enabled = running;
            try list.append(a, close);
            if (!app.attached) {
                var remove = entry("Remove icon", .remove_icon);
                remove.enabled = !app.locked;
                try list.append(a, remove);
            }
            return .{ .title = app.name, .items = try list.toOwnedSlice(a) };
        },
        .dock => {
            try list.append(a, .{ .label = "Position", .sub = try positionItems(a, levels.dock) });
            var add = entry("Add a drawer", .add_drawer);
            add.enabled = canAddDrawer(m);
            try list.append(a, add);
            return .{ .title = "Dock", .items = try list.toOwnedSlice(a) };
        },
        .clip => |d| {
            try list.append(a, .{ .label = "Position", .sub = try positionItems(a, levels.clip) });
            try list.append(a, .{ .separator = true });
            try list.append(a, entry(if (d.collapsed) "Expand" else "Collapse", .collapse));
            var auto = entry("Autocollapse", .autocollapse);
            auto.checked = d.auto_collapse;
            try list.append(a, auto);
            return .{ .title = "Clip", .items = try list.toOwnedSlice(a) };
        },
        .drawer => |d| {
            try list.append(a, entry(if (d.collapsed) "Expand" else "Collapse", .collapse));
            try list.append(a, .{ .separator = true });
            var tiles: usize = 0;
            for (m.slots.items) |s| {
                if (s.alive and s.gi.dock == d) tiles += 1;
            }
            const label = if (tiles == 0)
                "Remove drawer"
            else
                try std.fmt.allocPrint(a, "Remove drawer and its {d} tile{s}", .{ tiles, if (tiles == 1) "" else "s" });
            try list.append(a, entry(label, .remove_drawer));
            const title = if (m.drawerIndex(d)) |i| m.drawer_names.items[i] else "Drawer";
            return .{ .title = title, .items = try list.toOwnedSlice(a) };
        },
    }
}

// ----------------------------------------------------------------------------
// A DockApp's own menu
// ----------------------------------------------------------------------------

/// How deep the submenus of a DockApp's menu may go.
const max_app_menu_depth: u32 = 3;

/// Where the menu file of a DockApp is: `own_dir` is the config directory.
/// `DockApp.menu` names it (an absolute path as it is, anything else inside
/// `dockapp-menus/`); without one it is `dockapp-menus/<name>.menu`. Null for
/// a tile that has none to look for (a minimized window's) or a name that
/// cannot be a file name. The file may not exist; that is not an error.
pub fn menuPath(a: Allocator, own_dir: []const u8, app: dockapp.DockApp) Allocator.Error!?[]const u8 {
    if (app.mini_window != 0) return null;
    if (app.menu) |v| {
        if (v.len == 0) return null;
        if (v[0] == '/') return try a.dupe(u8, v);
        if (std.mem.indexOf(u8, v, "..") != null) return null;
        return try std.fmt.allocPrint(a, "{s}/dockapp-menus/{s}", .{ own_dir, v });
    }
    if (app.name.len == 0) return null;
    const safe = try a.dupe(u8, app.name);
    for (safe) |*ch| {
        if (ch.* == '/' or ch.* == 0) ch.* = '_';
    }
    if (std.mem.eql(u8, safe, ".") or std.mem.eql(u8, safe, "..")) return null;
    return try std.fmt.allocPrint(a, "{s}/dockapp-menus/{s}.menu", .{ own_dir, safe });
}

/// The rows of a parsed menu file: commands, submenus and separators. What
/// only the compositor's own menu can do (the built-in commands, OPEN_MENU)
/// is left out: a DockApp's menu starts its own programs.
pub fn itemsFromMenu(a: Allocator, menu: *const wm_menu.Menu) Allocator.Error![]const SpecItem {
    return itemsAt(a, menu, 0);
}

fn itemsAt(a: Allocator, menu: *const wm_menu.Menu, depth: u32) Allocator.Error![]const SpecItem {
    var list: std.ArrayList(SpecItem) = .empty;
    for (menu.items) |it| {
        const right: []const u8 = it.shortcut orelse "";
        switch (it.action) {
            .exec => |c| try list.append(a, .{ .label = it.label, .run = c, .checked = it.checked, .shortcut = right }),
            .shexec => |c| try list.append(a, .{ .label = it.label, .run = c, .shell = true, .checked = it.checked, .shortcut = right }),
            .separator => try list.append(a, .{ .separator = true }),
            .label => try list.append(a, .{ .label = it.label, .enabled = false, .shortcut = right }),
            .submenu => |sub| {
                if (depth >= max_app_menu_depth) continue;
                const inner = try itemsAt(a, sub, depth + 1);
                // A submenu with nothing in it would show as a plain row.
                if (inner.len > 0) try list.append(a, .{ .label = it.label, .sub = inner });
            },
            .builtin, .open_menu, .unknown => {},
        }
    }
    return list.toOwnedSlice(a);
}

// ----------------------------------------------------------------------------
// Running a command
// ----------------------------------------------------------------------------

/// What is left for the compositor after `run` changed the model.
pub const Follow = enum {
    none,
    /// Start the program of tile `slot`.
    launch,
    /// Show the window of tile `slot`.
    show,
    /// Ask the program of tile `slot` to close.
    close_app,
};

pub const LevelChange = struct {
    /// The Clip's level, not the Dock's.
    clip: bool,
    level: Level,
};

pub const Result = struct {
    follow: Follow = .none,
    slot: usize = 0,
    /// WMState has to be written.
    save: bool = false,
    /// The tiles have to be drawn again.
    changed: bool = false,
    level: ?LevelChange = null,
};

/// Do `cmd` to the model. Never does more than the menu offered: a command
/// that does not fit `what` (or a tile that has gone) is ignored.
pub fn run(m: *dock_model.Model, what: What, cmd: Cmd) Result {
    if (!valid(m, what)) return .{};
    switch (what) {
        .app => |idx| return runApp(m, idx, cmd),
        .dock => switch (cmd) {
            .level => |l| return .{ .level = .{ .clip = false, .level = l } },
            .add_drawer => {
                var buf: [32]u8 = undefined;
                const name = std.fmt.bufPrint(&buf, "Drawer {d}", .{m.scr.drawers.items.len + 1}) catch "Drawer";
                const made = m.addDrawer(name) catch return .{};
                if (made == null) return .{};
                return .{ .save = true, .changed = true };
            },
            else => return .{},
        },
        .clip => |d| switch (cmd) {
            .level => |l| return .{ .level = .{ .clip = true, .level = l } },
            .collapse => {
                d.collapsed = !d.collapsed;
                return .{ .save = true, .changed = true };
            },
            .autocollapse => {
                d.auto_collapse = !d.auto_collapse;
                return .{ .save = true, .changed = true };
            },
            else => return .{},
        },
        .drawer => |d| switch (cmd) {
            .collapse => {
                d.collapsed = !d.collapsed;
                return .{ .save = true, .changed = true };
            },
            .remove_drawer => {
                m.removeDrawer(d);
                return .{ .save = true, .changed = true };
            },
            else => return .{},
        },
    }
}

fn runApp(m: *dock_model.Model, idx: usize, cmd: Cmd) Result {
    const s = m.slot(idx) orelse return .{};
    switch (cmd) {
        .launch => return .{ .follow = .launch, .slot = idx },
        .show => return .{ .follow = .show, .slot = idx },
        .close => return .{ .follow = .close_app, .slot = idx },
        .keep_icon => {
            if (!m.keepAttached(idx)) return .{};
            return .{ .save = true, .changed = true };
        },
        .remove_icon => {
            // A temporary tile goes with its program; a locked one stays.
            if (s.app.attached or s.app.locked) return .{};
            if (!m.removeSlot(idx)) return .{};
            return .{ .save = true, .changed = true };
        },
        .autolaunch => {
            if (s.app.attached) return .{};
            s.app.autolaunch = !s.app.autolaunch;
            s.gi.auto_launch = s.app.autolaunch;
            return .{ .save = true, .changed = true };
        },
        .lock => {
            if (s.app.attached) return .{};
            s.app.locked = !s.app.locked;
            s.gi.lock = s.app.locked;
            return .{ .save = true, .changed = true };
        },
        .move_to => |ws| {
            if (!m.setSlotWorkspace(idx, ws)) return .{};
            return .{ .save = true, .changed = true };
        },
        else => return .{},
    }
}

// ----------------------------------------------------------------------------
// Tests
// ----------------------------------------------------------------------------

const testing = std.testing;
fn testModel(apps: []const dockapp.DockApp, drawers: []const dockapp.DrawerInfo) !dock_model.Model {
    var m = try dock_model.Model.init(testing.allocator, .{ .apps = apps, .drawers = drawers }, &.{}, 3);
    m.layout(1000, 800, true, 0, .top_left);
    return m;
}

fn findItem(items: []const SpecItem, label: []const u8) ?SpecItem {
    for (items) |it| if (std.mem.eql(u8, it.label, label)) return it;
    return null;
}

test "every command survives the trip through its id" {
    const cmds = [_]Cmd{
        .launch,                    .show,         .close,                  .keep_icon,
        .remove_icon,               .autolaunch,   .lock,                   .{ .level = .normal },
        .{ .level = .auto },        .{ .level = .top }, .add_drawer,        .remove_drawer,
        .collapse,                  .autocollapse, .{ .move_to = null },    .{ .move_to = 0 },
        .{ .move_to = max_workspaces - 1 },
    };
    for (cmds, 0..) |c, i| {
        try testing.expect(std.meta.eql(c, Cmd.fromId(c.id()).?));
        for (cmds[i + 1 ..]) |d| try testing.expect(c.id() != d.id());
    }
    try testing.expect(Cmd.fromId(0) == null);
    try testing.expect(Cmd.fromId(12345) == null);
    try testing.expect(Cmd.fromId(Cmd.move_base + max_workspaces) == null);
}

test "a tile's menu: Launch needs a command, Remove icon is off for a locked tile" {
    const apps = [_]dockapp.DockApp{
        .{ .name = "term", .command = &.{"xterm"} },
        .{ .name = "empty", .command = &.{}, .locked = true },
    };
    var m = try testModel(&apps, &.{});
    defer m.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    const b0 = try build(arena.allocator(), &m, .{ .app = 0 }, .{ .dock = .normal, .clip = .normal }, &.{});
    try testing.expectEqualStrings("term", b0.title);
    try testing.expect(findItem(b0.items, "Launch").?.enabled);
    try testing.expect(!findItem(b0.items, "Show").?.enabled);
    try testing.expect(!findItem(b0.items, "Close").?.enabled);
    try testing.expect(findItem(b0.items, "Remove icon").?.enabled);
    try testing.expect(findItem(b0.items, "Move Icon To") == null);

    const b1 = try build(arena.allocator(), &m, .{ .app = 1 }, .{ .dock = .normal, .clip = .normal }, &.{});
    try testing.expect(!findItem(b1.items, "Launch").?.enabled);
    try testing.expect(!findItem(b1.items, "Remove icon").?.enabled);
    try testing.expect(findItem(b1.items, "Lock").?.checked);
}

test "Lock, Start at login and Remove icon change the model; a locked tile stays" {
    const apps = [_]dockapp.DockApp{.{ .name = "term", .command = &.{"xterm"} }};
    var m = try testModel(&apps, &.{});
    defer m.deinit();

    var r = run(&m, .{ .app = 0 }, .autolaunch);
    try testing.expect(r.save and r.changed);
    try testing.expect(m.slot(0).?.app.autolaunch and m.slot(0).?.gi.auto_launch);
    _ = run(&m, .{ .app = 0 }, .autolaunch);
    try testing.expect(!m.slot(0).?.app.autolaunch);

    _ = run(&m, .{ .app = 0 }, .lock);
    try testing.expect(m.slot(0).?.app.locked and m.slot(0).?.gi.lock);
    r = run(&m, .{ .app = 0 }, .remove_icon);
    try testing.expect(!r.changed);
    try testing.expect(m.slot(0) != null);
    _ = run(&m, .{ .app = 0 }, .lock);
    r = run(&m, .{ .app = 0 }, .remove_icon);
    try testing.expect(r.changed);
    try testing.expect(m.slot(0) == null);
    // The tile is gone: a late click on the old menu does nothing.
    r = run(&m, .{ .app = 0 }, .launch);
    try testing.expectEqual(Follow.none, r.follow);
}

test "Launch, Show and Close are for the compositor to do" {
    const apps = [_]dockapp.DockApp{.{ .name = "term", .command = &.{"xterm"} }};
    var m = try testModel(&apps, &.{});
    defer m.deinit();
    try testing.expectEqual(Follow.launch, run(&m, .{ .app = 0 }, .launch).follow);
    try testing.expectEqual(Follow.show, run(&m, .{ .app = 0 }, .show).follow);
    try testing.expectEqual(Follow.close_app, run(&m, .{ .app = 0 }, .close).follow);
}

test "the Dock's menu: the level is ticked, Position hands the change to the config" {
    var m = try testModel(&.{}, &.{});
    defer m.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const what: What = .{ .dock = m.scr.dock.? };
    const b = try build(arena.allocator(), &m, what, .{ .dock = .auto, .clip = .normal }, &.{});
    const pos = findItem(b.items, "Position").?;
    try testing.expect(pos.sub.len == 3);
    try testing.expect(findItem(pos.sub, "Auto raise & lower").?.checked);
    try testing.expect(!findItem(pos.sub, "Keep on Top").?.checked);

    const r = run(&m, what, .{ .level = .top });
    try testing.expect(r.level != null and !r.level.?.clip and r.level.?.level == .top);
    try testing.expect(!r.changed);
}

test "Add a drawer makes one; Remove drawer takes it and its tiles away" {
    var m = try testModel(&.{}, &.{});
    defer m.deinit();
    try testing.expectEqual(@as(usize, 0), m.scr.drawers.items.len);
    var r = run(&m, .{ .dock = m.scr.dock.? }, .add_drawer);
    try testing.expect(r.save and r.changed);
    try testing.expectEqual(@as(usize, 1), m.scr.drawers.items.len);

    const d = m.scr.drawers.items[0];
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const b = try build(arena.allocator(), &m, .{ .drawer = d }, .{ .dock = .normal, .clip = .normal }, &.{});
    try testing.expectEqualStrings("Drawer 1", b.title);
    try testing.expect(findItem(b.items, "Remove drawer") != null);

    r = run(&m, .{ .drawer = d }, .collapse);
    try testing.expect(r.changed);
    r = run(&m, .{ .drawer = d }, .remove_drawer);
    try testing.expect(r.changed);
    try testing.expectEqual(@as(usize, 0), m.scr.drawers.items.len);
    // The menu is still open for a drawer that is gone: nothing happens.
    r = run(&m, .{ .drawer = d }, .collapse);
    try testing.expect(!r.changed and !r.save);
}

test "the Clip's menu: Collapse and Autocollapse toggle the Clip they were opened on" {
    var m = try testModel(&.{}, &.{});
    defer m.deinit();
    const clip = m.currentClip();
    const what: What = .{ .clip = clip };
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    clip.collapsed = false;
    clip.auto_collapse = false;
    var b = try build(arena.allocator(), &m, what, .{ .dock = .normal, .clip = .top }, &.{});
    try testing.expect(findItem(b.items, "Collapse") != null);
    try testing.expect(!findItem(b.items, "Autocollapse").?.checked);
    try testing.expect(findItem(findItem(b.items, "Position").?.sub, "Keep on Top").?.checked);

    _ = run(&m, what, .collapse);
    try testing.expect(clip.collapsed);
    _ = run(&m, what, .autocollapse);
    try testing.expect(clip.auto_collapse);
    b = try build(arena.allocator(), &m, what, .{ .dock = .normal, .clip = .normal }, &.{});
    try testing.expect(findItem(b.items, "Expand") != null);
    // Not offered for a Clip: Add a drawer.
    try testing.expect(!run(&m, what, .add_drawer).changed);
}

test "classify finds the tile; Move Icon To is only in a Clip tile's menu and moves it" {
    const apps = [_]dockapp.DockApp{
        .{ .name = "term", .command = &.{"xterm"} },
        .{ .name = "clipper", .command = &.{"clipper"}, .place = .clip, .workspace = 0 },
    };
    var m = try testModel(&apps, &.{});
    defer m.deinit();
    const s0 = m.slot(0).?;
    try testing.expectEqual(@as(usize, 0), classify(&m, .{ .dock = s0.gi.dock.?, .icon = s0.gi }).?.app);
    const main = m.scr.dock.?.icons[0].?;
    try testing.expect(classify(&m, .{ .dock = m.scr.dock.?, .icon = main }).? == .dock);

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const b = try build(arena.allocator(), &m, .{ .app = 1 }, .{ .dock = .normal, .clip = .normal }, &.{});
    const mv = findItem(b.items, "Move Icon To").?;
    try testing.expectEqual(@as(usize, 4), mv.sub.len); // all + 3 workspaces
    try testing.expect(mv.sub[1].checked and !mv.sub[2].checked);

    const r = run(&m, .{ .app = 1 }, .{ .move_to = 2 });
    try testing.expect(r.changed);
    try testing.expectEqual(@as(?u32, 2), m.slot(1).?.app.workspace);
    _ = run(&m, .{ .app = 1 }, .{ .move_to = null });
    try testing.expectEqual(@as(?u32, null), m.slot(1).?.app.workspace);
}

test "a DockApp's menu file: where it is, and what of it becomes rows" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const plain: dockapp.DockApp = .{ .name = "wl-clock.WlClock", .command = &.{"wl-clock"} };
    try testing.expectEqualStrings("/c/dockapp-menus/wl-clock.WlClock.menu", (try menuPath(a, "/c", plain)).?);
    const slash: dockapp.DockApp = .{ .name = "a/b", .command = &.{"x"} };
    try testing.expectEqualStrings("/c/dockapp-menus/a_b.menu", (try menuPath(a, "/c", slash)).?);
    const named: dockapp.DockApp = .{ .name = "x", .command = &.{"x"}, .menu = "clock.menu" };
    try testing.expectEqualStrings("/c/dockapp-menus/clock.menu", (try menuPath(a, "/c", named)).?);
    const abs: dockapp.DockApp = .{ .name = "x", .command = &.{"x"}, .menu = "/opt/x/x.menu" };
    try testing.expectEqualStrings("/opt/x/x.menu", (try menuPath(a, "/c", abs)).?);
    const up: dockapp.DockApp = .{ .name = "x", .command = &.{"x"}, .menu = "../../etc/passwd" };
    try testing.expect((try menuPath(a, "/c", up)) == null);
    const mini: dockapp.DockApp = .{ .name = "w", .command = &.{}, .mini_window = 7 };
    try testing.expect((try menuPath(a, "/c", mini)) == null);

    const parsed = try wm_menu.parse(a,
        \\"Clock" MENU
        \\  "12 hours" EXEC wl-clock --12h
        \\  "-" SEPARATOR
        \\  "Run" SHEXEC date > /tmp/x
        \\  "Lock" LOCK_SCREEN
        \\  "Status" SHORTCUT "14:13" LABEL
        \\  "Auto" CHECKED SHEXEC kill -USR2 1
        \\  "More" MENU
        \\    "Inner" EXEC inner
        \\  "More" END
        \\  "Empty" MENU
        \\  "Empty" END
        \\"Clock" END
    );
    const items = try itemsFromMenu(a, parsed.menu);
    // The built-in command and the empty submenu are gone.
    try testing.expectEqual(@as(usize, 6), items.len);
    try testing.expectEqualStrings("wl-clock --12h", items[0].run);
    try testing.expect(items[1].separator);
    try testing.expect(items[2].shell);
    try testing.expect(!items[3].enabled and items[3].run.len == 0);
    try testing.expectEqualStrings("14:13", items[3].shortcut);
    try testing.expect(items[4].checked and items[4].shell);
    try testing.expectEqualStrings("inner", items[5].sub[0].run);
}

test "a DockApp's rows come first in its tile's menu" {
    const apps = [_]dockapp.DockApp{.{ .name = "term", .command = &.{"xterm"} }};
    var m = try testModel(&apps, &.{});
    defer m.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const extra = [_]SpecItem{.{ .label = "Mine", .run = "mine" }};
    const b = try build(arena.allocator(), &m, .{ .app = 0 }, .{ .dock = .normal, .clip = .normal }, &extra);
    try testing.expectEqualStrings("Mine", b.items[0].label);
    try testing.expect(b.items[1].separator);
    try testing.expectEqualStrings("Show", b.items[2].label);
}
