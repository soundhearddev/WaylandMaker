// SPDX-License-Identifier: GPL-3.0

const std = @import("std");
const krb = @import("krb.zig");
const scale = @import("scale.zig");

pub const usage =
    \\usage: wl-krb [options]
    \\
    \\A Kerberos 5 ticket DockApp for the dock of wmaker-wl. The tile shows how
    \\long the ticket-granting ticket still lives. The tickets and the actions
    \\(renew / get new ticket / destroy) are in the tile's right-click menu: that
    \\menu is wmaker-wl's own, wl-krb only keeps its menu file up to date
    \\(~/.config/wmaker-wl/dockapp-menus/<name>.menu).
    \\
    \\options:
    \\  -n, --name NAME        app_id suffix; keep it equal to the program name (default: wl-krb)
    \\  -i, --interval SEC     read the ticket cache at least every SEC seconds, 1..3600 (default: 20)
    \\      --menu-dir DIR     where the menu file goes (default: <wmaker-wl config>/dockapp-menus)
    \\      --no-menu-file     do not write a menu file
    \\
    \\commands (run with /bin/sh -c; kinit and kdestroy come from your own PATH):
    \\      --renew-cmd CMD    renew the ticket        (default: kinit -R)
    \\      --kinit-cmd CMD    get a new ticket; reads the password on stdin, the principal is appended
    \\                         (default: kinit; the password comes from wl-krb's own window)
    \\      --destroy-cmd CMD  destroy the tickets     (default: kdestroy)
    \\      --principal NAME   who \"Get new ticket\" asks a password for (default: the principal of the
    \\                         ticket cache, else $USER)
    \\      --login-cmd CMD    use this instead of wl-krb's own password window, e.g. a small terminal
    \\                         with kinit in it; {principal} is replaced by the (quoted) principal
    \\      --prompt-cmd CMD   ask for the password with this program instead of wl-krb's own window;
    \\                         it must print the password on stdout (exit status != 0 = cancelled);
    \\                         {prompt} = "Password for alice@REALM: ", {principal}, both quoted. Also what
    \\                         runs if the own window cannot be opened (then: fuzzel, if installed)
    \\                         e.g. 'fuzzel --dmenu --prompt-only={prompt} --password'
    \\
    \\automatic renewal (can also be switched in the menu):
    \\      --auto-renew       start with it on
    \\      --renew-before MIN renew when less than MIN minutes are left, 1..600 (default: 30)
    \\
    \\  -v, --verbose          also log DEBUG lines (everything is logged to stderr and to the log file)
    \\  -h, --help             show this text
    \\
    \\log file: $XDG_STATE_HOME/wl-krb/wl-krb.log (else ~/.local/state/wl-krb/wl-krb.log), "daemon" lines
    \\from the DockApp, "action" lines from the menu entries. Watch it with: tail -f <that file>
    \\
    \\run by the menu entries (you rarely type this yourself):
    \\      --action NAME      renew | new | destroy | refresh | auto: do it, log it, show a notification,
    \\                         and tell the running wl-krb (see menufile.zig)
    \\
    \\testing, no compositor needed:
    \\      --demo STATE       made-up tickets instead of the real cache: none, valid, expiring, expired
    \\      --snapshot FILE    draw the tile into FILE (PPM image) and exit
    \\      --print-menu       print the menu file for the current tickets and exit
    \\      --snapshot-prompt FILE  draw the password window into FILE (PPM image) and exit
    \\      --size PX          tile size for --snapshot, 16..256 (default: 64)
    \\
    \\clicks on the tile (the right click opens the menu of wmaker-wl):
    \\      --left-click WHAT  none | renew | password | refresh (default: none)
    \\
    \\Signals: SIGUSR1 re-reads the tickets, SIGUSR2 switches automatic renewal
    \\(the menu entries send them).
    \\
;

/// What a menu entry does (`wl-krb --action NAME`, run by the compositor).
pub const Action = enum { renew, new, destroy, refresh, auto };

/// What a left click on the tile does.
pub const LeftClick = enum { none, renew, password, refresh };

pub const Options = struct {
    left_click: LeftClick = .none,
    name: []const u8 = "wl-krb",
    interval: u32 = 20,
    menu_dir: ?[:0]const u8 = null,
    menu_file: bool = true,
    renew_cmd: [:0]const u8 = "kinit -R",
    kinit_cmd: [:0]const u8 = "kinit",
    principal: ?[:0]const u8 = null,
    login_cmd: ?[:0]const u8 = null,
    prompt_cmd: ?[:0]const u8 = null,
    destroy_cmd: [:0]const u8 = "kdestroy",
    auto_renew: bool = false,
    renew_before_min: u32 = 30,
    verbose: bool = false,
    demo: ?krb.Level = null,
    snapshot: ?[:0]const u8 = null,
    print_menu: bool = false,
    snapshot_prompt: ?[:0]const u8 = null,
    action: ?Action = null,
    size: u16 = 64,
};

pub const Error = error{
    HelpRequested,
    UnknownOption,
    MissingValue,
    InvalidName,
    InvalidValue,
};

pub const max_name = 32;

pub fn parse(it: anytype) Error!Options {
    var o: Options = .{};
    while (it.next()) |arg| {
        if (eql(arg, "-h") or eql(arg, "--help")) return error.HelpRequested;

        if (eql(arg, "-v") or eql(arg, "--verbose")) {
            o.verbose = true;
        } else if (eql(arg, "--auto-renew")) {
            o.auto_renew = true;
        } else if (eql(arg, "--no-menu-file")) {
            o.menu_file = false;
        } else if (eql(arg, "--print-menu")) {
            o.print_menu = true;
        } else if (try value(arg, "-n", "--name", it)) |v| {
            if (!validName(v)) return error.InvalidName;
            o.name = v;
        } else if (try value(arg, "-i", "--interval", it)) |v| {
            o.interval = try number(u32, v, 1, 3600);
        } else if (try value(arg, "", "--menu-dir", it)) |v| {
            if (v.len == 0) return error.InvalidValue;
            o.menu_dir = v;
        } else if (try value(arg, "", "--renew-cmd", it)) |v| {
            if (v.len == 0) return error.InvalidValue;
            o.renew_cmd = v;
        } else if (try value(arg, "", "--kinit-cmd", it)) |v| {
            if (v.len == 0) return error.InvalidValue;
            o.kinit_cmd = v;
        } else if (try value(arg, "", "--principal", it)) |v| {
            if (v.len == 0 or v.len > 128) return error.InvalidValue;
            o.principal = v;
        } else if (try value(arg, "", "--login-cmd", it)) |v| {
            if (v.len == 0) return error.InvalidValue;
            o.login_cmd = v;
        } else if (try value(arg, "", "--prompt-cmd", it)) |v| {
            if (v.len == 0) return error.InvalidValue;
            o.prompt_cmd = v;
        } else if (try value(arg, "", "--destroy-cmd", it)) |v| {
            if (v.len == 0) return error.InvalidValue;
            o.destroy_cmd = v;
        } else if (try value(arg, "", "--renew-before", it)) |v| {
            o.renew_before_min = try number(u32, v, 1, 600);
        } else if (try value(arg, "", "--left-click", it)) |v| {
            o.left_click = std.meta.stringToEnum(LeftClick, v) orelse return error.InvalidValue;
        } else if (try value(arg, "", "--action", it)) |v| {
            o.action = std.meta.stringToEnum(Action, v) orelse return error.InvalidValue;
        } else if (try value(arg, "", "--demo", it)) |v| {
            o.demo = std.meta.stringToEnum(krb.Level, v) orelse return error.InvalidValue;
        } else if (try value(arg, "", "--size", it)) |v| {
            o.size = try number(u16, v, @intCast(scale.min_side), @intCast(scale.max_side));
        } else if (try value(arg, "", "--snapshot-prompt", it)) |v| {
            if (v.len == 0) return error.InvalidValue;
            o.snapshot_prompt = v;
        } else if (try value(arg, "", "--snapshot", it)) |v| {
            if (v.len == 0) return error.InvalidValue;
            o.snapshot = v;
        } else {
            return error.UnknownOption;
        }
    }
    return o;
}

fn number(comptime T: type, v: []const u8, lo: T, hi: T) Error!T {
    const n = std.fmt.parseInt(T, v, 10) catch return error.InvalidValue;
    if (n < lo or n > hi) return error.InvalidValue;
    return n;
}

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

/// `-n VALUE`, `--name VALUE` or `--name=VALUE`: the value, or null if `arg`
/// is some other option.
fn value(arg: [:0]const u8, short: []const u8, long: []const u8, it: anytype) Error!?[:0]const u8 {
    if ((short.len > 0 and eql(arg, short)) or eql(arg, long)) {
        return it.next() orelse error.MissingValue;
    }
    if (arg.len > long.len and std.mem.startsWith(u8, arg, long) and arg[long.len] == '=') {
        return arg[long.len + 1 ..];
    }
    return null;
}

/// A name becomes part of an app_id; wmaker-wl accepts letters, digits, `.-_+`
/// (not starting with `.` or `-`), we keep to letters, digits, `_` and `-`.
pub fn validName(name: []const u8) bool {
    if (name.len == 0 or name.len > max_name) return false;
    for (name) |ch| {
        if (!std.ascii.isAlphanumeric(ch) and ch != '_' and ch != '-') return false;
    }
    return name[0] != '-';
}

const SliceArgs = struct {
    items: []const [:0]const u8,
    i: usize = 0,

    pub fn next(s: *SliceArgs) ?[:0]const u8 {
        if (s.i >= s.items.len) return null;
        defer s.i += 1;
        return s.items[s.i];
    }
};

fn run(items: []const [:0]const u8) Error!Options {
    var a: SliceArgs = .{ .items = items };
    return parse(&a);
}

test "defaults" {
    const o = try run(&.{});
    try std.testing.expectEqualStrings("wl-krb", o.name);
    try std.testing.expectEqual(@as(u32, 20), o.interval);
    try std.testing.expectEqualStrings("kinit -R", o.renew_cmd);
    try std.testing.expect(o.demo == null and !o.auto_renew);
}

test "values, both spellings" {
    const o = try run(&.{ "-n", "krb2", "--interval=5", "--menu-dir=/x/m", "--renew-before", "10", "--auto-renew", "--demo", "expiring" });
    try std.testing.expectEqualStrings("krb2", o.name);
    try std.testing.expectEqual(@as(u32, 5), o.interval);
    try std.testing.expectEqualStrings("/x/m", o.menu_dir.?);
    try std.testing.expectEqual(@as(u32, 10), o.renew_before_min);
    try std.testing.expect(o.auto_renew);
    try std.testing.expectEqual(krb.Level.expiring, o.demo.?);
}

test "--left-click" {
    try std.testing.expectEqual(LeftClick.none, (try run(&.{})).left_click);
    try std.testing.expectEqual(LeftClick.password, (try run(&.{ "--left-click", "password" })).left_click);
    try std.testing.expectEqual(LeftClick.renew, (try run(&.{"--left-click=renew"})).left_click);
    try std.testing.expectError(error.InvalidValue, run(&.{ "--left-click", "explode" }));
}

test "--action" {
    try std.testing.expectEqual(Action.renew, (try run(&.{ "--action", "renew" })).action.?);
    try std.testing.expectEqual(Action.auto, (try run(&.{"--action=auto"})).action.?);
    try std.testing.expectError(error.InvalidValue, run(&.{ "--action", "explode" }));
}

test "--principal and --login-cmd" {
    const o = try run(&.{ "--principal", "bob@X.ORG", "--login-cmd=foot sh -c 'kinit {principal}'" });
    try std.testing.expectEqualStrings("bob@X.ORG", o.principal.?);
    try std.testing.expectEqualStrings("foot sh -c 'kinit {principal}'", o.login_cmd.?);
    try std.testing.expectError(error.InvalidValue, run(&.{ "--principal", "" }));
}

test "commands can be replaced" {
    const o = try run(&.{ "--kinit-cmd", "foot kinit", "--renew-cmd=kinit -R -l 10h", "--destroy-cmd", "kdestroy -A" });
    try std.testing.expectEqualStrings("foot kinit", o.kinit_cmd);
    try std.testing.expectEqualStrings("kinit -R -l 10h", o.renew_cmd);
    try std.testing.expectEqualStrings("kdestroy -A", o.destroy_cmd);
}

test "errors" {
    try std.testing.expectError(error.HelpRequested, run(&.{"-h"}));
    try std.testing.expectError(error.UnknownOption, run(&.{"--nope"}));
    try std.testing.expectError(error.MissingValue, run(&.{"--interval"}));
    try std.testing.expectError(error.InvalidName, run(&.{ "-n", "-bad" }));
    try std.testing.expectError(error.InvalidName, run(&.{ "-n", "a b" }));
    try std.testing.expectError(error.InvalidValue, run(&.{ "-i", "0" }));
    try std.testing.expectError(error.InvalidValue, run(&.{ "-i", "3601" }));
    try std.testing.expectError(error.InvalidValue, run(&.{ "--demo", "bogus" }));
    try std.testing.expectError(error.InvalidValue, run(&.{ "--size", "15" }));
    try std.testing.expectError(error.InvalidValue, run(&.{ "--menu-dir", "" }));
}

test "--prompt-cmd" {
    const o = try run(&.{ "--prompt-cmd", "fuzzel --dmenu --prompt-only={prompt} --password" });
    try std.testing.expectEqualStrings("fuzzel --dmenu --prompt-only={prompt} --password", o.prompt_cmd.?);
    try std.testing.expect((try run(&.{})).prompt_cmd == null);
    try std.testing.expectError(error.InvalidValue, run(&.{ "--prompt-cmd=" }));
    try std.testing.expectError(error.MissingValue, run(&.{"--prompt-cmd"}));
}
