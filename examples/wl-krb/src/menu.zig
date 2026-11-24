// SPDX-License-Identifier: GPL-3.0
//
// The ticket menu: what it says (`build`), how big it is (`measure`) and how it
// looks (`render`, NeXTSTEP style: grey, black title bar, white/dark bevel).
// It is drawn by us into an xdg_popup, so it needs no toolkit.
// All of it is pure apart from the font, hence unit-testable.

const std = @import("std");
const draw = @import("draw.zig");
const krb = @import("krb.zig");
const text = @import("text.zig");

pub const Action = enum { none, renew, new_ticket, destroy, refresh, toggle_auto, quit };
pub const Kind = enum { title, info, separator, action, toggle };

pub const Item = struct {
    kind: Kind,
    label: []const u8 = "",
    /// Right-aligned, dim (an expiry time, the command behind an action).
    right: []const u8 = "",
    action: Action = .none,
    enabled: bool = true,
    checked: bool = false,
    bold: bool = false,
    /// Drawn in a fainter grey.
    dim: bool = false,
    /// Drawn in red (an error message).
    bad: bool = false,

    pub fn selectable(i: Item) bool {
        return (i.kind == .action or i.kind == .toggle) and i.enabled;
    }
};

pub const max_items = 40;

pub const Model = struct {
    items: [max_items]Item = undefined,
    n: usize = 0,
    store: [8192]u8 = undefined,
    used: usize = 0,

    pub fn list(m: *const Model) []const Item {
        return m.items[0..m.n];
    }

    fn add(m: *Model, it: Item) void {
        if (m.n < max_items) {
            m.items[m.n] = it;
            m.n += 1;
        }
    }

    /// Format into the model's own storage (the items point into it).
    fn print(m: *Model, comptime fmt: []const u8, args: anytype) []const u8 {
        const rest = m.store[m.used..];
        const s = std.fmt.bufPrint(rest, fmt, args) catch return "";
        m.used += s.len;
        return s;
    }

    fn copy(m: *Model, s: []const u8) []const u8 {
        return m.print("{s}", .{s});
    }

    /// `template` with each "{s}" / "{d}" replaced by the next of `args`
    /// (the templates are runtime strings, one per language).
    fn subst(m: *Model, template: []const u8, args: []const []const u8) []const u8 {
        const start = m.used;
        var i: usize = 0;
        var ai: usize = 0;
        while (i < template.len) {
            const ph = i + 2 < template.len and template[i] == '{' and template[i + 2] == '}' and (template[i + 1] == 's' or template[i + 1] == 'd');
            const piece: []const u8 = if (ph) blk: {
                defer ai += 1;
                i += 3;
                break :blk if (ai < args.len) args[ai] else "";
            } else blk: {
                i += 1;
                break :blk template[i - 1 .. i];
            };
            if (m.used + piece.len > m.store.len) break;
            @memcpy(m.store[m.used..][0..piece.len], piece);
            m.used += piece.len;
        }
        return m.store[start..m.used];
    }
};

pub const Strings = struct {
    title: []const u8,
    no_ticket: []const u8,
    no_cache: []const u8,
    valid_until: []const u8, // two {s}: end, time left
    expired_since: []const u8, // {s}
    renewable_until: []const u8, // {s}
    not_renewable: []const u8,
    services: []const u8,
    more: []const u8, // {d}
    renew: []const u8,
    new_ticket: []const u8,
    destroy: []const u8,
    refresh: []const u8,
    auto_renew: []const u8,
    quit: []const u8,
    running: []const u8,
    cache: []const u8,
    expired_short: []const u8,
    /// Same for the tile.
    tile_none: []const u8,
    tile_expired: []const u8,
};

pub const de: Strings = .{
    .title = "Kerberos-Tickets",
    .no_ticket = "Kein Ticket",
    .no_cache = "Kein Ticket-Cache gefunden",
    .valid_until = "Gültig bis {s}  (noch {s})",
    .expired_since = "Abgelaufen seit {s}",
    .renewable_until = "Erneuerbar bis {s}",
    .not_renewable = "Nicht erneuerbar",
    .services = "Dienst-Tickets",
    .more = "… und {d} weitere",
    .renew = "Ticket erneuern",
    .new_ticket = "Neues Ticket holen …",
    .destroy = "Tickets löschen",
    .refresh = "Neu einlesen",
    .auto_renew = "Automatisch erneuern",
    .quit = "Beenden",
    .running = "Läuft …",
    .cache = "Cache",
    .expired_short = "abgelaufen",
    .tile_none = "kein Ticket",
    .tile_expired = "abgelaufen",
};

pub const en: Strings = .{
    .title = "Kerberos tickets",
    .no_ticket = "No ticket",
    .no_cache = "No credential cache found",
    .valid_until = "Valid until {s}  ({s} left)",
    .expired_since = "Expired since {s}",
    .renewable_until = "Renewable until {s}",
    .not_renewable = "Not renewable",
    .services = "Service tickets",
    .more = "… and {d} more",
    .renew = "Renew ticket",
    .new_ticket = "Get new ticket …",
    .destroy = "Destroy tickets",
    .refresh = "Refresh",
    .auto_renew = "Renew automatically",
    .quit = "Quit",
    .running = "Working …",
    .cache = "Cache",
    .expired_short = "expired",
    .tile_none = "no ticket",
    .tile_expired = "expired",
};

pub const BuildOpts = struct {
    strings: *const Strings = &de,
    german: bool = true,
    auto_renew: bool = false,
    busy: bool = false,
    /// What the last kinit / kdestroy said when it failed ("" = nothing).
    error_text: []const u8 = "",
};

const max_services = 10;

pub fn build(m: *Model, snap: *const krb.Snapshot, now: i64, o: BuildOpts) void {
    m.* = .{};
    const st = o.strings;
    const sum = krb.summarize(snap, now);
    var tb: [40]u8 = undefined;
    var lb: [16]u8 = undefined;

    m.add(.{ .kind = .title, .label = st.title, .bold = true });

    if (o.busy) m.add(.{ .kind = .info, .label = st.running, .dim = true });
    if (o.error_text.len > 0) m.add(.{ .kind = .info, .label = m.copy(o.error_text), .bad = true });

    // ---- the main ticket ---------------------------------------------------
    switch (snap.status) {
        .failed, .no_cache => m.add(.{ .kind = .info, .label = st.no_cache, .dim = true }),
        .ok => {
            m.add(.{ .kind = .info, .label = m.copy(snap.principal.slice()), .bold = true });
            if (krb.mainCred(snap)) |cr| {
                if (sum.level == .expired) {
                    m.add(.{ .kind = .info, .label = m.subst(st.expired_since, &.{krb.fmtTime(&tb, cr.end, now, o.german)}), .bad = true });
                } else {
                    const until = krb.fmtTime(&tb, cr.end, now, o.german);
                    m.add(.{ .kind = .info, .label = m.subst(st.valid_until, &.{ until, krb.fmtLeft(&lb, sum.left) }) });
                }
                if (cr.renewable and cr.renew_till > now) {
                    m.add(.{ .kind = .info, .label = m.subst(st.renewable_until, &.{krb.fmtTime(&tb, cr.renew_till, now, o.german)}), .dim = true });
                } else if (sum.level != .expired) {
                    m.add(.{ .kind = .info, .label = st.not_renewable, .dim = true });
                }
            } else {
                m.add(.{ .kind = .info, .label = st.no_ticket, .dim = true });
            }
        },
    }

    // ---- service tickets ---------------------------------------------------
    var services: usize = 0;
    for (snap.list()) |cr| {
        if (!cr.tgt) services += 1;
    }
    if (services > 0) {
        m.add(.{ .kind = .separator });
        m.add(.{ .kind = .info, .label = m.print("{s} ({d})", .{ st.services, services }), .bold = true });
        var shown: usize = 0;
        for (snap.list()) |cr| {
            if (cr.tgt) continue;
            if (shown == max_services) break;
            shown += 1;
            // The realm is the same almost everywhere: leave it out.
            var name = cr.server.slice();
            const realm = snap.realm();
            if (realm.len > 0 and name.len > realm.len + 1 and std.mem.endsWith(u8, name, realm) and name[name.len - realm.len - 1] == '@') {
                name = name[0 .. name.len - realm.len - 1];
            }
            const expired = cr.end <= now;
            m.add(.{
                .kind = .info,
                .label = m.copy(name),
                .right = if (expired) st.expired_short else m.copy(krb.fmtTime(&tb, cr.end, now, o.german)),
                .dim = true,
                .bad = false,
            });
        }
        const rest = services - shown + snap.dropped;
        if (rest > 0) {
            var nb: [16]u8 = undefined;
            m.add(.{ .kind = .info, .label = m.subst(st.more, &.{std.fmt.bufPrint(&nb, "{d}", .{rest}) catch ""}), .dim = true });
        }
    }
    if (snap.cache.len > 0) m.add(.{ .kind = .info, .label = m.print("{s}: {s}", .{ st.cache, snap.cache.slice() }), .dim = true });

    // ---- actions -----------------------------------------------------------
    m.add(.{ .kind = .separator });
    m.add(.{ .kind = .action, .label = st.renew, .right = "kinit -R", .action = .renew, .enabled = sum.can_renew and !o.busy });
    m.add(.{ .kind = .action, .label = st.new_ticket, .right = "kinit", .action = .new_ticket, .enabled = !o.busy });
    m.add(.{ .kind = .action, .label = st.destroy, .right = "kdestroy", .action = .destroy, .enabled = snap.status == .ok and !o.busy });
    m.add(.{ .kind = .separator });
    m.add(.{ .kind = .toggle, .label = st.auto_renew, .action = .toggle_auto, .checked = o.auto_renew });
    m.add(.{ .kind = .action, .label = st.refresh, .action = .refresh });
    m.add(.{ .kind = .separator });
    m.add(.{ .kind = .action, .label = st.quit, .action = .quit });
}

// ----------------------------------------------------------------------------
// Size
// ----------------------------------------------------------------------------

pub const Row = struct { y: i32, h: i32 };

pub const Metrics = struct {
    w: i32,
    h: i32,
    rows: [max_items]Row,
    pad_x: i32,
    gap: i32,
    margin: i32,
};

pub const min_w = 210;
pub const max_w = 480;

/// Lay the model out for the font's current size.
pub fn measure(m: *const Model, f: *const text.Font) Metrics {
    const line = f.ascent() + f.descent();
    const row_h = line + 6;
    const title_h = line + 9;
    const sep_h = 7;
    const margin = 2; // black frame + bevel
    var out: Metrics = .{ .w = 0, .h = 0, .rows = undefined, .pad_x = 12, .gap = 24, .margin = margin };

    var y: i32 = margin;
    var widest: i32 = 0;
    for (m.list(), 0..) |it, i| {
        const h: i32 = switch (it.kind) {
            .title => title_h,
            .separator => sep_h,
            else => row_h,
        };
        out.rows[i] = .{ .y = y, .h = h };
        y += h;
        if (it.kind != .separator) {
            const check: i32 = if (it.kind == .toggle) line else 0;
            var w = out.pad_x * 2 + check + f.width(it.label, it.bold);
            if (it.right.len > 0) w += out.gap + f.width(it.right, false);
            widest = @max(widest, w);
        }
    }
    out.w = std.math.clamp(widest + 2 * margin, min_w, max_w);
    out.h = y + margin;
    return out;
}

/// The selectable row under pixel row `y`, if any.
pub fn itemAt(m: *const Model, mt: *const Metrics, y: i32) ?usize {
    for (m.list(), 0..) |it, i| {
        const r = mt.rows[i];
        if (y >= r.y and y < r.y + r.h) return if (it.selectable()) i else null;
    }
    return null;
}

/// The next (dir = 1) or previous (dir = -1) selectable row, wrapping.
pub fn step(m: *const Model, from: ?usize, dir: i32) ?usize {
    const n: i32 = @intCast(m.n);
    if (n == 0) return null;
    var i: i32 = if (from) |f| @intCast(f) else if (dir > 0) -1 else n;
    var tries: i32 = 0;
    while (tries < n) : (tries += 1) {
        i = @mod(i + dir, n);
        if (m.items[@intCast(i)].selectable()) return @intCast(i);
    }
    return null;
}

// ----------------------------------------------------------------------------
// Look
// ----------------------------------------------------------------------------

const col_bg: u32 = 0xffbebebe;
const col_frame: u32 = 0xff000000;
const col_light: u32 = 0xffffffff;
const col_dark: u32 = 0xff6a6a6a;
const col_title_bg: u32 = 0xff1c1c1c;
const col_title_fg: u32 = 0xffffffff;
const col_hover: u32 = 0xffeeeeee;
const col_text: u32 = 0xff000000;
const col_dim: u32 = 0xff4a4a4a;
const col_off: u32 = 0xff7c7c7c;
const col_bad: u32 = 0xff9c1010;

pub fn render(s: draw.Surface, m: *const Model, mt: *const Metrics, f: *const text.Font, hover: ?usize) void {
    draw.fillRect(s, 0, 0, s.w, s.h, col_bg);
    draw.bevel(s, 0, 0, s.w, s.h, col_frame, col_frame);
    draw.bevel(s, 1, 1, s.w - 2, s.h - 2, col_light, col_dark);

    const inner_l = mt.margin;
    const inner_w = s.w - 2 * mt.margin;
    for (m.list(), 0..) |it, i| {
        const r = mt.rows[i];
        const base = r.y + @divFloor(r.h - (f.ascent() + f.descent()), 2) + f.ascent();
        switch (it.kind) {
            .separator => {
                draw.fillRect(s, inner_l + 6, r.y + 3, inner_w - 12, 1, col_dark);
                draw.fillRect(s, inner_l + 6, r.y + 4, inner_w - 12, 1, col_light);
            },
            .title => {
                draw.fillRect(s, inner_l, r.y, inner_w, r.h, col_title_bg);
                _ = f.draw(s, inner_l + mt.pad_x, base, it.label, col_title_fg, true);
            },
            .info, .action, .toggle => {
                const hot = hover != null and hover.? == i and it.selectable();
                if (hot) {
                    draw.fillRect(s, inner_l, r.y, inner_w, r.h, col_hover);
                    draw.bevel(s, inner_l, r.y, inner_w, r.h, col_light, col_dark);
                }
                const color: u32 = if (it.bad) col_bad else if (!it.enabled and (it.kind == .action or it.kind == .toggle)) col_off else if (it.dim) col_dim else col_text;
                var x = inner_l + mt.pad_x;
                if (it.kind == .toggle) {
                    const line = f.ascent() + f.descent();
                    const box = line - 4;
                    const by = r.y + @divFloor(r.h - box, 2);
                    draw.fillRect(s, x, by, box, box, col_light);
                    draw.bevel(s, x, by, box, box, col_dark, col_light);
                    if (it.checked) {
                        const u: f32 = @as(f32, @floatFromInt(box)) / 10.0;
                        const fx: f32 = @floatFromInt(x);
                        const fy: f32 = @floatFromInt(by);
                        draw.fillPoly(s, &.{
                            .{ fx + 1.8 * u, fy + 5.2 * u }, .{ fx + 3.4 * u, fy + 4.0 * u },
                            .{ fx + 4.4 * u, fy + 5.4 * u }, .{ fx + 7.6 * u, fy + 1.6 * u },
                            .{ fx + 9.0 * u, fy + 2.8 * u }, .{ fx + 4.6 * u, fy + 8.2 * u },
                        }, col_text, 1);
                    }
                    x += line;
                }
                // The right text has priority; the label gives way to it.
                const right_w: i32 = if (it.right.len > 0) f.width(it.right, false) else 0;
                const avail = inner_w - 2 * mt.pad_x - (x - inner_l - mt.pad_x) - (if (right_w > 0) right_w + mt.gap else 0);
                const cut = f.fit(it.label, avail, it.bold);
                const w = f.draw(s, x, base, it.label[0..cut.len], color, it.bold);
                if (cut.ellipsis) _ = f.draw(s, x + w, base, "…", color, it.bold);
                if (right_w > 0) {
                    _ = f.draw(s, inner_l + inner_w - mt.pad_x - right_w, base, it.right, if (it.enabled) col_dim else col_off, false);
                }
            },
        }
    }
}

// ----------------------------------------------------------------------------
// Tests
// ----------------------------------------------------------------------------

fn countKind(m: *const Model, k: Kind) usize {
    var n: usize = 0;
    for (m.list()) |it| {
        if (it.kind == k) n += 1;
    }
    return n;
}

fn find(m: *const Model, a: Action) ?Item {
    for (m.list()) |it| {
        if (it.action == a and it.kind != .info) return it;
    }
    return null;
}

test "build: valid, renewable cache offers everything" {
    const t: i64 = 1_800_000_000;
    const snap = krb.demo(.valid, t);
    var m: Model = undefined;
    build(&m, &snap, t, .{});
    try std.testing.expectEqual(Kind.title, m.items[0].kind);
    try std.testing.expectEqualStrings("alice@EXAMPLE.ORG", m.items[1].label);
    try std.testing.expect(find(&m, .renew).?.enabled);
    try std.testing.expect(find(&m, .destroy).?.enabled);
    try std.testing.expect(find(&m, .quit) != null);
    // The realm is left out of the service names.
    var found = false;
    for (m.list()) |it| {
        if (std.mem.eql(u8, it.label, "host/files.example.org")) found = true;
    }
    try std.testing.expect(found);
}

test "build: no cache - renew and destroy are greyed out, get-new works" {
    const t: i64 = 1_800_000_000;
    const snap = krb.demo(.none, t);
    var m: Model = undefined;
    build(&m, &snap, t, .{});
    try std.testing.expect(!find(&m, .renew).?.enabled);
    try std.testing.expect(!find(&m, .destroy).?.enabled);
    try std.testing.expect(find(&m, .new_ticket).?.enabled);
}

test "build: expired ticket cannot be renewed, busy blocks the actions" {
    const t: i64 = 1_800_000_000;
    var m: Model = undefined;
    build(&m, &krb.demo(.expired, t), t, .{});
    try std.testing.expect(!find(&m, .renew).?.enabled);
    build(&m, &krb.demo(.valid, t), t, .{ .busy = true });
    try std.testing.expect(!find(&m, .renew).?.enabled);
    try std.testing.expect(!find(&m, .new_ticket).?.enabled);
}

test "build: error text and the auto-renew checkbox" {
    const t: i64 = 1_800_000_000;
    var m: Model = undefined;
    build(&m, &krb.demo(.valid, t), t, .{ .error_text = "kinit: boom", .auto_renew = true });
    var bad = false;
    for (m.list()) |it| {
        if (it.bad and std.mem.eql(u8, it.label, "kinit: boom")) bad = true;
    }
    try std.testing.expect(bad);
    try std.testing.expect(find(&m, .toggle_auto).?.checked);
}

test "build: lots of tickets are cut off with a count" {
    const t: i64 = 1_800_000_000;
    var snap = krb.demo(.valid, t);
    var i: usize = 0;
    while (i < 20) : (i += 1) {
        var cr: krb.Cred = .{ .start = t - 100, .end = t + 3000 };
        cr.server.set("host/x.example.org@EXAMPLE.ORG");
        snap.n = @min(snap.n + 1, krb.max_creds);
        snap.creds[snap.n - 1] = cr;
    }
    var m: Model = undefined;
    build(&m, &snap, t, .{ .strings = &en, .german = false });
    try std.testing.expect(m.n <= max_items);
    var more = false;
    for (m.list()) |it| {
        if (std.mem.startsWith(u8, it.label, "… and ")) more = true;
    }
    try std.testing.expect(more);
}

test "step skips what cannot be selected and wraps" {
    const t: i64 = 1_800_000_000;
    var m: Model = undefined;
    build(&m, &krb.demo(.none, t), t, .{});
    const first = step(&m, null, 1).?;
    try std.testing.expect(m.items[first].selectable());
    try std.testing.expectEqual(Action.new_ticket, m.items[first].action); // renew is off
    const last = step(&m, null, -1).?;
    try std.testing.expectEqual(Action.quit, m.items[last].action);
    try std.testing.expectEqual(first, step(&m, last, 1).?);
}

test "measure and render with a real font" {
    var f = text.openDefault(null) catch return error.SkipZigTest;
    defer f.close();
    f.setSize(13);
    const t: i64 = 1_800_000_000;
    var m: Model = undefined;
    build(&m, &krb.demo(.valid, t), t, .{});
    const mt = measure(&m, &f);
    try std.testing.expect(mt.w >= min_w and mt.w <= max_w and mt.h > 100);
    // Rows are contiguous and inside the menu.
    var y = mt.margin;
    for (0..m.n) |i| {
        try std.testing.expectEqual(y, mt.rows[i].y);
        y += mt.rows[i].h;
    }
    try std.testing.expectEqual(y + mt.margin, mt.h);

    const px = try std.testing.allocator.alloc(u32, @intCast(mt.w * mt.h));
    defer std.testing.allocator.free(px);
    const s = draw.Surface.init(px, mt.w, mt.h);
    render(s, &m, &mt, &f, step(&m, null, 1));
    for (px) |p| try std.testing.expectEqual(@as(u32, 0xff), p >> 24);
    // itemAt finds the Quit row at its middle, nothing on a separator.
    const q = step(&m, null, -1).?;
    try std.testing.expectEqual(@as(?usize, q), itemAt(&m, &mt, mt.rows[q].y + 3));
    try std.testing.expectEqual(@as(?usize, null), itemAt(&m, &mt, 0));
}
