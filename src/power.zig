// SPDX-License-Identifier: GPL-3.0
//
// Screen blanking (DPMS): `blank_after` seconds without input switch the
// monitors off, the first input switches them on again.
//
// The clock is ours: wlroots' idle notifier only tells clients (swayidle,
// lockers) how long it has been quiet, it does not blank anything itself.
// A program that holds an idle inhibitor (a video player, a presentation)
// keeps the screens on. The model does not know about this: a blanked
// monitor stays on the desk and keeps its windows, only the real output is
// switched off (`setLit`), so waking up is not a layout change.
//
// `blank_after = 0` (the default) never blanks on its own; the `blank_screen`
// command (bind it to a key) switches them off at once. Compositor side; reads
// `cfg.blank_after`, and `Protocols.notifyActivity` calls `activity`.

const std = @import("std");
const log = std.log.scoped(.power);

const wayland = @import("wayland");
const wl = wayland.server.wl;
const wlr = @import("wlroots");

const config = @import("config.zig");
const Server = @import("server.zig").Server;
const Monitor = @import("output.zig").Monitor;

/// Input within this many ms of the screens going off is not a wake-up.
const wake_guard_ms: u64 = 500;

pub const Power = struct {
    server: *Server,
    timer: ?*wl.EventSource = null,
    /// The screens are switched off by `blank`.
    blanked: bool = false,
    /// When (`Server.nowMs`) they went off. Input right after that does not
    /// wake them: the release of the key that asked for it, a bump of the desk.
    blanked_at_ms: u64 = 0,

    pub fn create(server: *Server) !*Power {
        const p = try server.gpa.create(Power);
        p.* = .{ .server = server };
        p.arm();
        return p;
    }

    pub fn destroy(p: *Power) void {
        if (p.timer) |t| t.remove();
        p.timer = null;
        p.server.gpa.destroy(p);
    }

    /// Input happened (or a monitor came, or the session came back): wake the
    /// screens if they are off, and start counting again.
    pub fn activity(p: *Power) void {
        if (p.blanked) {
            if (p.server.nowMs() -% p.blanked_at_ms < wake_guard_ms) return;
            p.wake();
        }
        p.arm();
    }

    /// The `blank_screen` command: off now, whatever the idle clock says (an
    /// idle inhibitor does not stop a key the user pressed).
    pub fn blankNow(p: *Power) void {
        if (!p.blanked) p.blank();
    }

    /// config.lua was (re)loaded: a new `blank_after` counts from now; 0
    /// turns blanking off. Screens that are dark stay dark until input.
    pub fn configChanged(p: *Power) void {
        if (!p.blanked) p.arm();
    }

    /// Switch one real output on or off without touching the desk or the
    /// model. False when the output refuses (a nested window, say).
    pub fn setLit(m: *Monitor, on: bool) bool {
        var state = wlr.Output.State.init();
        defer state.finish();
        state.setEnabled(on);
        return m.wlr_output.commitState(&state);
    }

    fn arm(p: *Power) void {
        const secs = p.server.wm.cfg.blank_after;
        if (secs == 0) {
            if (p.timer) |t| t.timerUpdate(0) catch {};
            return;
        }
        const timer = p.timer orelse blk: {
            const t = p.server.loop.addTimer(*Power, onTimer, p) catch {
                log.warn("out of memory: the screens will not blank", .{});
                return;
            };
            p.timer = t;
            break :blk t;
        };
        timer.timerUpdate(config.blankDelayMs(secs)) catch |err| log.warn("blank timer: {t}", .{err});
    }

    fn onTimer(p: *Power) c_int {
        const server = p.server;
        // Not while a program asks for the screen to stay on, and not while
        // another session owns the screens (nothing to switch off then).
        const away = if (server.session) |s| !s.active else false;
        if (p.blanked) return 0; // dark already; the next input wakes it
        if (server.protocols.inhibitors > 0 or away) {
            p.arm();
            return 0;
        }
        p.blank();
        return 0;
    }

    fn blank(p: *Power) void {
        var n: usize = 0;
        var it = p.server.monitors.iterator(.forward);
        while (it.next()) |m| {
            // A monitor that is off by its rule is dark already.
            if (m.gone or !m.in_layout) continue;
            if (setLit(m, false)) {
                n += 1;
            } else {
                log.warn("output {s}: cannot be switched off", .{m.wlr_output.name});
            }
        }
        if (n == 0) return;
        p.blanked = true;
        p.blanked_at_ms = p.server.nowMs();
        if (p.timer) |t| t.timerUpdate(0) catch {};
        log.info("{d} screen(s) off", .{n});
    }

    fn wake(p: *Power) void {
        p.blanked = false;
        var it = p.server.monitors.iterator(.forward);
        while (it.next()) |m| {
            if (m.gone or !m.in_layout) continue;
            if (!setLit(m, true)) log.warn("output {s}: cannot be switched on again", .{m.wlr_output.name});
        }
        log.info("screens on", .{});
        p.server.requestFrames();
    }
};
