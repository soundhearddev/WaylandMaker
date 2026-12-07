// SPDX-License-Identifier: GPL-3.0
//
// A very small terminal: a fixed grid of characters and the part of the VT100
// language that programs like kinit actually use (text, CR/LF, backspace, tab,
// cursor moves, erase, "dim"). Everything else is swallowed, never drawn as
// garbage. Pure: no Wayland, no fonts, no pty. See prompt.zig for the window.

const std = @import("std");

pub const cols = 66;
pub const rows = 6;

pub const Cell = struct {
    cp: u21 = ' ',
    /// Drawn in the dim colour (our own hints, the command line).
    dim: bool = false,
};

const State = enum { ground, esc, csi, osc, osc_esc };

pub const Screen = struct {
    cells: [rows][cols]Cell = @splat(@splat(.{})),
    /// The cursor. `cx` is 0..cols-1.
    cx: usize = 0,
    cy: usize = 0,
    /// The last column was written: the next character goes to the next line.
    wrap_pending: bool = false,
    dim: bool = false,

    state: State = .ground,
    params: [8]u16 = @splat(0),
    nparams: usize = 0,
    /// Unfinished UTF-8 sequence.
    utf: [4]u8 = undefined,
    utf_len: usize = 0,
    utf_need: usize = 0,

    pub fn row(s: *const Screen, y: usize) *const [cols]Cell {
        return &s.cells[y];
    }

    /// Everything the program printed, byte by byte.
    pub fn feed(s: *Screen, bytes: []const u8) void {
        for (bytes) |b| s.put(b);
    }

    /// Our own line in the dim colour (a hint; not from the program).
    pub fn hint(s: *Screen, line: []const u8) void {
        const was = s.dim;
        s.dim = true;
        s.feed(line);
        s.dim = was;
    }

    pub fn put(s: *Screen, b: u8) void {
        switch (s.state) {
            .ground => s.ground(b),
            .esc => switch (b) {
                '[' => {
                    s.state = .csi;
                    s.params = @splat(0);
                    s.nparams = 1;
                },
                ']' => s.state = .osc,
                0x1b => {}, // ESC ESC: stay
                else => s.state = .ground, // a two-byte sequence we do not know
            },
            .csi => s.csi(b),
            .osc => switch (b) {
                0x07 => s.state = .ground,
                0x1b => s.state = .osc_esc,
                else => {},
            },
            .osc_esc => s.state = .ground, // ESC \ (or anything): the string ends
        }
    }

    fn ground(s: *Screen, b: u8) void {
        // The rest of a UTF-8 character?
        if (s.utf_need > 0) {
            if ((b & 0xc0) == 0x80) {
                s.utf[s.utf_len] = b;
                s.utf_len += 1;
                if (s.utf_len == s.utf_need) {
                    const cp = std.unicode.utf8Decode(s.utf[0..s.utf_len]) catch 0xfffd;
                    s.utf_need = 0;
                    s.utf_len = 0;
                    s.putChar(cp);
                }
                return;
            }
            // Broken sequence: show a replacement character, then treat `b` normally.
            s.utf_need = 0;
            s.utf_len = 0;
            s.putChar(0xfffd);
        }
        switch (b) {
            0x1b => s.state = .esc,
            '\n', 0x0b, 0x0c => s.lineFeed(),
            '\r' => {
                s.cx = 0;
                s.wrap_pending = false;
            },
            0x08 => {
                if (s.cx > 0) s.cx -= 1;
                s.wrap_pending = false;
            },
            '\t' => {
                s.cx = @min((s.cx / 8 + 1) * 8, cols - 1);
                s.wrap_pending = false;
            },
            0x00...0x07, 0x0e...0x1a, 0x1c...0x1f, 0x7f => {}, // bell, shift in/out, ...: nothing to show
            0x20...0x7e => s.putChar(b),
            else => {
                const n = std.unicode.utf8ByteSequenceLength(b) catch 0;
                if (n < 2) {
                    s.putChar(0xfffd);
                } else {
                    s.utf[0] = b;
                    s.utf_len = 1;
                    s.utf_need = n;
                }
            },
        }
    }

    fn putChar(s: *Screen, cp: u21) void {
        if (s.wrap_pending) {
            s.cx = 0;
            s.lineFeed();
            s.wrap_pending = false;
        }
        s.cells[s.cy][s.cx] = .{ .cp = cp, .dim = s.dim };
        if (s.cx + 1 == cols) {
            s.wrap_pending = true;
        } else {
            s.cx += 1;
        }
    }

    fn lineFeed(s: *Screen) void {
        s.wrap_pending = false;
        if (s.cy + 1 < rows) {
            s.cy += 1;
            return;
        }
        for (1..rows) |y| s.cells[y - 1] = s.cells[y];
        s.cells[rows - 1] = @splat(.{});
    }

    fn csi(s: *Screen, b: u8) void {
        switch (b) {
            '0'...'9' => {
                const p = &s.params[s.nparams - 1];
                p.* = @min(@as(u32, p.*) * 10 + (b - '0'), 9999);
            },
            ';' => {
                if (s.nparams < s.params.len) s.nparams += 1;
            },
            0x20...0x2f, 0x3a, 0x3c...0x3f => {}, // intermediates and '?', '>' ...: ignore
            0x40...0x7e => {
                s.state = .ground;
                s.csiDone(b);
            },
            0x1b => s.state = .esc,
            else => s.state = .ground, // garbage: give up on the sequence
        }
    }

    /// Parameter `i` of the sequence, `def` if it was left out or 0.
    fn arg(s: *const Screen, i: usize, def: usize) usize {
        if (i >= s.nparams or s.params[i] == 0) return def;
        return s.params[i];
    }

    fn csiDone(s: *Screen, final: u8) void {
        s.wrap_pending = false;
        switch (final) {
            'A' => s.cy -|= s.arg(0, 1),
            'B' => s.cy = @min(s.cy + s.arg(0, 1), rows - 1),
            'C' => s.cx = @min(s.cx + s.arg(0, 1), cols - 1),
            'D' => s.cx -|= s.arg(0, 1),
            'G' => s.cx = @min(s.arg(0, 1) - 1, cols - 1),
            'H', 'f' => {
                s.cy = @min(s.arg(0, 1) - 1, rows - 1);
                s.cx = @min(s.arg(1, 1) - 1, cols - 1);
            },
            'J' => switch (if (s.nparams > 0) s.params[0] else 0) {
                0 => {
                    s.eraseLine(s.cy, s.cx, cols);
                    for (s.cy + 1..rows) |y| s.eraseLine(y, 0, cols);
                },
                1 => {
                    for (0..s.cy) |y| s.eraseLine(y, 0, cols);
                    s.eraseLine(s.cy, 0, s.cx + 1);
                },
                else => for (0..rows) |y| s.eraseLine(y, 0, cols),
            },
            'K' => switch (if (s.nparams > 0) s.params[0] else 0) {
                0 => s.eraseLine(s.cy, s.cx, cols),
                1 => s.eraseLine(s.cy, 0, s.cx + 1),
                else => s.eraseLine(s.cy, 0, cols),
            },
            'm' => for (0..s.nparams) |i| switch (s.params[i]) {
                0, 22 => s.dim = false,
                2 => s.dim = true,
                else => {}, // colours, bold, ...: one colour is all we have
            },
            else => {},
        }
    }

    fn eraseLine(s: *Screen, y: usize, from: usize, to: usize) void {
        for (from..@min(to, cols)) |x| s.cells[y][x] = .{};
    }

    /// The text of row `y` without trailing blanks (UTF-8, into `buf`).
    pub fn rowText(s: *const Screen, y: usize, buf: []u8) []const u8 {
        var last: usize = 0;
        for (s.cells[y], 0..) |cell, x| {
            if (cell.cp != ' ') last = x + 1;
        }
        var n: usize = 0;
        for (s.cells[y][0..last]) |cell| {
            const l = std.unicode.utf8Encode(cell.cp, buf[n..]) catch break;
            n += l;
        }
        return buf[0..n];
    }
};

fn expectRow(s: *const Screen, y: usize, want: []const u8) !void {
    var b: [cols * 4]u8 = undefined;
    try std.testing.expectEqualStrings(want, s.rowText(y, &b));
}

test "plain text, CR LF and the cursor" {
    var s: Screen = .{};
    s.feed("Password for alice@EXAMPLE.ORG: ");
    try expectRow(&s, 0, "Password for alice@EXAMPLE.ORG:");
    try std.testing.expectEqual(@as(usize, 32), s.cx);
    s.feed("\r\nkinit: Preauthentication failed\r\n");
    try expectRow(&s, 1, "kinit: Preauthentication failed");
    try std.testing.expectEqual(@as(usize, 0), s.cx);
    try std.testing.expectEqual(@as(usize, 2), s.cy);
}

test "a long line wraps, and the screen scrolls" {
    var s: Screen = .{};
    s.feed("x" ** (cols + 5));
    try std.testing.expectEqual(@as(usize, 1), s.cy);
    try expectRow(&s, 1, "xxxxx");
    // More lines than rows: the oldest ones drop out.
    var s2: Screen = .{};
    for (0..rows + 2) |i| {
        var b: [16]u8 = undefined;
        s2.feed(std.fmt.bufPrint(&b, "line {d}\r\n", .{i}) catch unreachable);
    }
    try expectRow(&s2, 0, "line 3");
    try expectRow(&s2, rows - 2, "line 7");
    try expectRow(&s2, rows - 1, "");
}

test "exactly full line does not scroll early" {
    var s: Screen = .{};
    s.feed("y" ** cols);
    try std.testing.expectEqual(@as(usize, 0), s.cy);
    s.feed("\r\n");
    try std.testing.expectEqual(@as(usize, 1), s.cy);
}

test "backspace, erase to end of line, rewrite" {
    var s: Screen = .{};
    s.feed("abc\x08\x08\x1b[Kxy");
    try expectRow(&s, 0, "axy");
    s.feed("\r\x1b[2Kdone");
    try expectRow(&s, 0, "done");
    s.feed("\x08 \x08"); // the classic "erase one character"
    try expectRow(&s, 0, "don");
}

test "clear screen and cursor position" {
    var s: Screen = .{};
    s.feed("one\r\ntwo\r\nthree");
    s.feed("\x1b[2J\x1b[H");
    try expectRow(&s, 0, "");
    try expectRow(&s, 2, "");
    try std.testing.expectEqual(@as(usize, 0), s.cx);
    try std.testing.expectEqual(@as(usize, 0), s.cy);
    s.feed("\x1b[3;5Hx");
    try std.testing.expectEqual(@as(u21, 'x'), s.cells[2][4].cp);
    // Out of range positions are clamped, not a crash.
    s.feed("\x1b[999;999Hz");
    try std.testing.expectEqual(@as(u21, 'z'), s.cells[rows - 1][cols - 1].cp);
}

test "dim attribute: SGR 2 on, 0 off; colours are ignored" {
    var s: Screen = .{};
    s.feed("\x1b[2mdim\x1b[0m \x1b[1;31mred\x1b[0m");
    try std.testing.expect(s.cells[0][0].dim);
    try std.testing.expect(!s.cells[0][4].dim);
    try expectRow(&s, 0, "dim red");
    s.hint("hint");
    try std.testing.expect(s.cells[0][7].dim);
    try std.testing.expect(!s.dim);
}

test "UTF-8, also split over two feeds, and broken UTF-8" {
    var s: Screen = .{};
    s.feed("d\xc3");
    s.feed("\xa4\xe2\x82\xac!");
    try expectRow(&s, 0, "dä€!");
    var s2: Screen = .{};
    s2.feed("a\xe2\x82x");
    try expectRow(&s2, 0, "a\u{fffd}x");
    var s3: Screen = .{};
    s3.feed("\xff\xfe");
    try expectRow(&s3, 0, "\u{fffd}\u{fffd}");
}

test "OSC titles, unknown escapes and bell are swallowed" {
    var s: Screen = .{};
    s.feed("a\x1b]0;some title\x07b\x1b]2;x\x1b\\c\x1bcd\x07e");
    try expectRow(&s, 0, "abcde");
    s.feed("\x1b[?25l\x1b[?2004hf");
    try expectRow(&s, 0, "abcdef");
}

test "tab goes to the next stop" {
    var s: Screen = .{};
    s.feed("a\tb");
    try std.testing.expectEqual(@as(u21, 'b'), s.cells[0][8].cp);
}

test "garbage never leaves the grid or crashes" {
    var s: Screen = .{};
    var prng = std.Random.DefaultPrng.init(0xc0ffee);
    const r = prng.random();
    var buf: [4096]u8 = undefined;
    for (0..50) |_| {
        r.bytes(&buf);
        s.feed(&buf);
        try std.testing.expect(s.cx < cols and s.cy < rows);
    }
    // And a sequence with far too many parameters.
    s.feed("\x1b[1;2;3;4;5;6;7;8;9;10;11;12;99999999999999m");
    try std.testing.expect(s.cx < cols and s.cy < rows);
}
