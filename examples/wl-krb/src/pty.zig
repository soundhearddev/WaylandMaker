// SPDX-License-Identifier: GPL-3.0
//
// A command on a pseudo-terminal, by hand (posix_openpt, fork, setsid, TIOCSCTTY):
// no forkpty, so no -lutil on old glibc. kinit then behaves exactly as in a
// real terminal: it prompts, turns the echo off for the password, and so on.

const std = @import("std");

const c = @cImport({
    @cDefine("_GNU_SOURCE", "1");
    @cInclude("stdlib.h");
    @cInclude("fcntl.h");
    @cInclude("unistd.h");
    @cInclude("signal.h");
    @cInclude("termios.h");
    @cInclude("sys/ioctl.h");
    @cInclude("sys/wait.h");
    @cInclude("time.h");
});

pub const Error = error{ OpenFailed, ForkFailed };

pub const Read = union(enum) {
    /// Bytes were read.
    data: usize,
    /// Nothing right now.
    again,
    /// The command closed the terminal (it ended).
    closed,
};

pub const Exit = struct {
    /// Exit status; 255 if a signal ended it.
    code: u8,
};

pub const Pty = struct {
    master: c_int = -1,
    pid: c.pid_t = 0,

    pub fn running(p: *const Pty) bool {
        return p.pid != 0;
    }

    /// Start `/bin/sh -c cmd` on a new terminal of cols x rows characters.
    pub fn spawn(p: *Pty, cmd: [:0]const u8, cols: u16, rows: u16) Error!void {
        if (p.running()) return error.ForkFailed;
        const m = c.posix_openpt(c.O_RDWR | c.O_NOCTTY | c.O_CLOEXEC);
        if (m < 0) return error.OpenFailed;
        var ok = false;
        defer if (!ok) {
            _ = c.close(m);
        };
        if (c.grantpt(m) != 0 or c.unlockpt(m) != 0) return error.OpenFailed;
        var name: [128]u8 = undefined;
        if (c.ptsname_r(m, &name, name.len) != 0) return error.OpenFailed;
        // Open the slave side here, so that failing is an error for the caller, not a dead child.
        const s = c.open(&name, c.O_RDWR | c.O_NOCTTY);
        if (s < 0) return error.OpenFailed;
        defer _ = c.close(s);

        var ws: c.struct_winsize = .{ .ws_row = rows, .ws_col = cols, .ws_xpixel = 0, .ws_ypixel = 0 };
        _ = c.ioctl(s, c.TIOCSWINSZ, &ws);
        var t: c.struct_termios = undefined;
        if (c.tcgetattr(s, &t) == 0) {
            t.c_iflag |= c.IUTF8;
            _ = c.tcsetattr(s, c.TCSANOW, &t);
        }

        const pid = c.fork();
        if (pid < 0) return error.ForkFailed;
        if (pid == 0) {
            // The child: its own session, the terminal as controlling terminal and stdio.
            _ = c.setsid();
            _ = c.ioctl(s, c.TIOCSCTTY, @as(c_int, 0));
            _ = c.dup2(s, 0);
            _ = c.dup2(s, 1);
            _ = c.dup2(s, 2);
            if (s > 2) _ = c.close(s);
            _ = c.close(m);
            // The DockApp ignores SIGPIPE; a command must not inherit that.
            _ = c.signal(c.SIGPIPE, c.SIG_DFL);
            _ = c.setenv("TERM", "dumb", 1);
            var argv = [_:null]?[*:0]const u8{ "sh", "-c", cmd.ptr };
            _ = c.execv("/bin/sh", @ptrCast(&argv));
            c._exit(127);
        }
        const fl = c.fcntl(m, c.F_GETFL);
        _ = c.fcntl(m, c.F_SETFL, fl | c.O_NONBLOCK);
        p.master = m;
        p.pid = pid;
        ok = true;
    }

    pub fn fd(p: *const Pty) c_int {
        return p.master;
    }

    /// Non-blocking read of what the command printed.
    pub fn read(p: *Pty, buf: []u8) Read {
        if (p.master < 0) return .closed;
        const n = c.read(p.master, buf.ptr, buf.len);
        if (n > 0) return .{ .data = @intCast(n) };
        if (n == 0) return .closed;
        return switch (std.posix.errno(n)) {
            .AGAIN, .INTR => .again,
            else => .closed, // EIO: the last holder of the slave side is gone
        };
    }

    /// Type to the command (a short write is fine for keystrokes).
    pub fn write(p: *Pty, bytes: []const u8) void {
        if (p.master < 0) return;
        _ = c.write(p.master, bytes.ptr, bytes.len);
    }

    /// True while the terminal does not echo what is typed: a password prompt.
    pub fn echoOff(p: *const Pty) bool {
        if (p.master < 0) return false;
        var t: c.struct_termios = undefined;
        if (c.tcgetattr(p.master, &t) != 0) return false;
        return (t.c_lflag & c.ECHO) == 0;
    }

    /// Non-blocking: how the command ended, once it did.
    pub fn reap(p: *Pty) ?Exit {
        if (!p.running()) return null;
        var status: c_int = 0;
        const r = c.waitpid(p.pid, &status, c.WNOHANG);
        if (r == 0) return null;
        const exited = (status & 0x7f) == 0;
        const code: u8 = if (exited) @intCast((status >> 8) & 0xff) else 255;
        p.pid = 0;
        return .{ .code = if (r < 0) 255 else code };
    }

    /// Release the terminal (after `reap`, once the rest of the output was read).
    pub fn closeMaster(p: *Pty) void {
        if (p.master >= 0) _ = c.close(p.master);
        p.master = -1;
    }

    /// End the command if it still runs (SIGHUP like a closed terminal, then SIGTERM,
    /// SIGKILL if it insists) and release the terminal.
    pub fn stop(p: *Pty) void {
        p.closeMaster();
        if (!p.running()) return;
        _ = c.kill(-p.pid, c.SIGHUP);
        _ = c.kill(-p.pid, c.SIGTERM);
        var i: usize = 0;
        while (i < 50) : (i += 1) { // up to 0.5 s
            var status: c_int = 0;
            if (c.waitpid(p.pid, &status, c.WNOHANG) != 0) {
                p.pid = 0;
                return;
            }
            const ts: c.struct_timespec = .{ .tv_sec = 0, .tv_nsec = 10_000_000 };
            _ = c.nanosleep(&ts, null);
        }
        _ = c.kill(-p.pid, c.SIGKILL);
        var status: c_int = 0;
        _ = c.waitpid(p.pid, &status, 0);
        p.pid = 0;
    }
};

// ----------------------------------------------------------------------------
// Tests (they need /dev/ptmx; skipped where there is none)
// ----------------------------------------------------------------------------

fn waitFor(p: *Pty, out: []u8, len: *usize, needle: []const u8) bool {
    var i: usize = 0;
    while (i < 500) : (i += 1) {
        while (true) {
            switch (p.read(out[len.*..])) {
                .data => |n| len.* += n,
                else => break,
            }
        }
        if (std.mem.indexOf(u8, out[0..len.*], needle) != null) return true;
        const ts: c.struct_timespec = .{ .tv_sec = 0, .tv_nsec = 5_000_000 };
        _ = c.nanosleep(&ts, null);
    }
    return false;
}

test "output comes back with CR LF, and the exit status" {
    var p: Pty = .{};
    p.spawn("printf 'hello\\n'; exit 3", 58, 6) catch return error.SkipZigTest;
    defer p.stop();
    var out: [256]u8 = undefined;
    var len: usize = 0;
    try std.testing.expect(waitFor(&p, &out, &len, "hello\r\n"));
    var ex: ?Exit = null;
    var i: usize = 0;
    while (ex == null and i < 500) : (i += 1) {
        ex = p.reap();
        if (ex == null) {
            const ts: c.struct_timespec = .{ .tv_sec = 0, .tv_nsec = 5_000_000 };
            _ = c.nanosleep(&ts, null);
        }
    }
    try std.testing.expectEqual(@as(u8, 3), ex.?.code);
}

test "a password prompt: echo is off, typed text arrives, nothing is echoed" {
    var p: Pty = .{};
    p.spawn("stty -echo; printf 'pw: '; read x; printf 'got:%s\\n' \"$x\"", 58, 6) catch return error.SkipZigTest;
    defer p.stop();
    var out: [256]u8 = undefined;
    var len: usize = 0;
    try std.testing.expect(waitFor(&p, &out, &len, "pw: "));
    try std.testing.expect(p.echoOff());
    p.write("secret\r");
    try std.testing.expect(waitFor(&p, &out, &len, "got:secret"));
    // The typed text itself was never echoed back: it only appears in "got:".
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, out[0..len], "secret"));
}

test "echo is on for an ordinary prompt" {
    var p: Pty = .{};
    p.spawn("printf 'name: '; read x; printf 'hi %s\\n' \"$x\"", 58, 6) catch return error.SkipZigTest;
    defer p.stop();
    var out: [256]u8 = undefined;
    var len: usize = 0;
    try std.testing.expect(waitFor(&p, &out, &len, "name: "));
    try std.testing.expect(!p.echoOff());
    p.write("bob\r");
    try std.testing.expect(waitFor(&p, &out, &len, "hi bob"));
}

test "stop ends a command that does not want to end" {
    var p: Pty = .{};
    p.spawn("trap '' HUP TERM; sleep 30", 58, 6) catch return error.SkipZigTest;
    p.stop();
    try std.testing.expect(!p.running());
    try std.testing.expectEqual(@as(c_int, -1), p.master);
}

test "the command sees the terminal size and a tty" {
    var p: Pty = .{};
    p.spawn("[ -t 0 ] && stty size", 58, 6) catch return error.SkipZigTest;
    defer p.stop();
    var out: [64]u8 = undefined;
    var len: usize = 0;
    try std.testing.expect(waitFor(&p, &out, &len, "6 58"));
}
