// SPDX-License-Identifier: GPL-3.0
//
// The switches and hooks for debugging a running wmaker-wl:
//
//   WMAKER_CHECKS=1   after every manage sequence, check the data-model
//                     invariants (invariants.zig) and log violations as
//                     `err(check)`. Costs O(windows) per sequence.
//   WMAKER_TRACE=1    keep `debug` log lines in the flight recorder too.
//   pkill -USR1 wmaker-wl
//                     write a state dump (dump.zig) to
//                     $XDG_RUNTIME_DIR/wmaker-wl-state.txt (else /tmp) and
//                     into the log.
//
// The signal handler only sets a flag; the dump itself happens in the next
// manage sequence (it reads the model, which must not change underneath).
//
// A crash (a Zig panic: failed assertion, `unreachable`, index out of bounds,
// integer overflow) writes the same state dump to stderr before the stack
// trace (`crashPanic`, installed as `panic` in main.zig). stderr ends up in
// `session.log` or the journal, so what the session was doing is in the log
// the user is told to read. Not covered: a crash inside wlroots or libc.

const std = @import("std");
const log = std.log.scoped(.check);
const types = @import("types.zig");
const invariants = @import("invariants.zig");
const dump = @import("dump.zig");
const trace = @import("trace.zig");
const perf = @import("perf.zig");

pub var checks_enabled = false;
var dump_requested = std.atomic.Value(bool).init(false);
/// How many sequences broke an invariant (for the dump and for tests).
pub var violations_seen: u64 = 0;

pub fn initFromEnv() void {
    trace.initFromEnv();
    if (std.c.getenv("WMAKER_CHECKS")) |p| {
        const v = std.mem.span(p);
        checks_enabled = v.len > 0 and !std.mem.eql(u8, v, "0");
    }
}

/// Ask for a state dump in the next manage sequence (SIGUSR1; the compositor
/// takes the signal through its event loop, so this is not a signal handler).
pub fn requestDump() void {
    dump_requested.store(true, .monotonic);
}

/// Run the invariant check if it is switched on; log what it finds.
pub fn maybeCheck(wm: *types.WindowManager) void {
    if (!checks_enabled) return;
    const span = perf.start(wm.io, .checks);
    defer _ = perf.stop(wm.io, span);
    const rep = invariants.check(wm);
    if (rep.clean()) return;
    violations_seen += 1;
    log.err("{d} invariant violation(s) after manage sequence:", .{rep.total});
    for (0..rep.n) |i| log.err("  {s}", .{rep.message(i)});
}

/// Serve a pending SIGUSR1.
pub fn maybeDump(wm: *types.WindowManager) void {
    if (!dump_requested.swap(false, .monotonic)) return;
    var buf: [64 * 1024]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    dump.write(wm, &w, 80) catch {}; // too long: what fitted is still useful
    const text = w.buffered();

    var path_buf: [256]u8 = undefined;
    const dir = if (std.c.getenv("XDG_RUNTIME_DIR")) |d| std.mem.span(d) else "/tmp";
    const path = std.fmt.bufPrint(&path_buf, "{s}/wmaker-wl-state.txt", .{dir}) catch "/tmp/wmaker-wl-state.txt";
    if (std.Io.Dir.cwd().writeFile(wm.io, .{ .sub_path = path, .data = text })) {
        std.log.scoped(.dump).info("state dump written to {s} ({d} bytes)", .{ path, text.len });
    } else |err| {
        std.log.scoped(.dump).warn("cannot write {s}: {t}; dump follows in the log", .{ path, err });
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |l| std.log.scoped(.dump).info("{s}", .{l});
    }
}

// ---- a crash --------------------------------------------------------------------------

/// The model the crash handler reads: set once it exists, null again before
/// it is freed.
var crash_wm: ?*types.WindowManager = null;
/// A second panic (in the dump itself) goes straight to the default one.
var in_crash = std.atomic.Value(bool).init(false);
/// Not on the stack: a panic may come from a deep one.
var crash_buf: [64 * 1024]u8 = undefined;

pub fn watchForCrash(wm: ?*types.WindowManager) void {
    crash_wm = wm;
}

/// What a crash prints after its message: the state dump (dump.zig, the last
/// 80 log lines included) between two marker lines that are easy to find in
/// a long log.
pub fn crashReport(wm: *types.WindowManager, w: *std.Io.Writer) std.Io.Writer.Error!void {
    try w.writeAll("wmaker-wl: state of the dying process:\n");
    try dump.write(wm, w, 80);
    try w.writeAll("wmaker-wl: end of the state dump; the stack trace follows\n");
}

/// The `panic` of the program: say what happened, print the state dump, then
/// do what the default handler does (stack trace, abort). The message comes
/// first and alone, so that it is in the log even if reading the model
/// goes wrong in a broken state.
pub fn crashPanic(msg: []const u8, first_trace_addr: ?usize) noreturn {
    if (crash_wm) |wm| {
        if (!in_crash.swap(true, .monotonic)) {
            std.debug.print("\nwmaker-wl: crash: {s}\n", .{msg});
            var w: std.Io.Writer = .fixed(&crash_buf);
            crashReport(wm, &w) catch {}; // too long: what fitted is still useful
            std.debug.print("{s}", .{w.buffered()});
        }
    }
    std.debug.defaultPanic(msg, first_trace_addr);
}
