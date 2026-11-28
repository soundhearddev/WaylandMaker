// SPDX-License-Identifier: GPL-3.0
//
// What wl-krb does, where you can see it: every line goes to stderr and to
//   $XDG_STATE_HOME/wl-krb/wl-krb.log   (else ~/.local/state/wl-krb/wl-krb.log)
// "daemon" lines come from the DockApp itself, "action" lines from the menu
// entries (they run `wl-krb --action ...`, started by the compositor, whose
// stderr nobody sees). -v adds the DEBUG lines. The file is cut to a fresh
// one (the old one kept as .1) when it gets bigger than 256 KB.

const std = @import("std");

const c = @cImport({
    @cInclude("stdio.h");
    @cInclude("stdlib.h");
    @cInclude("time.h");
    @cInclude("unistd.h");
    @cInclude("sys/stat.h");
    @cInclude("errno.h");
});

const max_size = 256 * 1024;

var file: ?*c.FILE = null;
var verbose: bool = false;
var tag: []const u8 = "daemon";
var path_buf: [600]u8 = undefined;
var path_len: usize = 0;

/// mkdir -p.
pub fn makePath(path: []const u8) bool {
    var buf: [512]u8 = undefined;
    if (path.len == 0 or path.len >= buf.len) return false;
    @memcpy(buf[0..path.len], path);
    buf[path.len] = 0;
    var i: usize = 1;
    while (i <= path.len) : (i += 1) {
        if (i == path.len or buf[i] == '/') {
            const saved = buf[i];
            buf[i] = 0;
            if (c.mkdir(&buf, 0o755) != 0 and c.__errno_location().* != 17) return false; // 17 = EEXIST
            buf[i] = saved;
        }
    }
    return true;
}

fn logDir(buf: []u8) ?[]const u8 {
    if (c.getenv("XDG_STATE_HOME")) |x| {
        const s = std.mem.span(x);
        if (s.len > 0) return std.fmt.bufPrint(buf, "{s}/wl-krb", .{s}) catch null;
    }
    if (c.getenv("HOME")) |h| return std.fmt.bufPrint(buf, "{s}/.local/state/wl-krb", .{std.mem.span(h)}) catch null;
    return null;
}

/// Open the log file; `who` is "daemon" or "action".
pub fn init(is_verbose: bool, who: []const u8) void {
    verbose = is_verbose;
    tag = who;
    var dir_buf: [512]u8 = undefined;
    const dir = logDir(&dir_buf) orelse return;
    if (!makePath(dir)) return;
    const p = std.fmt.bufPrintZ(&path_buf, "{s}/wl-krb.log", .{dir}) catch return;
    path_len = p.len;

    // Too big: keep one old generation.
    if (c.fopen(p.ptr, "rb")) |f| {
        _ = c.fseek(f, 0, c.SEEK_END);
        const size = c.ftell(f);
        _ = c.fclose(f);
        if (size > max_size) {
            var old: [620]u8 = undefined;
            if (std.fmt.bufPrintZ(&old, "{s}.1", .{p})) |o| _ = c.rename(p.ptr, o.ptr) else |_| {}
        }
    }
    file = c.fopen(p.ptr, "ab");
}

/// Where the log goes ("" if no file could be opened).
pub fn filePath() []const u8 {
    return if (file != null) path_buf[0..path_len] else "";
}

fn write(level: []const u8, comptime fmt: []const u8, args: anytype) void {
    var msg: [1024]u8 = undefined;
    const body = std.fmt.bufPrint(&msg, fmt, args) catch msg[0..msg.len];
    var tm: c.struct_tm = undefined;
    var now: c.time_t = c.time(null);
    _ = c.localtime_r(&now, &tm);
    var line: [1100]u8 = undefined;
    const out = std.fmt.bufPrint(&line, "{d:0>2}:{d:0>2}:{d:0>2} {s:<6} {s:<5} {s}\n", .{
        @as(u32, @intCast(tm.tm_hour)), @as(u32, @intCast(tm.tm_min)), @as(u32, @intCast(tm.tm_sec)),
        tag, level, body,
    }) catch line[0..line.len];
    std.debug.print("{s}", .{out});
    if (file) |f| {
        _ = c.fwrite(out.ptr, 1, out.len, f);
        _ = c.fflush(f);
    }
}

pub fn info(comptime fmt: []const u8, args: anytype) void {
    write("INFO", fmt, args);
}

pub fn warn(comptime fmt: []const u8, args: anytype) void {
    write("WARN", fmt, args);
}

pub fn err(comptime fmt: []const u8, args: anytype) void {
    write("ERROR", fmt, args);
}

pub fn debug(comptime fmt: []const u8, args: anytype) void {
    if (verbose) write("DEBUG", fmt, args);
}

test "log writes a line to the file" {
    const dir = "/tmp/wlkrb-logtest";
    _ = c.setenv("XDG_STATE_HOME", dir, 1);
    init(false, "test");
    defer {
        if (file) |f| _ = c.fclose(f);
        file = null;
    }
    try std.testing.expect(filePath().len > 0);
    info("hello {d}", .{42});
    debug("hidden {d}", .{1});
    const f = c.fopen("/tmp/wlkrb-logtest/wl-krb/wl-krb.log", "rb").?;
    defer _ = c.fclose(f);
    var buf: [4096]u8 = undefined;
    const n = c.fread(&buf, 1, buf.len, f);
    try std.testing.expect(std.mem.indexOf(u8, buf[0..n], "INFO  hello 42") != null);
    try std.testing.expect(std.mem.indexOf(u8, buf[0..n], "hidden") == null);
}
