//! Where a new floating window opens in the `classic` layout: Window
//! Maker's placement.c (`WindowPlacement` = auto, smart, cascade, random,
//! center; `manual`, where the user clicks the place, is not ported).
//!
//! Only std: every size is that of the whole frame (title bar, border and
//! resize bar included) and every position that of the frame's top-left corner.

const std = @import("std");

pub const hstep: i32 = 8; // PLACETEST_HSTEP
pub const vstep: i32 = 8; // PLACETEST_VSTEP

pub const Box = struct { x: i32, y: i32, w: i32, h: i32 };

pub const Mode = enum { auto, smart, cascade, random, center };

pub const Result = struct { x: i32, y: i32 };

fn overlaps(o: Box, x: i32, y: i32, w: i32, h: i32) bool {
    return o.x < x + w and o.x + o.w > x and o.y < y + h and o.y + o.h > y;
}

/// placement.c screen_has_space: nothing lies in the rectangle.
fn hasSpace(others: []const Box, x: i32, y: i32, w: i32, h: i32) bool {
    for (others) |o| if (overlaps(o, x, y, w, h)) return false;
    return true;
}

/// placement.c calcSumOfCoveredAreas.
fn coveredArea(others: []const Box, x: i32, y: i32, w: i32, h: i32) i64 {
    var sum: i64 = 0;
    for (others) |o| {
        if (!overlaps(o, x, y, w, h)) continue;
        const iw = @min(o.x + o.w, x + w) - @max(o.x, x);
        const ih = @min(o.y + o.h, y + h) - @max(o.y, y);
        sum += @as(i64, iw) * ih;
    }
    return sum;
}

fn smart(area: Box, others: []const Box, w: i32, h: i32) Result {
    const x2 = area.x + area.w;
    const y2 = area.y + area.h;
    var min_isect: i64 = std.math.maxInt(i64);
    var min_x = area.x;
    var min_y = area.y;

    var ty = area.y;
    while (ty + h < y2) : (ty += vstep) {
        var tx = area.x;
        while (tx + w < x2) : (tx += hstep) {
            const sum = coveredArea(others, tx, ty, w, h);
            if (sum < min_isect) {
                min_isect = sum;
                min_x = tx;
                min_y = ty;
            }
        }
    }

    // The coarse grid found a neighbourhood; look at every pixel in it.
    const from_x = @max(min_x - hstep + 1, area.x);
    var to_x = min_x + hstep;
    if (to_x + w > x2) to_x = x2 - w;
    const from_y = @max(min_y - vstep + 1, area.y);
    var to_y = min_y + vstep;
    if (to_y + h > y2) to_y = y2 - h;

    var tx = from_x;
    while (tx < to_x) : (tx += 1) {
        var ty2 = from_y;
        while (ty2 < to_y) : (ty2 += 1) {
            const sum = coveredArea(others, tx, ty2, w, h);
            if (sum < min_isect) {
                min_isect = sum;
                min_x = tx;
                min_y = ty2;
            }
        }
    }
    return .{ .x = min_x, .y = min_y };
}

fn center(area: Box, w: i32, h: i32) ?Result {
    if (w > area.w or h > area.h) return null;
    return .{ .x = area.x + @divTrunc(area.w - w, 2), .y = area.y + @divTrunc(area.h - h, 2) };
}

/// placement.c autoPlaceWindow: the middle if nothing lies there, else the
/// first free place (fvwm2's smart placement: rows from the top, columns from the left).
fn auto(area: Box, others: []const Box, w: i32, h: i32) ?Result {
    if (center(area, w, h)) |c| {
        if (hasSpace(others, c.x, c.y, w, h)) return c;
    }
    var y = area.y;
    while (y + h < area.y + area.h) : (y += vstep) {
        var x = area.x;
        while (x + w < area.x + area.w) : (x += hstep) {
            if (hasSpace(others, x, y, w, h)) return .{ .x = x, .y = y };
        }
    }
    return null;
}

/// placement.c cascadeWindow: `step` (a title bar's height) lower and to the
/// right of the one before; back to the corner when it would leave the area.
fn cascade(area: Box, index: *u32, w: i32, h: i32, step: i32) Result {
    const off = step * @as(i32, @intCast(@min(index.*, 1 << 20)));
    var x = area.x + off;
    var y = area.y + off;
    if (w + x > area.x + area.w or h + y > area.y + area.h) {
        index.* = 0;
        x = area.x;
        y = area.y;
    }
    return .{ .x = x, .y = y };
}

fn random(area: Box, seed: u64, w: i32, h: i32) Result {
    const rw = @max(area.w - w, 1);
    const rh = @max(area.h - h, 1);
    var prng = std.Random.DefaultPrng.init(seed);
    const r = prng.random();
    return .{
        .x = area.x + r.intRangeLessThan(i32, 0, rw),
        .y = area.y + r.intRangeLessThan(i32, 0, rh),
    };
}

/// placement.c PlaceWindow. `area` is where windows may go, `others` the
/// frames of the windows on the workspace, `step` the title height (the
/// cascade offset), `index` the workspace's cascade counter, `seed` for `random`.
pub fn place(mode: Mode, area: Box, others: []const Box, w: i32, h: i32, step: i32, index: *u32, seed: u64) Result {
    var r: Result = undefined;
    switch (mode) {
        .smart => r = smart(area, others, w, h),
        .random => r = random(area, seed, w, h),
        .cascade => {
            r = cascade(area, index, w, h, step);
            index.* += 1;
        },
        .center, .auto => {
            if (mode == .center) if (center(area, w, h)) |c| return clip(c, area, w, h);
            if (auto(area, others, w, h)) |a| return clip(a, area, w, h);
            // Nothing free (also: too big): cascade, as Window Maker does.
            index.* += 1;
            r = cascade(area, index, w, h, step);
        },
    }
    return clip(r, area, w, h);
}

/// Keep the frame inside the area when it fits (placement.c, "clip to usableArea").
fn clip(r: Result, area: Box, w: i32, h: i32) Result {
    var x = r.x;
    var y = r.y;
    if (x + w > area.x + area.w) x = area.x + area.w - w;
    if (y + h > area.y + area.h) y = area.y + area.h - h;
    if (x < area.x) x = area.x;
    if (y < area.y) y = area.y;
    return .{ .x = x, .y = y };
}

test "auto: the middle when free" {
    var i: u32 = 0;
    const r = place(.auto, .{ .x = 0, .y = 0, .w = 1000, .h = 800 }, &.{}, 400, 300, 22, &i, 1);
    try std.testing.expectEqual(Result{ .x = 300, .y = 250 }, r);
}

test "auto: the first free place when the middle is taken" {
    var i: u32 = 0;
    const area: Box = .{ .x = 0, .y = 0, .w = 1000, .h = 800 };
    const others = [_]Box{.{ .x = 300, .y = 250, .w = 400, .h = 300 }};
    const r = place(.auto, area, &others, 300, 200, 22, &i, 1);
    try std.testing.expectEqual(Result{ .x = 0, .y = 0 }, r);
}

test "auto: nothing free cascades" {
    var i: u32 = 0;
    const area: Box = .{ .x = 0, .y = 0, .w = 500, .h = 400 };
    const others = [_]Box{.{ .x = 0, .y = 0, .w = 500, .h = 400 }};
    const a = place(.auto, area, &others, 300, 200, 22, &i, 1);
    try std.testing.expectEqual(Result{ .x = 22, .y = 22 }, a);
    const b = place(.auto, area, &others, 300, 200, 22, &i, 1);
    try std.testing.expectEqual(Result{ .x = 44, .y = 44 }, b);
}

test "cascade steps by the title height and wraps" {
    var i: u32 = 0;
    const area: Box = .{ .x = 10, .y = 20, .w = 300, .h = 300 };
    const a = place(.cascade, area, &.{}, 200, 200, 25, &i, 0);
    try std.testing.expectEqual(Result{ .x = 10, .y = 20 }, a);
    const b = place(.cascade, area, &.{}, 200, 200, 25, &i, 0);
    try std.testing.expectEqual(Result{ .x = 35, .y = 45 }, b);
    // 10 + 25*5 + 200 > 310: back to the corner
    i = 5;
    const c = place(.cascade, area, &.{}, 200, 200, 25, &i, 0);
    try std.testing.expectEqual(Result{ .x = 10, .y = 20 }, c);
    try std.testing.expectEqual(@as(u32, 1), i);
}

test "smart: covers the least" {
    var i: u32 = 0;
    const area: Box = .{ .x = 0, .y = 0, .w = 1000, .h = 800 };
    // a wide window across the top half
    const others = [_]Box{.{ .x = 0, .y = 0, .w = 1000, .h = 400 }};
    const r = place(.smart, area, &others, 300, 300, 22, &i, 0);
    try std.testing.expect(r.y >= 400 - 8); // below it, nothing covered
    try std.testing.expectEqual(@as(i64, 0), coveredArea(&others, r.x, r.y, 300, 300));
}

test "random stays inside" {
    var i: u32 = 0;
    const area: Box = .{ .x = 100, .y = 50, .w = 800, .h = 600 };
    var seed: u64 = 1;
    while (seed < 50) : (seed += 1) {
        const r = place(.random, area, &.{}, 300, 200, 22, &i, seed);
        try std.testing.expect(r.x >= 100 and r.x + 300 <= 900);
        try std.testing.expect(r.y >= 50 and r.y + 200 <= 650);
    }
}

test "a window bigger than the area is put in the corner" {
    var i: u32 = 0;
    const r = place(.auto, .{ .x = 5, .y = 7, .w = 100, .h = 100 }, &.{}, 300, 300, 22, &i, 0);
    try std.testing.expectEqual(Result{ .x = 5, .y = 7 }, r);
}
