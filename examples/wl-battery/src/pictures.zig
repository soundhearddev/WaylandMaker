// SPDX-License-Identifier: GPL-3.0

//! The tile's pictures. tools/bake.zig turns data/*.png into constants at build
//! time (cropped to the visible part, premultiplied ARGB), so at run time there
//! is no PNG decoder, no allocation and no cache: a picture is scaled straight
//! into the frame, in integer arithmetic. The constants live in the read-only
//! part of the binary; the kernel only pages in what is drawn.

const std = @import("std");
const draw = @import("draw.zig");
const data = @import("pictures_data");

/// One name per picture, in the order build.zig bakes them: the five charge
/// levels (full .. empty), `none` (no battery) and `charging` (the bolt).
pub const Pic = data.Pic;

pub const Image = struct {
    w: usize,
    h: usize,
    /// Premultiplied ARGB, row after row.
    px: []const u32,
};

pub fn get(p: Pic) Image {
    const e = data.entries[@intFromEnum(p)];
    const w: usize = e.w;
    const h: usize = e.h;
    return .{ .w = w, .h = h, .px = data.px[e.off..][0 .. w * h] };
}

/// Largest size with the picture's proportions that fits `bw` x `bh`.
pub fn fitSize(w: usize, h: usize, bw: usize, bh: usize) [2]usize {
    if (w == 0 or h == 0 or bw == 0 or bh == 0) return .{ 1, 1 };
    if (w * bh >= h * bw) return .{ bw, @max(1, h * bw / w) };
    return .{ @max(1, w * bh / h), bh };
}

// ----------------------------------------------------------------------------
// Pixel arithmetic
// ----------------------------------------------------------------------------

/// v / 255, rounded, for v in 0 ..= 255 * 255.
inline fn div255(v: u32) u32 {
    const t = v + 128;
    return (t + (t >> 8)) >> 8;
}

/// A premultiplied pixel over `dst`: out = src + dst * (1 - alpha).
inline fn over(dst: u32, src: u32) u32 {
    const a = src >> 24;
    if (a == 255) return src;
    const inv = 255 - a;
    var out: u32 = 0;
    inline for (.{ 0, 8, 16, 24 }) |shift| {
        const sh: u5 = shift;
        const d = (dst >> sh) & 0xff;
        const s = (src >> sh) & 0xff;
        const v: u32 = @min(s + div255(d * inv), 255);
        out |= v << sh;
    }
    return out;
}

/// Average of the source pixels in [x0, x1) x [y0, y1): all channels are
/// premultiplied, so the plain mean is the right one (no dark fringe).
fn boxAverage(img: Image, x0: usize, x1: usize, y0: usize, y1: usize) u32 {
    var sum = [4]u32{ 0, 0, 0, 0 };
    for (y0..y1) |y| {
        for (img.px[y * img.w + x0 .. y * img.w + x1]) |p| {
            sum[0] += p & 0xff;
            sum[1] += (p >> 8) & 0xff;
            sum[2] += (p >> 16) & 0xff;
            sum[3] += p >> 24;
        }
    }
    const n: u32 = @intCast((x1 - x0) * (y1 - y0));
    var out: u32 = 0;
    inline for (0..4) |i| out |= ((sum[i] + n / 2) / n) << (8 * i);
    return out;
}

/// Bilinear sample, 8 bit fixed point; `px`/`py` are positions in 1/65536
/// source pixels, pixel centres at whole numbers.
fn bilinear(img: Image, px: i64, py: i64) u32 {
    const fx = px >> 16;
    const fy = py >> 16;
    const tx: u32 = @intCast((px & 0xffff) >> 8);
    const ty: u32 = @intCast((py & 0xffff) >> 8);
    const last_x: i64 = @intCast(img.w - 1);
    const last_y: i64 = @intCast(img.h - 1);
    const x0: usize = @intCast(std.math.clamp(fx, 0, last_x));
    const x1: usize = @intCast(std.math.clamp(fx + 1, 0, last_x));
    const y0: usize = @intCast(std.math.clamp(fy, 0, last_y));
    const y1: usize = @intCast(std.math.clamp(fy + 1, 0, last_y));
    const p00 = img.px[y0 * img.w + x0];
    const p10 = img.px[y0 * img.w + x1];
    const p01 = img.px[y1 * img.w + x0];
    const p11 = img.px[y1 * img.w + x1];
    const w00 = (256 - tx) * (256 - ty);
    const w10 = tx * (256 - ty);
    const w01 = (256 - tx) * ty;
    const w11 = tx * ty;
    var out: u32 = 0;
    inline for (.{ 0, 8, 16, 24 }) |shift| {
        const sh: u5 = shift;
        const v = ((p00 >> sh) & 0xff) * w00 + ((p10 >> sh) & 0xff) * w10 +
            ((p01 >> sh) & 0xff) * w01 + ((p11 >> sh) & 0xff) * w11;
        out |= ((v + 32768) >> 16) << sh;
    }
    return out;
}

/// Draw `img`, scaled to `dw` x `dh`, with its top left corner at (x, y) over
/// what is in `s`. Smaller: box average; bigger: bilinear. Clipped to `s`.
pub fn blit(s: draw.Surface, img: Image, x: i32, y: i32, dw: usize, dh: usize) void {
    if (dw == 0 or dh == 0 or img.w == 0 or img.h == 0) return;
    const shrink = dw <= img.w;
    const row_from: usize = if (y < 0) @intCast(-y) else 0;
    const row_to: usize = @intCast(std.math.clamp(@as(i64, s.h) - y, 0, @as(i64, @intCast(dh))));
    const col_from: usize = if (x < 0) @intCast(-x) else 0;
    const col_to: usize = @intCast(std.math.clamp(@as(i64, s.w) - x, 0, @as(i64, @intCast(dw))));
    // Completely outside (left of / above / right of / below the surface).
    if (row_from >= row_to or col_from >= col_to) return;

    for (row_from..row_to) |dy| {
        const out_row: usize = @intCast((y + @as(i32, @intCast(dy))) * s.w);
        // Box: the source rows of this row, the same for every column.
        const sy0 = dy * img.h / dh;
        const sy1 = @max(sy0 + 1, @min(img.h, ((dy + 1) * img.h + dh - 1) / dh));
        const py: i64 = @divFloor((2 * @as(i64, @intCast(dy)) + 1) * @as(i64, @intCast(img.h)) * 32768, @as(i64, @intCast(dh))) - 32768;
        for (col_from..col_to) |dx| {
            const p = if (shrink) blk: {
                const sx0 = dx * img.w / dw;
                const sx1 = @max(sx0 + 1, @min(img.w, ((dx + 1) * img.w + dw - 1) / dw));
                break :blk boxAverage(img, sx0, sx1, sy0, sy1);
            } else blk: {
                const px: i64 = @divFloor((2 * @as(i64, @intCast(dx)) + 1) * @as(i64, @intCast(img.w)) * 32768, @as(i64, @intCast(dw))) - 32768;
                break :blk bilinear(img, px, py);
            };
            if (p >> 24 == 0) continue;
            const i = out_row + @as(usize, @intCast(x + @as(i32, @intCast(dx))));
            s.px[i] = over(s.px[i], p);
        }
    }
}

// ----------------------------------------------------------------------------
// Tests
// ----------------------------------------------------------------------------

test "every baked picture is non-empty and premultiplied" {
    inline for (@typeInfo(Pic).@"enum".fields) |f| {
        const img = get(@field(Pic, f.name));
        try std.testing.expect(img.w > 0 and img.h > 0 and img.w <= 1024 and img.h <= 1024);
        try std.testing.expectEqual(img.w * img.h, img.px.len);
        for (img.px) |p| {
            const a = p >> 24;
            try std.testing.expect((p >> 16 & 0xff) <= a and (p >> 8 & 0xff) <= a and (p & 0xff) <= a);
        }
    }
}

test "the baked pictures are cropped: every edge touches something visible" {
    inline for (@typeInfo(Pic).@"enum".fields) |f| {
        const img = get(@field(Pic, f.name));
        var top = false;
        var bottom = false;
        var left = false;
        var right = false;
        for (0..img.w) |x| {
            if (img.px[x] >> 24 != 0) top = true;
            if (img.px[(img.h - 1) * img.w + x] >> 24 != 0) bottom = true;
        }
        for (0..img.h) |y| {
            if (img.px[y * img.w] >> 24 != 0) left = true;
            if (img.px[y * img.w + img.w - 1] >> 24 != 0) right = true;
        }
        try std.testing.expect(top and bottom and left and right);
    }
}

test "fitSize keeps the proportions" {
    try std.testing.expectEqual([2]usize{ 38, 38 }, fitSize(48, 48, 38, 38));
    try std.testing.expectEqual([2]usize{ 38, 19 }, fitSize(100, 50, 38, 38));
    try std.testing.expectEqual([2]usize{ 19, 38 }, fitSize(50, 100, 38, 38));
    try std.testing.expectEqual([2]usize{ 1, 1 }, fitSize(0, 5, 10, 10));
}

test "over: opaque replaces, transparent keeps, half mixes without leaving 255" {
    try std.testing.expectEqual(@as(u32, 0xff112233), over(0xff000000, 0xff112233));
    try std.testing.expectEqual(@as(u32, 0xff445566), over(0xff445566, 0));
    // 50 % white (premultiplied: 0x80808080) over opaque black.
    const m = over(0xff000000, 0x80808080);
    try std.testing.expectEqual(@as(u32, 0xff), m >> 24 & 0xff);
    try std.testing.expectEqual(@as(u32, 0x80), m & 0xff);
    // Never carries into the next channel, whatever the inputs.
    var a: u32 = 0;
    while (a < 256) : (a += 5) {
        var d: u32 = 0;
        while (d < 256) : (d += 5) {
            const c = a; // premultiplied: colour <= alpha
            const p = over(0xff000000 | d << 16 | d << 8 | d, a << 24 | c << 16 | c << 8 | c);
            try std.testing.expectEqual(@as(u32, 0xff), p >> 24);
        }
    }
}

test "blit: a solid picture stays solid at any size, in both directions" {
    var red: [8 * 8]u32 = @splat(0xffff0000);
    const img: Image = .{ .w = 8, .h = 8, .px = &red };
    for ([_]usize{ 1, 3, 8, 13, 40 }) |side| {
        var buf: [40 * 40]u32 = @splat(0xff000000);
        const s = draw.Surface.init(&buf, 40, 40);
        blit(s, img, 0, 0, side, side);
        for (0..side) |y| for (0..side) |x| try std.testing.expectEqual(@as(u32, 0xffff0000), s.get(@intCast(x), @intCast(y)));
        if (side < 40) try std.testing.expectEqual(@as(u32, 0xff000000), s.get(@intCast(side), 0));
    }
}

test "blit: transparency stays transparent, clipping never writes outside" {
    var clear: [4 * 4]u32 = @splat(0);
    const img: Image = .{ .w = 4, .h = 4, .px = &clear };
    var buf: [10 * 10]u32 = @splat(0xff102030);
    const s = draw.Surface.init(&buf, 10, 10);
    blit(s, img, 2, 2, 5, 5);
    for (buf) |p| try std.testing.expectEqual(@as(u32, 0xff102030), p);

    var white: [4 * 4]u32 = @splat(0xffffffff);
    const w: Image = .{ .w = 4, .h = 4, .px = &white };
    blit(s, w, -3, -3, 8, 8); // only the lower right 5x5 is inside
    try std.testing.expectEqual(@as(u32, 0xffffffff), s.get(0, 0));
    try std.testing.expectEqual(@as(u32, 0xffffffff), s.get(4, 4));
    try std.testing.expectEqual(@as(u32, 0xff102030), s.get(5, 5));
    blit(s, w, 8, 8, 8, 8); // mostly outside
    try std.testing.expectEqual(@as(u32, 0xffffffff), s.get(9, 9));
    blit(s, w, 100, 100, 8, 8); // completely outside
    blit(s, w, -100, -100, 8, 8);
}

test "blit: a half transparent edge blends instead of leaving a fringe" {
    // 2x1: opaque red, then transparent; shrunk to 1x1 it is half red, premultiplied.
    var px = [_]u32{ 0xffff0000, 0 };
    const img: Image = .{ .w = 2, .h = 1, .px = &px };
    var buf: [1]u32 = .{0xff000000};
    blit(draw.Surface.init(&buf, 1, 1), img, 0, 0, 1, 1);
    try std.testing.expectEqual(@as(u32, 0xff), buf[0] >> 24);
    // Red, half covered, over black: 0x80 (not the 0xff of an un-premultiplied mean).
    try std.testing.expectEqual(@as(u32, 0x80), buf[0] >> 16 & 0xff);
    try std.testing.expectEqual(@as(u32, 0), buf[0] & 0xffff);
}
