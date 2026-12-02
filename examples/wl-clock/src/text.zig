// SPDX-License-Identifier: GPL-3.0

const std = @import("std");
const dr = @import("draw.zig");

const c = @cImport({
    @cInclude("ft2build.h");
    @cInclude("freetype/freetype.h");
});

const bold_data = @embedFile("font_ttf");
const regular_data = @embedFile("font_regular_ttf");

const load_render: i32 = 1 << 2; // FT_LOAD_RENDER

pub const Font = struct {
    lib: c.FT_Library = null,
    bold_face: c.FT_Face = null,
    regular_face: c.FT_Face = null,
    /// Which of the two the next measuring / drawing uses.
    bold: bool = true,
    size: i32 = 0,

    pub const Error = error{FreeType};

    pub fn open() Error!Font {
        var f: Font = .{};
        if (c.FT_Init_FreeType(&f.lib) != 0) return error.FreeType;
        errdefer _ = c.FT_Done_FreeType(f.lib);
        if (c.FT_New_Memory_Face(f.lib, bold_data.ptr, @intCast(bold_data.len), 0, &f.bold_face) != 0) return error.FreeType;
        errdefer _ = c.FT_Done_Face(f.bold_face);
        if (c.FT_New_Memory_Face(f.lib, regular_data.ptr, @intCast(regular_data.len), 0, &f.regular_face) != 0) return error.FreeType;
        return f;
    }

    pub fn close(f: *Font) void {
        if (f.regular_face != null) _ = c.FT_Done_Face(f.regular_face);
        if (f.bold_face != null) _ = c.FT_Done_Face(f.bold_face);
        if (f.lib != null) _ = c.FT_Done_FreeType(f.lib);
        f.* = .{};
    }

    /// Pixel size (em height). All later measuring and drawing uses it.
    pub fn setSize(f: *Font, px: i32) void {
        const n: i32 = @max(px, 5);
        if (n == f.size) return;
        _ = c.FT_Set_Pixel_Sizes(f.bold_face, 0, @intCast(n));
        _ = c.FT_Set_Pixel_Sizes(f.regular_face, 0, @intCast(n));
        f.size = n;
    }

    fn cur(f: *const Font) c.FT_Face {
        return if (f.bold) f.bold_face else f.regular_face;
    }

    /// Distance from the baseline up to the top of a line, in px.
    pub fn ascent(f: *const Font) i32 {
        return @intCast((f.cur().*.size.*.metrics.ascender + 63) >> 6);
    }

    /// Distance from the baseline down to the bottom of a line, in px.
    pub fn descent(f: *const Font) i32 {
        return @intCast((-f.cur().*.size.*.metrics.descender + 63) >> 6);
    }

    /// Height of the figures (what a centred number is centred by).
    pub fn digitHeight(f: *const Font) i32 {
        if (c.FT_Load_Char(f.cur(), '0', load_render) != 0) return f.size;
        return @intCast(f.cur().*.glyph.*.bitmap_top);
    }

    pub fn width(f: *const Font, s: []const u8) i32 {
        var w: i32 = 0;
        var it = codepoints(s);
        while (it.next()) |cp| {
            if (c.FT_Load_Char(f.cur(), cp, load_render) != 0) continue;
            w += @intCast(f.cur().*.glyph.*.advance.x >> 6);
        }
        return w;
    }

    /// Draw `s` with its baseline at `y`, starting at `x`; returns the width.
    pub fn draw(f: *const Font, s: dr.Surface, x: i32, y: i32, text: []const u8, color: u32) i32 {
        var pen = x;
        var it = codepoints(text);
        while (it.next()) |cp| {
            if (c.FT_Load_Char(f.cur(), cp, load_render) != 0) continue;
            const g = f.cur().*.glyph;
            const bm = g.*.bitmap;
            const rows: i32 = @intCast(bm.rows);
            const cols: i32 = @intCast(bm.width);
            const gx = pen + @as(i32, @intCast(g.*.bitmap_left));
            const gy = y - @as(i32, @intCast(g.*.bitmap_top));
            var ry: i32 = 0;
            while (ry < rows) : (ry += 1) {
                var rx: i32 = 0;
                while (rx < cols) : (rx += 1) {
                    const a = bm.buffer[@intCast(ry * bm.pitch + rx)];
                    if (a != 0) dr.blend(s, gx + rx, gy + ry, color, @as(f32, @floatFromInt(a)) / 255.0);
                }
            }
            pen += @intCast(g.*.advance.x >> 6);
        }
        return pen - x;
    }
};

const Codepoints = struct {
    s: []const u8,
    pos: usize = 0,

    fn next(it: *Codepoints) ?u21 {
        if (it.pos >= it.s.len) return null;
        const n = std.unicode.utf8ByteSequenceLength(it.s[it.pos]) catch {
            it.pos += 1;
            return 0xfffd;
        };
        if (it.pos + n > it.s.len) {
            it.pos = it.s.len;
            return 0xfffd;
        }
        const cp = std.unicode.utf8Decode(it.s[it.pos..][0..n]) catch {
            it.pos += 1;
            return 0xfffd;
        };
        it.pos += n;
        return cp;
    }
};

fn codepoints(s: []const u8) Codepoints {
    return .{ .s = s };
}

test "codepoints decodes UTF-8 and survives garbage" {
    var it = codepoints("aä…");
    try std.testing.expectEqual(@as(?u21, 'a'), it.next());
    try std.testing.expectEqual(@as(?u21, 0xe4), it.next());
    try std.testing.expectEqual(@as(?u21, 0x2026), it.next());
    try std.testing.expectEqual(@as(?u21, null), it.next());
    var bad = codepoints("\xff\xe2\x80");
    try std.testing.expectEqual(@as(?u21, 0xfffd), bad.next());
    try std.testing.expectEqual(@as(?u21, 0xfffd), bad.next());
    try std.testing.expectEqual(@as(?u21, null), bad.next());
}

test "the built-in font has every character the clock can show" {
    var f = try Font.open();
    defer f.close();
    f.setSize(13);
    // Every string the face can show (labels are the person's own, anything else is drawn as the font's fallback).
    for ([_][]const u8{ "0123456789:", "AMPM", "SunMonTueWedThuFriSat", "JanFebMarAprMayJunJulAugSepOctNovDec" }) |s| {
        var it = codepoints(s);
        while (it.next()) |cp| try std.testing.expect(c.FT_Get_Char_Index(f.bold_face, cp) != 0 and c.FT_Get_Char_Index(f.regular_face, cp) != 0);
    }
    try std.testing.expect(f.width("Wed") > f.width("We"));
    try std.testing.expect(f.ascent() > 5 and f.descent() > 0 and f.digitHeight() > 5);

    var buf: [60 * 20]u32 = @splat(0xff000000);
    const s = dr.Surface.init(&buf, 60, 20);
    _ = f.draw(s, 2, 14, "Hi", 0xffffffff);
    var lit: usize = 0;
    for (buf) |p| {
        if (p != 0xff000000) lit += 1;
    }
    try std.testing.expect(lit > 10);
}
