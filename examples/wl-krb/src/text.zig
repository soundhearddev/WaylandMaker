// SPDX-License-Identifier: GPL-3.0
//
// Text for the tile and the menu: FreeType, grayscale antialiasing, a
// Helvetica-like TrueType font (Liberation Sans, DejaVu Sans or FreeSans,
// whichever is installed; or --font FILE). UTF-8 in, so umlauts and the
// ellipsis come out right.

const std = @import("std");
const dr = @import("draw.zig");

const c = @cImport({
    @cInclude("ft2build.h");
    @cInclude("freetype/freetype.h");
    @cInclude("unistd.h");
});

const load_render: i32 = 1 << 2; // FT_LOAD_RENDER

pub const Font = struct {
    lib: c.FT_Library = null,
    regular: c.FT_Face = null,
    bold: c.FT_Face = null,
    size: i32 = 0,

    pub const Error = error{ FreeType, NoFont };

    /// `bold_path` null: the regular face is used for bold, too.
    pub fn open(regular_path: [:0]const u8, bold_path: ?[:0]const u8) Error!Font {
        var f: Font = .{};
        if (c.FT_Init_FreeType(&f.lib) != 0) return error.FreeType;
        errdefer _ = c.FT_Done_FreeType(f.lib);
        if (c.FT_New_Face(f.lib, regular_path.ptr, 0, &f.regular) != 0) return error.NoFont;
        errdefer _ = c.FT_Done_Face(f.regular);
        if (bold_path) |bp| {
            if (c.FT_New_Face(f.lib, bp.ptr, 0, &f.bold) != 0) f.bold = null;
        }
        return f;
    }

    pub fn close(f: *Font) void {
        if (f.bold != null) _ = c.FT_Done_Face(f.bold);
        if (f.regular != null) _ = c.FT_Done_Face(f.regular);
        if (f.lib != null) _ = c.FT_Done_FreeType(f.lib);
        f.* = .{};
    }

    /// Pixel size (em height). All later measuring and drawing uses it.
    pub fn setSize(f: *Font, px: i32) void {
        const n: i32 = @max(px, 5);
        if (n == f.size) return;
        _ = c.FT_Set_Pixel_Sizes(f.regular, 0, @intCast(n));
        if (f.bold != null) _ = c.FT_Set_Pixel_Sizes(f.bold, 0, @intCast(n));
        f.size = n;
    }

    fn face(f: *const Font, bold: bool) c.FT_Face {
        return if (bold and f.bold != null) f.bold else f.regular;
    }

    /// Distance from the baseline up to the top of a line, in px.
    pub fn ascent(f: *const Font) i32 {
        return @intCast((f.regular.*.size.*.metrics.ascender + 63) >> 6);
    }

    /// Distance from the baseline down to the bottom of a line, in px.
    pub fn descent(f: *const Font) i32 {
        return @intCast((-f.regular.*.size.*.metrics.descender + 63) >> 6);
    }

    /// Height of the figures (what a centred number should be centred by).
    pub fn digitHeight(f: *const Font, bold: bool) i32 {
        if (c.FT_Load_Char(f.face(bold), '0', load_render) != 0) return f.size;
        return @intCast(f.face(bold).*.glyph.*.bitmap_top);
    }

    pub fn width(f: *const Font, s: []const u8, bold: bool) i32 {
        const fc = f.face(bold);
        var w: i32 = 0;
        var it = codepoints(s);
        while (it.next()) |cp| {
            if (c.FT_Load_Char(fc, cp, load_render) != 0) continue;
            w += @intCast(fc.*.glyph.*.advance.x >> 6);
        }
        return w;
    }

    /// Draw `s` with its baseline at `y`, starting at `x`; returns the width.
    pub fn draw(f: *const Font, s: dr.Surface, x: i32, y: i32, text: []const u8, color: u32, bold: bool) i32 {
        const fc = f.face(bold);
        var pen = x;
        var it = codepoints(text);
        while (it.next()) |cp| {
            if (c.FT_Load_Char(fc, cp, load_render) != 0) continue;
            const g = fc.*.glyph;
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

    /// The longest start of `s` that fits `max_w` px, with "…" if cut.
    /// Returns how many bytes of `s` to draw and whether to append the ellipsis.
    pub fn fit(f: *const Font, s: []const u8, max_w: i32, bold: bool) struct { len: usize, ellipsis: bool } {
        if (f.width(s, bold) <= max_w) return .{ .len = s.len, .ellipsis = false };
        const room = max_w - f.width("…", bold);
        var w: i32 = 0;
        var len: usize = 0;
        var it = codepoints(s);
        const fc = f.face(bold);
        while (it.next()) |cp| {
            if (c.FT_Load_Char(fc, cp, load_render) != 0) continue;
            w += @intCast(fc.*.glyph.*.advance.x >> 6);
            if (w > room) break;
            len = it.pos;
        }
        return .{ .len = len, .ellipsis = true };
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

// ----------------------------------------------------------------------------
// Finding a font
// ----------------------------------------------------------------------------

const Candidate = struct { regular: [:0]const u8, bold: [:0]const u8 };

const candidates = [_]Candidate{
    .{ .regular = "/usr/share/fonts/truetype/liberation/LiberationSans-Regular.ttf", .bold = "/usr/share/fonts/truetype/liberation/LiberationSans-Bold.ttf" },
    .{ .regular = "/usr/share/fonts/liberation/LiberationSans-Regular.ttf", .bold = "/usr/share/fonts/liberation/LiberationSans-Bold.ttf" },
    .{ .regular = "/usr/share/fonts/liberation-sans/LiberationSans-Regular.ttf", .bold = "/usr/share/fonts/liberation-sans/LiberationSans-Bold.ttf" },
    .{ .regular = "/usr/share/fonts/TTF/LiberationSans-Regular.ttf", .bold = "/usr/share/fonts/TTF/LiberationSans-Bold.ttf" },
    .{ .regular = "/usr/share/fonts/truetype/freefont/FreeSans.ttf", .bold = "/usr/share/fonts/truetype/freefont/FreeSansBold.ttf" },
    .{ .regular = "/usr/share/fonts/gnu-free/FreeSans.ttf", .bold = "/usr/share/fonts/gnu-free/FreeSansBold.ttf" },
    .{ .regular = "/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf", .bold = "/usr/share/fonts/truetype/dejavu/DejaVuSans-Bold.ttf" },
    .{ .regular = "/usr/share/fonts/dejavu/DejaVuSans.ttf", .bold = "/usr/share/fonts/dejavu/DejaVuSans-Bold.ttf" },
    .{ .regular = "/usr/share/fonts/TTF/DejaVuSans.ttf", .bold = "/usr/share/fonts/TTF/DejaVuSans-Bold.ttf" },
};

fn exists(path: [:0]const u8) bool {
    return c.access(path.ptr, c.F_OK) == 0;
}

/// Open the user's font (`regular_path`), or the first installed of the
/// well-known sans fonts.
pub fn openDefault(regular_path: ?[:0]const u8) Font.Error!Font {
    if (regular_path) |p| return Font.open(p, null);
    for (candidates) |cand| {
        if (!exists(cand.regular)) continue;
        return Font.open(cand.regular, if (exists(cand.bold)) cand.bold else null) catch continue;
    }
    return error.NoFont;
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

test "a font, if one is installed: sizes, widths and drawing" {
    var f = openDefault(null) catch return error.SkipZigTest;
    defer f.close();
    f.setSize(13);
    try std.testing.expect(f.width("Ticket", false) > f.width("Tic", false));
    try std.testing.expect(f.width("Ticket", true) >= f.width("Ticket", false));
    try std.testing.expect(f.ascent() > 5 and f.descent() > 0);

    var buf: [60 * 20]u32 = @splat(0xff000000);
    const s = dr.Surface.init(&buf, 60, 20);
    _ = f.draw(s, 2, 14, "Hi", 0xffffffff, false);
    var lit: usize = 0;
    for (buf) |p| {
        if (p != 0xff000000) lit += 1;
    }
    try std.testing.expect(lit > 10);

    const cut = f.fit("a very long principal name", 40, false);
    try std.testing.expect(cut.ellipsis and cut.len < 26);
}
