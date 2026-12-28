//! Window Maker's window menu (winmenu.c): the menu of one window, opened by
//! a right click on its title bar. Built as a `menu_model.SpecItem` menu,
//! shown by the same menu code as the Dock's tile menus; menu_scene.zig runs
//! what a row chooses (`decode`). No wlroots here.
//!
//! Rows, as in Window Maker: Maximize, Other maximization >, Miniaturize,
//! Shade, Hide, Move To >, Options > (Keep on top, Keep at bottom, Omnipresent),
//! Close, Kill >. Not there: Resize/Move (keyboard moving), Select,
//! Attributes..., Launch.

const std = @import("std");
const Allocator = std.mem.Allocator;

const types = @import("types.zig");
const menu_model = @import("menu_model.zig");
const action = @import("action.zig");
const titlebar = @import("titlebar.zig");

const SpecItem = menu_model.SpecItem;

/// Row ids of this menu start here, above the Dock menus' ones.
pub const id_base: u32 = 0x10000;
const id_maximize = id_base + 0;
const id_minimize = id_base + 1;
const id_shade = id_base + 2;
const id_hide = id_base + 3;
const id_omnipresent = id_base + 4;
const id_close = id_base + 5;
const id_on_top = id_base + 6;
const id_at_bottom = id_base + 7;
const id_kill = id_base + 8;
const id_other = id_base + 0x100; // + the MaxKind
const id_workspace = id_base + 0x200; // + the workspace index

pub fn isWindowId(id: u32) bool {
    return id >= id_base and id < id_base + 0x1000;
}

/// What a chosen row asks for.
pub const Choice = union(enum) {
    op: action.WindowOp,
    close,
    kill,
};

pub fn decode(id: u32) ?Choice {
    return switch (id) {
        id_maximize => .{ .op = .{ .maximize = .full } },
        id_minimize => .{ .op = .minimize },
        id_shade => .{ .op = .shade },
        id_hide => .{ .op = .hide },
        id_omnipresent => .{ .op = .omnipresent },
        id_close => .close,
        id_kill => .kill,
        id_on_top => .{ .op = .keep_on_top },
        id_at_bottom => .{ .op = .keep_at_bottom },
        else => blk: {
            const kinds = @typeInfo(types.MaxKind).@"enum".fields.len;
            if (id >= id_other and id < id_other + kinds) {
                break :blk .{ .op = .{ .maximize = @enumFromInt(id - id_other) } };
            }
            if (id >= id_workspace and id < id_workspace + 64) {
                break :blk .{ .op = .{ .move_to_workspace = id - id_workspace } };
            }
            break :blk null;
        },
    };
}

pub const Built = struct {
    title: []const u8,
    items: []const SpecItem,
};

const other_labels = [_]struct { kind: types.MaxKind, label: []const u8 }{
    .{ .kind = .vertical, .label = "Vertical" },
    .{ .kind = .horizontal, .label = "Horizontal" },
    .{ .kind = .left_half, .label = "Left half" },
    .{ .kind = .right_half, .label = "Right half" },
    .{ .kind = .top_half, .label = "Top half" },
    .{ .kind = .bottom_half, .label = "Bottom half" },
    .{ .kind = .top_left, .label = "Top left" },
    .{ .kind = .top_right, .label = "Top right" },
    .{ .kind = .bottom_left, .label = "Bottom left" },
    .{ .kind = .bottom_right, .label = "Bottom right" },
    .{ .kind = .central, .label = "Central" },
    .{ .kind = .tiled, .label = "Tiled" },
};

/// The menu of `win`. Everything is allocated from `a` (an arena that lives
/// until the menu has copied it).
pub fn build(a: Allocator, wm: *types.WindowManager, win: *const types.Window) Allocator.Error!Built {
    const floating = win.mode == .floating;
    const not_full = win.mode != .fullscreen;

    const maximized = switch (win.mode) {
        .tiled => if (win.column) |c| c.isMaximized() else false,
        .floating => win.max_kind == .full,
        .fullscreen => false,
    };

    var rows: std.ArrayList(SpecItem) = .empty;

    try rows.append(a, .{
        .label = if (maximized) "Unmaximize" else "Maximize",
        .id = id_maximize,
        .enabled = not_full and (floating or win.column != null),
    });

    var other: std.ArrayList(SpecItem) = .empty;
    for (other_labels) |o| try other.append(a, .{
        .label = o.label,
        .id = id_other + @intFromEnum(o.kind),
        .enabled = floating,
        .checked = win.max_kind == o.kind,
    });
    try rows.append(a, .{ .label = "Other maximization", .enabled = floating, .sub = try other.toOwnedSlice(a) });

    try rows.append(a, .{ .label = "Miniaturize", .id = id_minimize, .enabled = win.workspace != null });
    try rows.append(a, .{
        .label = if (win.shaded) "Unshade" else "Shade",
        .id = id_shade,
        .enabled = floating and (win.shaded or titlebar.top(&wm.cfg, win) > 0),
    });
    try rows.append(a, .{ .label = "Hide", .id = id_hide, .enabled = win.workspace != null });

    // Move To: the workspaces of the output the window is on.
    if (win.workspace) |ws| {
        const out = ws.output;
        const names = types.workspaceNames(wm, out);
        var wss: std.ArrayList(SpecItem) = .empty;
        var i: u32 = 0;
        while (i < out.workspace_count) : (i += 1) {
            const label = if (i < names.len and names[i].len > 0)
                names[i]
            else
                try std.fmt.allocPrint(a, "Workspace {d}", .{i + 1});
            try wss.append(a, .{
                .label = label,
                .id = id_workspace + i,
                .enabled = &out.workspaces[i] != ws,
            });
        }
        try rows.append(a, .{ .label = "Move To", .sub = try wss.toOwnedSlice(a) });
    }

    const opts = try a.dupe(SpecItem, &.{
        .{ .label = "Keep on top", .id = id_on_top, .enabled = floating, .checked = floating and win.stacking == .top },
        .{ .label = "Keep at bottom", .id = id_at_bottom, .enabled = floating, .checked = floating and win.stacking == .bottom },
        .{ .label = "Omnipresent", .id = id_omnipresent, .enabled = floating, .checked = floating and win.sticky },
    });
    try rows.append(a, .{ .label = "Options", .sub = opts });

    try rows.append(a, .{ .label = "Close", .id = id_close });
    // Window Maker asks before it kills; here the question is a submenu.
    const confirm = try a.dupe(SpecItem, &.{.{ .label = "Yes, kill the program", .id = id_kill }});
    try rows.append(a, .{ .label = "Kill", .sub = confirm });

    const title: []const u8 = if (win.title) |t| (if (t.len > 0) t else fallbackTitle(win)) else fallbackTitle(win);
    return .{ .title = title, .items = try rows.toOwnedSlice(a) };
}

fn fallbackTitle(win: *const types.Window) []const u8 {
    return win.app_id orelse "Window";
}

test "ids decode to what the menu asked for" {
    try std.testing.expect(!isWindowId(5));
    try std.testing.expect(isWindowId(id_close));
    try std.testing.expectEqual(types.MaxKind.full, decode(id_maximize).?.op.maximize);
    try std.testing.expectEqual(types.MaxKind.bottom_right, decode(id_other + @intFromEnum(types.MaxKind.bottom_right)).?.op.maximize);
    try std.testing.expectEqual(@as(u32, 3), decode(id_workspace + 3).?.op.move_to_workspace);
    try std.testing.expect(decode(id_close).? == .close);
    try std.testing.expect(decode(id_kill).? == .kill);
    try std.testing.expect(decode(id_on_top).?.op == .keep_on_top);
    try std.testing.expect(decode(id_at_bottom).?.op == .keep_at_bottom);
    try std.testing.expect(decode(id_base + 0x300) == null);
}

test "the labels of the other maximizations cover every kind but full" {
    try std.testing.expectEqual(@typeInfo(types.MaxKind).@"enum".fields.len - 1, other_labels.len);
}
