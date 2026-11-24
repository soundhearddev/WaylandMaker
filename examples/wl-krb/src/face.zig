// SPDX-License-Identifier: GPL-3.0
//
// The tile: one square ARGB picture at the size of the Dock tile (16..256 px),
// drawn at that size, not stretched (see scale.zig for the design grid).
//
//   +--------------+
//   |   [picture]  |   the icon (PNG) - or a plain placeholder key
//   | [ 7:42      ]|   time the ticket still lives (recessed field)
//   | [#######---] |   share of the lifetime that is left
//   +--------------+
//
// NeXTSTEP look: grey bevelled tile, light recessed field with black
// Helvetica-style text. No LCD, no green.

const std = @import("std");
const draw = @import("draw.zig");
const icon = @import("icon.zig");
const krb = @import("krb.zig");
const scale = @import("scale.zig");
const text = @import("text.zig");

pub const native = scale.native;
pub const tile: i32 = native;
pub const Pixels = [scale.max_pixels]u32;

pub const Canvas = struct {
    s: draw.Surface,
    m: scale.Metrics,

    pub fn init(px: []u32, side: i32) Canvas {
        const m = scale.Metrics.init(side);
        return .{ .s = draw.Surface.init(px, m.side, m.side), .m = m };
    }
};

// ---- palette (NeXTSTEP greys, the tile colours of wmaker-wl's Dock) --------
const col_tile_from: u32 = 0xffc6c2c6;
const col_tile_to: u32 = 0xff9a969a;
const col_light: u32 = 0xffffffff;
const col_dark: u32 = 0xff555555;
const col_field: u32 = 0xffe6e6e6;
const col_trough: u32 = 0xff8c8c8c;
const col_ink: u32 = 0xff000000;
const col_warn: u32 = 0xffb85c00;
const col_bad: u32 = 0xffa81818;
const col_bar: u32 = 0xff2c2c2c;

// ---- design grid (64 x 64) ---------------------------------------------
const pic_x = 13;
const pic_y = 4;
const pic_w = 38;
const pic_h = 38;
const field_x = 6;
const field_y = 43;
const field_w = 52;
const field_h = 12;
const bar_x = 6;
const bar_y = 57;
const bar_w = 52;
const bar_h = 3;

pub const Layout = struct {
    pic: scale.Box,
    field: scale.Box,
    bar: scale.Box,
    frame: i32,
};

pub fn layout(m: scale.Metrics) Layout {
    const frame = m.stroke(1);
    const field = m.box(field_x, field_y, field_w, field_h);
    var bar = m.box(bar_x, bar_y, bar_w, bar_h);
    // The bar's recess must not touch the field's, and must stay clear of the
    // tile's own two-step bevel; on a tiny tile there is no room: no bar.
    bar.y = @max(bar.y, field.y + field.h + 2 * frame);
    bar.h = @max(bar.h, 1);
    if (bar.y + bar.h + frame + 2 * frame > m.side) bar.h = 0;
    return .{
        .pic = m.box(pic_x, pic_y, pic_w, pic_h),
        .field = field,
        .bar = bar,
        .frame = frame,
    };
}

// ----------------------------------------------------------------------------
// The picture
// ----------------------------------------------------------------------------

/// The user's PNG, scaled to the picture box of the current tile size.
pub const Picture = struct {
    img: ?icon.Image = null,
    px: []u32 = &.{},
    w: usize = 0,
    h: usize = 0,
    side: i32 = 0,

    pub fn deinit(p: *Picture, alloc: std.mem.Allocator) void {
        if (p.img) |i| i.deinit(alloc);
        if (p.px.len > 0) alloc.free(p.px);
        p.* = .{};
    }

    pub fn load(p: *Picture, alloc: std.mem.Allocator, path: [:0]const u8) !void {
        p.img = try icon.loadPng(alloc, path);
        p.side = 0;
    }

    /// Scale for tile size `m.side` (only when that changed).
    pub fn prepare(p: *Picture, alloc: std.mem.Allocator, m: scale.Metrics) void {
        const img = p.img orelse return;
        if (p.side == m.side) return;
        const box = layout(m).pic;
        const sz = icon.fitSize(img.w, img.h, @intCast(@max(box.w, 1)), @intCast(@max(box.h, 1)));
        const scaled = icon.scaleTo(alloc, img, sz[0], sz[1]) catch return;
        if (p.px.len > 0) alloc.free(p.px);
        p.px = scaled;
        p.w = sz[0];
        p.h = sz[1];
        p.side = m.side;
    }
};

fn drawPicture(cv: Canvas, lay: Layout, pic: *const Picture, opacity: f32) void {
    const x0 = lay.pic.x + @divFloor(lay.pic.w - @as(i32, @intCast(pic.w)), 2);
    const y0 = lay.pic.y + @divFloor(lay.pic.h - @as(i32, @intCast(pic.h)), 2);
    for (0..pic.h) |y| {
        for (0..pic.w) |x| {
            var p = pic.px[y * pic.w + x];
            if (opacity < 1) p = (p & 0x00ffffff) | (@as(u32, @intFromFloat(@as(f32, @floatFromInt(p >> 24)) * opacity)) << 24);
            draw.blendArgb(cv.s, x0 + @as(i32, @intCast(x)), y0 + @as(i32, @intCast(y)), p);
        }
    }
}

/// No icon file: a plain key, graphite with a light emboss. A placeholder on
/// purpose - drop a real NeXTSTEP-style PNG in (see README).
fn drawPlaceholder(cv: Canvas, lay: Layout, opacity: f32) void {
    const m = cv.m;
    const ox: f32 = @floatFromInt(lay.pic.x);
    const oy: f32 = @floatFromInt(lay.pic.y);
    const u = m.f(1.0);
    // Key coordinates in picture units (0..38).
    const Shape = struct {
        fn all(cv_: Canvas, ox_: f32, oy_: f32, u_: f32, dx: f32, dy: f32, color: u32, op: f32) void {
            draw.fillRing(cv_.s, ox_ + (9 + dx) * u_, oy_ + (19 + dy) * u_, 8.5 * u_, 3.4 * u_, color, op);
            draw.fillPoly(cv_.s, &.{
                .{ ox_ + (16 + dx) * u_, oy_ + (16.6 + dy) * u_ },
                .{ ox_ + (36 + dx) * u_, oy_ + (16.6 + dy) * u_ },
                .{ ox_ + (36 + dx) * u_, oy_ + (21.4 + dy) * u_ },
                .{ ox_ + (16 + dx) * u_, oy_ + (21.4 + dy) * u_ },
            }, color, op);
            draw.fillPoly(cv_.s, &.{
                .{ ox_ + (28 + dx) * u_, oy_ + (21 + dy) * u_ },
                .{ ox_ + (32 + dx) * u_, oy_ + (21 + dy) * u_ },
                .{ ox_ + (32 + dx) * u_, oy_ + (28 + dy) * u_ },
                .{ ox_ + (28 + dx) * u_, oy_ + (28 + dy) * u_ },
            }, color, op);
            draw.fillPoly(cv_.s, &.{
                .{ ox_ + (33.5 + dx) * u_, oy_ + (21 + dy) * u_ },
                .{ ox_ + (36 + dx) * u_, oy_ + (21 + dy) * u_ },
                .{ ox_ + (36 + dx) * u_, oy_ + (25.5 + dy) * u_ },
                .{ ox_ + (33.5 + dx) * u_, oy_ + (25.5 + dy) * u_ },
            }, color, op);
        }
    };
    Shape.all(cv, ox, oy, u, 1.0, 1.0, col_light, 0.85 * opacity);
    Shape.all(cv, ox, oy, u, 0, 0, 0xff4a4a4a, opacity);
    // Highlight along the top of the shaft and the bow.
    draw.fillPoly(cv.s, &.{
        .{ ox + 16 * u, oy + 16.6 * u },
        .{ ox + 36 * u, oy + 16.6 * u },
        .{ ox + 36 * u, oy + 17.6 * u },
        .{ ox + 16 * u, oy + 17.6 * u },
    }, 0xff9a9a9a, opacity);
}

// ----------------------------------------------------------------------------
// Tile and empty field: the same for every frame of one size, built once.
// ----------------------------------------------------------------------------

var bg: Pixels = undefined;
var bg_side: i32 = 0;

fn background(cv: Canvas) []const u32 {
    const m = cv.m;
    const n = m.pixels();
    if (bg_side != m.side) {
        const own = Canvas.init(bg[0..n], m.side);
        draw.gradient(own.s, col_tile_from, col_tile_to);
        draw.bevelThick(own.s, 0, 0, m.side, m.side, 2 * m.stroke(1), col_light, col_dark);
        const lay = layout(m);
        // Recessed text field.
        const f = lay.field;
        draw.bevelThick(own.s, f.x - lay.frame, f.y - lay.frame, f.w + 2 * lay.frame, f.h + 2 * lay.frame, lay.frame, col_dark, col_light);
        draw.fillRect(own.s, f.x, f.y, f.w, f.h, col_field);
        // Recessed trough of the bar.
        const b = lay.bar;
        if (b.h > 0) {
            draw.bevelThick(own.s, b.x - lay.frame, b.y - lay.frame, b.w + 2 * lay.frame, b.h + 2 * lay.frame, lay.frame, col_dark, col_light);
            draw.fillRect(own.s, b.x, b.y, b.w, b.h, col_trough);
        }
        bg_side = m.side;
    }
    return bg[0..n];
}

pub const Labels = struct {
    none: []const u8,
    expired: []const u8,
};

pub const View = struct {
    sum: krb.Summary = .{},
    /// kinit / kdestroy is running.
    busy: bool = false,
    /// Shown instead of the time when there is none to show.
    labels: Labels = .{ .none = "no ticket", .expired = "expired" },
};

pub fn render(cv: Canvas, font: ?*text.Font, pic: *const Picture, v: View) void {
    const m = cv.m;
    const lay = layout(m);
    @memcpy(cv.s.px, background(cv));

    // The picture, dimmed when there is nothing to show for it.
    const opacity: f32 = switch (v.sum.level) {
        .valid, .expiring => 1.0,
        .expired => 0.55,
        .none => 0.45,
    };
    if (pic.img != null and pic.px.len > 0) drawPicture(cv, lay, pic, opacity) else drawPlaceholder(cv, lay, opacity);

    // The time, centred in the field.
    if (font) |f| {
        var tb: [16]u8 = undefined;
        const s: []const u8 = if (v.busy) "…" else switch (v.sum.level) {
            .none => v.labels.none,
            .expired => v.labels.expired,
            else => krb.fmtLeft(&tb, v.sum.left),
        };
        const color: u32 = if (v.busy) col_ink else switch (v.sum.level) {
            .valid, .none => col_ink,
            .expiring => col_warn,
            .expired => col_bad,
        };
        const room = lay.field.w - 2 * m.stroke(2);
        var px = m.stroke(11);
        f.setSize(px);
        while (px > 6 and (f.width(s, true) > room or f.ascent() + f.descent() > lay.field.h + 2)) {
            px -= 1;
            f.setSize(px);
        }
        const w = f.width(s, true);
        if (w <= room) {
            const base = lay.field.y + @divFloor(lay.field.h + f.digitHeight(true), 2);
            _ = f.draw(cv.s, lay.field.x + @divFloor(lay.field.w - w, 2), base, s, color, true);
        }
    }

    // The bar: what is left of the lifetime.
    if (lay.bar.h > 0 and v.sum.level != .none and v.sum.level != .expired) {
        const fill = @divFloor(lay.bar.w * @as(i32, v.sum.percent) + 50, 100);
        const col: u32 = if (v.sum.level == .expiring) col_warn else col_bar;
        draw.fillRect(cv.s, lay.bar.x, lay.bar.y, @max(fill, 1), lay.bar.h, col);
    }
}

// ----------------------------------------------------------------------------
// Tests
// ----------------------------------------------------------------------------

const Px64 = [64 * 64]u32;

test "render: opaque, Dock bevel, recessed field, no font needed" {
    var px: Px64 = undefined;
    const cv = Canvas.init(&px, 64);
    const pic: Picture = .{};
    render(cv, null, &pic, .{});
    for (px) |p| try std.testing.expectEqual(@as(u32, 0xff), p >> 24);
    try std.testing.expectEqual(col_light, cv.s.get(10, 0));
    try std.testing.expectEqual(col_dark, cv.s.get(10, 63));
    try std.testing.expectEqual(col_field, cv.s.get(field_x + 1, field_y + 1));
}

test "render: the bar follows the remaining lifetime" {
    var px: Px64 = undefined;
    const cv = Canvas.init(&px, 64);
    const pic: Picture = .{};
    const t: i64 = 1_800_000_000;
    render(cv, null, &pic, .{ .sum = krb.summarize(&krb.demo(.valid, t), t) }); // ~77 %
    try std.testing.expectEqual(col_bar, cv.s.get(bar_x + 10, bar_y + 1));
    try std.testing.expectEqual(col_trough, cv.s.get(bar_x + bar_w - 3, bar_y + 1));
    render(cv, null, &pic, .{ .sum = krb.summarize(&krb.demo(.expiring, t), t) });
    try std.testing.expectEqual(col_warn, cv.s.get(bar_x, bar_y + 1));
    render(cv, null, &pic, .{ .sum = krb.summarize(&krb.demo(.expired, t), t) });
    try std.testing.expectEqual(col_trough, cv.s.get(bar_x, bar_y + 1));
}

test "render: placeholder key is dimmed without a ticket" {
    var a: Px64 = undefined;
    var b: Px64 = undefined;
    const t: i64 = 1_800_000_000;
    const pic: Picture = .{};
    render(Canvas.init(&a, 64), null, &pic, .{ .sum = krb.summarize(&krb.demo(.valid, t), t) });
    render(Canvas.init(&b, 64), null, &pic, .{});
    try std.testing.expect(!std.mem.eql(u32, &a, &b));
}

test "every tile size draws an opaque face inside its buffer" {
    var buf: Pixels = undefined;
    const t: i64 = 1_800_000_000;
    var font = text.openDefault(null) catch null;
    defer if (font != null) font.?.close();
    const pic: Picture = .{};
    var side: i32 = scale.min_side;
    while (side <= scale.max_side) : (side += 7) {
        const cv = Canvas.init(&buf, side);
        render(cv, if (font != null) &font.? else null, &pic, .{ .sum = krb.summarize(&krb.demo(.valid, t), t) });
        for (cv.s.px) |p| try std.testing.expectEqual(@as(u32, 0xff), p >> 24);
        render(cv, if (font != null) &font.? else null, &pic, .{ .busy = true });
        for (cv.s.px) |p| try std.testing.expectEqual(@as(u32, 0xff), p >> 24);
    }
}

test "layout: field and bar stay inside the tile, picture above the field" {
    var side: i32 = scale.min_side;
    while (side <= scale.max_side) : (side += 1) {
        const lay = layout(scale.Metrics.init(side));
        try std.testing.expect(lay.pic.y + lay.pic.h <= lay.field.y);
        if (lay.bar.h > 0) {
            try std.testing.expect(lay.field.y + lay.field.h + 2 * lay.frame <= lay.bar.y);
            try std.testing.expect(lay.bar.y + lay.bar.h + lay.frame <= side);
        }
        try std.testing.expect(lay.field.x - lay.frame >= 0 and lay.field.x + lay.field.w + lay.frame <= side);
    }
}
