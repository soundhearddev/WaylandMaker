// SPDX-License-Identifier: GPL-3.0

const std = @import("std");

pub const Surface = struct {
    px: []u32,
    w: i32,
    h: i32,

    pub fn init(px: []u32, w: i32, h: i32) Surface {
        std.debug.assert(px.len >= @as(usize, @intCast(w)) * @as(usize, @intCast(h)));
        return .{ .px = px[0 .. @as(usize, @intCast(w)) * @as(usize, @intCast(h))], .w = w, .h = h };
    }

    pub fn at(s: Surface, x: i32, y: i32) ?usize {
        if (x < 0 or y < 0 or x >= s.w or y >= s.h) return null;
        return @intCast(y * s.w + x);
    }

    pub fn get(s: Surface, x: i32, y: i32) u32 {
        return s.px[s.at(x, y).?];
    }
};

pub fn mix(a: u32, b: u32, t: f32) u32 {
    var out: u32 = 0xff000000;
    inline for (.{ 0, 8, 16 }) |shift| {
        const ca: f32 = @floatFromInt((a >> shift) & 0xff);
        const cb: f32 = @floatFromInt((b >> shift) & 0xff);
        const v = std.math.clamp(@round(ca + (cb - ca) * t), 0, 255);
        const iv: u32 = @intFromFloat(v);
        out |= iv << shift;
    }
    return out;
}

pub fn put(s: Surface, x: i32, y: i32, color: u32) void {
    if (s.at(x, y)) |i| s.px[i] = color;
}

/// `color` (opaque) over the pixel, `coverage` 0..1.
pub fn blend(s: Surface, x: i32, y: i32, color: u32, coverage: f32) void {
    if (s.at(x, y)) |i| s.px[i] = mix(s.px[i], color, coverage);
}

/// `color` (opaque) over the pixel, `a` 0..255 coverage, integer arithmetic:
/// what the text uses (a glyph is a few hundred of these per frame).
pub fn blendA8(s: Surface, x: i32, y: i32, color: u32, a: u8) void {
    const i = s.at(x, y) orelse return;
    const cov: u32 = a;
    const inv = 255 - cov;
    const d = s.px[i];
    var out: u32 = 0xff000000;
    inline for (.{ 0, 8, 16 }) |shift| {
        const sh: u5 = shift;
        const v = ((color >> sh) & 0xff) * cov + ((d >> sh) & 0xff) * inv;
        const t = v + 128;
        out |= ((t + (t >> 8)) >> 8) << sh;
    }
    s.px[i] = out;
}

pub fn fillRect(s: Surface, x: i32, y: i32, w: i32, h: i32, color: u32) void {
    var yy = @max(y, 0);
    const y1 = @min(y + h, s.h);
    const x0 = @max(x, 0);
    const x1 = @min(x + w, s.w);
    while (yy < y1) : (yy += 1) {
        var xx = x0;
        while (xx < x1) : (xx += 1) s.px[@intCast(yy * s.w + xx)] = color;
    }
}

/// 1 px frame: `tl` on the top and left edge, `br` on the bottom and right.
pub fn bevel(s: Surface, x: i32, y: i32, w: i32, h: i32, tl: u32, br: u32) void {
    var i: i32 = 0;
    while (i < w) : (i += 1) {
        put(s, x + i, y, tl);
        put(s, x + i, y + h - 1, br);
    }
    i = 0;
    while (i < h) : (i += 1) {
        put(s, x, y + i, tl);
        put(s, x + w - 1, y + i, br);
    }
}

/// A frame `t` px thick: `t` one-pixel frames, each one inside the last.
pub fn bevelThick(s: Surface, x: i32, y: i32, w: i32, h: i32, t: i32, tl: u32, br: u32) void {
    var k: i32 = 0;
    while (k < t) : (k += 1) bevel(s, x + k, y + k, w - 2 * k, h - 2 * k, tl, br);
}

/// Diagonal gradient over the whole surface (top left `from`, bottom right `to`).
pub fn gradient(s: Surface, from: u32, to: u32) void {
    const den: f32 = @floatFromInt(@max(s.w + s.h - 2, 1));
    var y: i32 = 0;
    while (y < s.h) : (y += 1) {
        var x: i32 = 0;
        while (x < s.w) : (x += 1) {
            s.px[@intCast(y * s.w + x)] = mix(from, to, @as(f32, @floatFromInt(x + y)) / den);
        }
    }
}

// ----------------------------------------------------------------------------
// Antialiased shapes: 4x4 supersampling
// ----------------------------------------------------------------------------

pub const Pt = [2]f32;
const supersample = 4;

fn insidePoly(pts: []const Pt, x: f32, y: f32) bool {
    var in = false;
    var j = pts.len - 1;
    for (pts, 0..) |a, i| {
        const b = pts[j];
        if ((a[1] > y) != (b[1] > y) and x < (b[0] - a[0]) * (y - a[1]) / (b[1] - a[1]) + a[0]) in = !in;
        j = i;
    }
    return in;
}

fn bounds(s: Surface, min_x: f32, max_x: f32, min_y: f32, max_y: f32) [4]i32 {
    return .{
        @max(0, @as(i32, @intFromFloat(@floor(min_x)))),
        @min(s.w - 1, @as(i32, @intFromFloat(@ceil(max_x)))),
        @max(0, @as(i32, @intFromFloat(@floor(min_y)))),
        @min(s.h - 1, @as(i32, @intFromFloat(@ceil(max_y)))),
    };
}

pub fn fillPoly(s: Surface, pts: []const Pt, color: u32, opacity: f32) void {
    if (pts.len < 3) return;
    var min_x = pts[0][0];
    var max_x = pts[0][0];
    var min_y = pts[0][1];
    var max_y = pts[0][1];
    for (pts) |p| {
        min_x = @min(min_x, p[0]);
        max_x = @max(max_x, p[0]);
        min_y = @min(min_y, p[1]);
        max_y = @max(max_y, p[1]);
    }
    const b = bounds(s, min_x, max_x, min_y, max_y);
    var y = b[2];
    while (y <= b[3]) : (y += 1) {
        var x = b[0];
        while (x <= b[1]) : (x += 1) {
            var hits: u32 = 0;
            var sy: u32 = 0;
            while (sy < supersample) : (sy += 1) {
                var sx: u32 = 0;
                while (sx < supersample) : (sx += 1) {
                    const fx = @as(f32, @floatFromInt(x)) + (@as(f32, @floatFromInt(sx)) + 0.5) / supersample;
                    const fy = @as(f32, @floatFromInt(y)) + (@as(f32, @floatFromInt(sy)) + 0.5) / supersample;
                    if (insidePoly(pts, fx, fy)) hits += 1;
                }
            }
            if (hits > 0) blend(s, x, y, color, opacity * @as(f32, @floatFromInt(hits)) / (supersample * supersample));
        }
    }
}

/// A disc (r_in = 0) or a ring.
pub fn fillRing(s: Surface, cx: f32, cy: f32, r_out: f32, r_in: f32, color: u32, opacity: f32) void {
    const b = bounds(s, cx - r_out, cx + r_out, cy - r_out, cy + r_out);
    var y = b[2];
    while (y <= b[3]) : (y += 1) {
        var x = b[0];
        while (x <= b[1]) : (x += 1) {
            var hits: u32 = 0;
            var sy: u32 = 0;
            while (sy < supersample) : (sy += 1) {
                var sx: u32 = 0;
                while (sx < supersample) : (sx += 1) {
                    const dx = @as(f32, @floatFromInt(x)) + (@as(f32, @floatFromInt(sx)) + 0.5) / supersample - cx;
                    const dy = @as(f32, @floatFromInt(y)) + (@as(f32, @floatFromInt(sy)) + 0.5) / supersample - cy;
                    const d2 = dx * dx + dy * dy;
                    if (d2 <= r_out * r_out and d2 >= r_in * r_in) hits += 1;
                }
            }
            if (hits > 0) blend(s, x, y, color, opacity * @as(f32, @floatFromInt(hits)) / (supersample * supersample));
        }
    }
}

// ----------------------------------------------------------------------------

test "mix" {
    try std.testing.expectEqual(@as(u32, 0xff000000), mix(0xff000000, 0xffffffff, 0));
    try std.testing.expectEqual(@as(u32, 0xffffffff), mix(0xff000000, 0xffffffff, 1));
    try std.testing.expectEqual(@as(u32, 0xff808080), mix(0xff000000, 0xffffffff, 0.5));
    try std.testing.expectEqual(@as(u32, 0xffffffff), mix(0xff000000, 0xffffffff, 3));
}

test "blendA8: 0 keeps, 255 replaces, the middle mixes, off-surface is ignored" {
    var buf: [4]u32 = @splat(0xff000000);
    const s = Surface.init(&buf, 2, 2);
    blendA8(s, 0, 0, 0xffffffff, 0);
    try std.testing.expectEqual(@as(u32, 0xff000000), buf[0]);
    blendA8(s, 1, 0, 0xff123456, 255);
    try std.testing.expectEqual(@as(u32, 0xff123456), buf[1]);
    blendA8(s, 0, 1, 0xffffffff, 128);
    try std.testing.expectEqual(@as(u32, 0xff808080), buf[2]);
    blendA8(s, -1, 0, 0xffffffff, 255);
    blendA8(s, 2, 2, 0xffffffff, 255);
    try std.testing.expectEqual(@as(u32, 0xff000000), buf[3]);
}

test "fillRect clips instead of overflowing" {
    var buf: [16]u32 = @splat(0);
    const s = Surface.init(&buf, 4, 4);
    fillRect(s, -5, -5, 100, 100, 0xff112233);
    for (buf) |p| try std.testing.expectEqual(@as(u32, 0xff112233), p);
    fillRect(s, 3, 3, 10, 10, 0xff000000);
    try std.testing.expectEqual(@as(u32, 0xff000000), buf[15]);
}

test "ring: hole stays empty, ring is solid" {
    var buf: [20 * 20]u32 = @splat(0xff000000);
    const s = Surface.init(&buf, 20, 20);
    fillRing(s, 10, 10, 8, 4, 0xffffffff, 1);
    try std.testing.expectEqual(@as(u32, 0xff000000), s.get(10, 10));
    try std.testing.expectEqual(@as(u32, 0xffffffff), s.get(10, 4)); // r = 6
    try std.testing.expectEqual(@as(u32, 0xff000000), s.get(0, 0));
}

test "poly covers its inside" {
    var buf: [16 * 16]u32 = @splat(0xff000000);
    const s = Surface.init(&buf, 16, 16);
    fillPoly(s, &.{ .{ 2, 2 }, .{ 14, 2 }, .{ 14, 14 }, .{ 2, 14 } }, 0xffffffff, 1);
    try std.testing.expectEqual(@as(u32, 0xffffffff), s.get(8, 8));
    try std.testing.expectEqual(@as(u32, 0xff000000), s.get(0, 0));
}
