// SPDX-License-Identifier: GPL-3.0
//
// Drag and drop between clients (a file from Thunar into a browser, text into
// a terminal, a tab out of a window).
//
// wlroots runs the protocol (wl_data_device: offers, enter/motion/drop, the
// grab that keeps everything else from the pointer while it lasts). What the
// compositor owes it:
//
//   * start the drag when a client asks, if the request carries the serial of
//     a button press or touch it really had (`request_start_drag`); a request
//     without one is refused and its source destroyed;
//   * show the drag icon at the pointer, above everything, and never let it
//     be the "surface under the pointer" (the drop target is what lies under
//     the icon: `Cursor.hitAt` skips it);
//   * keep telling wlroots what is under the pointer or finger (the normal
//     `pointerNotifyEnter`/`Motion` do that, the grab passes them on);
//   * Escape cancels (the protocol leaves that to us);
//   * afterwards, put pointer and keyboard back in order: the grab swallowed
//     enter and focus changes.
//
// Nothing here runs unless a drag is under way: one listener on the seat, and
// `icon_tree == null` makes every hook below return at once.

const std = @import("std");
const log = std.log.scoped(.dnd);

const wayland = @import("wayland");
const wl = wayland.server.wl;
const wlr = @import("wlroots");

const Server = @import("server.zig").Server;

const key_escape: u32 = 1; // evdev KEY_ESC

pub const Dnd = struct {
    server: *Server,
    /// The drag under way, if any.
    active: ?*wlr.Drag = null,
    /// Its icon in the scene (null: no icon, or it is already gone).
    icon_tree: ?*wlr.SceneTree = null,
    /// Runs once after a drag ended, outside wlroots' own teardown.
    after: ?*wl.EventSource = null,

    request_start: wl.Listener(*wlr.Seat.event.RequestStartDrag) = .init(onRequestStart),
    start: wl.Listener(*wlr.Drag) = .init(onStart),
    drag_destroy: wl.Listener(*wlr.Drag) = .init(onDragDestroy),
    icon_destroy: wl.Listener(*wlr.Drag.Icon) = .init(onIconDestroy),

    pub fn init(d: *Dnd, server: *Server) void {
        d.* = .{ .server = server };
        server.seat.events.request_start_drag.add(&d.request_start);
        server.seat.events.start_drag.add(&d.start);
    }

    pub fn deinit(d: *Dnd) void {
        if (d.after) |s| s.remove();
        d.after = null;
        if (d.active != null) {
            d.drag_destroy.link.remove();
            if (d.icon_tree != null) d.icon_destroy.link.remove();
        }
        d.request_start.link.remove();
        d.start.link.remove();
    }

    // ---- start -------------------------------------------------------------------------

    /// A client wants to drag. Valid only with the serial of the press (or
    /// touch) that is still held, and one drag at a time.
    fn onRequestStart(listener: *wl.Listener(*wlr.Seat.event.RequestStartDrag), event: *wlr.Seat.event.RequestStartDrag) void {
        const d: *Dnd = @fieldParentPtr("request_start", listener);
        const seat = d.server.seat;
        if (d.active == null) {
            if (seat.validatePointerGrabSerial(event.origin, event.serial)) {
                seat.startPointerDrag(event.drag, event.serial);
                return;
            }
            var point: *wlr.TouchPoint = undefined;
            if (seat.validateTouchGrabSerial(event.origin, event.serial, &point)) {
                seat.startTouchDrag(event.drag, event.serial, point);
                return;
            }
        }
        log.debug("drag refused: no matching press", .{});
        if (event.drag.source) |source| source.destroy();
    }

    /// The drag began (pointer or touch): its icon goes into the scene.
    fn onStart(listener: *wl.Listener(*wlr.Drag), drag: *wlr.Drag) void {
        const d: *Dnd = @fieldParentPtr("start", listener);
        d.active = drag;
        drag.events.destroy.add(&d.drag_destroy);
        const icon = drag.icon orelse return;
        // Created last under the scene root: above windows, Dock and menus.
        d.icon_tree = wlr.SceneTree.createSceneDragIcon(&d.server.scene.tree, icon) catch {
            log.warn("out of memory: the drag has no icon", .{});
            return;
        };
        icon.events.destroy.add(&d.icon_destroy);
        const c = &d.server.cursor;
        d.follow(c.wlr_cursor.x, c.wlr_cursor.y);
    }

    // ---- while it lasts ----------------------------------------------------------------

    pub fn dragging(d: *const Dnd) bool {
        return d.active != null;
    }

    /// A finger (not the pointer) holds the drag.
    pub fn byTouch(d: *const Dnd) bool {
        const drag = d.active orelse return false;
        return drag.grab_type == .keyboard_touch;
    }

    /// The pointer or finger is at (x, y) on the desk: the icon follows.
    pub fn follow(d: *Dnd, x: f64, y: f64) void {
        const tree = d.icon_tree orelse return;
        tree.node.setPosition(@intFromFloat(@floor(x)), @intFromFloat(@floor(y)));
    }

    /// Is `node` part of the icon? The icon lies under the pointer by
    /// construction and must not count as what the pointer is over.
    pub fn isIcon(d: *const Dnd, node: *wlr.SceneNode) bool {
        const tree = d.icon_tree orelse return false;
        var t = node.parent;
        while (t) |p| : (t = p.node.parent) {
            if (p == tree) return true;
        }
        return false;
    }

    /// Run `f` with the icon out of the hit test. Only while there is one.
    pub fn hide(d: *Dnd, enabled: bool) void {
        if (d.icon_tree) |tree| tree.node.setEnabled(enabled);
    }

    /// Escape cancels the drag (the key is consumed). True: it did.
    pub fn cancelOnKey(d: *Dnd, evdev: u32) bool {
        if (evdev != key_escape) return false;
        const drag = d.active orelse return false;
        if (drag.grab_type == .keyboard_touch) {
            d.server.seat.touchEndGrab();
        } else {
            d.server.seat.pointerEndGrab();
        }
        return true;
    }

    // ---- end ---------------------------------------------------------------------------

    fn onIconDestroy(listener: *wl.Listener(*wlr.Drag.Icon), _: *wlr.Drag.Icon) void {
        const d: *Dnd = @fieldParentPtr("icon_destroy", listener);
        d.icon_destroy.link.remove();
        d.icon_tree = null; // wlroots takes the node down with the icon
    }

    fn onDragDestroy(listener: *wl.Listener(*wlr.Drag), _: *wlr.Drag) void {
        const d: *Dnd = @fieldParentPtr("drag_destroy", listener);
        d.drag_destroy.link.remove();
        if (d.icon_tree != null) {
            d.icon_destroy.link.remove();
            d.icon_tree = null;
        }
        d.active = null;
        // wlroots is still taking the drag down: restore after it is done.
        if (d.after == null) {
            d.after = d.server.loop.addIdle(*Dnd, restore, d) catch null;
            if (d.after == null) restore(d);
        }
    }

    /// The grab swallowed enter and focus changes: tell the surface under the
    /// pointer again, and give the keyboard back to whoever should have it
    /// (with focus_follows_mouse that may be another window by now).
    fn restore(d: *Dnd) void {
        d.after = null;
        if (d.active != null) return; // the next drag began already
        const server = d.server;
        server.cursor.refresh();
        server.restoreKeyboardFocus();
    }
};
