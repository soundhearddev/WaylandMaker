// SPDX-License-Identifier: GPL-3.0
//
// Stands in for rdp.zig when wmaker-wl is built without `-Drdp=true`: the same
// interface, no process handling, no timers. `rdp = true` and `rdp_toggle`
// only say that this build has no RDP.

const std = @import("std");
const log = std.log.scoped(.rdp);

const Server = @import("server.zig").Server;

pub const Rdp = struct {
    server: *Server,
    warned: bool = false,

    pub fn create(server: *Server) !*Rdp {
        const r = try server.gpa.create(Rdp);
        r.* = .{ .server = server };
        return r;
    }

    pub fn destroy(r: *Rdp) void {
        r.server.gpa.destroy(r);
    }

    pub fn running(_: *const Rdp) bool {
        return false;
    }

    pub fn configChanged(r: *Rdp) void {
        if (r.server.wm.cfg.rdp) r.say();
    }

    pub fn toggle(r: *Rdp) void {
        r.say();
    }

    pub fn start(r: *Rdp) void {
        r.say();
    }

    pub fn stop(_: *Rdp) void {}

    fn say(r: *Rdp) void {
        if (r.warned) return;
        r.warned = true;
        log.warn("this wmaker-wl was built without RDP: rebuild with `zig build -Drdp=true` (needs FreeRDP 3), see docs/RDP.md", .{});
    }
};
