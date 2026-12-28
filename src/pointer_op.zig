// SPDX-License-Identifier: GPL-3.0
//
// Moving and resizing a window with the pointer: the state machine of
// `types.OpState`.
//
//   idle --begin--> requested --startPending--> running --release--> ending --finish--> idle
//                       |                                                                  ^
//                       `-- button up / window gone before the next pass ------------------'
//
// `requested` exists to keep one rule: an operation starts at a pass boundary,
// with the window's geometry of that moment, and ends at one.
//
// The cursor feeds `setDelta` (distance from where the press happened) and the
// manage pass calls `startPending`, `apply` and `finish` (manage.zig).

const std = @import("std");

const model = @import("model.zig");
const types = model.types;
const action = model.action;
const workspace = model.workspace;
const snap = @import("snap.zig");
const maxgeom = @import("maxgeom.zig");

const Seat = types.Seat;
const Window = types.Window;
const WindowManager = types.WindowManager;

/// An operation is in progress and the pointer belongs to it, not to clients.
pub fn grabbing(seat: *const Seat) bool {
    return seat.op_state == .requested or seat.op_state == .running;
}

/// Record the intent to start `op` on `win`. The button that started it is
/// held (`seat.op_button_down`).
pub fn begin(wm: *WindowManager, seat: *Seat, op: types.PointerOp, win: ?*Window) bool {
    if (seat.op_state != .idle) return false; // one operation at a time
    const w = win orelse return false;
    if (w.workspace == null or w.closed) return false;

    seat.op = op;
    seat.op_state = .requested;
    seat.op_window = w;
    seat.op_dx = 0;
    seat.op_dy = 0;
    seat.op_detached = false;
    seat.op_lock_x = false;
    seat.op_max_dragged = false;
    seat.op_button_down = true;

    // Which corner a resize pulls on: the one nearest the pointer. A
    // client-requested resize overrides this with the real handle.
    const t = w.target;
    seat.op_resize_left = seat.pointer_x < t.x + @divTrunc(t.w, 2);
    seat.op_resize_top = seat.pointer_y < t.y + @divTrunc(t.h, 2);

    action.requestFocus(wm, w);
    return true;
}

/// The pointer is `dx`, `dy` away from where the operation began.
pub fn setDelta(seat: *Seat, dx: i32, dy: i32) void {
    seat.op_dx = dx;
    seat.op_dy = dy;
}

/// The button went up.
pub fn release(seat: *Seat) void {
    seat.op_button_down = false;
    switch (seat.op_state) {
        // The pass never saw it: nothing to end.
        .requested => cancel(seat),
        .running => seat.op_state = .ending,
        .ending, .idle => {},
    }
}

fn cancel(seat: *Seat) void {
    seat.op = .none;
    seat.op_state = .idle;
    seat.op_window = null;
}

/// Top of every pass, before layout.
pub fn startPending(wm: *WindowManager) void {
    var it = wm.seats.first();
    while (it) |seat| : (it = types.nextSeat(seat, wm)) {
        if (seat.op_state != .requested) continue;

        const w = seat.op_window;
        const alive = w != null and w.?.workspace != null and !w.?.closed;
        if (!alive or !seat.op_button_down) {
            // Target vanished, or the button is already up: do not start an
            // operation that could never be released.
            cancel(seat);
            continue;
        }
        seat.op_state = .running;
        snapshot(seat, w.?);
    }
}

/// Remember the geometry the operation started from (output-local content
/// rect, and whether the window is floating already).
fn snapshot(seat: *Seat, w: *Window) void {
    const out = (w.workspace orelse return).output;
    seat.op_start_rect = .{
        .x = w.target.x - out.rect.x,
        .y = w.target.y - out.rect.y,
        .w = w.target.w,
        .h = w.target.h,
    };
    seat.op_detached = w.mode == .floating;
    if (w.mode == .floating) {
        w.float_rect = seat.op_start_rect;
        w.has_float_rect = true;
    }
}

/// Apply the CUMULATIVE delta (`start + delta`, never `+=`). Runs every pass
/// while an operation is running.
pub fn apply(wm: *WindowManager) void {
    var it = wm.seats.first();
    while (it) |seat| : (it = types.nextSeat(seat, wm)) applyOne(wm, seat);
}

fn applyOne(wm: *WindowManager, seat: *Seat) void {
    if (seat.op_state != .running and seat.op_state != .ending) return;
    const w = seat.op_window orelse return;
    if (w.workspace == null or w.closed) return;
    // Fullscreen windows do not move or resize.
    if (w.mode == .fullscreen) return;

    switch (seat.op) {
        .none => {},
        .move => {
            if (w.mode == .tiled and wm.cfg.tiled_drag == .reorder) {
                reorder(wm, seat, w);
                return;
            }
            if (!detach(wm, seat, w)) return;
            if (w.max_kind != null and !dragMaximized(wm, seat, w)) return;
            w.float_rect.x = seat.op_start_rect.x + seat.op_dx;
            w.float_rect.y = seat.op_start_rect.y + seat.op_dy;
            if (seat.op_state == .ending) snapWindow(wm, seat, w);
        },
        .resize => {
            if (!detach(wm, seat, w)) return;
            // Resized by hand: no longer "maximized". A mere click keeps it.
            if (seat.op_dx != 0 or seat.op_dy != 0) w.max_kind = null;
            w.float_rect = resizedRect(seat, w, wm.cfg.min_window_size);
            w.has_float_rect = true;
        },
    }
}

/// A maximized window is being moved: what `drag_maximized_window` says.
/// False: it stays where it is (a mere click, or `no_move`).
fn dragMaximized(wm: *WindowManager, seat: *Seat, w: *Window) bool {
    if (!seat.op_max_dragged) {
        // A click without motion changes nothing, whatever the threshold.
        const moved = @abs(seat.op_dx) + @abs(seat.op_dy);
        if (moved == 0 or moved < wm.cfg.drag_threshold) return false;
        if (wm.cfg.drag_maximized_window == .no_move) return false;
        seat.op_max_dragged = true;
    }
    switch (wm.cfg.drag_maximized_window) {
        .move => {},
        .no_move => return false,
        .unmaximize => w.max_kind = null,
        .restore_geometry => {
            const out = (w.workspace orelse return false).output;
            const start = seat.op_start_rect;
            const old = w.max_restore;
            // The grabbed point of the title bar stays under the pointer, at
            // the same share of the width.
            const press = seat.pointer_x - seat.op_dx - out.rect.x;
            const into = std.math.clamp(press - start.x, 0, @max(start.w, 0));
            const share = @divTrunc(@as(i64, into) * old.w, @max(start.w, 1));
            seat.op_start_rect = .{ .x = press - @as(i32, @intCast(share)), .y = start.y, .w = old.w, .h = old.h };
            w.float_rect = seat.op_start_rect;
            w.max_kind = null;
        },
    }
    return true;
}

const Snap = struct { out: *types.Output, kind: types.MaxKind };

/// What letting go now would do (`window_snapping`): only a floating window
/// that was really dragged, never a mere click next to an edge.
fn snapTarget(wm: *WindowManager, seat: *const Seat) ?Snap {
    const cfg = &wm.cfg;
    if (!cfg.window_snapping or seat.op != .move) return null;
    if (seat.op_state != .running and seat.op_state != .ending) return null;
    const w = seat.op_window orelse return null;
    if (w.mode != .floating or w.workspace == null or w.closed) return null;
    if (w.max_kind != null and cfg.drag_maximized_window == .no_move) return null;
    if (@abs(seat.op_dx) + @abs(seat.op_dy) < cfg.drag_threshold) return null;
    const out = types.outputAt(wm, seat.pointer_x, seat.pointer_y) orelse return null;
    const r = out.rect;
    const kind = snap.detect(.{ .x = r.x, .y = r.y, .w = r.w, .h = r.h }, seat.pointer_x, seat.pointer_y, .{
        .edge = cfg.snap_edge_detect,
        .corner = cfg.snap_corner_detect,
        .top_maximizes = cfg.snap_top_maximizes,
    }) orelse return null;
    return .{ .out = out, .kind = kind };
}

/// The frame (global) a drag in progress would snap to, for the outline.
pub fn snapPreview(wm: *WindowManager) ?types.Rect {
    var it = wm.seats.first();
    while (it) |seat| : (it = types.nextSeat(seat, wm)) {
        if (seat.op_state != .running) continue;
        const s = snapTarget(wm, seat) orelse continue;
        const work = s.out.workArea();
        // Halves, quarters and `full` do not depend on the current frame.
        const f = maxgeom.frame(s.kind, .{ .x = work.x, .y = work.y, .w = work.w, .h = work.h }, .{ .x = 0, .y = 0, .w = 0, .h = 0 });
        return .{ .x = f.x, .y = f.y, .w = f.w, .h = f.h };
    }
    return null;
}

/// The button went up on an edge: maximize there.
fn snapWindow(wm: *WindowManager, seat: *Seat, w: *Window) void {
    const s = snapTarget(wm, seat) orelse return;
    if (w.workspace.?.output != s.out) {
        workspace.moveToWorkspace(wm, w, s.out.ws()) catch return;
        workspace.activate(w);
        wm.active_output = s.out;
    }
    // "Unmaximize" leads back to where the drag began, not to the screen edge.
    // A window that stayed maximized while dragged keeps its older way back.
    const back = if (w.max_kind != null) w.max_restore else seat.op_start_rect;
    w.float_rect = back;
    w.has_float_rect = true;
    w.max_kind = null;
    action.windowOp(wm, w, .{ .maximize = s.kind });
}

/// A tiled window must be dragged `drag_threshold` pixels before it leaves the
/// strip, so a plain click with the mouse modifier changes nothing. Returns
/// false while the window is still below the threshold.
fn detach(wm: *WindowManager, seat: *Seat, w: *Window) bool {
    if (seat.op_detached) return true;
    const moved = @abs(seat.op_dx) + @abs(seat.op_dy);
    if (moved < wm.cfg.drag_threshold) return false;

    workspace.floatWindow(wm, w);
    w.float_rect = seat.op_start_rect;
    w.has_float_rect = true;
    seat.op_detached = true;
    workspace.activate(w);
    return true;
}

/// `tiled_drag = "reorder"`: a tiled window follows the pointer through the
/// strip. After `drag_threshold` pixels (a plain click with the mouse
/// modifier changes nothing) it is put where the pointer is, every pass, so
/// the strip makes room while you drag. Over another output it moves to the
/// workspace shown there.
fn reorder(wm: *WindowManager, seat: *Seat, w: *Window) void {
    if (!seat.op_detached) {
        if (@abs(seat.op_dx) + @abs(seat.op_dy) < wm.cfg.drag_threshold) return;
        seat.op_detached = true;
    }
    const ws = w.workspace orelse return;
    if (types.outputAt(wm, seat.pointer_x, seat.pointer_y)) |out| {
        if (out != ws.output) {
            // Only the output changes in this pass. Where in the new strip it
            // goes is decided in the next one: until the layout has run, the
            // window's geometry is the old output's, and dropTarget reads it.
            workspace.moveToWorkspace(wm, w, out.ws()) catch return;
            workspace.activate(w);
            wm.active_output = out;
            wm.follow_request = true;
            return;
        }
    }
    const drop = workspace.dropTarget(&ws.strip, w, seat.pointer_x, seat.pointer_y);
    if (workspace.dropWindow(wm, w, drop)) wm.follow_request = true;
}

/// New content rect for a resize, from the start rect and the cumulative delta.
pub fn resizedRect(seat: *const Seat, w: *const Window, min_size: i32) types.Rect {
    var r = seat.op_start_rect;
    const min = @max(min_size, 1);

    var nw = if (seat.op_lock_x) r.w else if (seat.op_resize_left) r.w - seat.op_dx else r.w + seat.op_dx;
    var nh = if (seat.op_resize_top) r.h - seat.op_dy else r.h + seat.op_dy;
    const c = w.clampSize(@max(nw, min), @max(nh, min), min);
    nw = c.w;
    nh = c.h;

    // Growing from the left/top edge moves the origin so the opposite edge
    // stays put.
    if (seat.op_resize_left and !seat.op_lock_x) r.x += r.w - nw;
    if (seat.op_resize_top) r.y += r.h - nh;
    r.w = nw;
    r.h = nh;
    return r;
}

/// End of every pass (after layout, so the last delta is in the final frame).
pub fn finish(wm: *WindowManager) void {
    var it = wm.seats.first();
    while (it) |seat| : (it = types.nextSeat(seat, wm)) {
        if (seat.op_state != .ending) continue;
        cancel(seat);
        seat.op_button_down = false;
    }
}

/// A window is going away: an operation on it ends.
pub fn forget(seat: *Seat, win: *const Window) void {
    if (seat.op_window != win) return;
    seat.op_window = null;
    switch (seat.op_state) {
        .requested => cancel(seat),
        .running => seat.op_state = .ending,
        .ending, .idle => {},
    }
}

// ---- tests ------------------------------------------------------------------------

const testing = std.testing;

fn testSeat() Seat {
    return .{ .obj = undefined };
}

test "resizedRect: growing from the right/bottom, and from the left/top keeps the far edge" {
    var s = testSeat();
    var w: Window = .{ .obj = undefined, .node = undefined };
    s.op_start_rect = .{ .x = 100, .y = 100, .w = 400, .h = 300 };

    s.op_resize_left = false;
    s.op_resize_top = false;
    s.op_dx = 50;
    s.op_dy = -20;
    const a = resizedRect(&s, &w, 100);
    try testing.expectEqual(types.Rect{ .x = 100, .y = 100, .w = 450, .h = 280 }, a);

    s.op_resize_left = true;
    s.op_resize_top = true;
    const b = resizedRect(&s, &w, 100);
    // Width 350, height 320: origin moves so the right/bottom edge stays.
    try testing.expectEqual(types.Rect{ .x = 150, .y = 80, .w = 350, .h = 320 }, b);
    try testing.expectEqual(@as(i32, 500), b.x + b.w);
    try testing.expectEqual(@as(i32, 400), b.y + b.h);

    // Never below the minimum.
    s.op_dx = 1000;
    try testing.expectEqual(@as(i32, 100), resizedRect(&s, &w, 100).w);
}

test "release before the pass cancels, release while running ends" {
    var s = testSeat();
    s.op_state = .requested;
    s.op_button_down = true;
    release(&s);
    try testing.expectEqual(types.OpState.idle, s.op_state);
    try testing.expect(!grabbing(&s));

    s.op_state = .running;
    try testing.expect(grabbing(&s));
    release(&s);
    try testing.expectEqual(types.OpState.ending, s.op_state);
    try testing.expect(!grabbing(&s));
}

test "forget: an operation on a closed window ends" {
    var s = testSeat();
    var w: Window = .{ .obj = undefined, .node = undefined };
    s.op_window = &w;
    s.op_state = .running;
    forget(&s, &w);
    try testing.expect(s.op_window == null);
    try testing.expectEqual(types.OpState.ending, s.op_state);
}
