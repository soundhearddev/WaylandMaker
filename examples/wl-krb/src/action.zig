// SPDX-License-Identifier: GPL-3.0

const std = @import("std");
const job = @import("job.zig");
const krb = @import("krb.zig");
const log = @import("log.zig");
const menufile = @import("menufile.zig");
const prompt = @import("prompt.zig");
const text = @import("text.zig");
const options = @import("options.zig");

const c = @cImport({
    @cInclude("unistd.h");
    @cInclude("signal.h");
    @cInclude("dirent.h");
    @cInclude("stdio.h");
    @cInclude("stdlib.h");
});

/// Run `cmd` with sh and wait for it (`timeout_s` seconds; 0 = for ever).
fn runWait(cmd: [:0]const u8, timeout_s: u32) ?job.Result {
    var j: job.Job = .{};
    if (!j.start(cmd)) return null;
    var waited_ms: u64 = 0;
    while (true) {
        if (j.poll()) |res| return res;
        _ = c.usleep(50_000);
        waited_ms += 50;
        if (timeout_s != 0 and waited_ms > @as(u64, timeout_s) * 1000) {
            j.abandon();
            return null;
        }
    }
}

/// The contents of a small /proc file.
fn readProc(buf: []u8, pid: []const u8, name: []const u8) []const u8 {
    var path: [64]u8 = undefined;
    const p = std.fmt.bufPrintZ(&path, "/proc/{s}/{s}", .{ pid, name }) catch return "";
    const f = c.fopen(p.ptr, "rb") orelse return "";
    defer _ = c.fclose(f);
    const n = c.fread(buf.ptr, 1, buf.len, f);
    return buf[0..n];
}

/// Not a running DockApp: a menu entry (including this process), a snapshot, ...
fn isShortLived(cmdline: []const u8) bool {
    var it = std.mem.splitScalar(u8, cmdline, 0);
    while (it.next()) |arg| {
        for ([_][]const u8{ "--action", "--print-menu", "--snapshot", "--help", "-h" }) |flag| {
            if (std.mem.eql(u8, arg, flag) or (std.mem.startsWith(u8, arg, flag) and arg.len > flag.len and arg[flag.len] == '=')) return true;
        }
    }
    return false;
}

/// Tell the running wl-krb (the process of that name that is not a menu entry):
/// SIGUSR1 = look again, SIGUSR2 = switch auto-renew.
fn poke(exe: []const u8, signal: c_int, what: []const u8) void {
    const dir = c.opendir("/proc") orelse return log.warn("cannot read /proc: cannot tell the running wl-krb", .{});
    defer _ = c.closedir(dir);
    const me = c.getpid();
    const want = exe[0..@min(exe.len, 15)]; // the kernel's process name is 15 characters
    var sent: usize = 0;
    while (c.readdir(dir)) |ent| {
        const name = std.mem.span(@as([*:0]const u8, @ptrCast(&ent.*.d_name)));
        const pid = std.fmt.parseInt(c.pid_t, name, 10) catch continue;
        if (pid == me) continue;
        var comm: [64]u8 = undefined;
        if (!std.mem.eql(u8, std.mem.trimEnd(u8, readProc(&comm, name, "comm"), "\n"), want)) continue;
        var cmd: [4096]u8 = undefined;
        if (isShortLived(readProc(&cmd, name, "cmdline"))) continue;
        if (c.kill(pid, signal) == 0) {
            sent += 1;
            log.info("told the running {s} (pid {d}): {s}", .{ want, pid, what });
        } else {
            log.warn("cannot signal pid {d} (another user's?)", .{pid});
        }
    }
    if (sent == 0) log.warn("no running '{s}' found: the DockApp is not running under that name; the tile follows when it is", .{want});
}

fn notify(body: []const u8, critical: bool) void {
    var q1: [1024]u8 = undefined;
    var cmd: [1280]u8 = undefined;
    const line = std.fmt.bufPrintZ(&cmd, "notify-send -a wl-krb -u {s} wl-krb {s}", .{
        if (critical) "critical" else "normal", menufile.shq(&q1, body),
    }) catch return;
    const res = runWait(line, 10) orelse return log.warn("cannot run notify-send", .{});
    if (res.code == 127) {
        log.debug("no notify-send installed: no notification", .{});
    } else if (!res.ok) {
        log.warn("notify-send failed (exit {d}): {s}", .{ res.code, res.text() });
    }
}

/// How the tickets look now, in words.
fn statusLine(t: *menufile.Text) void {
    const st = &menufile.en;
    var snap: krb.Snapshot = undefined;
    krb.read(&snap);
    const now = krb.unixNow();
    const sum = krb.summarize(&snap, now);
    var tb: [40]u8 = undefined;
    var lb: [16]u8 = undefined;
    switch (sum.level) {
        .none => t.raw(if (snap.status == .failed) st.no_klist else st.tile_none),
        .expired => t.raw(st.tile_expired),
        else => if (krb.mainCred(&snap)) |cr| {
            t.subst(st.valid_until, &.{ krb.fmtTime(&tb, cr.end, now), krb.fmtLeft(&lb, sum.left) });
        },
    }
}

/// `tmpl` with every "{principal}" replaced; null if it does not fit `buf`. The result is NUL-terminated.
fn expand(buf: []u8, tmpl: []const u8, principal: []const u8) ?[:0]const u8 {
    var n: usize = 0;
    var i: usize = 0;
    while (i < tmpl.len) {
        const piece: []const u8 = if (std.mem.startsWith(u8, tmpl[i..], "{principal}")) blk: {
            i += "{principal}".len;
            break :blk principal;
        } else blk: {
            i += 1;
            break :blk tmpl[i - 1 .. i];
        };
        if (n + piece.len >= buf.len) return null;
        @memcpy(buf[n..][0..piece.len], piece);
        n += piece.len;
    }
    buf[n] = 0;
    return buf[0..n :0];
}

test "expand replaces {principal}" {
    var b: [64]u8 = undefined;
    try std.testing.expectEqualStrings("foot sh -c 'kinit 'a@B''", expand(&b, "foot sh -c 'kinit {principal}'", "'a@B'").?);
    try std.testing.expectEqualStrings("no placeholder", expand(&b, "no placeholder", "x").?);
    var tiny: [4]u8 = undefined;
    try std.testing.expect(expand(&tiny, "{principal}", "toolong") == null);
}

/// "Get new ticket": our own password window, then kinit with the password on its stdin.
fn getNewTicket(o: options.Options, exe: []const u8) u8 {
    const st = &menufile.en;
    var font = text.Font.open() catch {
        log.err("cannot start FreeType: no password window", .{});
        return 1;
    };
    defer font.close();

    // Who it is for: --principal, else the principal of the cache, else the user name.
    var snap: krb.Snapshot = undefined;
    krb.read(&snap);
    var user: [128]u8 = undefined;
    var principal: []const u8 = o.principal orelse snap.principal.slice();
    if (principal.len == 0) {
        if (c.getenv("USER")) |u| {
            const s = std.mem.span(u);
            const n = @min(s.len, user.len);
            @memcpy(user[0..n], s[0..n]);
            principal = user[0..n];
        }
    }

    var body: menufile.Text = .{};
    body.raw(st.new_ticket);
    body.raw(": ");
    // --login-cmd: the user's own login, e.g. a small terminal with kinit in it.
    if (o.login_cmd) |tmpl| {
        var q: [512]u8 = undefined;
        var cmd: [1536]u8 = undefined;
        const line = expand(&cmd, tmpl, menufile.shq(&q, principal)) orelse {
            log.err("--login-cmd is too long", .{});
            return 1;
        };
        log.info("running: {s}", .{line});
        const res = runWait(line, 0) orelse {
            log.err("could not run the login command", .{});
            return 1;
        };
        if (!res.ok) log.warn("login command ended with exit {d}{s}{s}", .{ res.code, if (res.text().len > 0) ": " else "", res.text() });
        statusLine(&body);
        log.info("result: {s}", .{body.slice()});
        notify(body.slice(), false);
        poke(exe, c.SIGUSR1, "read the tickets again");
        return if (res.ok) 0 else 1;
    }
    const outcome = prompt.run(&font, o.kinit_cmd, principal) catch |err| {
        log.err("cannot open the password window: {t}", .{err});
        body.raw(st.notify_failed);
        body.raw(" (no password window)");
        notify(body.slice(), true);
        return 1;
    };
    switch (outcome) {
        .cancelled => {
            log.info("cancelled", .{});
            return 0;
        },
        .ok => {
            statusLine(&body);
            log.info("result: {s}", .{body.slice()});
            notify(body.slice(), false);
            poke(exe, c.SIGUSR1, "read the tickets again");
            return 0;
        },
    }
}

/// Returns the process exit status.
pub fn run(a: options.Action, o: options.Options, exe: []const u8) u8 {
    const st = &menufile.en;
    log.info("menu entry '{t}' started", .{a});

    switch (a) {
        .refresh => {
            poke(exe, c.SIGUSR1, "read the tickets again");
            return 0;
        },
        .auto => {
            poke(exe, c.SIGUSR2, "switch automatic renewal");
            return 0;
        },
        else => {},
    }

    if (a == .new) return getNewTicket(o, exe);

    const cmd = switch (a) {
        .renew => o.renew_cmd,
        else => o.destroy_cmd,
    };
    const label = switch (a) {
        .renew => st.renew,
        .new => st.new_ticket,
        else => st.destroy,
    };
    log.info("running: {s}", .{cmd});

    var body: menufile.Text = .{};
    var failed = false;
    const res = runWait(cmd, 60);
    if (res) |r| {
        if (r.ok) {
            log.info("'{s}' ended fine", .{cmd});
        } else {
            failed = true;
            log.warn("'{s}' failed (exit {d}){s}{s}", .{ cmd, r.code, if (r.text().len > 0) ": " else "", r.text() });
        }
    } else {
        failed = true;
        log.err("could not run '{s}' (no /bin/sh, or it did not end within 60 s)", .{cmd});
    }

    body.raw(label);
    body.raw(": ");
    if (failed) {
        body.raw(st.notify_failed);
        if (res) |r| {
            if (r.text().len > 0) {
                body.raw(" (");
                body.raw(r.text());
                body.raw(")");
            }
        }
    } else {
        statusLine(&body);
    }
    log.info("result: {s}", .{body.slice()});
    notify(body.slice(), failed);
    poke(exe, c.SIGUSR1, "read the tickets again");
    return if (failed) 1 else 0;
}

test "isShortLived tells menu entries from the DockApp" {
    try std.testing.expect(isShortLived("/x/wl-krb\x00--action\x00renew\x00"));
    try std.testing.expect(isShortLived("wl-krb\x00--action=auto\x00"));
    try std.testing.expect(isShortLived("wl-krb\x00--print-menu\x00"));
    try std.testing.expect(!isShortLived("/x/wl-krb\x00-i\x0030\x00--menu-dir\x00/x\x00"));
    try std.testing.expect(!isShortLived("wl-krb\x00"));
}
