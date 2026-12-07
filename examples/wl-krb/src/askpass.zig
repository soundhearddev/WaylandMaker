// SPDX-License-Identifier: GPL-3.0
//
// Asking for the password with somebody else's program: a command that shows
// a prompt and prints what was typed on stdout (fuzzel --dmenu --password, ...).
// This is what runs when --prompt-cmd is given, and when wl-krb's own terminal
// window cannot be opened.

const std = @import("std");
const menufile = @import("menufile.zig");

const c = @cImport({
    @cInclude("spawn.h");
    @cInclude("sys/wait.h");
    @cInclude("unistd.h");
    @cInclude("fcntl.h");
    @cInclude("stdlib.h");
});

extern "c" var environ: [*:null]?[*:0]u8;

/// What --prompt-cmd is, when it is not given and the window fails: fuzzel's
/// own password mode (--prompt-only: no list, --password: typed text shows as *).
pub const fuzzel_template = "fuzzel --dmenu --prompt-only={prompt} --password --namespace=wl-krb-password";

/// The fallback command for this system, or null if there is none.
pub fn detect() ?[:0]const u8 {
    if (inPath("fuzzel")) return fuzzel_template;
    return null;
}

fn inPath(name: []const u8) bool {
    const path = std.mem.span(c.getenv("PATH") orelse return false);
    var it = std.mem.splitScalar(u8, path, ':');
    var buf: [512]u8 = undefined;
    while (it.next()) |dir| {
        if (dir.len == 0) continue;
        const p = std.fmt.bufPrintZ(&buf, "{s}/{s}", .{ dir, name }) catch continue;
        if (c.access(p.ptr, c.X_OK) == 0) return true;
    }
    return false;
}

/// `tmpl` with every key ("{prompt}", ...) replaced by its value, in one pass
/// (a value is never searched for keys again). NUL-terminated; null if it does not fit.
pub fn expand(buf: []u8, tmpl: []const u8, keys: []const [2][]const u8) ?[:0]const u8 {
    var n: usize = 0;
    var i: usize = 0;
    outer: while (i < tmpl.len) {
        for (keys) |kv| {
            if (std.mem.startsWith(u8, tmpl[i..], kv[0])) {
                if (n + kv[1].len >= buf.len) return null;
                @memcpy(buf[n..][0..kv[1].len], kv[1]);
                n += kv[1].len;
                i += kv[0].len;
                continue :outer;
            }
        }
        if (n + 1 >= buf.len) return null;
        buf[n] = tmpl[i];
        n += 1;
        i += 1;
    }
    buf[n] = 0;
    return buf[0..n :0];
}

pub const Answer = union(enum) {
    /// What was typed (in the caller's buffer; wipe it when done).
    password: []const u8,
    /// The person closed it (Esc) or typed nothing.
    cancelled,
    /// The command could not be run (not installed, ...).
    failed,
};

/// Run the prompt command and read the password from its stdout. Blocks until
/// the person answered. `{prompt}` in `tmpl` becomes the (quoted) `prompt_text`,
/// `{principal}` the (quoted) principal.
pub fn ask(tmpl: []const u8, prompt_text: []const u8, principal: []const u8, out: []u8) Answer {
    var q1: [600]u8 = undefined;
    var q2: [300]u8 = undefined;
    var cmdbuf: [1536]u8 = undefined;
    const cmd = expand(&cmdbuf, tmpl, &.{
        .{ "{prompt}", menufile.shq(&q1, prompt_text) },
        .{ "{principal}", menufile.shq(&q2, principal) },
    }) orelse return .failed;

    var fds: [2]c_int = undefined;
    if (c.pipe(&fds) != 0) return .failed;
    _ = c.fcntl(fds[0], c.F_SETFD, c.FD_CLOEXEC);

    var fa: c.posix_spawn_file_actions_t = undefined;
    if (c.posix_spawn_file_actions_init(&fa) != 0) {
        _ = c.close(fds[0]);
        _ = c.close(fds[1]);
        return .failed;
    }
    defer _ = c.posix_spawn_file_actions_destroy(&fa);
    _ = c.posix_spawn_file_actions_adddup2(&fa, fds[1], 1);
    _ = c.posix_spawn_file_actions_addclose(&fa, fds[1]);

    var argv = [_:null]?[*:0]const u8{ "sh", "-c", cmd.ptr };
    var pid: c.pid_t = 0;
    const err = c.posix_spawn(&pid, "/bin/sh", &fa, null, @ptrCast(&argv), @ptrCast(environ));
    _ = c.close(fds[1]);
    if (err != 0) {
        _ = c.close(fds[0]);
        return .failed;
    }

    var len: usize = 0;
    while (len < out.len) {
        const n = c.read(fds[0], out[len..].ptr, out.len - len);
        if (n <= 0) break;
        len += @intCast(n);
    }
    _ = c.close(fds[0]);
    var status: c_int = 0;
    _ = c.waitpid(pid, &status, 0);

    const exited = (status & 0x7f) == 0;
    const code: u8 = if (exited) @intCast((status >> 8) & 0xff) else 255;
    if (code == 127) {
        std.crypto.secureZero(u8, out[0..len]);
        return .failed; // "command not found"
    }
    if (code != 0) {
        std.crypto.secureZero(u8, out[0..len]);
        return .cancelled;
    }
    // One line: the password without its newline.
    const nl = std.mem.indexOfScalar(u8, out[0..len], '\n') orelse len;
    if (nl == 0) return .cancelled;
    return .{ .password = out[0..nl] };
}

// ----------------------------------------------------------------------------
// Tests
// ----------------------------------------------------------------------------

test "expand: one pass, longest-first not needed, too long is null" {
    var b: [64]u8 = undefined;
    const keys: []const [2][]const u8 = &.{ .{ "{prompt}", "P{principal}" }, .{ "{principal}", "alice" } };
    // The value of {prompt} contains the text "{principal}": it must stay as it is.
    try std.testing.expectEqualStrings("x P{principal} y alice", expand(&b, "x {prompt} y {principal}", keys).?);
    try std.testing.expectEqualStrings("no keys", expand(&b, "no keys", keys).?);
    var tiny: [4]u8 = undefined;
    try std.testing.expect(expand(&tiny, "{principal}", keys) == null);
}

test "ask: the typed password comes back without the newline" {
    var out: [128]u8 = undefined;
    switch (ask("printf 'hunter2\\n'", "Password: ", "a@B", &out)) {
        .password => |pw| try std.testing.expectEqualStrings("hunter2", pw),
        else => return error.TestUnexpectedResult,
    }
}

test "ask: Esc (exit 1), nothing typed and a missing program" {
    var out: [128]u8 = undefined;
    try std.testing.expect(ask("exit 1", "", "", &out) == .cancelled);
    try std.testing.expect(ask("echo leaked; exit 1", "", "", &out) == .cancelled);
    try std.testing.expect(ask("echo", "", "", &out) == .cancelled);
    try std.testing.expect(ask("true", "", "", &out) == .cancelled);
    try std.testing.expect(ask("no-such-program-wl-krb", "", "", &out) == .failed);
}

test "ask: the prompt and the principal reach the command, quoted" {
    var out: [128]u8 = undefined;
    switch (ask("printf '%s|%s\\n' {prompt} {principal}", "it's: ", "a b@X", &out)) {
        .password => |pw| try std.testing.expectEqualStrings("it's: |a b@X", pw),
        else => return error.TestUnexpectedResult,
    }
}

test "ask: a failed attempt leaves nothing in the buffer" {
    var out: [32]u8 = undefined;
    _ = ask("echo secretpw; exit 1", "", "", &out);
    try std.testing.expect(std.mem.indexOf(u8, &out, "secretpw") == null);
}

test "the fuzzel template is a valid command line with a prompt" {
    var b: [600]u8 = undefined;
    const cmd = expand(&b, fuzzel_template, &.{.{ "{prompt}", "'Password for a@B: '" }}).?;
    try std.testing.expectEqualStrings("fuzzel --dmenu --prompt-only='Password for a@B: ' --password --namespace=wl-krb-password", cmd);
}
