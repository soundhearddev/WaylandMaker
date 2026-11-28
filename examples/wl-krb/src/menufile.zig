// SPDX-License-Identifier: GPL-3.0
//
// The tile's menu is wmaker-wl's, not ours: the compositor owns the right
// click on a DockApp tile and shows the rows of the menu file
//   ~/.config/wmaker-wl/dockapp-menus/<name>.menu
// above its own entries (docs/DOCKAPPS.md). The file is read each time the
// menu opens, so wl-krb keeps it up to date: it rewrites it whenever the
// tickets (or what it says about them) change.
//
// This file makes the text and writes it; no Wayland, no menu drawing.
//
//   "wl-krb" MENU
//       "alice@EXAMPLE.ORG"             SHEXEC ... klist ...   (details)
//       "Valid until 14:13  (7:42 left)" EXEC true
//       "Service tickets (5)" MENU
//           "host/files.example.org  14:13" EXEC true
//       "Service tickets (5)" END
//       "-" SEPARATOR
//       "Renew ticket" SHEXEC kinit -R || notify-send ...; pkill -USR1 -x wl-krb
//       ...
//   "wl-krb" END
//
// After a command the menu pokes the running wl-krb (SIGUSR1: read the cache
// now; SIGUSR2: switch automatic renewal) so the tile follows at once.

const std = @import("std");
const krb = @import("krb.zig");

const c = @cImport({
    @cInclude("stdio.h");
    @cInclude("stdlib.h");
    @cInclude("sys/stat.h");
    @cInclude("errno.h");
});

pub const Strings = struct {
    no_ticket: []const u8,
    no_cache: []const u8,
    valid_until: []const u8, // {s} end, {s} time left
    expired_since: []const u8, // {s}
    renewable_until: []const u8, // {s}
    not_renewable: []const u8,
    services: []const u8, // {s} count
    more: []const u8, // {s} count
    renew: []const u8,
    new_ticket: []const u8,
    destroy: []const u8,
    refresh: []const u8,
    auto_renew: []const u8,
    auto_failed: []const u8, // {s} message
    expired_short: []const u8,
    notify_failed: []const u8,
    /// Same for the tile.
    tile_none: []const u8,
    tile_expired: []const u8,
};

pub const de: Strings = .{
    .no_ticket = "Kein Ticket",
    .no_cache = "Kein Ticket-Cache gefunden",
    .valid_until = "Gültig bis {s}  (noch {s})",
    .expired_since = "Abgelaufen seit {s}",
    .renewable_until = "Erneuerbar bis {s}",
    .not_renewable = "Nicht erneuerbar",
    .services = "Dienst-Tickets ({s})",
    .more = "… und {s} weitere",
    .renew = "Ticket erneuern",
    .new_ticket = "Neues Ticket holen …",
    .destroy = "Tickets löschen",
    .refresh = "Neu einlesen",
    .auto_renew = "Automatisch erneuern",
    .auto_failed = "Auto-Erneuern fehlgeschlagen: {s}",
    .expired_short = "abgelaufen",
    .notify_failed = "fehlgeschlagen",
    .tile_none = "kein Ticket",
    .tile_expired = "abgelaufen",
};

pub const en: Strings = .{
    .no_ticket = "No ticket",
    .no_cache = "No credential cache found",
    .valid_until = "Valid until {s}  ({s} left)",
    .expired_since = "Expired since {s}",
    .renewable_until = "Renewable until {s}",
    .not_renewable = "Not renewable",
    .services = "Service tickets ({s})",
    .more = "… and {s} more",
    .renew = "Renew ticket",
    .new_ticket = "Get new ticket …",
    .destroy = "Destroy tickets",
    .refresh = "Refresh",
    .auto_renew = "Renew automatically",
    .auto_failed = "Auto-renew failed: {s}",
    .expired_short = "expired",
    .notify_failed = "failed",
    .tile_none = "no ticket",
    .tile_expired = "expired",
};

pub const Opts = struct {
    /// The tile's name = the menu's title.
    name: []const u8 = "wl-krb",
    strings: *const Strings = &de,
    german: bool = true,
    auto_renew: bool = false,
    /// What the last automatic renewal said when it failed ("" = nothing).
    error_text: []const u8 = "",
    renew_cmd: []const u8 = "kinit -R",
    kinit_cmd: []const u8 = "${TERMINAL:-xterm} -e kinit",
    destroy_cmd: []const u8 = "kdestroy",
    /// The program's own file name (what `pkill -x` must match).
    exe: []const u8 = "wl-krb",
};

/// Service tickets listed in the submenu.
const max_services = 12;

pub const Text = struct {
    buf: [8192]u8 = undefined,
    len: usize = 0,

    pub fn slice(t: *const Text) []const u8 {
        return t.buf[0..t.len];
    }

    fn raw(t: *Text, s: []const u8) void {
        const n = @min(s.len, t.buf.len - t.len);
        @memcpy(t.buf[t.len..][0..n], s[0..n]);
        t.len += n;
    }

    /// A menu label: in quotes, a quote inside becomes an apostrophe.
    fn quoted(t: *Text, s: []const u8) void {
        t.raw("\"");
        for (s) |ch| t.raw(if (ch == '"') "'" else if (ch == '\n') " " else &[1]u8{ch});
        t.raw("\"");
    }

    /// `template` with each "{s}" replaced by the next of `args`.
    fn subst(t: *Text, template: []const u8, args: []const []const u8) void {
        var i: usize = 0;
        var ai: usize = 0;
        while (i < template.len) {
            if (i + 2 < template.len and template[i] == '{' and template[i + 1] == 's' and template[i + 2] == '}') {
                if (ai < args.len) t.raw(args[ai]);
                ai += 1;
                i += 3;
            } else {
                t.raw(template[i .. i + 1]);
                i += 1;
            }
        }
    }

    /// `    "<label>" <verb> <command>` at `depth`.
    fn row(t: *Text, depth: usize, label: []const u8, verb: []const u8, cmd: []const u8) void {
        for (0..depth) |_| t.raw("    ");
        t.quoted(label);
        t.raw(" ");
        t.raw(verb);
        if (cmd.len > 0) {
            t.raw(" ");
            t.raw(cmd);
        }
        t.raw("\n");
    }

    /// A row that only shows something (clicking it does nothing).
    fn info(t: *Text, depth: usize, label: []const u8) void {
        t.row(depth, label, "EXEC", "true");
    }

    fn separator(t: *Text, depth: usize) void {
        t.row(depth, "-", "SEPARATOR", "");
    }
};

/// An action: the command, then a poke of the running wl-krb.
fn actionCmd(buf: []u8, cmd: []const u8, signal: []const u8, exe: []const u8, notify: ?[]const u8) []const u8 {
    if (notify) |msg| {
        return std.fmt.bufPrint(buf, "{s} || notify-send -u critical Kerberos '{s}' 2>/dev/null; pkill -{s} -x {s}", .{ cmd, msg, signal, exe }) catch "";
    }
    return std.fmt.bufPrint(buf, "{s}; pkill -{s} -x {s}", .{ cmd, signal, exe }) catch "";
}

pub fn build(t: *Text, snap: *const krb.Snapshot, now: i64, o: Opts) void {
    t.len = 0;
    const st = o.strings;
    const sum = krb.summarize(snap, now);
    var tb: [40]u8 = undefined;
    var lb: [16]u8 = undefined;
    var cb: [512]u8 = undefined;
    var lab: [320]u8 = undefined;

    t.quoted(o.name);
    t.raw(" MENU\n");

    // ---- the main ticket -----------------------------------------------------
    switch (snap.status) {
        .failed, .no_cache => t.info(1, st.no_cache),
        .ok => {
            // The principal's row shows klist in a terminal.
            t.row(1, snap.principal.slice(), "SHEXEC", "${TERMINAL:-xterm} -e sh -c 'klist -f; echo; read -r _'");
            if (krb.mainCred(snap)) |cr| {
                var l: Text = .{};
                if (sum.level == .expired) {
                    l.subst(st.expired_since, &.{krb.fmtTime(&tb, cr.end, now, o.german)});
                } else {
                    l.subst(st.valid_until, &.{ krb.fmtTime(&tb, cr.end, now, o.german), krb.fmtLeft(&lb, sum.left) });
                }
                t.info(1, l.slice());
                if (cr.renewable and cr.renew_till > now) {
                    var r: Text = .{};
                    r.subst(st.renewable_until, &.{krb.fmtTime(&tb, cr.renew_till, now, o.german)});
                    t.info(1, r.slice());
                } else if (sum.level != .expired) {
                    t.info(1, st.not_renewable);
                }
            } else {
                t.info(1, st.no_ticket);
            }
        },
    }
    if (o.error_text.len > 0) {
        var e: Text = .{};
        e.subst(st.auto_failed, &.{o.error_text});
        t.info(1, e.slice());
    }

    // ---- service tickets: a submenu --------------------------------------------
    var services: usize = 0;
    for (snap.list()) |cr| {
        if (!cr.tgt) services += 1;
    }
    if (services > 0) {
        var nb: [16]u8 = undefined;
        var title: Text = .{};
        title.subst(st.services, &.{std.fmt.bufPrint(&nb, "{d}", .{services}) catch ""});
        t.raw("    ");
        t.quoted(title.slice());
        t.raw(" MENU\n");
        var shown: usize = 0;
        for (snap.list()) |cr| {
            if (cr.tgt) continue;
            if (shown == max_services) break;
            shown += 1;
            var name = cr.server.slice();
            const realm = snap.realm(); // the realm is the same almost everywhere: leave it out
            if (realm.len > 0 and name.len > realm.len + 1 and std.mem.endsWith(u8, name, realm) and name[name.len - realm.len - 1] == '@') {
                name = name[0 .. name.len - realm.len - 1];
            }
            const when = if (cr.end <= now) st.expired_short else krb.fmtTime(&tb, cr.end, now, o.german);
            const l = std.fmt.bufPrint(&lab, "{s}  {s}", .{ name, when }) catch name;
            t.info(2, l);
        }
        const rest = services - shown + snap.dropped;
        if (rest > 0) {
            var more: Text = .{};
            more.subst(st.more, &.{std.fmt.bufPrint(&nb, "{d}", .{rest}) catch ""});
            t.info(2, more.slice());
        }
        t.raw("    ");
        t.quoted(title.slice());
        t.raw(" END\n");
    }

    // ---- actions ---------------------------------------------------------------
    t.separator(1);
    if (sum.can_renew) t.row(1, st.renew, "SHEXEC", actionCmd(&cb, o.renew_cmd, "USR1", o.exe, st.notify_failed));
    t.row(1, st.new_ticket, "SHEXEC", actionCmd(&cb, o.kinit_cmd, "USR1", o.exe, null));
    if (snap.status == .ok) t.row(1, st.destroy, "SHEXEC", actionCmd(&cb, o.destroy_cmd, "USR1", o.exe, null));
    t.separator(1);
    var ar: Text = .{};
    ar.raw(if (o.auto_renew) "[x] " else "[ ] ");
    ar.raw(st.auto_renew);
    t.row(1, ar.slice(), "SHEXEC", std.fmt.bufPrint(&cb, "pkill -USR2 -x {s}", .{o.exe}) catch "");
    t.row(1, st.refresh, "SHEXEC", std.fmt.bufPrint(&cb, "pkill -USR1 -x {s}", .{o.exe}) catch "");

    t.quoted(o.name);
    t.raw(" END\n");
}

// ----------------------------------------------------------------------------
// The file
// ----------------------------------------------------------------------------

/// `<config>/wmaker-wl/dockapp-menus` the way wmaker-wl finds its own
/// directory ($XDG_CONFIG_HOME, else ~/.config).
pub fn defaultDir(buf: []u8) ?[:0]const u8 {
    if (c.getenv("XDG_CONFIG_HOME")) |x| {
        const s = std.mem.span(x);
        if (s.len > 0) return std.fmt.bufPrintZ(buf, "{s}/wmaker-wl/dockapp-menus", .{s}) catch null;
    }
    if (c.getenv("HOME")) |h| return std.fmt.bufPrintZ(buf, "{s}/.config/wmaker-wl/dockapp-menus", .{std.mem.span(h)}) catch null;
    return null;
}

/// mkdir -p.
fn makePath(path: []const u8) bool {
    var buf: [512]u8 = undefined;
    if (path.len == 0 or path.len >= buf.len) return false;
    @memcpy(buf[0..path.len], path);
    buf[path.len] = 0;
    var i: usize = 1;
    while (i <= path.len) : (i += 1) {
        if (i == path.len or buf[i] == '/') {
            const saved = buf[i];
            buf[i] = 0;
            if (c.mkdir(&buf, 0o755) != 0 and c.__errno_location().* != c.EEXIST) return false;
            buf[i] = saved;
        }
    }
    return true;
}

/// Write `<dir>/<name>.menu` (a temporary file, then rename: the compositor
/// never reads half a file).
pub fn write(dir: []const u8, name: []const u8, data: []const u8) bool {
    if (!makePath(dir)) return false;
    var path: [640]u8 = undefined;
    var tmp: [660]u8 = undefined;
    const p = std.fmt.bufPrintZ(&path, "{s}/{s}.menu", .{ dir, name }) catch return false;
    const tp = std.fmt.bufPrintZ(&tmp, "{s}.tmp", .{p}) catch return false;
    const f = c.fopen(tp.ptr, "wb") orelse return false;
    const ok = c.fwrite(data.ptr, 1, data.len, f) == data.len;
    if (c.fclose(f) != 0 or !ok) {
        _ = c.remove(tp.ptr);
        return false;
    }
    if (c.rename(tp.ptr, p.ptr) != 0) {
        _ = c.remove(tp.ptr);
        return false;
    }
    return true;
}

// ----------------------------------------------------------------------------
// Tests
// ----------------------------------------------------------------------------

const T: i64 = 1_800_000_000;

fn has(text: []const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, text, needle) != null;
}

test "valid cache: title, rows, submenu, actions, balanced MENU/END" {
    var t: Text = .{};
    build(&t, &krb.demo(.valid, T), T, .{});
    const s = t.slice();
    try std.testing.expect(std.mem.startsWith(u8, s, "\"wl-krb\" MENU\n"));
    try std.testing.expect(std.mem.endsWith(u8, s, "\"wl-krb\" END\n"));
    try std.testing.expect(has(s, "\"alice@EXAMPLE.ORG\" SHEXEC"));
    try std.testing.expect(has(s, "\"Dienst-Tickets (5)\" MENU"));
    try std.testing.expect(has(s, "\"host/files.example.org  ")); // realm left out
    try std.testing.expect(has(s, "\"Ticket erneuern\" SHEXEC kinit -R || notify-send"));
    try std.testing.expect(has(s, "pkill -USR1 -x wl-krb"));
    try std.testing.expect(has(s, "\"Tickets löschen\" SHEXEC kdestroy; pkill -USR1"));
    try std.testing.expect(has(s, "\"[ ] Automatisch erneuern\" SHEXEC pkill -USR2 -x wl-krb"));
    try std.testing.expectEqual(std.mem.count(u8, s, " MENU\n"), std.mem.count(u8, s, " END\n"));
}

test "no cache: only what can work is offered" {
    var t: Text = .{};
    build(&t, &krb.demo(.none, T), T, .{ .strings = &en });
    const s = t.slice();
    try std.testing.expect(has(s, "\"No credential cache found\""));
    try std.testing.expect(!has(s, "Renew ticket"));
    try std.testing.expect(!has(s, "Destroy tickets"));
    try std.testing.expect(has(s, "\"Get new ticket …\" SHEXEC ${TERMINAL:-xterm} -e kinit"));
}

test "expired ticket cannot be renewed; auto-renew state and error show" {
    var t: Text = .{};
    build(&t, &krb.demo(.expired, T), T, .{ .strings = &en, .auto_renew = true, .error_text = "kinit: boom" });
    const s = t.slice();
    try std.testing.expect(!has(s, "Renew ticket"));
    try std.testing.expect(has(s, "Expired since"));
    try std.testing.expect(has(s, "\"[x] Renew automatically\""));
    try std.testing.expect(has(s, "\"Auto-renew failed: kinit: boom\""));
}

test "quotes in names cannot break the file" {
    var snap = krb.demo(.valid, T);
    snap.principal.set("a\"b@X");
    var t: Text = .{};
    build(&t, &snap, T, .{});
    try std.testing.expect(has(t.slice(), "\"a'b@X\""));
}

test "custom commands and exe name" {
    var t: Text = .{};
    build(&t, &krb.demo(.valid, T), T, .{ .kinit_cmd = "foot kinit", .exe = "wlkrb2" });
    try std.testing.expect(has(t.slice(), "\"Neues Ticket holen …\" SHEXEC foot kinit; pkill -USR1 -x wlkrb2"));
}

test "a very long cache is cut, not overflowed" {
    var snap = krb.demo(.valid, T);
    while (snap.n < krb.max_creds) : (snap.n += 1) {
        var cr: krb.Cred = .{ .start = T - 10, .end = T + 100 };
        cr.server.set("host/some-rather-long-host-name.example.org@EXAMPLE.ORG");
        snap.creds[snap.n] = cr;
    }
    var t: Text = .{};
    build(&t, &snap, T, .{});
    try std.testing.expect(t.len < t.buf.len);
    try std.testing.expect(has(t.slice(), "… und "));
    try std.testing.expect(std.mem.endsWith(u8, t.slice(), "\"wl-krb\" END\n"));
}

test "write: file appears, is replaced whole" {
    var dir: [64]u8 = undefined;
    const d = try std.fmt.bufPrint(&dir, "/tmp/wlkrb-test-{d}/a/b", .{std.c.getpid()});
    try std.testing.expect(write(d, "t", "one\n"));
    try std.testing.expect(write(d, "t", "two\n"));
    var path: [96]u8 = undefined;
    const p = try std.fmt.bufPrintZ(&path, "{s}/t.menu", .{d});
    const f = c.fopen(p.ptr, "rb").?;
    defer _ = c.fclose(f);
    var got: [16]u8 = undefined;
    const n = c.fread(&got, 1, got.len, f);
    try std.testing.expectEqualStrings("two\n", got[0..n]);
}
