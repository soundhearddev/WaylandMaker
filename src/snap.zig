// SPDX-License-Identifier: GPL-3.0
//! Window Maker's edge snapping (moveres.c, `WindowSnapping`): which
//! maximization a window dropped with the pointer at this place gets. Only
//! geometry; pointer_op.zig decides when, and applies it.

const std = @import("std");
const maxgeom = @import("maxgeom.zig");

pub const Distances = struct {
    /// Pixels from an edge of the screen that count as "on the edge" (0: never).
    edge: i32,
    /// The same for a corner; it wins over the edges.
    corner: i32,
    /// The top edge maximizes (else: the top half).
    top_maximizes: bool,
};

/// `screen` is the whole output, `x`, `y` the pointer on it.
pub fn detect(screen: maxgeom.Box, x: i32, y: i32, d: Distances) ?maxgeom.Kind {
    // 0 on the outermost pixel of that side.
    const left = x - screen.x;
    const right = screen.x + screen.w - 1 - x;
    const top = y - screen.y;
    const bottom = screen.y + screen.h - 1 - y;
    if (left < 0 or right < 0 or top < 0 or bottom < 0) return null;

    const near_left = left < d.corner;
    const near_right = right < d.corner;
    if (top < d.corner) {
        if (near_left) return .top_left;
        if (near_right) return .top_right;
    }
    if (bottom < d.corner) {
        if (near_left) return .bottom_left;
        if (near_right) return .bottom_right;
    }
    if (left < d.edge) return .left_half;
    if (right < d.edge) return .right_half;
    if (top < d.edge) return if (d.top_maximizes) .full else .top_half;
    if (bottom < d.edge) return .bottom_half;
    return null;
}

test "edges, corners and the middle" {
    const s: maxgeom.Box = .{ .x = 1920, .y = 0, .w = 1000, .h = 800 };
    const d: Distances = .{ .edge = 1, .corner = 10, .top_maximizes = false };
    const t = std.testing;
    try t.expectEqual(null, detect(s, 2400, 400, d));
    try t.expectEqual(maxgeom.Kind.left_half, detect(s, 1920, 400, d).?);
    try t.expectEqual(null, detect(s, 1921, 400, d));
    try t.expectEqual(maxgeom.Kind.right_half, detect(s, 2919, 400, d).?);
    try t.expectEqual(maxgeom.Kind.top_half, detect(s, 2400, 0, d).?);
    try t.expectEqual(maxgeom.Kind.bottom_half, detect(s, 2400, 799, d).?);
    try t.expectEqual(maxgeom.Kind.top_left, detect(s, 1925, 5, d).?);
    try t.expectEqual(maxgeom.Kind.top_right, detect(s, 2915, 5, d).?);
    try t.expectEqual(maxgeom.Kind.bottom_left, detect(s, 1925, 795, d).?);
    try t.expectEqual(maxgeom.Kind.bottom_right, detect(s, 2915, 795, d).?);
    // Another screen: nothing.
    try t.expectEqual(null, detect(s, 100, 400, d));
}

test "the top edge can maximize, and 0 switches edges off" {
    const s: maxgeom.Box = .{ .x = 0, .y = 0, .w = 1000, .h = 800 };
    const t = std.testing;
    try t.expectEqual(maxgeom.Kind.full, detect(s, 500, 0, .{ .edge = 1, .corner = 0, .top_maximizes = true }).?);
    try t.expectEqual(null, detect(s, 0, 0, .{ .edge = 0, .corner = 0, .top_maximizes = true }));
}
