// SPDX-License-Identifier: GPL-3.0
//
// Two wl_shm buffers of one size in one memfd (the tile and the menu popup
// each have a pair): draw into a free one, attach it, wait for `release`.

const std = @import("std");
const posix = std.posix;
const linux = std.os.linux;
const wayland = @import("wayland");
const wl = wayland.client.wl;

pub const Buf = struct {
    buffer: *wl.Buffer,
    /// The compositor still has it (attached, not yet released).
    busy: bool = false,
};

pub const Pair = struct {
    bufs: [2]Buf = undefined,
    pixels: []u32 = &.{},
    map: ?[]align(std.heap.page_size_min) u8 = null,
    w: i32 = 0,
    h: i32 = 0,

    pub fn free(p: *Pair) void {
        const map = p.map orelse return;
        for (&p.bufs) |b| b.buffer.destroy();
        posix.munmap(map);
        p.* = .{};
    }

    /// (Re)make the buffers for `w` x `h`; nothing to do if they exist.
    pub fn ensure(p: *Pair, shm: *wl.Shm, w: i32, h: i32) !void {
        if (p.map != null and p.w == w and p.h == h) return;
        p.free();

        const stride: i32 = w * 4;
        const one: usize = @as(usize, @intCast(w)) * @as(usize, @intCast(h)) * 4;
        const size: usize = one * 2;

        const rc = linux.memfd_create("wl-krb", linux.MFD.CLOEXEC);
        if (linux.errno(rc) != .SUCCESS) return error.MemfdCreate;
        const fd: posix.fd_t = @intCast(rc);
        defer _ = linux.close(fd);
        if (linux.errno(linux.ftruncate(fd, @intCast(size))) != .SUCCESS) return error.Truncate;

        const map = try posix.mmap(null, size, .{ .READ = true, .WRITE = true }, .{ .TYPE = .SHARED }, fd, 0);
        errdefer posix.munmap(map);

        // The pool can go as soon as the buffers exist; they keep the memory.
        const pool = try shm.createPool(fd, @intCast(size));
        defer pool.destroy();

        var made: usize = 0;
        errdefer for (p.bufs[0..made]) |b| b.buffer.destroy();
        for (&p.bufs, 0..) |*b, i| {
            b.* = .{ .buffer = try pool.createBuffer(@intCast(i * one), w, h, stride, .argb8888) };
            made += 1;
            b.buffer.setListener(*Buf, listener, b);
        }
        p.map = map;
        p.pixels = std.mem.bytesAsSlice(u32, map);
        p.w = w;
        p.h = h;
    }

    /// Index of a buffer the compositor is not using, if any.
    pub fn acquire(p: *const Pair) ?usize {
        if (!p.bufs[0].busy) return 0;
        if (!p.bufs[1].busy) return 1;
        return null;
    }

    /// The pixels of buffer `i`.
    pub fn pixelsOf(p: *const Pair, i: usize) []u32 {
        const n: usize = @as(usize, @intCast(p.w)) * @as(usize, @intCast(p.h));
        return p.pixels[i * n ..][0..n];
    }
};

fn listener(_: *wl.Buffer, event: wl.Buffer.Event, buf: *Buf) void {
    switch (event) {
        .release => buf.busy = false,
    }
}
