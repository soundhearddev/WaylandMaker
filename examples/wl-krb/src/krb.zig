// SPDX-License-Identifier: GPL-3.0
//
// Kerberos 5 ticket cache: read it (libkrb5), boil it down to what the tile
// shows (`Summary`, pure and unit-tested) and make fake caches for --demo.
//
// Only reading happens here. Renewing, getting and destroying tickets is
// done by the user's own kinit / kdestroy (see job.zig), so every setting in
// krb5.conf, every ccache type (FILE, KEYRING, KCM, DIR) and every
// pre-authentication method works exactly as on the command line.

const std = @import("std");

const c = @cImport({
    @cInclude("krb5.h");
    @cInclude("time.h");
});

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
// Reading the cache
// ----------------------------------------------------------------------------

const tkt_flg_forwardable: i32 = 0x40000000;
const tkt_flg_renewable: i32 = 0x00800000;

var ctx: c.krb5_context = null;

fn unparse(p: c.krb5_principal, out: *Name) void {
    var s: [*c]u8 = null;
    if (c.krb5_unparse_name(ctx, p, &s) != 0 or s == null) return;
    defer c.krb5_free_unparsed_name(ctx, s);
    out.set(std.mem.span(s));
}

/// Read the default credential cache into `out`.
pub fn read(out: *Snapshot) void {
    out.* = .{};
    if (ctx == null) {
        if (c.krb5_init_context(&ctx) != 0) {
            ctx = null;
            out.status = .failed;
            return;
        }
    }

    var cc: c.krb5_ccache = null;
    if (c.krb5_cc_default(ctx, &cc) != 0 or cc == null) return;
    defer _ = c.krb5_cc_close(ctx, cc);

    // "TYPE:name"
    {
        var tmp: [192]u8 = undefined;
        const ty = c.krb5_cc_get_type(ctx, cc);
        const nm = c.krb5_cc_get_name(ctx, cc);
        if (ty != null and nm != null) {
            const s = std.fmt.bufPrint(&tmp, "{s}:{s}", .{ std.mem.span(ty), std.mem.span(nm) }) catch "";
            out.cache.set(s);
        }
    }

    var princ: c.krb5_principal = null;
    if (c.krb5_cc_get_principal(ctx, cc, &princ) != 0 or princ == null) return; // empty / missing cache
    defer c.krb5_free_principal(ctx, princ);
    unparse(princ, &out.principal);
    out.status = .ok;

    var cur: c.krb5_cc_cursor = null;
    if (c.krb5_cc_start_seq_get(ctx, cc, &cur) != 0) return;
    defer _ = c.krb5_cc_end_seq_get(ctx, cc, &cur);

    while (true) {
        var cr: c.krb5_creds = undefined;
        if (c.krb5_cc_next_cred(ctx, cc, &cur, &cr) != 0) break;
        defer c.krb5_free_cred_contents(ctx, &cr);

        var one: Cred = .{};
        unparse(cr.server, &one.server);
        // Entries like krb5_ccache_conf_data/fast_avail are bookkeeping.
        if (std.mem.indexOf(u8, one.server.slice(), "krb5_ccache_conf_data") != null) continue;
        one.start = @as(i64, cr.times.starttime);
        if (one.start == 0) one.start = @as(i64, cr.times.authtime);
        one.end = @as(i64, cr.times.endtime);
        one.renew_till = @as(i64, cr.times.renew_till);
        one.renewable = cr.ticket_flags & tkt_flg_renewable != 0;
        one.forwardable = cr.ticket_flags & tkt_flg_forwardable != 0;
        one.tgt = std.mem.startsWith(u8, one.server.slice(), "krbtgt/");
        out.add(one);
    }

    // TGT first, the service tickets after it, soonest to expire first.
    std.mem.sort(Cred, out.creds[0..out.n], {}, lessCred);
}

fn lessCred(_: void, a: Cred, b: Cred) bool {
    if (a.tgt != b.tgt) return a.tgt;
    if (a.end != b.end) return a.end < b.end;
    return std.mem.order(u8, a.server.slice(), b.server.slice()) == .lt;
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
