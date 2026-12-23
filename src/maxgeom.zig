//! Window Maker's "other maximization" for a floating window (actions.c
//! wMaximizeWindow with MAX_VERTICAL, MAX_LEFTHALF, ...): which part of the
//! work area the frame of the window takes. Only std, so it has its own tests.
//!
//! The boxes are whole frames (title bar, border and resize bar included); the
//! caller subtracts the frame to get the client area.

const std = @import("std");

pub const Kind = enum {
    /// The whole work area (Window Maker's "Maximize").
    full,
    vertical,
    horizontal,
    left_half,
    right_half,
    top_half,
    bottom_half,
    top_left,
    top_right,
    bottom_left,
    bottom_right,
};

pub const Box = struct { x: i32, y: i32, w: i32, h: i32 };

/// The frame a window takes when maximized as `kind`: `area` is the work
/// area, `cur` the frame as it is now (`vertical` keeps its columns,
/// `horizontal` its rows).
pub fn frame(kind: Kind, area: Box, cur: Box) Box {
    const hw = @divTrunc(area.w, 2);
    const hh = @divTrunc(area.h, 2);
    const rx = area.x + hw; // the right half starts here
    const by = area.y + hh;
    return switch (kind) {
        .full => area,
        .vertical => .{ .x = cur.x, .y = area.y, .w = cur.w, .h = area.h },
        .horizontal => .{ .x = area.x, .y = cur.y, .w = area.w, .h = cur.h },
        .left_half => .{ .x = area.x, .y = area.y, .w = hw, .h = area.h },
        .right_half => .{ .x = rx, .y = area.y, .w = area.w - hw, .h = area.h },
        .top_half => .{ .x = area.x, .y = area.y, .w = area.w, .h = hh },
        .bottom_half => .{ .x = area.x, .y = by, .w = area.w, .h = area.h - hh },
        .top_left => .{ .x = area.x, .y = area.y, .w = hw, .h = hh },
        .top_right => .{ .x = rx, .y = area.y, .w = area.w - hw, .h = hh },
        .bottom_left => .{ .x = area.x, .y = by, .w = hw, .h = area.h - hh },
        .bottom_right => .{ .x = rx, .y = by, .w = area.w - hw, .h = area.h - hh },
    };
}

test "full takes the work area" {
    const a: Box = .{ .x = 64, .y = 0, .w = 1856, .h = 1080 };
    try std.testing.expectEqual(a, frame(.full, a, .{ .x = 100, .y = 100, .w = 300, .h = 200 }));
}

test "vertical and horizontal keep the other axis" {
    const a: Box = .{ .x = 0, .y = 0, .w = 1000, .h = 800 };
    const cur: Box = .{ .x = 100, .y = 50, .w = 300, .h = 200 };
    try std.testing.expectEqual(Box{ .x = 100, .y = 0, .w = 300, .h = 800 }, frame(.vertical, a, cur));
    try std.testing.expectEqual(Box{ .x = 0, .y = 50, .w = 1000, .h = 200 }, frame(.horizontal, a, cur));
}

test "halves and quarters tile the work area exactly (odd sizes too)" {
    const a: Box = .{ .x = 3, .y = 5, .w = 1001, .h = 801 };
    const cur: Box = .{ .x = 0, .y = 0, .w = 1, .h = 1 };
    const l = frame(.left_half, a, cur);
    const r = frame(.right_half, a, cur);
    try std.testing.expectEqual(a.w, l.w + r.w);
    try std.testing.expectEqual(l.x + l.w, r.x);
    const t = frame(.top_half, a, cur);
    const b = frame(.bottom_half, a, cur);
    try std.testing.expectEqual(a.h, t.h + b.h);
    const tl = frame(.top_left, a, cur);
    const br = frame(.bottom_right, a, cur);
    try std.testing.expectEqual(l.w, tl.w);
    try std.testing.expectEqual(t.h, tl.h);
    try std.testing.expectEqual(a.x + a.w, br.x + br.w);
    try std.testing.expectEqual(a.y + a.h, br.y + br.h);
    const tr = frame(.top_right, a, cur);
    const bl = frame(.bottom_left, a, cur);
    try std.testing.expectEqual(r.x, tr.x);
    try std.testing.expectEqual(b.y, bl.y);
}
