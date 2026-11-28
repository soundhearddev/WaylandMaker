// SPDX-License-Identifier: GPL-3.0
//
// Run kinit / kdestroy (or any shell command) in the background and find out
// how it ended. One job at a time. The child's stderr goes into a memfd, so
// "kinit: Ticket expired while renewing credentials" can be shown in the menu.

const std = @import("std");
const linux = std.os.linux;

const c = @cImport({
    @cInclude("spawn.h");
    @cInclude("sys/wait.h");
    @cInclude("unistd.h");
    @cInclude("signal.h");
});

extern "c" var environ: [*:null]?[*:0]u8;

pub const Result = struct {
    /// Exit status 0.
    ok: bool,
    /// Exit status (255: killed by a signal).
    code: u8 = 0,
    /// First line of what the command wrote to stderr (may be empty).
    message: [160]u8 = undefined,
    message_len: u8 = 0,

    pub fn text(r: *const Result) []const u8 {
        return r.message[0..r.message_len];
    }
};

pub const Job = struct {
    pid: c.pid_t = 0,
    errfd: c_int = -1,

    pub fn running(j: *const Job) bool {
        return j.pid != 0;
    }

    /// Start `/bin/sh -c cmd`. Returns false if that was not possible.
    pub fn start(j: *Job, cmd: [:0]const u8) bool {
        if (j.running()) return false;

        const rc = linux.memfd_create("wl-krb-err", linux.MFD.CLOEXEC);
        if (linux.errno(rc) != .SUCCESS) return false;
        const fd: c_int = @intCast(rc);

        var fa: c.posix_spawn_file_actions_t = undefined;
        if (c.posix_spawn_file_actions_init(&fa) != 0) {
            _ = c.close(fd);
            return false;
        }
        defer _ = c.posix_spawn_file_actions_destroy(&fa);
        _ = c.posix_spawn_file_actions_adddup2(&fa, fd, 2);

        var argv = [_:null]?[*:0]const u8{ "sh", "-c", cmd.ptr };
        var pid: c.pid_t = 0;
        const err = c.posix_spawn(&pid, "/bin/sh", &fa, null, @ptrCast(&argv), @ptrCast(environ));
        if (err != 0) {
            _ = c.close(fd);
            return false;
        }
        j.pid = pid;
        j.errfd = fd;
        return true;
    }

    /// Non-blocking: the result once the command has ended, else null.
    pub fn poll(j: *Job) ?Result {
        if (!j.running()) return null;
        var status: c_int = 0;
        const r = c.waitpid(j.pid, &status, c.WNOHANG);
        if (r == 0) return null;

        const exited = (status & 0x7f) == 0;
        const code: u8 = if (exited) @intCast((status >> 8) & 0xff) else 255;
        var res: Result = .{ .ok = r == j.pid and exited and code == 0, .code = code };
        if (j.errfd >= 0) {
            var buf: [160]u8 = undefined;
            const n = c.pread(j.errfd, &buf, buf.len, 0);
            if (n > 0) {
                const got = buf[0..@intCast(n)];
                const line = if (std.mem.indexOfScalar(u8, got, '\n')) |nl| got[0..nl] else got;
                const t = std.mem.trim(u8, line, " \t\r");
                @memcpy(res.message[0..t.len], t);
                res.message_len = @intCast(t.len);
            }
            _ = c.close(j.errfd);
        }
        j.* = .{};
        return res;
    }

    /// Leave the child alone on exit (it may be a terminal with a password prompt).
    pub fn abandon(j: *Job) void {
        if (j.errfd >= 0) _ = c.close(j.errfd);
        j.* = .{};
    }
};

test "a job that works, and one that fails with a message" {
    var j: Job = .{};
    try std.testing.expect(j.start("exit 0"));
    var res: ?Result = null;
    var i: usize = 0;
    while (res == null and i < 500) : (i += 1) {
        res = j.poll();
        if (res == null) _ = c.usleep(2000);
    }
    try std.testing.expect(res.?.ok);

    try std.testing.expect(j.start("echo 'kinit: boom' >&2; exit 1"));
    res = null;
    i = 0;
    while (res == null and i < 500) : (i += 1) {
        res = j.poll();
        if (res == null) _ = c.usleep(2000);
    }
    try std.testing.expect(!res.?.ok);
    try std.testing.expectEqualStrings("kinit: boom", res.?.text());
}
