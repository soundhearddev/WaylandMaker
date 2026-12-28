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
    /// Window Maker's "Central": the old size, in the middle of the work area.
    central,
    /// Window Maker's "Tiled" (MAXIMUS): the biggest free room around the
    /// window. Needs the other windows: see `tiled`.
    tiled,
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
        .central => central(area, cur),
        .tiled => area, // with no other windows; see `tiled`
    };
}

fn central(area: Box, cur: Box) Box {
    const w = @min(cur.w, area.w);
    const h = @min(cur.h, area.h);
    return .{ .x = area.x + @divTrunc(area.w - w, 2), .y = area.y + @divTrunc(area.h - h, 2), .w = w, .h = h };
}

/// `a` and `b` share more than an edge on one axis.
fn overlaps(a: i32, a_len: i32, b: i32, b_len: i32) bool {
    return a < b + b_len and b < a + a_len;
}

/// Window Maker's find_Maximus_geometry: `orig` (the frame as it is) grows
/// until it meets a window of `others` or the edge of `area`. First up and
/// down, past the windows that share a column with it, then left and right,
/// past those that share a row with the new height. A window that already lies
/// on `orig` limits nothing.
pub fn tiled(area: Box, orig: Box, others: []const Box) Box {
    var top = area.y;
    var bottom = area.y + area.h;
    for (others) |o| {
        if (!overlaps(orig.x, orig.w, o.x, o.w)) continue;
        if (o.y + o.h <= orig.y) top = @max(top, o.y + o.h);
        if (o.y >= orig.y + orig.h) bottom = @min(bottom, o.y);
    }
    var left = area.x;
    var right = area.x + area.w;
    for (others) |o| {
        if (!overlaps(top, bottom - top, o.y, o.h)) continue;
        if (o.x + o.w <= orig.x) left = @max(left, o.x + o.w);
        if (o.x >= orig.x + orig.w) right = @min(right, o.x);
    }
    return .{ .x = left, .y = top, .w = right - left, .h = bottom - top };
}

/// What asking for `req` does to a window that is maximized as `cur` (null:
/// not maximized). Null: it goes back to what it was. `alternative` is Window
/// Maker's `AlternativeHalfMaximized`: asking again does not restore (except
/// for `full`), and two halves or quarters combine (actions.c handleMaximize).
pub fn next(cur: ?Kind, req: Kind, alternative: bool) ?Kind {
    const c = cur orelse return req;
    if (c == req) return if (alternative and c != .full) c else null;
    if (!alternative) return req;
    if (pair(c, req, .top_left, .top_right)) return .top_half;
    if (pair(c, req, .bottom_left, .bottom_right)) return .bottom_half;
    if (pair(c, req, .top_left, .bottom_left)) return .left_half;
    if (pair(c, req, .top_right, .bottom_right)) return .right_half;
    if (pair(c, req, .left_half, .right_half) or pair(c, req, .top_half, .bottom_half)) return .full;
    return req;
}

fn pair(a: Kind, b: Kind, x: Kind, y: Kind) bool {
    return (a == x and b == y) or (a == y and b == x);
}

test "central keeps the size and never leaves the area" {
    const a: Box = .{ .x = 100, .y = 0, .w = 1000, .h = 800 };
    try std.testing.expectEqual(Box{ .x = 450, .y = 300, .w = 300, .h = 200 }, frame(.central, a, .{ .x = 0, .y = 0, .w = 300, .h = 200 }));
    try std.testing.expectEqual(a, frame(.central, a, .{ .x = 0, .y = 0, .w = 3000, .h = 900 }));
}

test "tiled grows up to the neighbours" {
    const a: Box = .{ .x = 0, .y = 0, .w = 1000, .h = 800 };
    const orig: Box = .{ .x = 400, .y = 300, .w = 100, .h = 100 };
    const others = [_]Box{
        .{ .x = 400, .y = 0, .w = 100, .h = 200 }, // above
        .{ .x = 0, .y = 300, .w = 200, .h = 100 }, // to the left
        .{ .x = 420, .y = 320, .w = 10, .h = 10 }, // on top of it: ignored
    };
    try std.testing.expectEqual(Box{ .x = 200, .y = 200, .w = 800, .h = 600 }, tiled(a, orig, &others));
}

test "next: again restores, the alternative transitions combine" {
    try std.testing.expectEqual(@as(?Kind, null), next(.left_half, .left_half, false));
    try std.testing.expectEqual(@as(?Kind, .left_half), next(.left_half, .left_half, true));
    try std.testing.expectEqual(@as(?Kind, null), next(.full, .full, true));
    try std.testing.expectEqual(@as(?Kind, .right_half), next(.left_half, .right_half, false));
    try std.testing.expectEqual(@as(?Kind, .full), next(.left_half, .right_half, true));
    try std.testing.expectEqual(@as(?Kind, .top_half), next(.top_right, .top_left, true));
    try std.testing.expectEqual(@as(?Kind, .left_half), next(.bottom_left, .top_left, true));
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
