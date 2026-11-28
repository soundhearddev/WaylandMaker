// SPDX-License-Identifier: GPL-3.0
//
// The tile picture: data/icon.png, built into the program, decoded with libpng's
// simplified API and scaled to the room the tile gives it (any size, with or
// without transparency).

const std = @import("std");

const c = @cImport({
    @cInclude("png.h");
});

pub const Image = struct {
    w: usize,
    h: usize,
    /// Straight-alpha ARGB.
    px: []u32,

    pub fn deinit(img: Image, alloc: std.mem.Allocator) void {
        alloc.free(img.px);
    }
};

pub const max_dim = 2048;

pub const Error = error{ OpenFailed, TooBig, OutOfMemory, ReadFailed };

// png.h defines these as macros built from casts; spelled out here.
const png_image_version: u32 = 1;
const png_format_bgra: u32 = 0x01 | 0x02 | 0x10; // ALPHA | COLOR | BGR

pub fn loadMemory(alloc: std.mem.Allocator, data: []const u8) Error!Image {
    var im: c.png_image = std.mem.zeroes(c.png_image);
    im.version = png_image_version;
    if (c.png_image_begin_read_from_memory(&im, data.ptr, data.len) == 0) return error.OpenFailed;
    // From here on libpng owns memory in `im` until finish_read / free.
    if (im.width == 0 or im.height == 0 or im.width > max_dim or im.height > max_dim) {
        c.png_image_free(&im);
        return error.TooBig;
    }
    im.format = png_format_bgra;
    const n = @as(usize, im.width) * @as(usize, im.height);
    const px = alloc.alloc(u32, n) catch {
        c.png_image_free(&im);
        return error.OutOfMemory;
    };
    errdefer alloc.free(px);
    if (c.png_image_finish_read(&im, null, px.ptr, 0, null) == 0) {
        c.png_image_free(&im);
        return error.ReadFailed;
    }
    // BGRA bytes in memory are ARGB as a little-endian u32: nothing to swap.
    return .{ .w = im.width, .h = im.height, .px = px };
}

/// Scale `img` into a `dw` x `dh` box (straight-alpha ARGB). Smaller: area
/// average; bigger: bilinear. Computed on premultiplied colours, so a
/// transparent edge does not leave a dark fringe.
pub fn scaleTo(alloc: std.mem.Allocator, img: Image, dw: usize, dh: usize) error{OutOfMemory}![]u32 {
    const out = try alloc.alloc(u32, dw * dh);
    const sx: f32 = @as(f32, @floatFromInt(img.w)) / @as(f32, @floatFromInt(dw));
    const sy: f32 = @as(f32, @floatFromInt(img.h)) / @as(f32, @floatFromInt(dh));
    for (0..dh) |y| {
        for (0..dw) |x| {
            const cx = (@as(f32, @floatFromInt(x)) + 0.5) * sx;
            const cy = (@as(f32, @floatFromInt(y)) + 0.5) * sy;
            out[y * dw + x] = if (sx <= 1 and sy <= 1) bilinear(img, cx, cy) else areaAverage(img, cx, cy, @max(sx, 1), @max(sy, 1));
        }
    }
    return out;
}

const Acc = struct {
    a: f32 = 0,
    r: f32 = 0,
    g: f32 = 0,
    b: f32 = 0,

    fn add(acc: *Acc, p: u32, wt: f32) void {
        const a: f32 = @floatFromInt(p >> 24);
        acc.a += a * wt;
        acc.r += @as(f32, @floatFromInt((p >> 16) & 0xff)) * a * wt;
        acc.g += @as(f32, @floatFromInt((p >> 8) & 0xff)) * a * wt;
        acc.b += @as(f32, @floatFromInt(p & 0xff)) * a * wt;
    }

    /// Divide by the total weight and un-premultiply.
    fn result(acc: Acc, total: f32) u32 {
        if (acc.a <= 0 or total <= 0) return 0;
        const a = acc.a / total;
        const ch = struct {
            fn f(v: f32, sum_a: f32) u32 {
                return @intFromFloat(std.math.clamp(@round(v / sum_a), 0, 255));
            }
        }.f;
        const alpha: u32 = @intFromFloat(std.math.clamp(@round(a), 0, 255));
        return alpha << 24 | ch(acc.r, acc.a) << 16 | ch(acc.g, acc.a) << 8 | ch(acc.b, acc.a);
    }
};

fn pixel(img: Image, x: i64, y: i64) u32 {
    const xx: usize = @intCast(std.math.clamp(x, 0, @as(i64, @intCast(img.w)) - 1));
    const yy: usize = @intCast(std.math.clamp(y, 0, @as(i64, @intCast(img.h)) - 1));
    return img.px[yy * img.w + xx];
}

fn bilinear(img: Image, cx: f32, cy: f32) u32 {
    const fx = cx - 0.5;
    const fy = cy - 0.5;
    const x0: i64 = @intFromFloat(@floor(fx));
    const y0: i64 = @intFromFloat(@floor(fy));
    const tx = fx - @floor(fx);
    const ty = fy - @floor(fy);
    var acc: Acc = .{};
    acc.add(pixel(img, x0, y0), (1 - tx) * (1 - ty));
    acc.add(pixel(img, x0 + 1, y0), tx * (1 - ty));
    acc.add(pixel(img, x0, y0 + 1), (1 - tx) * ty);
    acc.add(pixel(img, x0 + 1, y0 + 1), tx * ty);
    return acc.result(1);
}

fn areaAverage(img: Image, cx: f32, cy: f32, fw: f32, fh: f32) u32 {
    const x0: i64 = @intFromFloat(@floor(cx - fw / 2));
    const x1: i64 = @intFromFloat(@ceil(cx + fw / 2));
    const y0: i64 = @intFromFloat(@floor(cy - fh / 2));
    const y1: i64 = @intFromFloat(@ceil(cy + fh / 2));
    var acc: Acc = .{};
    var n: f32 = 0;
    var y = y0;
    while (y < y1) : (y += 1) {
        var x = x0;
        while (x < x1) : (x += 1) {
            acc.add(pixel(img, x, y), 1);
            n += 1;
        }
    }
    return acc.result(n);
}

/// Largest size with the picture's proportions that fits `bw` x `bh`.
pub fn fitSize(w: usize, h: usize, bw: usize, bh: usize) [2]usize {
    if (w == 0 or h == 0 or bw == 0 or bh == 0) return .{ 1, 1 };
    if (w * bh >= h * bw) return .{ bw, @max(1, h * bw / w) };
    return .{ @max(1, w * bh / h), bh };
}

test "fitSize keeps the proportions" {
    try std.testing.expectEqual([2]usize{ 38, 38 }, fitSize(48, 48, 38, 38));
    try std.testing.expectEqual([2]usize{ 38, 19 }, fitSize(100, 50, 38, 38));
    try std.testing.expectEqual([2]usize{ 19, 38 }, fitSize(50, 100, 38, 38));
}

test "scaleTo: a solid opaque picture stays solid, transparency stays transparent" {
    const a = std.testing.allocator;
    var red: [8 * 8]u32 = @splat(0xffff0000);
    const img: Image = .{ .w = 8, .h = 8, .px = &red };
    const small = try scaleTo(a, img, 3, 3);
    defer a.free(small);
    for (small) |p| try std.testing.expectEqual(@as(u32, 0xffff0000), p);
    const big = try scaleTo(a, img, 20, 20);
    defer a.free(big);
    for (big) |p| try std.testing.expectEqual(@as(u32, 0xffff0000), p);

    var clear: [4 * 4]u32 = @splat(0);
    const img2: Image = .{ .w = 4, .h = 4, .px = &clear };
    const t = try scaleTo(a, img2, 2, 2);
    defer a.free(t);
    for (t) |p| try std.testing.expectEqual(@as(u32, 0), p >> 24);
}

test "loadMemory: garbage is an error, not a crash; the built-in icon loads" {
    try std.testing.expectError(error.OpenFailed, loadMemory(std.testing.allocator, "not a png"));
    const img = try loadMemory(std.testing.allocator, @embedFile("icon_png"));
    defer img.deinit(std.testing.allocator);
    try std.testing.expect(img.w > 0 and img.h > 0 and img.w <= max_dim);
}
