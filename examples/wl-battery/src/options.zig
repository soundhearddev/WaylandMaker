// SPDX-License-Identifier: GPL-3.0

const std = @import("std");
const battery = @import("battery.zig");
const face = @import("face.zig");
const scale = @import("scale.zig");

pub const usage =
    \\usage: wl-battery [options]
    \\
    \\A battery monitor for the dock of wmaker-wl (a DockApp): drawn at the
    \\dock's tile size (`dock_size`), pixel for pixel, not stretched. It sets its
    \\app_id to "dockapp:<name>"; wmaker-wl docks it by itself, no entry or config
    \\needed. Shows the charge, time left, power, voltage and health.
    \\
    \\options:
    \\  -n, --name NAME      app_id suffix; keep it equal to the program name (default: wl-battery)
    \\  -b, --battery NAME   power supply to show, e.g. BAT1 (default: the first battery)
    \\  -i, --interval SEC   read the battery at least every SEC seconds, 1..3600 (default: 5);
    \\                       plug/unplug and charge changes arrive as kernel events at once
    \\  -w, --warn PCT      charge turns amber at or below PCT percent, 0..100 (default: 20)
    \\  -c, --crit PCT      charge turns red at or below PCT percent, at most --warn (default: 10)
    \\  -v, --verbose        print every redraw to stderr (to see what it does)
    \\      --snapshot FILE  draw one frame into FILE (PPM image) and exit; no
    \\                       Wayland connection needed
    \\      --size PX        with --snapshot: draw the picture at PX x PX (16..256, default 64)
    \\      --page NAME      with --snapshot: time, power, voltage or health (default: time)
    \\      --percent PCT    with --snapshot: show a made-up battery at PCT percent (0..100)
    \\      --status NAME    with --snapshot: made-up battery state: discharging (default),
    \\                       charging, full or idle (alone, it shows 50 %)
    \\  -h, --help           show this text
    \\
    \\A left click on the tile reads the battery again and flips the text field:
    \\time left, power, voltage, health (full charge against design capacity).
    \\
;

pub const Options = struct {
    name: []const u8 = "wl-battery",
    battery: ?[]const u8 = null,
    interval: u32 = 5,
    verbose: bool = false,
    snapshot: ?[:0]const u8 = null,
    /// With --snapshot: the picture is drawn at this many pixels a side.
    size: u16 = 64,
    /// With --snapshot: the field's page.
    page: face.Page = .time,
    warn: u8 = 20,
    crit: u8 = 10,
    /// With --snapshot: a made-up battery instead of the real one, to see every picture.
    demo: ?Demo = null,
};

/// --percent / --status: what a snapshot shows instead of /sys/class/power_supply.
pub const Demo = struct {
    percent: u8 = 50,
    status: battery.Status = .discharging,

    pub fn info(d: Demo) battery.Info {
        return .{
            .present = true,
            .ac = d.status != .discharging,
            .status = d.status,
            .percent = d.percent,
            .power_mw = 12_300,
            .minutes = if (d.status == .discharging or d.status == .charging) 83 else null,
            .voltage_mv = 12_100,
            .health = 94,
        };
    }
};

pub const Error = error{
    HelpRequested,
    UnknownOption,
    MissingValue,
    InvalidName,
    InvalidValue,
};

pub const max_name = 32;
pub const max_battery = 64;

/// Parse the arguments after the program name. `it` is anything with
/// `fn next(*@TypeOf(it.*)) ?[:0]const u8` (std.process.Args.Iterator, or a
/// slice walker in the tests). The returned strings point into the
/// arguments, which live as long as the process.
pub fn parse(it: anytype) Error!Options {
    var o: Options = .{};
    var crit_set = false;
    while (it.next()) |arg| {
        if (eql(arg, "-h") or eql(arg, "--help")) return error.HelpRequested;

        if (eql(arg, "-v") or eql(arg, "--verbose")) {
            o.verbose = true;
        } else if (try value(arg, "-n", "--name", it)) |v| {
            if (!validName(v)) return error.InvalidName;
            o.name = v;
        } else if (try value(arg, "-b", "--battery", it)) |v| {
            if (!validSupply(v)) return error.InvalidValue;
            o.battery = v;
        } else if (try value(arg, "-i", "--interval", it)) |v| {
            const n = std.fmt.parseInt(u32, v, 10) catch return error.InvalidValue;
            if (n < 1 or n > 3600) return error.InvalidValue;
            o.interval = n;
        } else if (try value(arg, "-w", "--warn", it)) |v| {
            o.warn = std.fmt.parseInt(u8, v, 10) catch return error.InvalidValue;
            if (o.warn > 100) return error.InvalidValue;
        } else if (try value(arg, "-c", "--crit", it)) |v| {
            o.crit = std.fmt.parseInt(u8, v, 10) catch return error.InvalidValue;
            if (o.crit > 100) return error.InvalidValue;
            crit_set = true;
        } else if (try value(arg, "", "--page", it)) |v| {
            o.page = std.meta.stringToEnum(face.Page, v) orelse return error.InvalidValue;
        } else if (try value(arg, "", "--size", it)) |v| {
            const n = std.fmt.parseInt(u16, v, 10) catch return error.InvalidValue;
            if (n < scale.min_side or n > scale.max_side) return error.InvalidValue;
            o.size = n;
        } else if (try value(arg, "", "--percent", it)) |v| {
            const n = std.fmt.parseInt(u8, v, 10) catch return error.InvalidValue;
            if (n > 100) return error.InvalidValue;
            var d = o.demo orelse Demo{};
            d.percent = n;
            o.demo = d;
        } else if (try value(arg, "", "--status", it)) |v| {
            const st: battery.Status = if (std.mem.eql(u8, v, "charging"))
                .charging
            else if (std.mem.eql(u8, v, "discharging"))
                .discharging
            else if (std.mem.eql(u8, v, "full"))
                .full
            else if (std.mem.eql(u8, v, "idle"))
                .idle
            else
                return error.InvalidValue;
            var d = o.demo orelse Demo{};
            d.status = st;
            o.demo = d;
        } else if (try value(arg, "", "--snapshot", it)) |v| {
            if (v.len == 0) return error.InvalidValue;
            o.snapshot = v;
        } else {
            return error.UnknownOption;
        }
    }
    // A low --warn alone pulls the default --crit down with it.
    if (!crit_set) o.crit = @min(o.crit, o.warn);
    if (o.crit > o.warn) return error.InvalidValue;
    return o;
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

/// A name becomes part of an app_id and is compared with an entry name, so
/// keep it to what a config file can spell without quoting. It must also be
/// a name wmaker-wl accepts for a tile (dockapp.validAppId: letters, digits,
/// `.-_+`, not starting with `.` or `-`); otherwise the compositor gives the
/// window no tile and never shows it.
pub fn validName(name: []const u8) bool {
    if (name.len == 0 or name.len > max_name) return false;
    for (name) |ch| {
        if (!std.ascii.isAlphanumeric(ch) and ch != '_' and ch != '-') return false;
    }
    return name[0] != '-';
}

/// A directory name below /sys/class/power_supply: no path tricks.
pub fn validSupply(name: []const u8) bool {
    if (name.len == 0 or name.len > max_battery) return false;
    for (name) |ch| {
        if (!std.ascii.isAlphanumeric(ch) and ch != '_' and ch != '-' and ch != '.' and ch != '+') return false;
    }
    return name[0] != '.';
}

// ----------------------------------------------------------------------------
// Tests
// ----------------------------------------------------------------------------

const TestIter = struct {
    args: []const [:0]const u8,
    i: usize = 0,

    pub fn next(self: *TestIter) ?[:0]const u8 {
        if (self.i >= self.args.len) return null;
        defer self.i += 1;
        return self.args[self.i];
    }
};

fn run(args: []const [:0]const u8) Error!Options {
    var it: TestIter = .{ .args = args };
    return parse(&it);
}

test "no arguments: the defaults" {
    const o = try run(&.{});
    try std.testing.expectEqualStrings("wl-battery", o.name);
    try std.testing.expect(o.battery == null and o.snapshot == null);
    try std.testing.expectEqual(@as(u32, 5), o.interval);
    try std.testing.expect(!o.verbose);
}

test "verbose" {
    try std.testing.expect((try run(&.{"-v"})).verbose);
    try std.testing.expect((try run(&.{"--verbose"})).verbose);
}

test "every option, in all its spellings" {
    const o = try run(&.{ "-n", "bat", "--battery", "BAT1", "-i", "30", "--snapshot", "/tmp/x.ppm" });
    try std.testing.expectEqualStrings("bat", o.name);
    try std.testing.expectEqualStrings("BAT1", o.battery.?);
    try std.testing.expectEqual(@as(u32, 30), o.interval);
    try std.testing.expectEqualStrings("/tmp/x.ppm", o.snapshot.?);

    const p = try run(&.{ "--name=a-b_c", "-b", "macsmc-battery", "--interval=1" });
    try std.testing.expectEqualStrings("a-b_c", p.name);
    try std.testing.expectEqualStrings("macsmc-battery", p.battery.?);
    try std.testing.expectEqual(@as(u32, 1), p.interval);
}

test "errors" {
    try std.testing.expectError(error.HelpRequested, run(&.{"--help"}));
    try std.testing.expectError(error.UnknownOption, run(&.{"--bogus"}));
    try std.testing.expectError(error.MissingValue, run(&.{"--battery"}));
    try std.testing.expectError(error.MissingValue, run(&.{"-i"}));
    try std.testing.expectError(error.InvalidName, run(&.{ "--name", "has space" }));
    try std.testing.expectError(error.InvalidValue, run(&.{ "-b", "../etc" }));
    try std.testing.expectError(error.InvalidValue, run(&.{ "-b", ".hidden" }));
    try std.testing.expectError(error.InvalidValue, run(&.{ "-i", "0" }));
    try std.testing.expectError(error.InvalidValue, run(&.{ "-i", "3601" }));
    try std.testing.expectError(error.InvalidValue, run(&.{ "-i", "abc" }));
    try std.testing.expectError(error.InvalidValue, run(&.{ "--snapshot", "" }));
}

test "validName" {
    try std.testing.expect(validName("wl-battery"));
    try std.testing.expect(!validName("-bat"));
    try std.testing.expect(!validName(""));
    try std.testing.expect(!validName("a b"));
    try std.testing.expect(!validName("a:b"));
    try std.testing.expect(validName("x" ** max_name));
    try std.testing.expect(!validName("x" ** (max_name + 1)));
}

test "validSupply" {
    try std.testing.expect(validSupply("BAT0"));
    try std.testing.expect(validSupply("hid-1.2"));
    try std.testing.expect(!validSupply("a/b"));
    try std.testing.expect(!validSupply(".."));
    try std.testing.expect(!validSupply(""));
}

test "--size: default 64, 16..256" {
    try std.testing.expectEqual(@as(u16, 64), (try run(&.{})).size);
    try std.testing.expectEqual(@as(u16, 96), (try run(&.{ "--size", "96" })).size);
    try std.testing.expectEqual(@as(u16, 128), (try run(&.{"--size=128"})).size);
    try std.testing.expectError(error.InvalidValue, run(&.{ "--size", "8" }));
    try std.testing.expectError(error.InvalidValue, run(&.{ "--size", "300" }));
    try std.testing.expectError(error.InvalidValue, run(&.{"--size=x"}));
    try std.testing.expectError(error.MissingValue, run(&.{"--size"}));
}

test "--warn, --crit and --page" {
    const d = try run(&.{});
    try std.testing.expectEqual(@as(u8, 20), d.warn);
    try std.testing.expectEqual(@as(u8, 10), d.crit);
    try std.testing.expectEqual(face.Page.time, d.page);
    const o = try run(&.{ "-w", "30", "--crit=5", "--page", "health" });
    try std.testing.expectEqual(@as(u8, 30), o.warn);
    try std.testing.expectEqual(@as(u8, 5), o.crit);
    try std.testing.expectEqual(face.Page.health, o.page);
    try std.testing.expectError(error.InvalidValue, run(&.{ "-w", "101" }));
    try std.testing.expectError(error.InvalidValue, run(&.{ "-w", "5", "-c", "6" })); // crit above warn
    try std.testing.expectEqual(@as(u8, 5), (try run(&.{ "-w", "5" })).crit);
    try std.testing.expectError(error.InvalidValue, run(&.{ "--page", "nope" }));
    try std.testing.expectError(error.MissingValue, run(&.{"-c"}));
}

test "--percent and --status make a demo battery" {
    try std.testing.expect((try run(&.{})).demo == null);
    const a = (try run(&.{ "--percent", "73" })).demo.?;
    try std.testing.expectEqual(@as(u8, 73), a.percent);
    try std.testing.expectEqual(battery.Status.discharging, a.status);
    const b = (try run(&.{ "--status=charging", "--percent=5" })).demo.?;
    try std.testing.expectEqual(@as(u8, 5), b.percent);
    try std.testing.expectEqual(battery.Status.charging, b.status);
    try std.testing.expectEqual(@as(u8, 50), (try run(&.{ "--status", "full" })).demo.?.percent);
    const i = b.info();
    try std.testing.expect(i.present and i.ac and i.minutes != null);
    try std.testing.expect((Demo{ .status = .full }).info().ac);
    try std.testing.expectError(error.InvalidValue, run(&.{ "--percent", "101" }));
    try std.testing.expectError(error.InvalidValue, run(&.{ "--percent", "x" }));
    try std.testing.expectError(error.InvalidValue, run(&.{ "--status", "burning" }));
    try std.testing.expectError(error.MissingValue, run(&.{"--status"}));
}
