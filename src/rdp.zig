// SPDX-License-Identifier: GPL-3.0
//
// The RDP service: starts and stops `wmaker-rdp`, the helper that speaks RDP
// (FreeRDP) and talks to this compositor as an ordinary Wayland client
// (screen capture, virtual pointer, virtual keyboard). See docs/RDP.md.
//
// Why a process of its own: it parses what comes from the network. A bug
// there ends the helper and not the session.
//
// What this file does is small: build the command line from config.lua,
// spawn it, kill it, and notice when it ended by itself. The `rdp` option is
// where the service starts from; `rdp_toggle` (a key bind) flips it while the
// session runs, and a reload that does not change `rdp` leaves that alone.

const std = @import("std");
const posix = std.posix;
const log = std.log.scoped(.rdp);

const wayland = @import("wayland");
const wl = wayland.server.wl;

const model = @import("model.zig");
const proc = model.proc;

const Server = @import("server.zig").Server;

extern "c" fn kill(pid: posix.pid_t, sig: c_int) c_int;

/// After the session started the outputs come up on their own time; the
/// helper needs one, so the first start waits.
const start_delay_ms: i32 = 1500;
/// How often a running helper is looked at (did it end by itself?).
const watch_ms: i32 = 2000;

pub const Rdp = struct {
    server: *Server,
    pid: ?posix.pid_t = null,
    /// One timer for both jobs: the delayed start and the look at the helper.
    timer: ?*wl.EventSource = null,
    start_pending: bool = false,
    /// The `rdp` option as last seen: only a change of it starts or stops.
    cfg_rdp: bool = false,
    /// Hash of the settings the running helper was started with.
    sig: u64 = 0,

    pub fn create(server: *Server) !*Rdp {
        const r = try server.gpa.create(Rdp);
        r.* = .{ .server = server };
        return r;
    }

    pub fn destroy(r: *Rdp) void {
        r.stop();
        if (r.timer) |t| t.remove();
        r.timer = null;
        r.server.gpa.destroy(r);
    }

    pub fn running(r: *const Rdp) bool {
        return r.pid != null;
    }

    /// After every (re)load of config.lua (Server.applyConfig).
    pub fn configChanged(r: *Rdp) void {
        const cfg = &r.server.wm.cfg;
        if (cfg.rdp != r.cfg_rdp) {
            r.cfg_rdp = cfg.rdp;
            if (cfg.rdp) r.startSoon() else r.stop();
            return;
        }
        // Port, address, output or keymap changed: the running service
        // restarts with them.
        if (r.pid != null and settingsSig(cfg) != r.sig) {
            log.info("the RDP settings changed, restarting the service", .{});
            r.stop();
            r.startSoon();
        }
    }

    /// The `rdp_toggle` command.
    pub fn toggle(r: *Rdp) void {
        if (r.pid != null or r.start_pending) {
            log.info("RDP service off", .{});
            r.stop();
        } else {
            log.info("RDP service on", .{});
            r.start();
        }
    }

    fn startSoon(r: *Rdp) void {
        r.start_pending = true;
        r.arm(start_delay_ms);
    }

    fn arm(r: *Rdp, ms: i32) void {
        const timer = r.timer orelse blk: {
            const t = r.server.loop.addTimer(*Rdp, onTimer, r) catch {
                log.err("out of memory: cannot arm the RDP timer", .{});
                return;
            };
            r.timer = t;
            break :blk t;
        };
        timer.timerUpdate(ms) catch |err| log.warn("RDP timer: {t}", .{err});
    }

    fn disarm(r: *Rdp) void {
        if (r.timer) |t| t.timerUpdate(0) catch {};
    }

    fn onTimer(r: *Rdp) c_int {
        if (r.start_pending) {
            r.start_pending = false;
            r.start();
            return 0;
        }
        if (r.pid) |pid| {
            // Signal 0 only asks whether the process is still there (the
            // kernel reaps it, see process.zig, so a dead one is gone).
            if (kill(pid, 0) != 0) {
                r.pid = null;
                log.warn("wmaker-rdp ended by itself; its log (wmaker-rdp.log in the rdp directory next to config.lua, else ~/.config/wmaker-wl/rdp) says why", .{});
                return 0;
            }
            r.arm(watch_ms);
        }
        return 0;
    }

    /// The directory of the config file, or null when there is none.
    fn configDir(cfg: *const model.config.Config) ?[]const u8 {
        if (!std.mem.startsWith(u8, cfg.config_file, "/")) return null;
        return std.fs.path.dirname(cfg.config_file);
    }

    fn settingsSig(cfg: *const model.config.Config) u64 {
        var h = std.hash.Wyhash.init(0);
        h.update(std.mem.asBytes(&cfg.rdp_port));
        h.update(cfg.rdp_address);
        h.update("\x00");
        h.update(cfg.rdp_output);
        h.update("\x00");
        h.update(cfg.keyboard_layout);
        h.update("\x00");
        h.update(cfg.keyboard_variant);
        h.update("\x00");
        h.update(cfg.keyboard_model);
        h.update("\x00");
        h.update(cfg.keyboard_options);
        return h.final();
    }

    /// Where the helper is: next to wmaker-wl (an install or `zig-out/bin`),
    /// else in $PATH.
    fn helperPath(r: *Rdp, a: std.mem.Allocator) ?[]const u8 {
        var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        if (std.process.executablePath(r.server.wm.io, &buf)) |n| {
            if (std.fs.path.dirname(buf[0..n])) |dir| {
                const p = std.fmt.allocPrint(a, "{s}/wmaker-rdp", .{dir}) catch return null;
                if (proc.exists(p)) return p;
            }
        } else |_| {}
        if (proc.exists("wmaker-rdp")) return "wmaker-rdp";
        return null;
    }

    pub fn start(r: *Rdp) void {
        if (r.pid != null) return;
        const cfg = &r.server.wm.cfg;
        var arena_state = std.heap.ArenaAllocator.init(r.server.gpa);
        defer arena_state.deinit();
        const a = arena_state.allocator();

        const exe = r.helperPath(a) orelse {
            log.err("wmaker-rdp not found: build with `zig build -Drdp=true` (needs FreeRDP 3), see docs/RDP.md", .{});
            return;
        };
        const port = std.fmt.allocPrint(a, "{d}", .{cfg.rdp_port}) catch return;

        var argv: std.ArrayList([]const u8) = .empty;
        const fixed = [_][]const u8{ exe, "--listen", cfg.rdp_address, "--port", port };
        argv.appendSlice(a, &fixed) catch return;
        // Next to config.lua when there is one; without a config file
        // ("(built-in defaults)" is no path) the helper uses
        // ~/.config/wmaker-wl/rdp, the same place `wmaker-rdp --add-user` does.
        if (configDir(cfg)) |dir| {
            const state_dir = std.fmt.allocPrint(a, "{s}/rdp", .{dir}) catch return;
            argv.append(a, "--state-dir") catch return;
            argv.append(a, state_dir) catch return;
        }
        // The helper's keymap is the compositor's, so that the keys of the
        // remote side mean what they would on this keyboard.
        const optional = [_]struct { []const u8, []const u8 }{
            .{ "--output", cfg.rdp_output },
            .{ "--layout", cfg.keyboard_layout },
            .{ "--variant", cfg.keyboard_variant },
            .{ "--model", cfg.keyboard_model },
            .{ "--options", cfg.keyboard_options },
        };
        for (optional) |o| {
            if (o[1].len == 0) continue;
            argv.append(a, o[0]) catch return;
            argv.append(a, o[1]) catch return;
        }

        r.pid = proc.spawnPid(argv.items) orelse return;
        r.sig = settingsSig(cfg);
        log.info("RDP service started on {s}:{d}", .{ cfg.rdp_address, cfg.rdp_port });
        r.arm(watch_ms);
    }

    pub fn stop(r: *Rdp) void {
        r.start_pending = false;
        r.disarm();
        const pid = r.pid orelse return;
        r.pid = null;
        _ = kill(pid, @intFromEnum(posix.SIG.TERM));
        log.info("RDP service stopped", .{});
    }
};
