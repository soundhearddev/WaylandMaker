// SPDX-License-Identifier: GPL-3.0
//
// Kerberos 5 ticket cache: read it (klist), boil it down to what the tile
// shows (`Summary`, pure and unit-tested) and make fake caches for --demo.
//
// The tickets are read by running the user's own `klist` (MIT Kerberos) with
// LC_ALL=C, which makes its dates "MM/DD/YY HH:MM:SS", and parsing what it
// prints. So nothing of Kerberos is linked into wl-krb: no library, no
// headers at build time, and every ccache type (FILE, KEYRING, KCM, DIR)
// works as it does on the command line. Renewing, getting and destroying
// tickets is done by kinit / kdestroy (menufile.zig, job.zig).

const std = @import("std");

const c = @cImport({
    @cInclude("time.h");
    @cInclude("unistd.h");
    @cInclude("spawn.h");
    @cInclude("poll.h");
    @cInclude("signal.h");
    @cInclude("sys/wait.h");
    @cInclude("fcntl.h");
});

extern "c" var environ: [*:null]?[*:0]u8;

pub const max_creds = 24;

/// A fixed-size string (principal names are short; no allocator needed).
pub const Name = struct {
    buf: [192]u8 = undefined,
    len: u8 = 0,

    pub fn slice(n: *const Name) []const u8 {
        return n.buf[0..n.len];
    }

    pub fn set(n: *Name, s: []const u8) void {
        const l = @min(s.len, n.buf.len);
        @memcpy(n.buf[0..l], s[0..l]);
        n.len = @intCast(l);
    }
};

pub const Cred = struct {
    server: Name = .{},
    start: i64 = 0,
    end: i64 = 0,
    renew_till: i64 = 0,
    renewable: bool = false,
    forwardable: bool = false,
    /// krbtgt/REALM@REALM: the ticket-granting ticket.
    tgt: bool = false,
};

pub const Snapshot = struct {
    pub const Status = enum { ok, no_cache, failed };

    status: Status = .no_cache,
    /// The default principal of the cache, e.g. alice@EXAMPLE.ORG.
    principal: Name = .{},
    /// "TYPE:name", e.g. KCM:1000 or FILE:/tmp/krb5cc_1000.
    cache: Name = .{},
    creds: [max_creds]Cred = undefined,
    n: usize = 0,
    /// Tickets that did not fit into `creds`.
    dropped: usize = 0,

    pub fn list(s: *const Snapshot) []const Cred {
        return s.creds[0..s.n];
    }

    fn add(s: *Snapshot, cred: Cred) void {
        if (s.n == max_creds) {
            s.dropped += 1;
            return;
        }
        s.creds[s.n] = cred;
        s.n += 1;
    }

    /// The realm part of the principal ("EXAMPLE.ORG"), or "".
    pub fn realm(s: *const Snapshot) []const u8 {
        const p = s.principal.slice();
        const at = std.mem.lastIndexOfScalar(u8, p, '@') orelse return "";
        return p[at + 1 ..];
    }
};

// ----------------------------------------------------------------------------
// What the tile shows
// ----------------------------------------------------------------------------

pub const Level = enum {
    /// No cache, or a cache without tickets.
    none,
    valid,
    /// Valid, but not for much longer (`expiring_s`).
    expiring,
    expired,
};

/// "Soon" means: less than this.
pub const expiring_s: i64 = 15 * 60;

pub const Summary = struct {
    level: Level = .none,
    /// Seconds until the main ticket expires (0 once it has).
    left: i64 = 0,
    /// Lifetime of the main ticket, start to end.
    total: i64 = 0,
    /// `kinit -R` would work right now: renewable, still valid, and the
    /// renewal period is not over.
    can_renew: bool = false,
    /// Seconds until the renewal period ends (0: not renewable).
    renew_left: i64 = 0,
    /// left / total in percent, 0..100.
    percent: u8 = 0,
};

/// The ticket that decides: the TGT, or else the one that lives longest.
pub fn mainCred(s: *const Snapshot) ?*const Cred {
    var best: ?*const Cred = null;
    for (s.list()) |*cr| {
        if (cr.tgt) return cr;
        if (best == null or cr.end > best.?.end) best = cr;
    }
    return best;
}

pub fn summarize(s: *const Snapshot, now: i64) Summary {
    const cr = mainCred(s) orelse return .{};
    const left = @max(cr.end - now, 0);
    const total = @max(cr.end - cr.start, 1);
    const renew_left: i64 = if (cr.renewable) @max(cr.renew_till - now, 0) else 0;
    return .{
        .level = if (left == 0) .expired else if (left < expiring_s) .expiring else .valid,
        .left = left,
        .total = total,
        .can_renew = cr.renewable and left > 0 and renew_left > 0,
        .renew_left = renew_left,
        .percent = @intCast(std.math.clamp(@divTrunc(left * 100, total), 0, 100)),
    };
}

/// "7:42" from an hour on, "42 min" below, "<1 min" at the very end.
pub fn fmtLeft(buf: []u8, secs: i64) []const u8 {
    const mins = @divFloor(@max(secs, 0), 60);
    if (mins >= 60) return std.fmt.bufPrint(buf, "{d}:{d:0>2}", .{ @divFloor(mins, 60), @mod(mins, 60) }) catch "";
    if (mins >= 1) return std.fmt.bufPrint(buf, "{d} min", .{mins}) catch "";
    return std.fmt.bufPrint(buf, "<1 min", .{}) catch "";
}

/// "20:00" today, "23.11. 20:00" (de) / "11/23 20:00" (en) on another day.
pub fn fmtTime(buf: []u8, t: i64, now: i64, german: bool) []const u8 {
    var tt: c.time_t = @intCast(t);
    var nn: c.time_t = @intCast(now);
    var tm: c.struct_tm = undefined;
    var nm: c.struct_tm = undefined;
    if (c.localtime_r(&tt, &tm) == null or c.localtime_r(&nn, &nm) == null) return "";
    const same_day = tm.tm_year == nm.tm_year and tm.tm_yday == nm.tm_yday;
    const fmt: [:0]const u8 = if (same_day) "%H:%M" else if (german) "%d.%m. %H:%M" else "%m/%d %H:%M";
    const n = c.strftime(buf.ptr, buf.len, fmt.ptr, &tm);
    return buf[0..n];
}

pub fn unixNow() i64 {
    return @intCast(c.time(null));
}

// ----------------------------------------------------------------------------
// Reading the cache: klist
// ----------------------------------------------------------------------------

/// "MM/DD/YY" + "HH:MM:SS" (klist in the C locale), local time, as Unix time.
fn parseStamp(date: []const u8, time: []const u8) ?i64 {
    var d = std.mem.splitScalar(u8, date, '/');
    const mon = std.fmt.parseInt(i32, d.next() orelse return null, 10) catch return null;
    const day = std.fmt.parseInt(i32, d.next() orelse return null, 10) catch return null;
    const yy = std.fmt.parseInt(i32, d.next() orelse return null, 10) catch return null;
    if (d.next() != null) return null;
    var t = std.mem.splitScalar(u8, time, ':');
    const hh = std.fmt.parseInt(i32, t.next() orelse return null, 10) catch return null;
    const mm = std.fmt.parseInt(i32, t.next() orelse return null, 10) catch return null;
    const ss = std.fmt.parseInt(i32, t.next() orelse return null, 10) catch return null;
    if (mon < 1 or mon > 12 or day < 1 or day > 31 or hh > 24 or mm > 59 or ss > 61) return null;

    var tm: c.struct_tm = std.mem.zeroes(c.struct_tm);
    tm.tm_year = if (yy < 100) (if (yy < 69) yy + 100 else yy) else yy - 1900; // POSIX %y
    tm.tm_mon = mon - 1;
    tm.tm_mday = day;
    tm.tm_hour = hh;
    tm.tm_min = mm;
    tm.tm_sec = ss;
    tm.tm_isdst = -1;
    const r = c.mktime(&tm);
    if (r == -1) return null;
    return @intCast(r);
}

fn after(line: []const u8, prefix: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, line, prefix)) return null;
    return std.mem.trim(u8, line[prefix.len..], " \t\r");
}

/// Parse the output of `LC_ALL=C klist` (MIT) into `out`.
pub fn parse(text: []const u8, out: *Snapshot) void {
    out.* = .{};
    var lines = std.mem.splitScalar(u8, text, '\n');
    var last: ?usize = null; // index of the last credential, for its "renew until"
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (line.len == 0) continue;

        if (after(line, "Ticket cache:")) |v| {
            out.cache.set(v);
        } else if (after(line, "Default principal:")) |v| {
            out.principal.set(v);
            out.status = .ok;
        } else if (line[0] == ' ' or line[0] == '\t') {
            // A line that belongs to the credential above it.
            const body = std.mem.trim(u8, line, " \t");
            if (after(body, "renew until")) |v| {
                var it = std.mem.tokenizeScalar(u8, v, ' ');
                const d = it.next() orelse continue;
                const t = it.next() orelse continue;
                if (last != null and last.? < out.n) {
                    if (parseStamp(d, t)) |rt| {
                        out.creds[last.?].renew_till = rt;
                        out.creds[last.?].renewable = true;
                    }
                }
            }
        } else if (std.ascii.isDigit(line[0])) {
            // 11/24/26 04:14:03  11/24/26 14:14:03  krbtgt/R@R
            var it = std.mem.tokenizeAny(u8, line, " \t");
            const d1 = it.next() orelse continue;
            const t1 = it.next() orelse continue;
            const d2 = it.next() orelse continue;
            const t2 = it.next() orelse continue;
            const server = std.mem.trim(u8, it.rest(), " \t");
            const start = parseStamp(d1, t1) orelse continue;
            const end = parseStamp(d2, t2) orelse continue;
            if (server.len == 0) continue;
            // Entries like krb5_ccache_conf_data/fast_avail are bookkeeping.
            if (std.mem.indexOf(u8, server, "krb5_ccache_conf_data") != null) {
                last = null;
                continue;
            }
            var cr: Cred = .{ .start = start, .end = end };
            cr.server.set(server);
            cr.tgt = std.mem.startsWith(u8, server, "krbtgt/");
            const before = out.n;
            out.add(cr);
            last = if (out.n > before) out.n - 1 else null;
        }
    }
    // TGT first, the service tickets after it, soonest to expire first.
    std.mem.sort(Cred, out.creds[0..out.n], {}, lessCred);
}

fn lessCred(_: void, a: Cred, b: Cred) bool {
    if (a.tgt != b.tgt) return a.tgt;
    if (a.end != b.end) return a.end < b.end;
    return std.mem.order(u8, a.server.slice(), b.server.slice()) == .lt;
}

const Run = union(enum) {
    /// klist printed this many bytes and exited 0.
    output: usize,
    /// klist ran and said there is no cache (exit status 1).
    no_cache,
    /// klist is not installed, hung, or died.
    failed,
};

/// Run `env LC_ALL=C klist` and collect its stdout into `buf` (3 s at most).
fn runKlist(buf: []u8) Run {
    var fds: [2]c_int = undefined;
    if (c.pipe(&fds) != 0) return .failed;
    defer _ = c.close(fds[0]);

    var fa: c.posix_spawn_file_actions_t = undefined;
    if (c.posix_spawn_file_actions_init(&fa) != 0) {
        _ = c.close(fds[1]);
        return .failed;
    }
    defer _ = c.posix_spawn_file_actions_destroy(&fa);
    _ = c.posix_spawn_file_actions_adddup2(&fa, fds[1], 1);
    _ = c.posix_spawn_file_actions_addclose(&fa, fds[0]);
    _ = c.posix_spawn_file_actions_addclose(&fa, fds[1]);
    _ = c.posix_spawn_file_actions_addopen(&fa, 2, "/dev/null", c.O_WRONLY, 0);

    var argv = [_:null]?[*:0]const u8{ "env", "LC_ALL=C", "klist", null };
    var pid: c.pid_t = 0;
    const err = c.posix_spawnp(&pid, "env", &fa, null, @ptrCast(&argv), @ptrCast(environ));
    _ = c.close(fds[1]);
    if (err != 0) return .failed;

    var len: usize = 0;
    var timed_out = false;
    while (len < buf.len) {
        var pfd = [1]c.struct_pollfd{.{ .fd = fds[0], .events = c.POLLIN, .revents = 0 }};
        const rc = c.poll(&pfd, 1, 3000);
        if (rc == 0) {
            timed_out = true;
            break;
        }
        if (rc < 0) continue; // EINTR (our signals)
        const n = c.read(fds[0], buf.ptr + len, buf.len - len);
        if (n <= 0) break;
        len += @intCast(n);
    }
    if (timed_out) _ = c.kill(pid, c.SIGKILL);
    var status: c_int = 0;
    _ = c.waitpid(pid, &status, 0);
    if (timed_out) return .failed;

    if ((status & 0x7f) != 0) return .failed; // killed by a signal
    return switch ((status >> 8) & 0xff) {
        0 => .{ .output = len },
        1 => .no_cache,
        else => .failed, // 127: no klist in PATH
    };
}

/// Read the default credential cache into `out`.
pub fn read(out: *Snapshot) void {
    var buf: [32768]u8 = undefined;
    switch (runKlist(&buf)) {
        .output => |n| parse(buf[0..n], out),
        .no_cache => out.* = .{},
        .failed => out.* = .{ .status = .failed },
    }
}

// ----------------------------------------------------------------------------
// --demo: made-up caches, to look at the tile and the menu without a KDC
// ----------------------------------------------------------------------------

pub fn demo(level: Level, at: i64) Snapshot {
    var s: Snapshot = .{};
    if (level == .none) return s;
    s.status = .ok;
    s.principal.set("alice@EXAMPLE.ORG");
    s.cache.set("KCM:1000");

    const left: i64 = switch (level) {
        .valid => 7 * 3600 + 42 * 60,
        .expiring => 9 * 60,
        else => -5 * 60,
    };
    const end = at + left;
    var tgt: Cred = .{ .tgt = true, .renewable = true, .forwardable = true };
    tgt.server.set("krbtgt/EXAMPLE.ORG@EXAMPLE.ORG");
    tgt.start = end - 10 * 3600;
    tgt.end = end;
    tgt.renew_till = tgt.start + 7 * 24 * 3600;
    s.add(tgt);

    const services = [_][]const u8{
        "host/files.example.org@EXAMPLE.ORG",
        "HTTP/wiki.example.org@EXAMPLE.ORG",
        "ldap/dc1.example.org@EXAMPLE.ORG",
        "nfs/nas.example.org@EXAMPLE.ORG",
        "imap/mail.example.org@EXAMPLE.ORG",
    };
    for (services, 0..) |name, i| {
        var cr: Cred = .{ .forwardable = true };
        cr.server.set(name);
        cr.start = tgt.start + @as(i64, @intCast(i)) * 1800;
        cr.end = @min(tgt.end, cr.start + 10 * 3600);
        s.add(cr);
    }
    return s;
}

// ----------------------------------------------------------------------------
// Tests
// ----------------------------------------------------------------------------

test "summarize: no cache, valid, expiring, expired" {
    const t: i64 = 1_800_000_000;
    try std.testing.expectEqual(Level.none, summarize(&demo(.none, t), t).level);

    const ok = summarize(&demo(.valid, t), t);
    try std.testing.expectEqual(Level.valid, ok.level);
    try std.testing.expectEqual(@as(i64, 7 * 3600 + 42 * 60), ok.left);
    try std.testing.expect(ok.can_renew);
    try std.testing.expect(ok.percent > 70 and ok.percent < 80); // 7:42 of 10:00

    const soon = summarize(&demo(.expiring, t), t);
    try std.testing.expectEqual(Level.expiring, soon.level);
    try std.testing.expect(soon.can_renew);

    const gone = summarize(&demo(.expired, t), t);
    try std.testing.expectEqual(Level.expired, gone.level);
    try std.testing.expectEqual(@as(i64, 0), gone.left);
    try std.testing.expectEqual(@as(u8, 0), gone.percent);
    try std.testing.expect(!gone.can_renew); // an expired ticket cannot be renewed
}

test "summarize: renewal period over, or not renewable" {
    const t: i64 = 1_800_000_000;
    var s = demo(.valid, t);
    s.creds[0].renew_till = t - 10;
    try std.testing.expect(!summarize(&s, t).can_renew);
    s = demo(.valid, t);
    s.creds[0].renewable = false;
    try std.testing.expect(!summarize(&s, t).can_renew);
}

test "mainCred: the TGT, else the longest-living ticket" {
    const t: i64 = 1_800_000_000;
    var s = demo(.valid, t);
    try std.testing.expect(mainCred(&s).?.tgt);
    s.creds[0].tgt = false; // no TGT any more
    const m = mainCred(&s).?;
    for (s.list()) |cr| try std.testing.expect(cr.end <= m.end);
}

test "fmtLeft" {
    var b: [16]u8 = undefined;
    try std.testing.expectEqualStrings("7:42", fmtLeft(&b, 7 * 3600 + 42 * 60 + 5));
    try std.testing.expectEqualStrings("1:00", fmtLeft(&b, 3600));
    try std.testing.expectEqualStrings("59 min", fmtLeft(&b, 3599));
    try std.testing.expectEqualStrings("9 min", fmtLeft(&b, 9 * 60));
    try std.testing.expectEqualStrings("<1 min", fmtLeft(&b, 30));
    try std.testing.expectEqualStrings("<1 min", fmtLeft(&b, -5));
}

test "fmtTime gives something" {
    var b: [32]u8 = undefined;
    try std.testing.expect(fmtTime(&b, 1_800_000_000, 1_800_000_000, true).len == 5);
    try std.testing.expect(fmtTime(&b, 1_800_000_000, 1_800_000_000 + 3 * 86400, false).len > 5);
}

test "realm" {
    const s = demo(.valid, 1);
    try std.testing.expectEqualStrings("EXAMPLE.ORG", s.realm());
}

const sample =
    "Ticket cache: FILE:/tmp/krb5cc_test\n" ++
    "Default principal: alice@TEST.LOCAL\n" ++
    "\n" ++
    "Valid starting     Expires            Service principal\n" ++
    "11/24/26 06:22:03  11/24/26 09:32:03  host/files.test.local@TEST.LOCAL\n" ++
    "11/24/26 04:14:03  11/24/26 14:14:03  krbtgt/TEST.LOCAL@TEST.LOCAL\n" ++
    "\trenew until 12/01/26 04:14:03\n" ++
    "01/01/70 00:00:00  01/01/70 00:00:00  krb5_ccache_conf_data/fast_avail/krbtgt/TEST.LOCAL@TEST.LOCAL@X-CACHECONF:\n" ++
    "11/24/26 06:27:03  11/24/26 11:32:03  HTTP/wiki.test.local@TEST.LOCAL\n";

test "parse: real klist output" {
    var s: Snapshot = undefined;
    parse(sample, &s);
    try std.testing.expectEqual(Snapshot.Status.ok, s.status);
    try std.testing.expectEqualStrings("alice@TEST.LOCAL", s.principal.slice());
    try std.testing.expectEqualStrings("FILE:/tmp/krb5cc_test", s.cache.slice());
    try std.testing.expectEqual(@as(usize, 3), s.n); // bookkeeping entry left out
    // The TGT comes first, with its renewal period; then by expiry.
    try std.testing.expect(s.creds[0].tgt and s.creds[0].renewable);
    try std.testing.expectEqual(@as(i64, 10 * 3600), s.creds[0].end - s.creds[0].start);
    try std.testing.expectEqual(@as(i64, 7 * 86400), s.creds[0].renew_till - s.creds[0].start);
    try std.testing.expectEqualStrings("host/files.test.local@TEST.LOCAL", s.creds[1].server.slice());
    try std.testing.expect(!s.creds[1].renewable and !s.creds[2].renewable);
    try std.testing.expectEqualStrings("HTTP/wiki.test.local@TEST.LOCAL", s.creds[2].server.slice());
}

test "parse: empty and garbage" {
    var s: Snapshot = undefined;
    parse("", &s);
    try std.testing.expectEqual(Snapshot.Status.no_cache, s.status);
    parse("klist: nonsense\n12/99/xx foo\n\tmore\n", &s);
    try std.testing.expectEqual(@as(usize, 0), s.n);
}

test "parseStamp: two-digit years, bad input" {
    const a = parseStamp("11/24/26", "04:14:03").?;
    const b = parseStamp("11/25/26", "04:14:03").?;
    try std.testing.expect(b - a >= 23 * 3600 and b - a <= 25 * 3600);
    try std.testing.expect(parseStamp("13/01/26", "00:00:00") == null);
    try std.testing.expect(parseStamp("11/24", "00:00:00") == null);
    try std.testing.expect(parseStamp("11/24/26", "04:14") == null);
}

test "read runs klist (or says it has none) without crashing" {
    var s: Snapshot = undefined;
    read(&s);
    try std.testing.expect(s.status == .ok or s.status == .no_cache or s.status == .failed);
}
