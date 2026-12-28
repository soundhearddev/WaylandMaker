// SPDX-License-Identifier: GPL-3.0
//
// The key bindings the compositor will actually have, for the read-only
// "Keyboard Shortcut Preferences" page: wmaker-wl's shipped defaults, then
// the user's `bind("..", "..")` and `unbind("..")` lines on top, with the same
// rule the compositor uses (a `bind` replaces a default on the same key
// combination, `unbind` removes one). Editing is not here yet (docs/TODO.md): this only
// shows what is in effect, and which entries come from the user's file.

const std = @import("std");
const xkb = @import("xkbcommon");

/// In which window layout a binding is active: `bind(keys, cmd, { layout = "classic" })`
/// (config.zig `BindLayout`, the same rule).
pub const Layout = enum {
    both,
    scrolling,
    classic,

    /// Are the two ever active together?
    pub fn overlaps(a: Layout, b: Layout) bool {
        return a == .both or b == .both or a == b;
    }

    /// What a `both` bind keeps after `taken` is taken away from it.
    pub fn rest(taken: Layout) Layout {
        return switch (taken) {
            .classic => .scrolling,
            .scrolling => .classic,
            .both => .both,
        };
    }

    pub fn active(l: Layout, in: Layout) bool {
        return l == .both or l == in;
    }

    pub fn label(l: Layout) [:0]const u8 {
        return switch (l) {
            .both => "both",
            .scrolling => "scrolling",
            .classic => "classic",
        };
    }
};

pub const Entry = struct {
    /// As written in the file: "Super+Shift+e".
    combo: []const u8,
    /// The second argument of bind(): "exit", "spawn foot -e htop".
    action: []const u8,
    /// Comes from the user's config.lua (new, or replacing a default).
    user: bool,
    /// The layout it is active in (the table of bind()'s third argument).
    layout: Layout = .both,
};

/// The layout an argument of `bind` / `unbind` names: `{ layout = "classic" }`
/// or just `"classic"`. null for what this window cannot read.
pub fn scopeOf(a: std.mem.Allocator, raw: []const u8) !?Layout {
    const t = std.mem.trim(u8, raw, " \t");
    if (t.len >= 2 and t[0] == '{') {
        if (lualine.tableLen(t) != t.len) return null;
        var inner = std.mem.trim(u8, t[1 .. t.len - 1], " \t");
        if (inner.len > 0 and inner[inner.len - 1] == ',') inner = std.mem.trim(u8, inner[0 .. inner.len - 1], " \t");
        const asg = lualine.assignment(inner) orelse return null;
        if (!std.mem.eql(u8, asg.key, "layout")) return null;
        const name = (try lualine.unquote(a, asg.value)) orelse return null;
        return std.meta.stringToEnum(Layout, name);
    }
    const name = (try lualine.unquote(a, t)) orelse return null;
    return std.meta.stringToEnum(Layout, name);
}

/// Can `scopeOf` read it (without an allocator at hand)?
fn scopeReadable(raw: []const u8) bool {
    // Room for the list `unquote` grows (its first step alone is over 128 bytes).
    var buf: [512]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&buf);
    const r = scopeOf(fba.allocator(), raw) catch return false;
    return r != null;
}

/// ` , { layout = "classic" }` for a bind limited to a layout, else nothing.
fn scopeText(l: Layout) []const u8 {
    return switch (l) {
        .both => "",
        .scrolling => ", { layout = \"scrolling\" }",
        .classic => ", { layout = \"classic\" }",
    };
}

/// "Shift+Super+E" and "super+shift+e" are the same key combination: the
/// modifiers as a sorted lower-case set, then the key. The compositor
/// compares parsed modifier bits and keysyms; this is the text equivalent.
/// Returned string lives in `a`.
pub fn normalize(a: std.mem.Allocator, combo: []const u8) ![]u8 {
    const s = std.mem.trim(u8, combo, " \t");

    // "Super++" is Super and the plus key.
    var key: []const u8 = s;
    var mods_part: []const u8 = "";
    if (std.mem.endsWith(u8, s, "++")) {
        key = "plus";
        mods_part = s[0 .. s.len - 2];
    } else if (std.mem.lastIndexOfScalar(u8, s, '+')) |i| {
        mods_part = s[0..i];
        key = std.mem.trim(u8, s[i + 1 ..], " \t");
    }

    var mods: [8][]const u8 = undefined;
    var n: usize = 0;
    var it = std.mem.splitScalar(u8, mods_part, '+');
    while (it.next()) |raw| {
        const t = std.mem.trim(u8, raw, " \t");
        if (t.len == 0 or n == mods.len) continue;
        mods[n] = modName(t);
        n += 1;
    }
    std.mem.sort([]const u8, mods[0..n], {}, lessStr);

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    for (mods[0..n]) |m| {
        for (m) |ch| try out.append(a, std.ascii.toLower(ch));
        try out.append(a, '+');
    }
    for (key) |ch| try out.append(a, std.ascii.toLower(ch));
    return out.toOwnedSlice(a);
}

fn lessStr(_: void, x: []const u8, y: []const u8) bool {
    return std.mem.lessThan(u8, x, y);
}

/// Canonical name of a modifier token. Unknown tokens are returned as they
/// are (and lower-cased by the caller): they just never match anything.
fn modName(t: []const u8) []const u8 {
    const eq = std.ascii.eqlIgnoreCase;
    if (eq(t, "super") or eq(t, "mod4") or eq(t, "logo")) return "super";
    if (eq(t, "shift")) return "shift";
    if (eq(t, "ctrl") or eq(t, "control")) return "ctrl";
    if (eq(t, "alt") or eq(t, "mod1")) return "alt";
    if (eq(t, "mod3")) return "mod3";
    if (eq(t, "mod5") or eq(t, "altgr")) return "mod5";
    return t;
}

const lualine = @import("lualine.zig");

const Builder = struct {
    a: std.mem.Allocator,
    list: std.ArrayList(Entry) = .empty,
    /// normalised combo of list[i]
    norm: std.ArrayList([]u8) = .empty,

    fn find(b: *const Builder, n: []const u8) ?usize {
        for (b.norm.items, 0..) |m, i| {
            if (std.mem.eql(u8, m, n)) return i;
        }
        return null;
    }

    fn add(b: *Builder, combo_text: []const u8, action_text: []const u8, layout: Layout, user: bool) !void {
        const combo = std.mem.trim(u8, combo_text, " \t");
        const action = std.mem.trim(u8, action_text, " \t");
        if (combo.len == 0 or action.len == 0) return;

        const n = try normalize(b.a, combo);
        const entry: Entry = .{
            .combo = try b.a.dupe(u8, combo),
            .action = try b.a.dupe(u8, action),
            .user = user,
            .layout = layout,
        };
        // The compositor's rule: a later bind replaces an earlier one where
        // both are active (a `classic` bind takes `classic` from a `both`
        // one and leaves a `scrolling` one alone). A replacement keeps the
        // place of the entry it replaces.
        const at = b.take(n, layout);
        if (at) |i| {
            try b.list.insert(b.a, i, entry);
            try b.norm.insert(b.a, i, n);
        } else {
            try b.list.append(b.a, entry);
            try b.norm.append(b.a, n);
        }
    }

    /// Take `layout` away from the entries on the combination `n`; the index
    /// of the first one that went.
    fn take(b: *Builder, n: []const u8, layout: Layout) ?usize {
        var first: ?usize = null;
        var i: usize = 0;
        while (i < b.list.items.len) {
            if (std.mem.eql(u8, b.norm.items[i], n) and b.list.items[i].layout.overlaps(layout)) {
                if (b.list.items[i].layout == .both and layout != .both) {
                    b.list.items[i].layout = layout.rest();
                    i += 1;
                } else {
                    if (first == null) first = i;
                    _ = b.list.orderedRemove(i);
                    _ = b.norm.orderedRemove(i);
                }
            } else i += 1;
        }
        return first;
    }

    fn remove(b: *Builder, combo_text: []const u8, layout: Layout) !void {
        const combo = std.mem.trim(u8, combo_text, " \t");
        if (combo.len == 0) return;
        _ = b.take(try normalize(b.a, combo), layout);
    }

    /// `bind("combo", "action"[, scope])` and `unbind("combo"[, scope])` lines.
    /// A loop that makes binds is not a line wlprefs can read: those binds are
    /// missing from the list (and are left alone in the file).
    fn feed(b: *Builder, text: []const u8, user: bool) !void {
        var lex: lualine.Lexer = .{};
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |raw| {
            const c = lualine.code(&lex, raw) orelse continue;
            const call = lualine.call(c.body) orelse continue;
            if (std.mem.eql(u8, call.name, "bind") and (call.n == 2 or call.n == 3)) {
                const combo = (try lualine.unquote(b.a, call.args[0])) orelse continue;
                const action = (try lualine.unquote(b.a, call.args[1])) orelse continue;
                const layout: Layout = if (call.n == 3) (try scopeOf(b.a, call.args[2])) orelse continue else .both;
                try b.add(combo, action, layout, user);
            } else if (std.mem.eql(u8, call.name, "unbind") and (call.n == 1 or call.n == 2)) {
                const combo = (try lualine.unquote(b.a, call.args[0])) orelse continue;
                const layout: Layout = if (call.n == 2) (try scopeOf(b.a, call.args[1])) orelse continue else .both;
                try b.remove(combo, layout);
            }
        }
    }
};

/// How many lines of `text` make key bindings in a way this window cannot
/// read: a loop (`for i = 1, 9 do bind(...) end`), a call with computed
/// arguments, two statements on one line. The compositor has those binds; the
/// list on the page cannot show them, so the page says how many lines there are.
pub fn computedBindLines(text: []const u8) usize {
    var lex: lualine.Lexer = .{};
    var n: usize = 0;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const c = lualine.codeAny(&lex, raw) orelse continue;
        if (!lualine.callsFunction(c.body, "bind") and !lualine.callsFunction(c.body, "unbind")) continue;
        // A plain `bind("a", "b")` / `unbind("a")` is what the list shows.
        if (lualine.call(c.body)) |call| {
            const plain_bind = std.mem.eql(u8, call.name, "bind") and
                (call.n == 2 or (call.n == 3 and scopeReadable(call.args[2])));
            const plain_unbind = std.mem.eql(u8, call.name, "unbind") and
                (call.n == 1 or (call.n == 2 and scopeReadable(call.args[1])));
            if (plain_bind or plain_unbind) continue;
        }
        n += 1;
    }
    return n;
}

/// The bindings in effect, in the order the compositor reads them. All
/// strings live in `a` (use an arena).
pub fn effective(a: std.mem.Allocator, defaults: []const u8, user: []const u8) ![]Entry {
    var b: Builder = .{ .a = a };
    try b.feed(defaults, false);
    try b.feed(user, true);
    return b.list.toOwnedSlice(a);
}

// ----------------------------------------------------------------------------
// Editing: from a list of bindings back to config.lua lines
// ----------------------------------------------------------------------------

extern fn xkb_utf32_to_keysym(ucs: u32) u32;

/// Is `name` a key the compositor can resolve? The same lookup as its
/// config.zig: a keysym name (case-insensitive as a fallback) or one
/// character written as itself.
pub fn keyKnown(a: std.mem.Allocator, name: []const u8) bool {
    if (name.len == 0) return false;
    const z = a.dupeZ(u8, name) catch return false;
    defer a.free(z);
    if (xkb.Keysym.fromName(z, .no_flags) != .NoSymbol) return true;
    if (xkb.Keysym.fromName(z, .case_insensitive) != .NoSymbol) return true;
    const n = std.unicode.utf8ByteSequenceLength(name[0]) catch return false;
    if (n != name.len) return false;
    const cp = std.unicode.utf8Decode(name) catch return false;
    return xkb_utf32_to_keysym(cp) != 0;
}

/// Why `combo` cannot be a key combination, or null if it can.
pub fn comboProblem(a: std.mem.Allocator, combo: []const u8) ?[]const u8 {
    const t = std.mem.trim(u8, combo, " \t");
    if (t.len == 0) return "Keys: empty";
    if (std.mem.indexOfScalar(u8, t, ',') != null) return "Keys: a comma is not allowed";

    var key: []const u8 = t;
    var mods_part: []const u8 = "";
    if (std.mem.endsWith(u8, t, "++")) {
        key = "plus";
        mods_part = t[0 .. t.len - 2];
    } else if (std.mem.lastIndexOfScalar(u8, t, '+')) |i| {
        mods_part = t[0..i];
        key = std.mem.trim(u8, t[i + 1 ..], " \t");
    }
    var it = std.mem.splitScalar(u8, mods_part, '+');
    while (it.next()) |raw| {
        const m = std.mem.trim(u8, raw, " \t");
        if (m.len == 0) {
            if (mods_part.len == 0) continue;
            return "Keys: empty modifier";
        }
        const known = std.mem.eql(u8, modName(m), "super") or std.mem.eql(u8, modName(m), "shift") or
            std.mem.eql(u8, modName(m), "ctrl") or std.mem.eql(u8, modName(m), "alt") or
            std.mem.eql(u8, modName(m), "mod3") or std.mem.eql(u8, modName(m), "mod5");
        if (!known) return "Keys: unknown modifier (Super, Ctrl, Alt, Shift)";
    }
    if (!keyKnown(a, key)) return "Keys: unknown key name";
    return null;
}

/// What `list` binds `norm` to in `layout`: the action of the entry that is
/// active there.
fn actionIn(list: []const Entry, norms: []const []u8, norm: []const u8, layout: Layout) ?[]const u8 {
    for (list, 0..) |e, i| {
        if (e.layout.active(layout) and std.mem.eql(u8, norms[i], norm)) return e.action;
    }
    return null;
}

fn normsOf(a: std.mem.Allocator, list: []const Entry) ![][]u8 {
    const out = try a.alloc([]u8, list.len);
    for (list, 0..) |e, i| out[i] = try normalize(a, e.combo);
    return out;
}

fn sameAction(x: ?[]const u8, y: ?[]const u8) bool {
    if (x == null or y == null) return x == null and y == null;
    return std.mem.eql(u8, x.?, y.?);
}

/// The `bind(..)` / `unbind(..)` lines that turn the shipped defaults into
/// `list`: a line for every entry that is new or different, an `unbind` for
/// every default that is gone. Entries equal to a default need no line.
///
/// Per key combination the two layouts are looked at one by one: when both
/// end up with the same action one plain line says it, else a line per layout
/// that differs from the default, with `{ layout = ... }`.
pub fn userLines(a: std.mem.Allocator, defaults: []const u8, list: []const Entry) ![]const []const u8 {
    const def = try effective(a, defaults, "");
    const dn = try normsOf(a, def);
    const wn = try normsOf(a, list);

    var unbinds: std.ArrayList([]const u8) = .empty;
    var binds_: std.ArrayList([]const u8) = .empty;
    const layouts = [_]Layout{ .scrolling, .classic };

    // Defaults that are gone, in a layout or altogether.
    var seen: std.ArrayList([]const u8) = .empty;
    for (def, 0..) |d, i| {
        const n = dn[i];
        var dup = false;
        for (seen.items) |x| if (std.mem.eql(u8, x, n)) {
            dup = true;
        };
        if (dup) continue;
        try seen.append(a, n);

        const w_s = actionIn(list, wn, n, .scrolling);
        const w_c = actionIn(list, wn, n, .classic);
        const d_s = actionIn(def, dn, n, .scrolling);
        const d_c = actionIn(def, dn, n, .classic);
        if (w_s == null and w_c == null) {
            try unbinds.append(a, try std.fmt.allocPrint(a, "unbind({s})", .{try lualine.quote(a, d.combo)}));
            continue;
        }
        const dl = [_]?[]const u8{ d_s, d_c };
        const wl = [_]?[]const u8{ w_s, w_c };
        for (layouts, 0..) |l, k| {
            if (wl[k] == null and dl[k] != null) {
                try unbinds.append(a, try std.fmt.allocPrint(a, "unbind({s}{s})", .{ try lualine.quote(a, d.combo), scopeText(l) }));
            }
        }
    }

    // New or changed entries.
    var done: std.ArrayList([]const u8) = .empty;
    for (list, 0..) |e, i| {
        const n = wn[i];
        var dup = false;
        for (done.items) |x| if (std.mem.eql(u8, x, n)) {
            dup = true;
        };
        if (dup) continue;
        try done.append(a, n);

        const w_s = actionIn(list, wn, n, .scrolling);
        const w_c = actionIn(list, wn, n, .classic);
        const d_s = actionIn(def, dn, n, .scrolling);
        const d_c = actionIn(def, dn, n, .classic);
        if (w_s != null and w_c != null and std.mem.eql(u8, w_s.?, w_c.?)) {
            if (!(sameAction(w_s, d_s) and sameAction(w_c, d_c))) {
                try binds_.append(a, try std.fmt.allocPrint(a, "bind({s}, {s})", .{ try lualine.quote(a, e.combo), try lualine.quote(a, w_s.?) }));
            }
            continue;
        }
        const dl = [_]?[]const u8{ d_s, d_c };
        const wl = [_]?[]const u8{ w_s, w_c };
        for (layouts, 0..) |l, k| {
            const act = wl[k] orelse continue;
            if (sameAction(act, dl[k])) continue;
            try binds_.append(a, try std.fmt.allocPrint(a, "bind({s}, {s}{s})", .{ try lualine.quote(a, e.combo), try lualine.quote(a, act), scopeText(l) }));
        }
    }

    try unbinds.appendSlice(a, binds_.items);
    return unbinds.toOwnedSlice(a);
}

/// What a `bind`/`unbind` statement means, as a string: the same key
/// combination (modifier order and case do not matter) with the same action
/// gives the same string. null if `call` is not a bind or unbind that
/// wlprefs can read.
fn statementKey(a: std.mem.Allocator, call: lualine.Call) !?[]u8 {
    if (std.mem.eql(u8, call.name, "bind") and (call.n == 2 or call.n == 3)) {
        const combo = (try lualine.unquote(a, call.args[0])) orelse return null;
        const action = (try lualine.unquote(a, call.args[1])) orelse return null;
        const layout: Layout = if (call.n == 3) (try scopeOf(a, call.args[2])) orelse return null else .both;
        return try std.fmt.allocPrint(a, "b:{s}\x00{s}\x00{s}", .{ try normalize(a, combo), std.mem.trim(u8, action, " \t"), layout.label() });
    }
    if (std.mem.eql(u8, call.name, "unbind") and (call.n == 1 or call.n == 2)) {
        const combo = (try lualine.unquote(a, call.args[0])) orelse return null;
        const layout: Layout = if (call.n == 2) (try scopeOf(a, call.args[1])) orelse return null else .both;
        return try std.fmt.allocPrint(a, "u:{s}\x00{s}", .{ try normalize(a, combo), layout.label() });
    }
    return null;
}

/// Make the plain `bind(..)`/`unbind(..)` lines of `text` say what `lines`
/// say, and touch as little as possible to get there:
///
///  * a line that is already one of `lines` (same combination, same action;
///    spacing, quotes and a comment behind it do not matter) stays exactly
///    where and as it is;
///  * an old line that is not wanted any more is dropped;
///  * a wanted line that is not there yet is added: where the first dropped
///    line was, else behind the last bind line there is, else at the end of
///    the file under a heading.
///
/// Everything else in the file -- loops that make binds, comments, other
/// settings -- is untouched. Result owned by the caller.
pub fn rewriteUserLines(gpa: std.mem.Allocator, text: []const u8, lines: []const []const u8) ![]u8 {
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    const a = scratch.allocator();

    // What each wanted line means, and whether an old line already says it.
    const wanted = try a.alloc(?[]u8, lines.len);
    for (lines, 0..) |l, i| {
        var lex: lualine.Lexer = .{};
        wanted[i] = null;
        const c = lualine.code(&lex, l) orelse continue;
        const call = lualine.call(c.body) orelse continue;
        wanted[i] = try statementKey(a, call);
    }
    const present = try a.alloc(bool, lines.len);
    @memset(present, false);

    var kept: std.ArrayList([]const u8) = .empty;
    defer kept.deinit(gpa);
    var insert_at: ?usize = null; // where the first dropped line was
    var after_last: ?usize = null; // behind the last bind line that stayed

    var lex: lualine.Lexer = .{};
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |raw| {
        if (lualine.code(&lex, raw)) |c| {
            if (lualine.call(c.body)) |call| {
                if (std.mem.eql(u8, call.name, "bind") or std.mem.eql(u8, call.name, "unbind")) {
                    var stays = false;
                    if (try statementKey(a, call)) |key| {
                        for (wanted, 0..) |w, i| {
                            if (!present[i] and w != null and std.mem.eql(u8, w.?, key)) {
                                present[i] = true;
                                stays = true;
                                break;
                            }
                        }
                    }
                    if (stays) {
                        try kept.append(gpa, raw);
                        after_last = kept.items.len;
                    } else if (insert_at == null) {
                        insert_at = kept.items.len;
                    }
                    continue;
                }
            }
        }
        try kept.append(gpa, raw);
    }

    // A file ending in a newline splits into a final empty piece: keep it last.
    var trailing_nl = false;
    if (kept.items.len > 0 and kept.items[kept.items.len - 1].len == 0 and text.len > 0 and text[text.len - 1] == '\n') {
        _ = kept.pop();
        trailing_nl = true;
    }

    var missing: usize = 0;
    for (lines, 0..) |_, i| {
        if (!present[i]) missing += 1;
    }

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);

    const at = @min(insert_at orelse after_last orelse kept.items.len, kept.items.len);
    const heading = insert_at == null and after_last == null and missing > 0;
    var first = true;
    const Join = struct {
        fn piece(o: *std.ArrayList(u8), g: std.mem.Allocator, f: *bool, s_: []const u8) !void {
            if (!f.*) try o.append(g, '\n');
            f.* = false;
            try o.appendSlice(g, s_);
        }
    };
    for (kept.items[0..at]) |p| try Join.piece(&out, gpa, &first, p);
    if (heading) {
        try Join.piece(&out, gpa, &first, "");
        try Join.piece(&out, gpa, &first, "-- ---- key bindings (set by wlprefs) ----");
    }
    for (lines, 0..) |l, i| {
        if (!present[i]) try Join.piece(&out, gpa, &first, l);
    }
    for (kept.items[at..]) |p| try Join.piece(&out, gpa, &first, p);

    if (trailing_nl or heading) try out.append(gpa, '\n');
    return out.toOwnedSlice(gpa);
}

/// Same list (same combinations with the same actions in the same layouts),
/// order aside?
pub fn sameList(a: std.mem.Allocator, x: []const Entry, y: []const Entry) !bool {
    if (x.len != y.len) return false;
    for (x) |e| {
        const en = try normalize(a, e.combo);
        var found = false;
        for (y) |f| {
            if (e.layout == f.layout and std.mem.eql(u8, en, try normalize(a, f.combo)) and std.mem.eql(u8, e.action, f.action)) {
                found = true;
                break;
            }
        }
        if (!found) return false;
    }
    return true;
}

// ----------------------------------------------------------------------------
// Tests
// ----------------------------------------------------------------------------

test "normalize: modifier order, case and aliases do not matter" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const x = try normalize(a, "Super+Shift+e");
    const y = try normalize(a, "shift + MOD4 + E");
    const z = try normalize(a, "Logo+Shift+e");
    try std.testing.expectEqualStrings("shift+super+e", x);
    try std.testing.expectEqualStrings(x, y);
    try std.testing.expectEqualStrings(x, z);
    // Different key or different modifier set: different combination.
    try std.testing.expect(!std.mem.eql(u8, x, try normalize(a, "Super+e")));
    try std.testing.expect(!std.mem.eql(u8, x, try normalize(a, "Super+Shift+q")));
    // No modifier at all.
    try std.testing.expectEqualStrings("print", try normalize(a, "Print"));
    // The plus key.
    try std.testing.expectEqualStrings("super+plus", try normalize(a, "Super++"));
}

test "effective: defaults, then the user's replace, add and remove" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const defaults =
        \\-- comment
        \\bind("Super+Return",       "spawn_terminal")
        \\bind("Super+q",            "close")
        \\bind("Super+Shift+e",      "exit")   -- trailing comment
        \\gap = 8
    ;
    const user =
        \\bind("shift+super+E", "shell notify-send bye")
        \\unbind("Super+q")
        \\bind("Super+x", "focus_left")
        \\bind("Super+Return", "spawn foot")
    ;
    const list = try effective(a, defaults, user);
    try std.testing.expectEqual(@as(usize, 3), list.len);

    // Super+Return replaced in place by the user's.
    try std.testing.expectEqualStrings("Super+Return", list[0].combo);
    try std.testing.expectEqualStrings("spawn foot", list[0].action);
    try std.testing.expect(list[0].user);
    // Super+q is gone; the replaced exit bind kept its place.
    try std.testing.expectEqualStrings("shift+super+E", list[1].combo);
    try std.testing.expectEqualStrings("shell notify-send bye", list[1].action);
    try std.testing.expect(list[1].user);
    // A new one is appended.
    try std.testing.expectEqualStrings("Super+x", list[2].combo);
}

test "effective: strings of every kind, malformed and computed lines are skipped" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const list = try effective(arena.allocator(),
        \\bind("Super+m", "shell echo a, b")
        \\bind('Super+n', [[shell echo "x"]])
        \\bind("nocomma")
        \\bind("", "close")
        \\bind("Super+z", "")
        \\unbind()
        \\bind("Super+k","focus_up")
        \\for i = 1, 9 do bind("Super+" .. i, "workspace " .. i) end
        \\--[[
        \\bind("Super+c", "close")
        \\]]
        \\-- bind("Super+d", "close")
    , "");
    try std.testing.expectEqual(@as(usize, 3), list.len);
    try std.testing.expectEqualStrings("shell echo a, b", list[0].action);
    try std.testing.expectEqualStrings("shell echo \"x\"", list[1].action);
    try std.testing.expectEqualStrings("Super+k", list[2].combo);
    try std.testing.expect(!list[0].user);
}

test "effective: the shipped default config yields a plausible list" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const list = try effective(arena.allocator(), @import("settings.zig").default_config_text, "");
    try std.testing.expect(list.len > 20);
    var found_close = false;
    for (list) |e| {
        try std.testing.expect(!e.user);
        if (std.mem.eql(u8, e.combo, "Super+q") and std.mem.eql(u8, e.action, "close")) found_close = true;
    }
    try std.testing.expect(found_close);
}

test "keyKnown and comboProblem" {
    const a = std.testing.allocator;
    try std.testing.expect(keyKnown(a, "Return"));
    try std.testing.expect(keyKnown(a, "q"));
    try std.testing.expect(keyKnown(a, "udiaeresis"));
    try std.testing.expect(keyKnown(a, "ü"));
    try std.testing.expect(!keyKnown(a, "Bogus_Key"));
    try std.testing.expect(!keyKnown(a, ""));
    try std.testing.expect(!keyKnown(a, "üü"));

    try std.testing.expect(comboProblem(a, "Super+q") == null);
    try std.testing.expect(comboProblem(a, "Super+Shift+ü") == null);
    try std.testing.expect(comboProblem(a, "Ctrl+Alt+Delete") == null);
    try std.testing.expect(comboProblem(a, "Print") == null);
    try std.testing.expect(comboProblem(a, "Super++") == null);
    try std.testing.expect(comboProblem(a, "") != null);
    try std.testing.expect(comboProblem(a, "Super+") != null);
    try std.testing.expect(comboProblem(a, "Hyper+q") != null);
    try std.testing.expect(comboProblem(a, "Super+q, close") != null);
    try std.testing.expect(comboProblem(a, "Super+Nonsense") != null);
}

test "userLines: nothing for the defaults, bind for new and changed, unbind for removed" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const defaults =
        \\bind("Super+Return", "spawn_terminal")
        \\bind("Super+q", "close")
        \\bind("Super+h", "focus_left")
    ;
    const unchanged = try effective(a, defaults, "");
    const none = try userLines(a, defaults, unchanged);
    try std.testing.expectEqual(@as(usize, 0), none.len);

    // Same keys, different spelling and order: still no lines.
    const respelled = [_]Entry{
        .{ .combo = "super+h", .action = "focus_left", .user = false },
        .{ .combo = "Mod4+q", .action = "close", .user = false },
        .{ .combo = "Super+Return", .action = "spawn_terminal", .user = false },
    };
    try std.testing.expectEqual(@as(usize, 0), (try userLines(a, defaults, &respelled)).len);

    // q removed, h changed, a new one (with quotes in the action).
    const edited = [_]Entry{
        .{ .combo = "Super+Return", .action = "spawn_terminal", .user = false },
        .{ .combo = "Super+h", .action = "focus_right", .user = true },
        .{ .combo = "Super+x", .action = "shell notify-send \"hi\"", .user = true },
    };
    const lines = try userLines(a, defaults, &edited);
    try std.testing.expectEqual(@as(usize, 3), lines.len);
    try std.testing.expectEqualStrings("unbind(\"Super+q\")", lines[0]);
    try std.testing.expectEqualStrings("bind(\"Super+h\", \"focus_right\")", lines[1]);
    try std.testing.expectEqualStrings("bind(\"Super+x\", \"shell notify-send \\\"hi\\\"\")", lines[2]);

    // And the compositor's own rule turns that back into the same list.
    var text: std.ArrayList(u8) = .empty;
    for (lines) |l| {
        try text.appendSlice(a, l);
        try text.append(a, '\n');
    }
    const back = try effective(a, defaults, text.items);
    try std.testing.expect(try sameList(a, back, &edited));
}

test "rewriteUserLines replaces the bind lines where the first one was" {
    const gpa = std.testing.allocator;
    const text =
        \\-- my config
        \\gap = 8
        \\bind("Super+x", "close")
        \\terminal = "foot"
        \\unbind("Super+q")
        \\bind("Super+y", "exit")
        \\-- end
        \\
    ;
    const out = try rewriteUserLines(gpa, text, &.{ "bind(\"Super+z\", \"minimize\")", "unbind(\"Super+h\")" });
    defer gpa.free(out);
    try std.testing.expectEqualStrings(
        \\-- my config
        \\gap = 8
        \\bind("Super+z", "minimize")
        \\unbind("Super+h")
        \\terminal = "foot"
        \\-- end
        \\
    , out);
}

test "rewriteUserLines: no old bind lines -> a block at the end; no new lines -> they vanish" {
    const gpa = std.testing.allocator;
    const a = try rewriteUserLines(gpa, "gap = 8\n", &.{"bind(\"Super+z\", \"minimize\")"});
    defer gpa.free(a);
    try std.testing.expectEqualStrings("gap = 8\n\n-- ---- key bindings (set by wlprefs) ----\nbind(\"Super+z\", \"minimize\")\n", a);

    const b = try rewriteUserLines(gpa, "gap = 8\nbind(\"Super+x\", \"close\")\n", &.{});
    defer gpa.free(b);
    try std.testing.expectEqualStrings("gap = 8\n", b);

    // Nothing to write into a file without bindings: unchanged, byte for byte.
    const c = try rewriteUserLines(gpa, "gap = 8", &.{});
    defer gpa.free(c);
    try std.testing.expectEqualStrings("gap = 8", c);

    // Empty file.
    const d = try rewriteUserLines(gpa, "", &.{"bind(\"Super+z\", \"minimize\")"});
    defer gpa.free(d);
    try std.testing.expect(std.mem.indexOf(u8, d, "bind(\"Super+z\", \"minimize\")\n") != null);

    // A commented-out bind line, a loop and a block comment are not bind lines.
    const e = try rewriteUserLines(gpa,
        \\-- bind("Super+x", "close")
        \\for i = 1, 3 do bind("Super+" .. i, "workspace " .. i) end
        \\--[[
        \\bind("Super+c", "close")
        \\]]
        \\
    , &.{"bind(\"Super+y\", \"exit\")"});
    defer gpa.free(e);
    try std.testing.expect(std.mem.startsWith(u8, e, "-- bind(\"Super+x\", \"close\")\nfor i = 1, 3 do"));
    try std.testing.expect(std.mem.indexOf(u8, e, "--[[\nbind(\"Super+c\", \"close\")\n]]\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, e, "bind(\"Super+y\", \"exit\")\n") != null);
}

test "rewriteUserLines leaves the lines that are still wanted exactly where and as they are" {
    const gpa = std.testing.allocator;
    const text =
        \\-- keys
        \\bind( "shift + Super+x" , 'close' )   -- my favourite
        \\gap = 8
        \\bind("Super+old", "exit")
        \\for i = 1, 3 do bind("Super+" .. i, "workspace " .. i) end
        \\bind("Super+x", "close")
        \\unbind("Super+q")
        \\-- end
        \\
    ;
    // Wanted: the first bind (same combination, other spelling), the unbind;
    // new: Super+n. Gone: Super+old; the second identical bind is a duplicate.
    const out = try rewriteUserLines(gpa, text, &.{
        "bind(\"Super+Shift+x\", \"close\")",
        "unbind(\"Super+q\")",
        "bind(\"Super+n\", \"spawn_terminal\")",
    });
    defer gpa.free(out);
    try std.testing.expectEqualStrings(
        \\-- keys
        \\bind( "shift + Super+x" , 'close' )   -- my favourite
        \\gap = 8
        \\bind("Super+n", "spawn_terminal")
        \\for i = 1, 3 do bind("Super+" .. i, "workspace " .. i) end
        \\unbind("Super+q")
        \\-- end
        \\
    , out);

    // Nothing changed: byte for byte the same file.
    const same = try rewriteUserLines(gpa, "bind(\"Super+x\", \"close\")\ngap = 8\n", &.{"bind(\"super+X\", \"close\")"});
    defer gpa.free(same);
    try std.testing.expectEqualStrings("bind(\"Super+x\", \"close\")\ngap = 8\n", same);

    // A new line goes behind the last bind that stayed, not to the end of the file.
    const added = try rewriteUserLines(gpa, "bind(\"Super+x\", \"close\")\ngap = 8\n", &.{ "bind(\"Super+x\", \"close\")", "bind(\"Super+n\", \"exit\")" });
    defer gpa.free(added);
    try std.testing.expectEqualStrings("bind(\"Super+x\", \"close\")\nbind(\"Super+n\", \"exit\")\ngap = 8\n", added);

    // Same key, other action: the old line goes, the new one takes its place.
    const changed = try rewriteUserLines(gpa, "bind(\"Super+x\", \"close\")\ngap = 8\n", &.{"bind(\"Super+x\", \"exit\")"});
    defer gpa.free(changed);
    try std.testing.expectEqualStrings("bind(\"Super+x\", \"exit\")\ngap = 8\n", changed);
}

test "computedBindLines counts what the list cannot show" {
    const text =
        \\bind("Super+a", "close")
        \\unbind("Super+q")
        \\for i = 1, 9 do bind("Super+" .. i, "workspace " .. i) end
        \\local function mybind(k) end
        \\bind("Super+b", "x"); bind("Super+c", "y")
        \\-- bind("Super+d", "z")
        \\--[[
        \\for i = 1, 3 do bind(i, i) end
        \\]]
        \\terminal = "my bind(x)"
        \\bind("Super+" .. "e", "close")
    ;
    try std.testing.expectEqual(@as(usize, 3), computedBindLines(text));
    try std.testing.expectEqual(@as(usize, 0), computedBindLines("bind(\"a\", \"b\")\n"));
}

test "sameList ignores order and key spelling" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const x = [_]Entry{ .{ .combo = "Super+a", .action = "close", .user = false }, .{ .combo = "Super+b", .action = "exit", .user = false } };
    const y = [_]Entry{ .{ .combo = "mod4+B", .action = "exit", .user = true }, .{ .combo = "super+a", .action = "close", .user = true } };
    try std.testing.expect(try sameList(a, &x, &y));
    const z = [_]Entry{ .{ .combo = "Super+a", .action = "close", .user = false }, .{ .combo = "Super+b", .action = "close", .user = false } };
    try std.testing.expect(!(try sameList(a, &x, &z)));
    try std.testing.expect(!(try sameList(a, &x, x[0..1])));
}

test "scoped binds: effective follows the compositor's rule per layout" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const defaults =
        \\bind("Super+h", "focus_left", { layout = "scrolling" })
        \\bind("Super+h", "maximize_left_half", { layout = "classic" })
        \\bind("Super+q", "close")
    ;
    const list = try effective(a, defaults, "");
    try std.testing.expectEqual(@as(usize, 3), list.len);
    try std.testing.expectEqual(Layout.scrolling, list[0].layout);
    try std.testing.expectEqual(Layout.classic, list[1].layout);
    try std.testing.expectEqual(Layout.both, list[2].layout);

    const user =
        \\bind("Super+q", "exit", "classic")
        \\unbind("Super+h", { layout = "scrolling" })
    ;
    const e2 = try effective(a, defaults, user);
    try std.testing.expectEqual(@as(usize, 3), e2.len);
    try std.testing.expectEqualStrings("maximize_left_half", e2[0].action);
    // `close` stays for the strip, `exit` is for the classic layout
    try std.testing.expectEqualStrings("close", e2[1].action);
    try std.testing.expectEqual(Layout.scrolling, e2[1].layout);
    try std.testing.expectEqualStrings("exit", e2[2].action);
    try std.testing.expectEqual(Layout.classic, e2[2].layout);
}

test "scoped binds: userLines writes one line per layout that differs" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const defaults =
        \\bind("Super+h", "focus_left", { layout = "scrolling" })
        \\bind("Super+h", "maximize_left_half", { layout = "classic" })
        \\bind("Super+q", "close")
    ;
    const unchanged = try effective(a, defaults, "");
    try std.testing.expectEqual(@as(usize, 0), (try userLines(a, defaults, unchanged)).len);

    const wanted = [_]Entry{
        .{ .combo = "Super+h", .action = "focus_left", .user = false, .layout = .scrolling },
        .{ .combo = "Super+q", .action = "close", .user = false, .layout = .scrolling },
        .{ .combo = "Super+q", .action = "exit", .user = true, .layout = .classic },
        .{ .combo = "Super+x", .action = "shell hi", .user = true },
    };
    const lines = try userLines(a, defaults, &wanted);
    try std.testing.expectEqual(@as(usize, 3), lines.len);
    try std.testing.expectEqualStrings("unbind(\"Super+h\", { layout = \"classic\" })", lines[0]);
    try std.testing.expectEqualStrings("bind(\"Super+q\", \"exit\", { layout = \"classic\" })", lines[1]);
    try std.testing.expectEqualStrings("bind(\"Super+x\", \"shell hi\")", lines[2]);

    // The compositor's rule turns the lines back into the same list.
    var text: std.ArrayList(u8) = .empty;
    for (lines) |l| {
        try text.appendSlice(a, l);
        try text.append(a, '\n');
    }
    const back = try effective(a, defaults, text.items);
    try std.testing.expect(try sameList(a, back, &wanted));
}

test "scoped binds: a key given the same action in both layouts is one plain line" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const defaults =
        \\bind("Super+h", "focus_left", { layout = "scrolling" })
    ;
    const wanted = [_]Entry{
        .{ .combo = "Super+h", .action = "close", .user = true, .layout = .scrolling },
        .{ .combo = "Super+h", .action = "close", .user = true, .layout = .classic },
    };
    const lines = try userLines(a, defaults, &wanted);
    try std.testing.expectEqual(@as(usize, 1), lines.len);
    try std.testing.expectEqualStrings("bind(\"Super+h\", \"close\")", lines[0]);
}

test "scoped binds are plain lines for the list and for rewriteUserLines" {
    const gpa = std.testing.allocator;
    const text =
        \\-- mine
        \\bind("Super+x", "close", { layout = "classic" })
        \\unbind("Super+y", { layout = "scrolling" })
        \\bind("Super+z", "close", { layout = pick() })
        \\
    ;
    // the first two are readable, the third one counts as computed
    try std.testing.expectEqual(@as(usize, 1), computedBindLines(text));

    // Wanting exactly the first line: the unbind goes, the bind stays as it is.
    const out = try rewriteUserLines(gpa, text, &.{"bind(\"Super+x\", \"close\", { layout = \"classic\" })"});
    defer gpa.free(out);
    try std.testing.expect(std.mem.indexOf(u8, out, "bind(\"Super+x\", \"close\", { layout = \"classic\" })\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "unbind") == null);
    try std.testing.expect(std.mem.indexOf(u8, out, "pick()") != null);
}
