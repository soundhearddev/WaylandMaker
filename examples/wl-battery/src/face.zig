// SPDX-License-Identifier: GPL-3.0
//
// The tile: NeXTSTEP-style, like the Dock's own tiles and wl-krb.
//
//   [battery picture]  87 %      data/battery.png (+ data/charging.png on top while charging)
//   [ 1:23 h    12 W ]           recessed field: time left / power (a click flips the page)
//   [#########-------]           recessed trough with the charge
//
// Text is FreeType (the font is built in), the pictures are PNGs built in: replace
// data/battery.png and data/charging.png and rebuild, no code to touch.

const std = @import("std");
const battery = @import("battery.zig");
const draw = @import("draw.zig");
const icon = @import("icon.zig");
const scale = @import("scale.zig");
const text = @import("text.zig");

/// The design grid: Window Maker's classic dock tile.
pub const native = scale.native;
/// The side to draw at when nobody proposed one.
pub const tile: i32 = native;

/// Room for the biggest tile (256 x 256).
pub const Pixels = [scale.max_pixels]u32;

/// Where a frame is drawn: `side` x `side` ARGB pixels and the design grid
/// laid over them.
pub const Canvas = struct {
    s: draw.Surface,
    m: scale.Metrics,

    /// `px` must hold at least side*side pixels (`side` is kept in range).
    pub fn init(px: []u32, side: i32) Canvas {
        const m = scale.Metrics.init(side);
        return .{ .s = draw.Surface.init(px, m.side, m.side), .m = m };
    }
};

pub const Info = battery.Info;

// ---- palette (NeXTSTEP greys, the tile colours of wmaker-wl's Dock) --------
const col_tile_from: u32 = 0xffc6c2c6;
const col_tile_to: u32 = 0xff9a969a;
const col_light: u32 = 0xffffffff;
const col_dark: u32 = 0xff555555;
const col_field: u32 = 0xffe6e6e6;
const col_trough: u32 = 0xff8c8c8c;
const col_ink: u32 = 0xff000000;
const col_bar: u32 = 0xff2c2c2c;
const col_good: u32 = 0xff2e7d32;
const col_warn: u32 = 0xffb85c00;
const col_bad: u32 = 0xffa81818;

// ---- design grid (64 x 64) ---------------------------------------------
const pic_x = 5;
const pic_y = 5;
const pic_w = 26;
const pic_h = 20;
const pct_x = 34;
const pct_w = 25;
const field_x = 6;
const field_y = 30;
const field_w = 52;
const field_h = 16;
const bar_x = 6;
const bar_y = 51;
const bar_w = 52;
const bar_h = 6;

pub const Layout = struct {
    /// The battery picture's box (the charging mark is centred in it too).
    pic: scale.Box,
    /// The percentage, right of the picture (same top and height).
    pct: scale.Box,
    /// The recessed text field and the recessed trough of the bar.
    field: scale.Box,
    bar: scale.Box,
    /// Thickness of the recess bevels.
    frame: i32,
};

pub fn layout(m: scale.Metrics) Layout {
    const frame = m.stroke(1);
    const pic = m.box(pic_x, pic_y, pic_w, pic_h);
    const field = m.box(field_x, field_y, field_w, field_h);
    var bar = m.box(bar_x, bar_y, bar_w, bar_h);
    // The bar's recess must not touch the field's, and must stay clear of the
    // tile's own two-step bevel; on a tiny tile there is no room: no bar.
    bar.y = @max(bar.y, field.y + field.h + 2 * frame);
    bar.h = @max(bar.h, 1);
    if (bar.y + bar.h + frame + 2 * frame > m.side) bar.h = 0;
    var pct = m.box(pct_x, pic_y, pct_w, pic_h);
    pct.h = @max(pct.h, 1);
    return .{ .pic = pic, .pct = pct, .field = field, .bar = bar, .frame = frame };
}

// ----------------------------------------------------------------------------
// What is shown
// ----------------------------------------------------------------------------

/// What the field says; a click on the tile goes to the next one.
pub const Page = enum {
    /// Time to empty / full.
    time,
    power,
    voltage,
    /// Full charge against design capacity.
    health,

    pub fn next(p: Page) Page {
        return switch (p) {
            .time => .power,
            .power => .voltage,
            .voltage => .health,
            .health => .time,
        };
    }
};

pub const View = struct {
    info: Info = .{},
    page: Page = .time,
    /// Percent at or below which the charge turns amber / red (not while charging).
    warn: u8 = 20,
    crit: u8 = 10,
};

const Level = enum { none, normal, charging, warn, crit };

fn levelOf(v: View) Level {
    const i = v.info;
    if (!i.present) return .none;
    if (i.status == .charging) return .charging;
    const pct = @min(i.percent, 100);
    if (pct <= v.crit) return .crit;
    if (pct <= v.warn) return .warn;
    return .normal;
}

const str_max = 14;
const Str = [str_max]u8;

fn put(dst: *Str, comptime fmt: []const u8, args: anytype) void {
    dst.* = @splat(0);
    _ = std.fmt.bufPrint(dst[0 .. str_max - 1], fmt, args) catch {
        dst.* = @splat(0);
    };
}

fn str(s: *const Str) []const u8 {
    return std.mem.sliceTo(s, 0);
}

/// Everything that can be seen on the tile, as the exact strings: two frames
/// with the same key are the same picture, so the program draws only when the
/// key changes (power that jitters inside one displayed digit costs nothing).
pub const Key = struct {
    present: bool,
    ac: bool,
    status: battery.Status,
    pct: u8,
    level: Level,
    page: Page,
    /// The field's text (centred).
    a: Str = @splat(0),
};

fn statusLabel(i: Info) []const u8 {
    if (!i.present) return "no battery";
    return switch (i.status) {
        .full => "full",
        .idle => if (i.ac) "AC" else "idle",
        .charging => "charging",
        .discharging => "…",
        .unknown => "?",
    };
}

fn fmtPower(dst: *Str, mw: u32) void {
    const tenths = (mw +| 50) / 100;
    if (tenths < 100) {
        put(dst, "{d}.{d} W", .{ tenths / 10, tenths % 10 });
    } else {
        put(dst, "{d} W", .{@min((mw +| 500) / 1000, 999)});
    }
}

pub fn key(v: View) Key {
    const i = v.info;
    var k: Key = .{
        .present = i.present,
        .ac = i.ac,
        .status = i.status,
        .pct = if (i.present) @min(i.percent, 100) else 0,
        .level = levelOf(v),
        .page = v.page,
    };
    switch (v.page) {
        .time => if (i.present) {
            if (i.minutes) |mins| put(&k.a, "{d}:{d:0>2} h", .{ mins / 60, mins % 60 });
        },
        .power => if (i.present) {
            if (i.power_mw) |mw| fmtPower(&k.a, mw);
        },
        .voltage => if (i.present) {
            if (i.voltage_mv) |mv| {
                const t = (mv +| 50) / 100;
                put(&k.a, "{d}.{d} V", .{ t / 10, t % 10 });
            }
        },
        .health => if (i.present) {
            if (i.health) |h| put(&k.a, "h {d}%", .{h});
        },
    }
    if (k.a[0] == 0) {
        // Nothing to show: the status, or a dash where the page has no number.
        if (v.page == .time or !i.present) put(&k.a, "{s}", .{statusLabel(i)}) else put(&k.a, "—", .{});
    }
    return k;
}

fn levelColor(l: Level) u32 {
    return switch (l) {
        .none, .normal => col_bar,
        .charging => col_good,
        .warn => col_warn,
        .crit => col_bad,
    };
}

// ----------------------------------------------------------------------------
// Pictures and font
// ----------------------------------------------------------------------------

/// A built-in PNG, scaled (area average) to the box of the current tile size.
pub const Picture = struct {
    img: ?icon.Image = null,
    px: []u32 = &.{},
    w: usize = 0,
    h: usize = 0,

    pub fn deinit(p: *Picture, alloc: std.mem.Allocator) void {
        if (p.img) |i| i.deinit(alloc);
        if (p.px.len > 0) alloc.free(p.px);
        p.* = .{};
    }

    pub fn load(p: *Picture, alloc: std.mem.Allocator, data: []const u8) !void {
        p.img = try icon.loadMemory(alloc, data);
    }

    /// Scale to fit `bw` x `bh`, keeping the proportions.
    fn fit(p: *Picture, alloc: std.mem.Allocator, bw: usize, bh: usize) void {
        const img = p.img orelse return;
        const sz = icon.fitSize(img.w, img.h, @max(bw, 1), @max(bh, 1));
        const scaled = icon.scaleTo(alloc, img, sz[0], sz[1]) catch return;
        if (p.px.len > 0) alloc.free(p.px);
        p.px = scaled;
        p.w = sz[0];
        p.h = sz[1];
    }
};

/// Font and pictures; made once, the pictures scaled again only when the tile size changes.
pub const Assets = struct {
    font: text.Font,
    bat: Picture = .{},
    bolt: Picture = .{},
    side: i32 = 0,

    pub fn open() text.Font.Error!Assets {
        return .{ .font = try text.Font.open() };
    }

    /// The built-in PNGs. A picture that cannot be decoded is simply left out.
    pub fn loadPictures(a: *Assets, alloc: std.mem.Allocator) !void {
        a.side = 0;
        var first: ?anyerror = null;
        a.bat.load(alloc, @embedFile("battery_png")) catch |e| {
            first = e;
        };
        a.bolt.load(alloc, @embedFile("charging_png")) catch |e| {
            first = first orelse e;
        };
        if (first) |e| return e;
    }

    pub fn deinit(a: *Assets, alloc: std.mem.Allocator) void {
        a.bat.deinit(alloc);
        a.bolt.deinit(alloc);
        a.font.close();
    }

    /// Scale the pictures for tile size `m.side` (only when that changed).
    pub fn prepare(a: *Assets, alloc: std.mem.Allocator, m: scale.Metrics) void {
        if (a.side == m.side) return;
        const box = layout(m).pic;
        a.bat.fit(alloc, @intCast(@max(box.w, 1)), @intCast(@max(box.h, 1)));
        // The charging mark sits on the picture: as high as it, a little over half as wide.
        const bw: usize = if (a.bat.w > 0) a.bat.w else @intCast(@max(box.w, 1));
        const bh: usize = if (a.bat.h > 0) a.bat.h else @intCast(@max(box.h, 1));
        a.bolt.fit(alloc, @max(bw * 3 / 5, 1), @max(bh, 1));
        a.side = m.side;
    }
};

fn drawPicture(cv: Canvas, box: scale.Box, pic: *const Picture, opacity: f32) void {
    if (pic.px.len == 0) return;
    const x0 = box.x + @divFloor(box.w - @as(i32, @intCast(pic.w)), 2);
    const y0 = box.y + @divFloor(box.h - @as(i32, @intCast(pic.h)), 2);
    for (0..pic.h) |y| {
        for (0..pic.w) |x| {
            var p = pic.px[y * pic.w + x];
            if (opacity < 1) p = (p & 0x00ffffff) | (@as(u32, @intFromFloat(@as(f32, @floatFromInt(p >> 24)) * opacity)) << 24);
            draw.blendArgb(cv.s, x0 + @as(i32, @intCast(x)), y0 + @as(i32, @intCast(y)), p);
        }
    }
}

// ----------------------------------------------------------------------------
// Tile, field and trough: the same for every frame of one size, built once.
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
        const f = lay.field;
        draw.bevelThick(own.s, f.x - lay.frame, f.y - lay.frame, f.w + 2 * lay.frame, f.h + 2 * lay.frame, lay.frame, col_dark, col_light);
        draw.fillRect(own.s, f.x, f.y, f.w, f.h, col_field);
        const b = lay.bar;
        if (b.h > 0) {
            draw.bevelThick(own.s, b.x - lay.frame, b.y - lay.frame, b.w + 2 * lay.frame, b.h + 2 * lay.frame, lay.frame, col_dark, col_light);
            draw.fillRect(own.s, b.x, b.y, b.w, b.h, col_trough);
        }
        bg_side = m.side;
    }
    return bg[0..n];
}

// ----------------------------------------------------------------------------
// Render
// ----------------------------------------------------------------------------

/// Shrink the font from `px_start` until `s` fits `room` wide and a line `max_h` high.
/// Text width is about linear in the size, so one measurement gives a near guess and the
/// loop only trims it (every glyph measured is a FreeType call: few of them is the point).
fn fitFont(f: *text.Font, px_start: i32, s: []const u8, room: i32, max_h: i32) void {
    var px = px_start;
    f.setSize(px);
    const w = f.width(s);
    if (w > room and w > 0 and room > 0) {
        px = @max(6, @divFloor(px * room, w));
        f.setSize(px);
    }
    while (px > 6 and (f.width(s) > room or f.ascent() + f.descent() > max_h)) {
        px -= 1;
        f.setSize(px);
    }
}

/// Call `Assets.prepare` for this canvas first (the pictures are scaled there).
pub fn render(cv: Canvas, a: *Assets, v: View) void {
    const m = cv.m;
    const lay = layout(m);
    const k = key(v);
    const f = &a.font;
    const ink = levelColor(k.level);

    @memcpy(cv.s.px, background(cv));

    // The picture, dimmed without a battery; the charging mark on top of it.
    drawPicture(cv, lay.pic, &a.bat, if (k.present) 1.0 else 0.45);
    if (k.present and k.status == .charging) drawPicture(cv, lay.pic, &a.bolt, 1.0);

    // The percentage: big figures and a smaller %, on one baseline, centred in its box.
    {
        var nb: Str = undefined;
        put(&nb, "{d}", .{k.pct});
        const digits: []const u8 = if (k.present) str(&nb) else "—";
        const sign: []const u8 = if (k.present) "%" else "";
        const gap = m.stroke(1);
        var px = m.stroke(22);
        var small: i32 = 0;
        var w1: i32 = 0;
        var dh: i32 = 0;
        while (true) {
            f.setSize(px);
            w1 = f.width(digits);
            dh = f.digitHeight();
            small = @max(@divFloor(px * 6, 11), 6);
            f.setSize(small);
            const total = w1 + (if (sign.len > 0) f.width(sign) + gap else 0);
            if ((dh <= lay.pct.h and total <= lay.pct.w) or px <= 7) break;
            // Width is about linear in the size: jump near the answer, then trim.
            const guess = if (total > lay.pct.w) @divFloor(px * lay.pct.w, total) else px - 1;
            px = @max(@min(guess, px - 1), 7);
        }
        const base = lay.pct.y + @divFloor(lay.pct.h + dh, 2);
        f.setSize(px);
        _ = f.draw(cv.s, lay.pct.x, base, digits, ink);
        if (sign.len > 0) {
            f.setSize(small);
            _ = f.draw(cv.s, lay.pct.x + w1 + gap, base, sign, ink);
        }
    }
    // The field: one text, big, centred.
    {
        const sa = str(&k.a);
        const room = lay.field.w - 2 * m.stroke(2);
        fitFont(f, m.stroke(15), sa, room, lay.field.h + 2);
        const base = lay.field.y + @divFloor(lay.field.h + f.digitHeight(), 2);
        const w = f.width(sa);
        if (w <= room) _ = f.draw(cv.s, lay.field.x + @divFloor(lay.field.w - w, 2), base, sa, col_ink);
    }

    // The bar: the charge.
    if (lay.bar.h > 0 and k.present) {
        var fill = @divFloor(lay.bar.w * @as(i32, k.pct) + 50, 100);
        if (k.pct > 0) fill = @max(fill, 1);
        draw.fillRect(cv.s, lay.bar.x, lay.bar.y, fill, lay.bar.h, ink);
    }
}

// ----------------------------------------------------------------------------
// Tests
// ----------------------------------------------------------------------------

const Px64 = [64 * 64]u32;

const Fixture = struct {
    assets: Assets,

    fn init(m: scale.Metrics) !Fixture {
        var fx: Fixture = .{ .assets = try Assets.open() };
        try fx.assets.loadPictures(std.testing.allocator);
        fx.assets.prepare(std.testing.allocator, m);
        return fx;
    }

    fn deinit(fx: *Fixture) void {
        fx.assets.deinit(std.testing.allocator);
    }
};

fn info(pct: u8, status: battery.Status) Info {
    return .{ .present = true, .ac = status != .discharging, .status = status, .percent = pct, .power_mw = 12_300, .minutes = 83, .voltage_mv = 12_100, .health = 94 };
}

test "formatting of the field" {
    const k = key(.{ .info = info(87, .discharging) });
    try std.testing.expectEqualStrings("1:23 h", str(&k.a));
    try std.testing.expectEqualStrings("12 W", str(&k.b));
    var i = info(87, .discharging);
    i.power_mw = 7_440;
    try std.testing.expectEqualStrings("7.4 W", str(&key(.{ .info = i }).b));
    try std.testing.expectEqualStrings("12.1 V", str(&key(.{ .info = info(5, .full), .page = .voltage }).a));
    try std.testing.expectEqualStrings("h 94%", str(&key(.{ .info = info(5, .full), .page = .health }).a));
    // No number: the status; no battery: say so; a page without its number: a dash.
    var n = info(100, .full);
    n.minutes = null;
    n.power_mw = null;
    n.voltage_mv = null;
    try std.testing.expectEqualStrings("full", str(&key(.{ .info = n }).a));
    try std.testing.expectEqualStrings("—", str(&key(.{ .info = n, .page = .voltage }).a));
    try std.testing.expectEqualStrings("no battery", str(&key(.{}).a));
    try std.testing.expectEqualStrings("no battery", str(&key(.{ .page = .health }).a));
}

test "key: only what is visible makes a new frame" {
    const base = key(.{ .info = info(50, .discharging) });
    var i = info(50, .discharging);
    i.power_mw = 12_340; // still "12 W"
    i.voltage_mv = 11_900; // not on this page
    try std.testing.expect(std.meta.eql(base, key(.{ .info = i })));
    i.power_mw = 13_000;
    try std.testing.expect(!std.meta.eql(base, key(.{ .info = i })));
    try std.testing.expect(!std.meta.eql(base, key(.{ .info = info(51, .discharging) })));
    try std.testing.expect(!std.meta.eql(base, key(.{ .info = info(50, .discharging), .page = .voltage })));
}

test "level: amber and red only while not charging" {
    try std.testing.expectEqual(Level.normal, levelOf(.{ .info = info(50, .discharging) }));
    try std.testing.expectEqual(Level.warn, levelOf(.{ .info = info(20, .discharging) }));
    try std.testing.expectEqual(Level.crit, levelOf(.{ .info = info(10, .discharging) }));
    try std.testing.expectEqual(Level.charging, levelOf(.{ .info = info(5, .charging) }));
    try std.testing.expectEqual(Level.none, levelOf(.{}));
    try std.testing.expectEqual(Level.warn, levelOf(.{ .info = info(30, .discharging), .warn = 30 }));
}

test "pages cycle" {
    try std.testing.expectEqual(Page.time, Page.time.next().next().next());
}

test "render: opaque, Dock bevel, recessed field" {
    var px: Px64 = undefined;
    const cv = Canvas.init(&px, 64);
    var fx = try Fixture.init(cv.m);
    defer fx.deinit();
    render(cv, &fx.assets, .{ .info = info(87, .discharging) });
    for (px) |p| try std.testing.expectEqual(@as(u32, 0xff), p >> 24);
    try std.testing.expectEqual(col_light, cv.s.get(10, 0));
    try std.testing.expectEqual(col_dark, cv.s.get(10, 63));
}

test "render: the bar follows the charge, in the colour of its level" {
    var px: Px64 = undefined;
    const cv = Canvas.init(&px, 64);
    var fx = try Fixture.init(cv.m);
    defer fx.deinit();
    render(cv, &fx.assets, .{ .info = info(50, .discharging) });
    try std.testing.expectEqual(col_bar, cv.s.get(bar_x + 10, bar_y + 2));
    try std.testing.expectEqual(col_trough, cv.s.get(bar_x + bar_w - 4, bar_y + 2));
    render(cv, &fx.assets, .{ .info = info(50, .charging) });
    try std.testing.expectEqual(col_good, cv.s.get(bar_x + 10, bar_y + 2));
    render(cv, &fx.assets, .{ .info = info(15, .discharging) });
    try std.testing.expectEqual(col_warn, cv.s.get(bar_x + 2, bar_y + 2));
    render(cv, &fx.assets, .{ .info = info(5, .discharging) });
    try std.testing.expectEqual(col_bad, cv.s.get(bar_x + 1, bar_y + 2));
    render(cv, &fx.assets, .{ .info = info(100, .full) });
    try std.testing.expectEqual(col_bar, cv.s.get(bar_x + bar_w - 1, bar_y + 2));
}

test "render: no battery leaves the bar empty and does not crash" {
    var px: Px64 = undefined;
    const cv = Canvas.init(&px, 64);
    var fx = try Fixture.init(cv.m);
    defer fx.deinit();
    render(cv, &fx.assets, .{});
    try std.testing.expectEqual(col_trough, cv.s.get(bar_x + 1, bar_y + 2));
    render(cv, &fx.assets, .{ .info = .{ .present = true, .percent = 255, .minutes = 0xffffffff, .power_mw = 0xffffffff, .voltage_mv = 0xffffffff, .health = 255 } });
    render(cv, &fx.assets, .{ .info = .{ .present = true, .percent = 255, .health = 255 }, .page = .health });
}

test "render: charging, the page and the status each change the picture" {
    var a: Px64 = undefined;
    var b: Px64 = undefined;
    var fx = try Fixture.init(scale.Metrics.init(64));
    defer fx.deinit();
    render(Canvas.init(&a, 64), &fx.assets, .{ .info = info(60, .discharging) });
    render(Canvas.init(&b, 64), &fx.assets, .{ .info = info(60, .charging) });
    try std.testing.expect(!std.mem.eql(u32, &a, &b));
    render(Canvas.init(&b, 64), &fx.assets, .{ .info = info(60, .discharging), .page = .voltage });
    try std.testing.expect(!std.mem.eql(u32, &a, &b));
    // The same view twice is the same picture.
    render(Canvas.init(&b, 64), &fx.assets, .{ .info = info(60, .discharging) });
    try std.testing.expect(std.mem.eql(u32, &a, &b));
}

test "every tile size draws an opaque face inside its buffer" {
    var buf: Pixels = undefined;
    var fx = try Fixture.init(scale.Metrics.init(64));
    defer fx.deinit();
    var side: i32 = scale.min_side;
    while (side <= scale.max_side) : (side += 7) {
        const cv = Canvas.init(&buf, side);
        fx.assets.prepare(std.testing.allocator, cv.m);
        for ([_]View{ .{ .info = info(87, .charging) }, .{ .info = info(100, .full), .page = .health }, .{} }) |v| {
            render(cv, &fx.assets, v);
            for (cv.s.px) |p| try std.testing.expectEqual(@as(u32, 0xff), p >> 24);
        }
    }
}

test "layout: picture, field and bar stay inside the tile, in order" {
    var side: i32 = scale.min_side;
    while (side <= scale.max_side) : (side += 1) {
        const lay = layout(scale.Metrics.init(side));
        try std.testing.expect(lay.pic.y + lay.pic.h <= lay.field.y);
        try std.testing.expect(lay.pct.x >= lay.pic.x + lay.pic.w);
        try std.testing.expect(lay.pct.x + lay.pct.w <= side);
        if (lay.bar.h > 0) {
            try std.testing.expect(lay.field.y + lay.field.h + 2 * lay.frame <= lay.bar.y);
            try std.testing.expect(lay.bar.y + lay.bar.h + lay.frame <= side);
        }
    }
}
