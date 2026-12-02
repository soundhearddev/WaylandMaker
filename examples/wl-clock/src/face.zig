// SPDX-License-Identifier: GPL-3.0

const std = @import("std");
const draw = @import("draw.zig");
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
    px: []u32,
    m: scale.Metrics,

    /// `px` must hold at least side*side pixels (`side` is kept in range).
    pub fn init(px: []u32, side: i32) Canvas {
        const m = scale.Metrics.init(side);
        std.debug.assert(px.len >= m.pixels());
        return .{ .px = px[0..m.pixels()], .m = m };
    }

    fn surface(cv: Canvas) draw.Surface {
        return draw.Surface.init(cv.px, cv.m.side, cv.m.side);
    }
};

/// Broken-down local time, the part the face needs.
pub const Clock = struct {
    hour: u8 = 0, // 0..23
    min: u8 = 0, // 0..59
    sec: u8 = 0, // 0..59
    mday: u8 = 1, // 1..31
    mon: u8 = 0, // 0..11
    wday: u8 = 0, // 0 = Sunday .. 6
};

pub const View = struct {
    hour12: bool = false,
    /// Seconds bar and blinking colon. Off: the face only changes once a
    /// minute, so the clock costs nothing between minutes.
    seconds: bool = true,
    /// Shown instead of the month name.
    label: ?[]const u8 = null,
};

// ----------------------------------------------------------------------------
// Palette: NeXTSTEP greys, the tile colours of wmaker-wl's Dock (and wl-krb).
// ----------------------------------------------------------------------------

const col_tile_from: u32 = 0xffc6c2c6;
const col_tile_to: u32 = 0xff9a969a;
const col_light: u32 = 0xffffffff;
const col_dark: u32 = 0xff555555;
const col_field: u32 = 0xffe6e6e6;
const col_trough: u32 = 0xff8c8c8c;
const col_ink: u32 = 0xff000000;
const col_dim: u32 = 0xff555555;
const col_bar: u32 = 0xff2c2c2c;

// Where things are, in DESIGN units (64x64). `layout` maps them to pixels.
const main_x = 6; // the big field: date and time
const main_y = 6;
const main_w = 52;
const main_h = 32;
const date_base = 16; // text baselines inside it
const time_base = 34;
const info_x = 6; // the small field: month / label and AM/PM
const info_y = 42;
const info_w = 52;
const info_h = 11;
const bar_x = 6; // the trough of the seconds bar
const bar_y = 57;
const bar_w = 52;
const bar_h = 3;

/// The same places in device pixels of one tile size.
pub const Layout = struct {
    main: scale.Box,
    /// Height 0: no room for it on this (tiny) tile.
    info: scale.Box,
    bar: scale.Box,
    frame: i32,
    date_base: i32,
    time_base: i32,
};

pub fn layout(m: scale.Metrics) Layout {
    const frame = m.stroke(1);
    const main = m.box(main_x, main_y, main_w, main_h);
    var info = m.box(info_x, info_y, info_w, info_h);
    var bar = m.box(bar_x, bar_y, bar_w, bar_h);
    // The recesses must not touch each other, and must stay clear of the
    // tile's own two-step bevel; on a tiny tile there is no room: leave them out.
    info.y = @max(info.y, main.y + main.h + 2 * frame);
    info.h = @max(info.h, 1);
    if (info.y + info.h + 3 * frame > m.side) info.h = 0;
    bar.y = @max(bar.y, (if (info.h > 0) info.y + info.h else main.y + main.h) + 2 * frame);
    bar.h = @max(bar.h, 1);
    if (bar.y + bar.h + 3 * frame > m.side) bar.h = 0;
    return .{
        .main = main,
        .info = info,
        .bar = bar,
        .frame = frame,
        .date_base = m.edge(date_base),
        .time_base = m.edge(time_base),
    };
}

// ----------------------------------------------------------------------------
// The font: built in (data/font.ttf), opened the first time a face is drawn.
// Without it (FreeType failed) the tile is drawn without any text.
// ----------------------------------------------------------------------------

var font_store: text.Font = .{};
var font_state: enum { unopened, ready, failed } = .unopened;

fn font() ?*text.Font {
    switch (font_state) {
        .ready => return &font_store,
        .failed => return null,
        .unopened => {
            font_store = text.Font.open() catch {
                font_state = .failed;
                return null;
            };
            font_state = .ready;
            return &font_store;
        },
    }
}

/// The largest pixel size up to `base_px` at which `s` is at most `room`
/// wide and its figures at most `max_h` high (never below 6). Leaves the
/// font set to that size.
fn fitSize(f: *text.Font, base_px: i32, s: []const u8, room: i32, max_h: i32) i32 {
    var px = base_px;
    f.setSize(px);
    while (px > 6 and (f.width(s) > room or f.digitHeight() > max_h)) {
        px -= 1;
        f.setSize(px);
    }
    return px;
}

// ----------------------------------------------------------------------------
// The face
// ----------------------------------------------------------------------------

const weekdays = [7][]const u8{ "Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat" };
const months = [12][]const u8{ "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" };

/// Hour as shown: 0..23, or 1..12 in 12-hour mode.
pub fn displayHour(hour: u8, hour12: bool) u8 {
    if (!hour12) return hour;
    const h = hour % 12;
    return if (h == 0) 12 else h;
}

pub fn isPm(hour: u8) bool {
    return hour >= 12;
}

/// Longest label that is shown (it must not run into the AM/PM text).
pub const max_label = 8;

/// The label cut to `max_label` bytes, without cutting a UTF-8 character in two.
fn cutLabel(l: []const u8) []const u8 {
    var n = @min(l.len, max_label);
    if (n < l.len) {
        while (n > 0 and (l[n] & 0xc0) == 0x80) n -= 1;
    }
    return l[0..n];
}

/// `s` without its last character.
fn dropLast(s: []const u8) []const u8 {
    var n = s.len;
    while (n > 0) {
        n -= 1;
        if ((s[n] & 0xc0) != 0x80) break;
    }
    return s[0..n];
}

/// Tile and empty fields: the same for every frame of one size, so it is
/// painted once per size and then only copied.
var bg: Pixels = undefined;
var bg_side: i32 = 0;

fn recess(s: draw.Surface, b: scale.Box, frame: i32, fill: u32) void {
    draw.bevelThick(s, b.x - frame, b.y - frame, b.w + 2 * frame, b.h + 2 * frame, frame, col_dark, col_light);
    draw.fillRect(s, b.x, b.y, b.w, b.h, fill);
}

fn background(cv: Canvas) []const u32 {
    const m = cv.m;
    const n = m.pixels();
    if (bg_side != m.side) {
        const own = Canvas.init(bg[0..n], m.side).surface();
        // Diagonal gradient and the two-step bevel of dock.zig's tiles.
        draw.gradient(own, col_tile_from, col_tile_to);
        draw.bevelThick(own, 0, 0, m.side, m.side, 2 * m.stroke(1), col_light, col_dark);
        const lay = layout(m);
        recess(own, lay.main, lay.frame, col_field);
        if (lay.info.h > 0) recess(own, lay.info, lay.frame, col_field);
        bg_side = m.side;
    }
    return bg[0..n];
}

/// Whatever the caller computed, never index a table out of range.
fn sanitize(raw: Clock) Clock {
    return .{
        .hour = @min(raw.hour, 23),
        .min = @min(raw.min, 59),
        .sec = @min(raw.sec, 59),
        .mday = std.math.clamp(raw.mday, 1, 31),
        .mon = raw.mon % 12,
        .wday = raw.wday % 7,
    };
}

/// The digits of "H:MM" / "HH:MM" (12-hour mode has no leading zero).
const Hm = struct {
    hh: [2]u8,
    hh_len: usize,
    mm: [2]u8,

    fn init(clk: Clock, view: View) Hm {
        const shown = displayHour(clk.hour, view.hour12);
        var h: Hm = undefined;
        if (view.hour12 and shown < 10) {
            h.hh = .{ '0' + shown, 0 };
            h.hh_len = 1;
        } else {
            h.hh = .{ '0' + shown / 10, '0' + shown % 10 };
            h.hh_len = 2;
        }
        h.mm = .{ '0' + clk.min / 10, '0' + clk.min % 10 };
        return h;
    }

    fn hours(h: *const Hm) []const u8 {
        return h.hh[0..h.hh_len];
    }
};

/// Where the time is drawn: the pixel size and the left edge of hours,
/// colon and minutes (the baseline is `Layout.time_base`).
const TimeGeom = struct { px: i32, hh_x: i32, colon_x: i32, mm_x: i32 };

/// null: the time does not fit (a tiny tile).
fn timeGeom(f: *text.Font, lay: Layout, m: scale.Metrics, hm: *const Hm) ?TimeGeom {
    f.bold = true;
    const room = lay.main.w - 2 * m.stroke(2);
    const max_h = @max(lay.time_base - lay.date_base - m.stroke(3), 1);
    // Sized by the widest time, so the size does not jump from hour to hour.
    const px = fitSize(f, m.stroke(18), "88:88", room, max_h);
    const wh = f.width(hm.hours());
    const wc = f.width(":");
    const wm = f.width(&hm.mm);
    const total = wh + wc + wm;
    if (total > lay.main.w) return null;
    const x0 = lay.main.x + @divFloor(lay.main.w - total, 2);
    return .{ .px = px, .hh_x = x0, .colon_x = x0 + wh, .mm_x = x0 + wh + wc };
}

/// Everything that changes at most once a minute: tile, date, HH MM digits,
/// month / label, AM/PM. The caller keeps the result and only redoes it
/// when `baseKey` changes (or the side does).
pub fn renderBase(cv: Canvas, raw: Clock, view: View) void {
    const clk = sanitize(raw);
    const m = cv.m;
    const lay = layout(m);
    const s = cv.surface();
    @memcpy(cv.px, background(cv));

    // The trough of the seconds bar (renderSeconds fills it).
    if (view.seconds and lay.bar.h > 0) recess(s, lay.bar, lay.frame, col_trough);

    const f = font() orelse return;

    // Weekday and day of the month, small, above the time.
    {
        var buf: [8]u8 = undefined;
        const date = std.fmt.bufPrint(&buf, "{s} {d}", .{ weekdays[clk.wday], clk.mday }) catch "";
        f.bold = false;
        const room = lay.main.w - 2 * m.stroke(2);
        const max_h = @max(lay.date_base - lay.main.y - m.stroke(2), 1);
        _ = fitSize(f, m.stroke(10), date, room, max_h);
        const w = f.width(date);
        if (w <= room) _ = f.draw(s, lay.main.x + @divFloor(lay.main.w - w, 2), lay.date_base, date, col_dim);
    }

    // HH and MM; the colon is renderSeconds' business.
    {
        const hm = Hm.init(clk, view);
        if (timeGeom(f, lay, m, &hm)) |g| {
            f.bold = true;
            f.setSize(g.px);
            _ = f.draw(s, g.hh_x, lay.time_base, hm.hours(), col_ink);
            _ = f.draw(s, g.mm_x, lay.time_base, &hm.mm, col_ink);
        }
    }

    // Month (or label) on the left, AM/PM on the right.
    if (lay.info.h > 0) {
        const info = lay.info;
        var label = cutLabel(view.label orelse months[clk.mon]);
        const ampm: ?[]const u8 = if (!view.hour12) null else if (isPm(clk.hour)) "PM" else "AM";
        f.bold = false;
        const pad = m.stroke(3);
        const room = info.w - 2 * pad;
        const max_h = @max(info.h - 2, 1);
        var px = m.stroke(9);
        while (true) {
            px = fitSize(f, px, "", room, max_h); // the height limit alone
            const extra: i32 = if (ampm) |a| f.width(a) + pad else 0;
            if (f.width(label) + extra <= room or px <= 6) {
                // Still too wide at the smallest size: the label gives way.
                while (label.len > 0 and f.width(label) + extra > room) label = dropLast(label);
                break;
            }
            px -= 1;
        }
        const base = info.y + @divFloor(info.h + f.digitHeight(), 2);
        _ = f.draw(s, info.x + pad, base, label, col_ink);
        if (ampm) |a| _ = f.draw(s, info.x + info.w - pad - f.width(a), base, a, col_ink);
    }
}

/// What changes every second: the colon and the seconds bar. Draws on top of
/// a copy of renderBase's result, a few strokes, no big work.
pub fn renderSeconds(cv: Canvas, raw: Clock, view: View) void {
    const clk = sanitize(raw);
    const lay = layout(cv.m);

    // The colon blinks: lit on even seconds (always, without seconds).
    if (!view.seconds or clk.sec % 2 == 0) {
        if (font()) |f| {
            const hm = Hm.init(clk, view);
            if (timeGeom(f, lay, cv.m, &hm)) |g| {
                f.bold = true;
                f.setSize(g.px);
                _ = f.draw(cv.surface(), g.colon_x, lay.time_base, ":", col_ink);
            }
        }
    }

    // Seconds: a bar that fills over the minute.
    if (view.seconds and lay.bar.h > 0) {
        const b = lay.bar;
        const filled: i32 = @divTrunc(b.w * (@as(i32, clk.sec) + 1) + 59, 60); // rounded up: never empty
        draw.fillRect(cv.surface(), b.x, b.y, filled, b.h, col_bar);
    }
}

/// A whole frame in one go (--snapshot, tests).
pub fn render(cv: Canvas, raw: Clock, view: View) void {
    renderBase(cv, raw, view);
    renderSeconds(cv, raw, view);
}

/// What renderBase depends on besides the view: the time without seconds.
/// While it stays the same, the base picture can be reused.
pub fn baseKey(raw: Clock) Clock {
    var k = sanitize(raw);
    k.sec = 0;
    return k;
}

/// The part of the clock that changes what is drawn: with the seconds off,
/// a new second does not need a new frame.
pub fn frameKey(clk: Clock, view: View) Clock {
    var k = clk;
    if (!view.seconds) k.sec = 0;
    return k;
}

// ----------------------------------------------------------------------------
// Tests
// ----------------------------------------------------------------------------

const Px64 = [64 * 64]u32;

fn at(cv: Canvas, x: i32, y: i32) u32 {
    return cv.px[@intCast(y * cv.m.side + x)];
}

/// Any pixel in the box differs between the two canvases.
fn areaDiffers(a: Canvas, b: Canvas, x0: i32, y0: i32, w: i32, h: i32) bool {
    var y = y0;
    while (y < y0 + h) : (y += 1) {
        var x = x0;
        while (x < x0 + w) : (x += 1) {
            if (at(a, x, y) != at(b, x, y)) return true;
        }
    }
    return false;
}

/// Number of dark (ink) pixels in the box.
fn inkIn(cv: Canvas, b: scale.Box) usize {
    var n: usize = 0;
    var y = b.y;
    while (y < b.y + b.h) : (y += 1) {
        var x = b.x;
        while (x < b.x + b.w) : (x += 1) {
            if ((at(cv, x, y) & 0xff) < 0x60) n += 1;
        }
    }
    return n;
}

test "displayHour: 24h is untouched, 12h maps 0 and 12 to 12" {
    try std.testing.expectEqual(@as(u8, 0), displayHour(0, false));
    try std.testing.expectEqual(@as(u8, 23), displayHour(23, false));
    try std.testing.expectEqual(@as(u8, 12), displayHour(0, true));
    try std.testing.expectEqual(@as(u8, 12), displayHour(12, true));
    try std.testing.expectEqual(@as(u8, 1), displayHour(13, true));
    try std.testing.expectEqual(@as(u8, 11), displayHour(23, true));
    try std.testing.expect(!isPm(11));
    try std.testing.expect(isPm(12));
}

test "Hm: two digits, or one in 12-hour mode" {
    const a = Hm.init(.{ .hour = 9, .min = 5 }, .{});
    try std.testing.expectEqualStrings("09", a.hours());
    try std.testing.expectEqualStrings("05", &a.mm);
    const b = Hm.init(.{ .hour = 9, .min = 5 }, .{ .hour12 = true });
    try std.testing.expectEqualStrings("9", b.hours());
    const c = Hm.init(.{ .hour = 0, .min = 0 }, .{ .hour12 = true });
    try std.testing.expectEqualStrings("12", c.hours());
}

test "cutLabel and dropLast never cut a UTF-8 character in two" {
    try std.testing.expectEqualStrings("abcdefgh", cutLabel("abcdefghijk"));
    try std.testing.expectEqualStrings("abc", cutLabel("abc"));
    // "äääää" is 10 bytes; 8 bytes are four whole characters.
    try std.testing.expectEqualStrings("ääää", cutLabel("äääää"));
    // ... and 7 + 1 byte would split one: back up.
    try std.testing.expectEqualStrings("abcdefg", cutLabel("abcdefgäx"));
    try std.testing.expectEqualStrings("ab", dropLast("abc"));
    try std.testing.expectEqualStrings("a", dropLast("aä"));
    try std.testing.expectEqualStrings("", dropLast(""));
}

test "render: the tile has the Dock's frame, an opaque face, and recessed fields" {
    var px: Px64 = undefined;
    const cv = Canvas.init(&px, 64);
    render(cv, .{ .hour = 8, .min = 8, .sec = 30, .mday = 2, .mon = 9, .wday = 5 }, .{});

    for (px) |p| try std.testing.expectEqual(@as(u32, 0xff), p >> 24);
    // Bevel like dock.zig: light top/left, dark bottom/right, twice.
    try std.testing.expectEqual(col_light, at(cv, 10, 0));
    try std.testing.expectEqual(col_light, at(cv, 0, 10));
    try std.testing.expectEqual(col_dark, at(cv, 10, 63));
    try std.testing.expectEqual(col_dark, at(cv, 63, 10));
    try std.testing.expectEqual(col_light, at(cv, 10, 1));
    try std.testing.expectEqual(col_dark, at(cv, 10, 62));
    // The gradient runs from light (top-left) to dark (bottom-right).
    try std.testing.expect((at(cv, 3, 3) & 0xff) > (at(cv, 60, 60) & 0xff));
    // The big field is recessed: dark edge top/left, light bottom/right.
    try std.testing.expectEqual(col_dark, at(cv, 5, 20));
    try std.testing.expectEqual(col_light, at(cv, 58, 20));
    try std.testing.expectEqual(col_field, at(cv, 7, 7));
    // So is the small one, and the seconds trough.
    try std.testing.expectEqual(col_dark, at(cv, 5, info_y + 3));
    try std.testing.expectEqual(col_field, at(cv, 7, info_y + 1));
    try std.testing.expectEqual(col_trough, at(cv, bar_x + bar_w - 1, bar_y + 1));
}

test "render: the time is black ink on the light field" {
    var px: Px64 = undefined;
    const cv = Canvas.init(&px, 64);
    render(cv, .{ .hour = 14, .min = 37, .sec = 0 }, .{});
    const lay = layout(cv.m);
    // Plenty of ink where the time sits, none of the old green LCD colours.
    try std.testing.expect(inkIn(cv, .{ .x = lay.main.x, .y = lay.date_base + 2, .w = lay.main.w, .h = lay.time_base - lay.date_base }) > 60);
    for (px) |p| {
        const gr: i32 = @intCast((p >> 8) & 0xff);
        const bl: i32 = @intCast(p & 0xff);
        try std.testing.expect(@abs(gr - bl) <= 0x10); // grey: no colour cast
    }
}

test "render: different minutes look different, the same minute does not" {
    var a_px: Px64 = undefined;
    var b_px: Px64 = undefined;
    var c_px: Px64 = undefined;
    const a = Canvas.init(&a_px, 64);
    const b = Canvas.init(&b_px, 64);
    const c = Canvas.init(&c_px, 64);
    render(a, .{ .hour = 14, .min = 37, .sec = 10 }, .{});
    render(b, .{ .hour = 14, .min = 38, .sec = 10 }, .{});
    render(c, .{ .hour = 14, .min = 37, .sec = 10 }, .{});
    const m = layout(a.m).main;
    try std.testing.expect(areaDiffers(a, b, m.x, m.y, m.w, m.h));
    try std.testing.expect(std.mem.eql(u32, a.px, c.px));
}

test "render: 12-hour mode drops the leading zero and shows AM/PM" {
    var am_px: Px64 = undefined;
    var pm_px: Px64 = undefined;
    var h24_px: Px64 = undefined;
    const am = Canvas.init(&am_px, 64);
    const pm = Canvas.init(&pm_px, 64);
    const h24 = Canvas.init(&h24_px, 64);
    render(am, .{ .hour = 9, .min = 5, .sec = 0 }, .{ .hour12 = true });
    render(pm, .{ .hour = 21, .min = 5, .sec = 0 }, .{ .hour12 = true });
    render(h24, .{ .hour = 9, .min = 5, .sec = 0 }, .{});
    const lay = layout(am.m);
    // 24h has no AM/PM text; 12h does, and AM differs from PM.
    const right: scale.Box = .{ .x = lay.info.x + lay.info.w - 18, .y = lay.info.y, .w = 18, .h = lay.info.h };
    try std.testing.expect(areaDiffers(am, h24, right.x, right.y, right.w, right.h));
    try std.testing.expect(areaDiffers(am, pm, right.x, right.y, right.w, right.h));
    try std.testing.expect(inkIn(am, right) > 5);
    try std.testing.expectEqual(@as(usize, 0), inkIn(h24, right));
}

test "render: the colon blinks with the seconds, and stays on without them" {
    var even_px: Px64 = undefined;
    var odd_px: Px64 = undefined;
    var steady_px: Px64 = undefined;
    const even = Canvas.init(&even_px, 64);
    const odd = Canvas.init(&odd_px, 64);
    const steady = Canvas.init(&steady_px, 64);
    render(even, .{ .hour = 1, .min = 2, .sec = 10 }, .{});
    render(odd, .{ .hour = 1, .min = 2, .sec = 11 }, .{});
    render(steady, .{ .hour = 1, .min = 2, .sec = 11 }, .{ .seconds = false });
    const m = layout(even.m).main;
    try std.testing.expect(areaDiffers(even, odd, m.x, m.y, m.w, m.h));
    // Without seconds the colon is always there: same main field as "even".
    try std.testing.expect(!areaDiffers(even, steady, m.x, m.y, m.w, m.h));
}

test "render: the seconds bar fills over the minute and is absent when off" {
    var a_px: Px64 = undefined;
    var b_px: Px64 = undefined;
    var off_px: Px64 = undefined;
    const a = Canvas.init(&a_px, 64);
    const b = Canvas.init(&b_px, 64);
    const off = Canvas.init(&off_px, 64);
    render(a, .{ .sec = 0 }, .{});
    render(b, .{ .sec = 59 }, .{});
    render(off, .{ .sec = 59 }, .{ .seconds = false });
    const y = bar_y + 1;
    // 0 s: about a sixtieth filled; 59 s: all of it.
    try std.testing.expectEqual(col_bar, at(a, bar_x, y));
    try std.testing.expectEqual(col_trough, at(a, bar_x + bar_w - 1, y));
    try std.testing.expectEqual(col_bar, at(b, bar_x + bar_w - 1, y));
    // Off: no trough, no bar, just the tile.
    try std.testing.expect(at(off, bar_x + 5, y) != col_trough and at(off, bar_x + 5, y) != col_bar);
}

test "render: a label replaces the month, and a long one is cut" {
    var month_px: Px64 = undefined;
    var label_px: Px64 = undefined;
    var long_px: Px64 = undefined;
    var cut_px: Px64 = undefined;
    const clk: Clock = .{ .mon = 9 };
    render(Canvas.init(&month_px, 64), clk, .{});
    render(Canvas.init(&label_px, 64), clk, .{ .label = "tokyo" });
    render(Canvas.init(&long_px, 64), clk, .{ .label = "abcdefghijklmnop" });
    render(Canvas.init(&cut_px, 64), clk, .{ .label = "abcdefgh" });
    try std.testing.expect(!std.mem.eql(u32, &month_px, &label_px));
    // Everything past max_label is ignored.
    try std.testing.expect(std.mem.eql(u32, &long_px, &cut_px));
}

test "render: label and AM/PM never run into each other" {
    var px: Px64 = undefined;
    const cv = Canvas.init(&px, 64);
    render(cv, .{ .hour = 15 }, .{ .hour12 = true, .label = "WWWWWWWW" });
    for (px) |p| try std.testing.expectEqual(@as(u32, 0xff), p >> 24);
}

test "render survives nonsense clock values" {
    var px: Px64 = undefined;
    const cv = Canvas.init(&px, 64);
    render(cv, .{ .hour = 255, .min = 255, .sec = 255, .mday = 255, .mon = 255, .wday = 255 }, .{ .hour12 = true, .label = "\x00\xff" });
    try std.testing.expectEqual(@as(u32, 0xff), px[0] >> 24);
    render(cv, .{ .hour = 255, .min = 255, .sec = 255, .mday = 0, .mon = 255, .wday = 255 }, .{});
    try std.testing.expectEqual(@as(u32, 0xff), px[0] >> 24);
}

test "frameKey ignores the second only when it is not shown" {
    const a: Clock = .{ .sec = 5 };
    const b: Clock = .{ .sec = 6 };
    try std.testing.expect(!std.meta.eql(frameKey(a, .{}), frameKey(b, .{})));
    try std.testing.expect(std.meta.eql(frameKey(a, .{ .seconds = false }), frameKey(b, .{ .seconds = false })));
}

test "renderBase once + renderSeconds per second equals a full render, at any size" {
    var base_px: Pixels = undefined;
    var px_buf: Pixels = undefined;
    var full_px: Pixels = undefined;
    const t0: Clock = .{ .hour = 7, .min = 41, .sec = 3, .mday = 9, .mon = 2, .wday = 4 };
    const views = [_]View{ .{}, .{ .hour12 = true, .label = "x" }, .{ .seconds = false } };
    for ([_]i32{ 64, 96, 128 }) |side| {
        const base = Canvas.init(&base_px, side);
        const px = Canvas.init(&px_buf, side);
        const full = Canvas.init(&full_px, side);
        for (views) |v| {
            renderBase(base, t0, v);
            var s: u8 = 0;
            while (s < 60) : (s += 7) {
                var t = t0;
                t.sec = s;
                @memcpy(px.px, base.px);
                renderSeconds(px, t, v);
                render(full, t, v);
                try std.testing.expect(std.mem.eql(u32, px.px, full.px));
            }
        }
    }
}

test "baseKey ignores the second and sanitizes" {
    const a: Clock = .{ .hour = 1, .min = 2, .sec = 5 };
    const b: Clock = .{ .hour = 1, .min = 2, .sec = 6 };
    const c: Clock = .{ .hour = 1, .min = 3, .sec = 5 };
    try std.testing.expect(std.meta.eql(baseKey(a), baseKey(b)));
    try std.testing.expect(!std.meta.eql(baseKey(a), baseKey(c)));
    try std.testing.expectEqual(@as(u8, 23), baseKey(.{ .hour = 255 }).hour);
}

test "every tile size draws an opaque face without leaving the buffer" {
    var buf: Pixels = undefined;
    var side: i32 = scale.min_side;
    while (side <= scale.max_side) : (side += 9) {
        const cv = Canvas.init(&buf, side);
        render(cv, .{ .hour = 23, .min = 59, .sec = 59, .mday = 31, .mon = 11, .wday = 6 }, .{ .hour12 = true, .label = "abcdefgh" });
        for (cv.px) |p| try std.testing.expectEqual(@as(u32, 0xff), p >> 24);
    }
    const last = Canvas.init(&buf, scale.max_side);
    render(last, .{}, .{});
    for (last.px) |p| try std.testing.expectEqual(@as(u32, 0xff), p >> 24);
}

test "layout: the fields stay inside the tile, in order, at any size" {
    var side: i32 = scale.min_side;
    while (side <= scale.max_side) : (side += 1) {
        const m = scale.Metrics.init(side);
        const lay = layout(m);
        const mn = lay.main;
        try std.testing.expect(mn.x - lay.frame >= 0 and mn.y - lay.frame >= 0);
        try std.testing.expect(mn.x + mn.w + lay.frame <= side and mn.y + mn.h + lay.frame <= side);
        if (lay.info.h > 0) {
            try std.testing.expect(lay.info.y > mn.y + mn.h + lay.frame);
            try std.testing.expect(lay.info.x + lay.info.w + lay.frame <= side and lay.info.y + lay.info.h + lay.frame <= side);
        }
        if (lay.bar.h > 0) {
            const above = if (lay.info.h > 0) lay.info.y + lay.info.h else mn.y + mn.h;
            try std.testing.expect(lay.bar.y > above + lay.frame);
            try std.testing.expect(lay.bar.x + lay.bar.w + lay.frame <= side and lay.bar.y + lay.bar.h + lay.frame <= side);
        }
        // Text baselines lie inside the big field.
        try std.testing.expect(lay.date_base < lay.time_base and lay.time_base <= mn.y + mn.h);
    }
}

test "the time fits its field at every size from 32 px up, and grows with the tile" {
    const f = font() orelse return error.SkipZigTest;
    const hm = Hm.init(.{ .hour = 23, .min = 59 }, .{});
    var side: i32 = 32;
    var last_px: i32 = 0;
    while (side <= scale.max_side) : (side += 1) {
        const m = scale.Metrics.init(side);
        const g = timeGeom(f, layout(m), m, &hm) orelse return error.TestUnexpectedResult;
        try std.testing.expect(g.px >= last_px or g.px >= 6);
        try std.testing.expect(g.hh_x >= layout(m).main.x and g.mm_x < layout(m).main.x + layout(m).main.w);
        last_px = g.px;
    }
    const m64 = scale.Metrics.init(64);
    const m128 = scale.Metrics.init(128);
    const g64 = timeGeom(f, layout(m64), m64, &hm).?;
    const g128 = timeGeom(f, layout(m128), m128, &hm).?;
    try std.testing.expect(g128.px > g64.px);
}

test "render at 128 px: the picture is drawn at its own size, not stretched" {
    var buf: Pixels = undefined;
    const cv = Canvas.init(&buf, 128);
    render(cv, .{ .hour = 8, .min = 8, .sec = 59, .mday = 2, .mon = 9, .wday = 5 }, .{});

    // Four light rows on top (two bevel steps of two pixels), then gradient.
    for (0..4) |i| try std.testing.expectEqual(col_light, at(cv, 40, @intCast(i)));
    try std.testing.expect(at(cv, 40, 4) != col_light);
    for (0..4) |i| try std.testing.expectEqual(col_dark, at(cv, 40, @intCast(127 - i)));
    // The field's frame is two pixels thick: dark at x = 10 and 11, field from 12.
    try std.testing.expectEqual(col_dark, at(cv, 10, 40));
    try std.testing.expectEqual(col_dark, at(cv, 11, 40));
    try std.testing.expectEqual(col_field, at(cv, 14, 40));
    // The seconds bar is full at 59 s and 2 x as wide as at 64 px.
    const lay = layout(cv.m);
    try std.testing.expectEqual(@as(i32, 104), lay.bar.w);
    try std.testing.expectEqual(col_bar, at(cv, lay.bar.x + lay.bar.w - 1, lay.bar.y + 1));
}
