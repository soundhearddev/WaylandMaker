//! The pure part of Window Maker's frame (see titlebar.zig): sizes, hit
//! testing, bevel colours and the button bitmaps. Only std, so it has its own tests.

const std = @import("std");

pub const resizebar_height: i32 = 8; // RESIZEBAR_HEIGHT
pub const resizebar_corner: i32 = 28; // RESIZEBAR_CORNER_WIDTH
pub const resizebar_min_width: i32 = 20; // RESIZEBAR_MIN_WIDTH

/// framewin.c: `theight = fontheight + (clearance + 4) * 2`, then limited by
/// WindowTitleMinHeight / WindowTitleMaxHeight.
pub fn heightFor(font_height: i32, clearance: i32, min: i32, max: i32) i32 {
    var h = font_height + (clearance + 4) * 2;
    if (h > max) h = max;
    if (h < min) h = min;
    return @max(h, 1);
}

pub const Box = struct { x: i32, y: i32, w: i32, h: i32 };

/// Where the parts of a title bar stand, in coordinates of the frame's top-left corner.
pub const Parts = struct {
    /// The whole title bar (buttons included): `width` x `th`.
    th: i32,
    width: i32,
    /// The miniaturize button (left), when it fits and is wanted.
    left: ?Box,
    /// The close button (right). It starts 1 px left of its width from the
    /// right edge (framewin.c: `x = width - bsize + 1`), so its last column is
    /// cut off by the frame's edge: `Box.w` is what is visible.
    right: ?Box,
    /// The title between the buttons.
    title: Box,
};

/// framewin.c: updateTitlebar / wFrameWindowResizeInternal. `width` is the
/// client width. The left button needs `width >= th * 4`, the right one `width >= th * 2`.
pub fn parts(width: i32, th: i32, want_left: bool, want_right: bool) Parts {
    const show_left = want_left and width >= th * 4;
    const show_right = want_right and width >= th * 2;
    const lw: i32 = if (show_left) th else 0;
    const rw: i32 = if (show_right) th else 0;
    return .{
        .th = th,
        .width = width,
        .left = if (show_left) .{ .x = 0, .y = 0, .w = th, .h = th } else null,
        .right = if (show_right) .{ .x = width - th + 1, .y = 0, .w = th - 1, .h = th } else null,
        // The title bar window is `width + 1` wide (framewin.c), the buttons
        // are inside it, the last pixel is beyond the frame.
        .title = .{ .x = lw, .y = 0, .w = width + 1 - lw - rw - @as(i32, if (show_right) 0 else 1), .h = th },
    };
}

pub const Part = enum { none, title, left_button, right_button, resize_left, resize_middle, resize_right };

fn inBox(b: Box, x: i32, y: i32) bool {
    return x >= b.x and y >= b.y and x < b.x + b.w and y < b.y + b.h;
}

/// What lies at (`x`, `y`), relative to the frame's top-left corner, for a
/// frame of client size `w` x `h`, title height `th` and resize bar `rb`.
pub fn hit(p: Parts, h: i32, rb: i32, x: i32, y: i32) Part {
    if (p.th > 0 and y >= 0 and y < p.th) {
        if (p.left) |b| if (inBox(b, x, y)) return .left_button;
        if (p.right) |b| if (inBox(b, x, y)) return .right_button;
        if (x >= 0 and x < p.width) return .title;
        return .none;
    }
    if (rb > 0 and y >= p.th + h and y < p.th + h + rb and x >= 0 and x < p.width) {
        const cw = cornerWidth(p.width);
        if (x <= cw) return .resize_left;
        if (x >= p.width - cw - 1) return .resize_right;
        return .resize_middle;
    }
    return .none;
}

/// framewin.c: the corner handle is 28 px, or what fits when the bar is narrow.
pub fn cornerWidth(width: i32) i32 {
    var cw: i32 = resizebar_corner;
    if (width < cw * 2 + resizebar_min_width) cw = @divTrunc(width - resizebar_min_width, 2);
    return @max(cw, 0);
}

// ---- colours (texture.c wTextureMakeSolid, wrlib/color.c) --------------------

pub const Shades = struct { light: u32, dim: u32, dark: u32 };

fn channel(c: u32, shift: u5) i32 {
    return @intCast((c >> shift) & 0xff);
}

/// The light and dim line colours of a solid texture of colour `rgb`
/// (0xRRGGBB): Window Maker scales the HSV value by 1.6 (light) and 0.5
/// (dim) and keeps black from staying black. The dark line is black.
pub fn shades(rgb: u32) Shades {
    const r = channel(rgb, 16);
    const g = channel(rgb, 8);
    const b = channel(rgb, 0);
    // texture.c: black gets the fixed greys 0xb6da / 0x6185 (16-bit), i.e. 0xb6 and 0x61.
    if (r == 0 and g == 0 and b == 0) return .{ .light = 0xb6b6b6, .dim = 0x616161, .dark = 0x000000 };
    return .{ .light = scaleValue(r, g, b, 16, 10), .dim = scaleValue(r, g, b, 5, 10), .dark = 0x000000 };
}

/// HSV value scaled by num/den (RRGBtoHSV, then RHSVtoRGB), clamped to 255.
fn scaleValue(r: i32, g: i32, b: i32, num: i32, den: i32) u32 {
    const max = @max(r, @max(g, b));
    const min = @min(r, @min(g, b));
    var v: i32 = max;
    const delta = max - min;
    // Saturation and hue as in color.c (hue in degrees, integer math).
    const s: i32 = if (max != 0) @divTrunc(delta * 255, max) else 0;
    var hue: i32 = 0;
    if (s != 0) {
        const rr = max - r;
        const gg = max - g;
        const bb = max - b;
        if (r == max) {
            hue = @divTrunc((bb - gg) * 60, delta);
        } else if (g == max) {
            hue = 120 + @divTrunc((rr - bb) * 60, delta);
        } else {
            hue = 240 + @divTrunc((gg - rr) * 60, delta);
        }
        if (hue < 0) hue += 360;
    }
    v = @min(@divTrunc(v * num, den), 255);
    // back to RGB
    if (s == 0) {
        const u: u32 = @intCast(v);
        return (u << 16) | (u << 8) | u;
    }
    const sector = @divTrunc(hue, 60);
    const f = hue - sector * 60; // 0..59
    const p = @divTrunc(v * (255 - s), 255);
    const q = @divTrunc(v * (255 * 60 - s * f), 255 * 60);
    const t = @divTrunc(v * (255 * 60 - s * (60 - f)), 255 * 60);
    const rgb: [3]i32 = switch (sector) {
        0 => .{ v, t, p },
        1 => .{ q, v, p },
        2 => .{ p, v, t },
        3 => .{ p, q, v },
        4 => .{ t, p, v },
        else => .{ v, p, q },
    };
    return (@as(u32, @intCast(rgb[0])) << 16) | (@as(u32, @intCast(rgb[1])) << 8) | @as(u32, @intCast(rgb[2]));
}

// ---- the button bitmaps (def_pixmaps.h PRED_CLOSE_XPM / PRED_ICONIFY_XPM) -----

pub const button_size: usize = 10;

/// 10x10 masks of the two button images: '#' is drawn in the title colour.
/// (Window Maker's XPMs: every colour but "None" is a pixel of the mask.)
pub const close_mask = [button_size][button_size]u8{
    "##......##".*,
    "###....###".*,
    ".###..###.".*,
    "..######..".*,
    "...####...".*,
    "...####...".*,
    "..######..".*,
    ".###..###.".*,
    "###....###".*,
    "##......##".*,
};

pub const iconify_mask = [button_size][button_size]u8{
    "##########".*,
    "##########".*,
    "##########".*,
    "#........#".*,
    "#........#".*,
    "#........#".*,
    "#........#".*,
    "#........#".*,
    "#........#".*,
    "##########".*,
};

// ---- tests ---------------------------------------------------------------------

test "title height follows Window Maker: font + 8, limited" {
    try std.testing.expectEqual(@as(i32, 22), heightFor(14, 0, 0, 10000));
    try std.testing.expectEqual(@as(i32, 26), heightFor(14, 2, 0, 10000));
    try std.testing.expectEqual(@as(i32, 20), heightFor(14, 0, 0, 20));
    try std.testing.expectEqual(@as(i32, 40), heightFor(14, 0, 40, 10000));
}

test "parts: both buttons, title between them" {
    const p = parts(400, 22, true, true);
    try std.testing.expectEqual(@as(i32, 22), p.left.?.w);
    // the close button starts one pixel inside the right edge of the title bar window
    try std.testing.expectEqual(@as(i32, 400 - 22 + 1), p.right.?.x);
    try std.testing.expectEqual(@as(i32, 22), p.title.x);
    try std.testing.expectEqual(p.right.?.x, p.title.x + p.title.w);
}

test "parts: narrow windows lose the buttons (th*4 and th*2)" {
    const p = parts(60, 22, true, true);
    try std.testing.expect(p.left == null);
    try std.testing.expect(p.right != null);
    const q = parts(50, 22, true, true);
    try std.testing.expect(q.left == null and q.right != null);
    const r = parts(43, 22, true, true);
    try std.testing.expect(r.right == null);
    try std.testing.expectEqual(@as(i32, 43), r.title.w);
}

test "hit: buttons, title, resize bar" {
    const p = parts(400, 22, true, true);
    try std.testing.expectEqual(Part.left_button, hit(p, 300, 8, 5, 5));
    try std.testing.expectEqual(Part.right_button, hit(p, 300, 8, 395, 5));
    try std.testing.expectEqual(Part.title, hit(p, 300, 8, 200, 5));
    try std.testing.expectEqual(Part.none, hit(p, 300, 8, 200, 100)); // the client
    try std.testing.expectEqual(Part.resize_left, hit(p, 300, 8, 10, 22 + 300 + 3));
    try std.testing.expectEqual(Part.resize_middle, hit(p, 300, 8, 200, 22 + 300 + 3));
    try std.testing.expectEqual(Part.resize_right, hit(p, 300, 8, 390, 22 + 300 + 3));
    try std.testing.expectEqual(Part.none, hit(p, 300, 0, 200, 22 + 300 + 3));
}

test "shades: black and grey" {
    const k = shades(0x000000);
    try std.testing.expectEqual(@as(u32, 0xb6b6b6), k.light);
    try std.testing.expectEqual(@as(u32, 0x616161), k.dim);
    // #aaaaaa: value 170 -> light 272 (clamped 255), dim 85
    const g = shades(0xaaaaaa);
    try std.testing.expectEqual(@as(u32, 0xffffff), g.light);
    try std.testing.expectEqual(@as(u32, 0x555555), g.dim);
}

test "shades keep the hue" {
    const s = shades(0x336699);
    // lighter and darker, same ordering of the channels
    try std.testing.expect((s.light >> 16) & 0xff > 0x33);
    try std.testing.expect(s.light & 0xff > (s.light >> 16) & 0xff);
    try std.testing.expect(s.dim & 0xff < 0x99);
}

test "masks are 10x10 and symmetric" {
    for (close_mask) |row| try std.testing.expectEqual(@as(usize, 10), row.len);
    for (0..10) |y| for (0..10) |x| {
        try std.testing.expectEqual(close_mask[y][x], close_mask[y][9 - x]);
        try std.testing.expectEqual(close_mask[y][x], close_mask[9 - y][x]);
    };
}
