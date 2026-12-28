// SPDX-License-Identifier: GPL-3.0
//
// The manage pass: place new windows, run what was queued, decide the focus,
// lay out, and tell a `Sink` what the result is. It names no compositor
// library, so it is tested with a fake sink (see the tests at the end).
//
//   events (map, unmap, key, output change, SIGHUP, ...)
//        |  edit the model, `backend.manageDirty`
//        v
//   run(wm, sink)      one pass per turn of the event loop, never nested
//        |  reap, reload, place new windows, run queued commands,
//        |  decide the focus, lay out, then tell the sink the result
//        v
//   Sink               what the compositor does about it (xdg configure,
//                      scene nodes, keyboard focus)
//
// Nothing here names wlroots. That keeps the whole pass testable without a
// display.

const std = @import("std");
const log = std.log.scoped(.manage);

const model = @import("model.zig");
const types = model.types;
const config = model.config;
const layout = model.layout;
const workspace = model.workspace;
const action = model.action;
const boot = @import("boot.zig");
const pointer_op = @import("pointer_op.zig");
const placing = @import("placing.zig");
const perf = @import("perf.zig");
const titlebar = @import("titlebar.zig");
const outputs = @import("outputs.zig");
const dockhost = @import("dockhost.zig");
const diag = @import("diag.zig");
const motion = model.motion;
const miniaturize = @import("miniaturize.zig");
const dock_model = @import("dock_model.zig");
const backend = @import("backend.zig");

const Window = types.Window;
const Output = types.Output;
const Seat = types.Seat;
const WindowManager = types.WindowManager;

// ============================================================================
// The compositor side
// ============================================================================

/// What the client is told. A field that is null is not sent.
pub const Configure = struct {
    /// Content size, borders excluded.
    size: ?struct { w: i32, h: i32 } = null,
    /// The window sits in a column (drops rounded corners, shadows).
    tiled: ?bool = null,
    /// Enter (true) or leave (false) fullscreen on the window's output.
    fullscreen: ?bool = null,
};

/// Which colours the title bar of a window has (Window Maker's F/P/U).
pub const TitleState = enum {
    focused,
    /// The window whose dialog (a window with it as parent) has the focus.
    pfocused,
    unfocused,
};

/// Where and how a window is drawn.
pub const Placement = struct {
    visible: bool,
    /// Content rectangle (borders and the window frame excluded) in layout coordinates.
    rect: types.Rect = .{},
    /// Window Maker's frame: the title bar above `rect` and the resize bar
    /// below it (0: none). The border surrounds all of it.
    top: i32 = 0,
    bottom: i32 = 0,
    title_state: TitleState = .unfocused,
    /// Rolled up: only the title bar shows, the client is hidden.
    shaded: bool = false,
    /// Above or below the other floating windows.
    stacking: types.Stacking = .normal,
    /// NoMiniaturizeButton / NoCloseButton in WMWindowAttributes.
    left_button: bool = true,
    right_button: bool = true,
    border: types.BorderKind = .none,
    border_width: i32 = 0,
    mode: types.Mode = .tiled,
    /// The window holds the keyboard focus: it goes on top of its layer.
    raise: bool = false,
    /// The part of the frame (content, title bar, resize bar and border) to
    /// show, relative to the content's top-left corner. Null: all of it. Set while a window opens
    /// and while a column is scrolled under the Dock.
    clip: ?types.Rect = null,
    /// Its column fills the work area (told to the client as `maximized`).
    maximized: bool = false,
    /// null: an ordinary window. Else a DockApp: drawn directly over the Dock
    /// tiles that are above (true) or below (false) the windows, instead of in
    /// the layer of its mode (view.zig).
    dockapp_up: ?bool = null,
};

pub const Sink = struct {
    ctx: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        configure: *const fn (ctx: *anyopaque, win: *Window, c: Configure) void,
        place: *const fn (ctx: *anyopaque, win: *Window, p: Placement) void,
        /// Keyboard focus to `win`, or to nobody.
        focus: *const fn (ctx: *anyopaque, win: ?*Window) void,
        /// The window is gone from the model; free what the compositor kept
        /// for it. The `Window` itself is freed by the caller afterwards.
        release: *const fn (ctx: *anyopaque, win: *Window) void,
        /// `wm.quit` was set: end the event loop.
        quit: *const fn (ctx: *anyopaque) void,
        /// `warp_mouse_to_focus`: put the pointer at this point of the
        /// layout (the middle of the window that just got the focus).
        warp: *const fn (ctx: *anyopaque, x: i32, y: i32) void,
    };

    pub fn configure(s: Sink, win: *Window, c: Configure) void {
        s.vtable.configure(s.ctx, win, c);
    }
    pub fn place(s: Sink, win: *Window, p: Placement) void {
        s.vtable.place(s.ctx, win, p);
    }
    fn focus(s: Sink, win: ?*Window) void {
        s.vtable.focus(s.ctx, win);
    }
    fn release(s: Sink, win: *Window) void {
        s.vtable.release(s.ctx, win);
    }
    fn quit(s: Sink) void {
        s.vtable.quit(s.ctx);
    }
    fn warp(s: Sink, x: i32, y: i32) void {
        s.vtable.warp(s.ctx, x, y);
    }
};

// ============================================================================
// Creating and changing model objects (called by the event handlers)
// ============================================================================

pub fn createWindow(wm: *WindowManager, obj: *backend.Window, node: *backend.Node) !*Window {
    const win = try wm.gpa.create(Window);
    win.* = .{ .obj = obj, .node = node };
    wm.windows.append(win);
    return win;
}

/// Replace a string the client set (title, app_id). Null clears it.
pub fn setString(wm: *WindowManager, dst: *?[]u8, src: ?[]const u8) void {
    if (dst.*) |old| wm.gpa.free(old);
    dst.* = if (src) |s| wm.gpa.dupe(u8, s) catch null else null;
}

/// The client's size hints (xdg min/max size; 0 = none).
pub fn setHints(win: *Window, min_w: i32, min_h: i32, max_w: i32, max_h: i32) void {
    win.min_w = min_w;
    win.min_h = min_h;
    win.max_w = max_w;
    win.max_h = max_h;
}

/// The client reported the size its content has now.
pub fn setActualSize(win: *Window, w: i32, h: i32) void {
    win.actual_w = w;
    win.actual_h = h;
    win.ready = w > 0 and h > 0;
}

/// What a toplevel has said about its size before it is mapped.
pub const InitialHints = struct { min_w: i32 = 0, min_h: i32 = 0, max_w: i32 = 0, max_h: i32 = 0 };
pub const InitialSize = struct { w: i32, h: i32 };

/// The size a NEW window will be given by the first manage pass, worked out
/// before there is a `Window` at all.
///
/// Why: a toplevel is only mapped (and only becomes a `Window`) after its
/// first buffer, and that buffer is drawn for whatever size the very first
/// configure said. That configure used to be 0x0, "pick your own size", so
/// every client drew its first frame at its default size, was mapped, got its
/// real size from the first pass and drew everything again: two renders, one
/// of them thrown away, and a first visible frame that is the wrong one. With
/// the size known here the first buffer is already the right one.
///
/// It must agree with `layout.compute` + `applyManage` for the plain case (a
/// new tiled window in a new column) and say nothing for every case in which
/// the window will not simply get a column of the default width: dialogs,
/// windows that cannot be resized, floating or special rules, a window that
/// stacks into an existing column, one that starts on another workspace.
/// null then means "0x0, the client picks", which is what always happened.
/// A wrong guess costs one more configure, like before; it never breaks.
pub fn initialSize(wm: *WindowManager, app_id: ?[]const u8, has_parent: bool, hints: InitialHints) ?InitialSize {
    const cfg = &wm.cfg;
    if (has_parent) return null;
    if (hints.min_w > 0 and hints.min_w == hints.max_w and hints.min_h > 0 and hints.min_h == hints.max_h) return null;

    // Every window floats in the classic layout: the client picks its size.
    if (cfg.window_layout == .classic) return null;

    const out = types.workingOutput(wm) orelse return null;
    const attrs = wm.attrs.lookup(app_id);
    if (attrs.floating orelse false) return null;
    if (attrs.is("omnipresent") or attrs.is("keep_on_top") or attrs.is("start_maximized") or attrs.is("unfocusable")) return null;
    if (attrs.start_workspace != null) return null;
    if (cfg.new_window == .stack and out.ws().strip.active != null) return null;

    const work = out.workArea();
    const bw: i32 = if (attrs.is("no_border")) 0 else cfg.border_width;
    const outer_w = layout.columnWidthFor(work.w, cfg.default_column_width, cfg);
    const col_h = @max(1, work.h - 2 * cfg.outer_gap);

    // The same arithmetic as `layout.compute` (one window: the whole column)
    // and `Window.clampSize`.
    var w: i32 = @max(1, outer_w - 2 * bw);
    var h: i32 = @max(1, col_h - 2 * bw - titlebar.topFor(cfg, attrs));
    w = @max(w, @max(cfg.min_window_size, hints.min_w));
    h = @max(h, @max(cfg.min_window_size, hints.min_h));
    if (hints.max_w > 0) w = @min(w, @max(hints.max_w, hints.min_w));
    if (hints.max_h > 0) h = @min(h, @max(hints.max_h, hints.min_h));
    return .{ .w = @max(1, w), .h = @max(1, h) };
}

/// A monitor appeared. `now` is milliseconds on a clock that only goes
/// forward (the monitor manager settles after a quiet time).
pub fn createOutput(wm: *WindowManager, obj: *backend.Output, now: u64) !*Output {
    const out = try wm.gpa.create(Output);
    errdefer wm.gpa.destroy(out);
    out.* = .{ .obj = obj };

    // Workspaces need a stable address (Strip and Column keep back-pointers),
    // which is why the array lives inside the heap-allocated Output.
    out.workspace_count = wm.cfg.workspace_count;
    var i: u32 = 0;
    while (i < out.workspace_count) : (i += 1) out.workspaces[i].init(out, i);

    wm.outputs.append(out);
    wm.monitors.changed(now);
    return out;
}

/// The monitor's place on the desk, or its identity, changed.
pub fn setOutputRect(wm: *WindowManager, out: *Output, rect: types.Rect, now: u64) void {
    if (std.meta.eql(out.rect, rect)) return;
    out.rect = rect;
    wm.monitors.changed(now);
}

/// The part of the monitor layer-shell bars and panels leave free (null: all
/// of it). The compositor calls it after every arrangement of the layer
/// surfaces; windows are placed inside it (`Output.workArea`).
pub fn setOutputUsable(wm: *WindowManager, out: *Output, usable: ?types.Rect) void {
    if (std.meta.eql(out.usable, usable)) return;
    out.usable = usable;
    backend.manageDirty(wm.obj);
}

pub fn setOutputInfo(wm: *WindowManager, out: *Output, name: []const u8, make: ?[]const u8, model_name: ?[]const u8, description: ?[]const u8, scale: i32, now: u64) void {
    out.mon.name.set(name);
    if (make) |s| out.mon.make.set(s);
    if (model_name) |s| out.mon.model.set(s);
    if (description) |s| out.mon.description.set(s);
    out.mon.scale = scale;
    out.mon.complete = true;
    wm.monitors.changed(now);
}

/// The scale of the output changed (a `monitor()` rule set it).
pub fn setOutputScale(wm: *WindowManager, out: *Output, scale: i32) void {
    if (out.mon.scale == scale) return;
    out.mon.scale = scale;
    backend.manageDirty(wm.obj);
}

/// The monitor is gone. Its windows move on in the next pass.
pub fn removeOutput(wm: *WindowManager, out: *Output, now: u64) void {
    out.removed = true;
    wm.monitors.changed(now);
}

pub fn createSeat(wm: *WindowManager, obj: *backend.Seat) !*Seat {
    const seat = try wm.gpa.create(Seat);
    seat.* = .{ .obj = obj };
    wm.seats.append(seat);
    return seat;
}

/// Focus request from the pointer (click, hover) or a client (activation).
pub fn requestFocus(wm: *WindowManager, win: *Window) void {
    action.requestFocus(wm, win);
}

/// A client asked to enter or leave fullscreen.
pub fn requestFullscreen(wm: *WindowManager, win: *Window, on: bool) void {
    if (win.workspace == null) return;
    wm.pending_fullscreen = .{ .win = win, .on = on };
    backend.manageDirty(wm.obj);
}

/// A client asked for its column to be (un)maximized. Maximize in a tiling
/// layout means the column fills the work area.
pub fn requestMaximize(wm: *WindowManager, win: *Window, on: bool) void {
    const col = win.column orelse return;
    if (col.isMaximized() != on) workspace.toggleMaximized(wm, col);
    wm.follow_request = true;
    backend.manageDirty(wm.obj);
}

/// A client asked to be minimized (Window Maker: miniaturized).
pub fn requestMinimize(wm: *WindowManager, win: *Window) void {
    if (win.workspace == null) return;
    workspace.minimize(wm, win);
    wm.follow_request = true;
    backend.manageDirty(wm.obj);
}

/// The client's app_id arrived or changed: its Window Maker attributes
/// (WMWindowAttributes) follow it. Whether it floats is only revisited for a
/// window that is already placed (a DockApp declares itself late); a new one
/// is decided by `placeNew`.
pub fn appIdChanged(wm: *WindowManager, win: *Window) void {
    win.attrs = wm.attrs.lookup(win.app_id);
    recheckFloating(wm, win);
    backend.manageDirty(wm.obj);
}

/// Attributes or size hints changed after the window was placed: it may
/// have to leave the strip now (a DockApp declares itself late, a dialog
/// reports min == max late).
pub fn recheckFloating(wm: *WindowManager, win: *Window) void {
    if (win.new or win.mode != .tiled) return;

    win.sticky = win.attrs.is("omnipresent");
    const should_float = win.attrs.floating orelse
        (wantsFloating(win) or win.attrs.is("omnipresent") or win.attrs.is("keep_on_top"));
    if (should_float) workspace.floatWindow(wm, win);
}

/// The window is gone (unmapped or destroyed). The pass frees it.
pub fn closeWindowObject(wm: *WindowManager, win: *Window) void {
    win.closed = true;
    backend.manageDirty(wm.obj);
}

// ============================================================================
// The pass
// ============================================================================

/// One pass. `now_ms` is the time on a clock that only goes forward, read once
/// so that every animation of the pass sees the same moment.
pub fn run(wm: *WindowManager, sink: Sink, now_ms: u64) void {
    // WMAKER_CHECKS=1 and SIGUSR1 (diag.zig): look at the model after the pass.
    defer diag.maybeCheck(wm);
    defer diag.maybeDump(wm);

    // 0. Time. `anim_active` is raised again below by whatever still moves;
    //    when nothing does, the compositor asks for no further frames.
    wm.clock.setSlowdown(wm.cfg.anim_slowdown);
    wm.clock.advance(now_ms);
    wm.anim_active = false;

    // 1. Drop what is gone.
    reapWindows(wm, sink);
    reapOutputs(wm);

    // 1b. Monitors that have been quiet long enough: rules, profile. The
    //     compositor wakes the loop for it (`outputs.settleWaitMs`).
    outputs.settle(wm, now_ms);

    // 1c. DockApps are icons, not windows: out of the model's windows now.
    adoptDockApps(wm, sink);

    // 2. A config reload asked for by SIGHUP. Before the queue: it runs the
    //    queue itself first, on the config that produced it.
    if (wm.reload_pending) {
        wm.reload_pending = false;
        reload(wm);
    }

    // 3. New windows, then what the user pressed since the last pass.
    placeNew(wm);
    pointer_op.startPending(wm);
    pointer_op.apply(wm);
    placing.follow(wm);
    runPending(wm);
    dockhost.runRequests(wm);

    // 3b. The `reload_config` command. After the queue ran.
    if (wm.reload_pending) {
        wm.reload_pending = false;
        reload(wm);
    }

    // 3c. `window_layout` may have changed (a reload, or the first pass):
    //     the windows move between the strip and the floating layer.
    syncLayout(wm);

    // 4. Client-requested fullscreen.
    if (wm.pending_fullscreen) |pf| {
        wm.pending_fullscreen = null;
        if (pf.win.workspace != null and !pf.win.closed) {
            if (pf.on) workspace.setFullscreen(wm, pf.win) else workspace.leaveFullscreen(pf.win);
            workspace.activate(pf.win);
            wm.focus_request = pf.win;
            wm.follow_request = true;
        }
    }

    // 4b. The Dock: tiles follow the programs and the config, and the room it
    //     takes is known before the layout.
    const dock_host = dockhost.update(wm, now_ms);

    // 5. Struts and dynamic workspaces, after everything that moves windows.
    prepareOutputs(wm);

    // 6. Who gets the keyboard focus. Decided BEFORE the layout and made the
    //    active window of its workspace, so the strip scrolls to it.
    const focus_target = resolveFocus(wm);
    if (focus_target) |w| if (w.workspace) |ws| {
        wm.active_output = ws.output;
        workspace.activate(w);
    };

    // 7. Layout: geometry only.
    const layout_span = probeStart(wm, .layout);
    layoutAll(wm);
    probeEnd(wm, layout_span, null);

    // 8. What the compositor has to do about it.
    var it = wm.windows.first();
    while (it) |w| : (it = types.nextWindow(w, wm)) {
        miniaturizeBegin(wm, w);
        const configure_span = probeStart(wm, .configure);
        applyManage(wm, sink, w);
        probeEnd(wm, configure_span, w);
        const place_span = probeStart(wm, .place);
        applyRender(wm, sink, w, w == focus_target);
        probeEnd(wm, place_span, w);
        miniaturizeEnd(wm, w);
    }
    miniaturizeTick(wm);

    // 8b. Where the DockApps go.
    dockhost.apply(wm, dock_host, sink);

    // 9. Keyboard focus.
    var focus_changed = false;
    var sit = wm.seats.first();
    while (sit) |s| : (sit = types.nextSeat(s, wm)) {
        if (setSeatFocus(s, focus_target)) {
            sink.focus(focus_target);
            focus_changed = true;
        }
    }

    // 9b. `warp_mouse_to_focus`: a focus change that came from the keyboard
    //     (or a command) takes the pointer along. One that came from the
    //     pointer must not, or the pointer would jump while it is used.
    // Nor may it move while a window follows the pointer (placing.zig).
    if (focus_changed and wm.cfg.warp_mouse_to_focus and !wm.focus_by_pointer and wm.placing == null) {
        if (focus_target) |w| if ((w.visible orelse false) and w.mode != .fullscreen) {
            sink.warp(w.target.x + @divTrunc(w.target.w, 2), w.target.y + @divTrunc(w.target.h, 2));
        };
    }

    // 10. End a finished pointer operation (after layout, so its last delta is
    //     in the final frame).
    pointer_op.finish(wm);

    // 11. Consumed.
    wm.focus_request = null;
    wm.follow_request = false;
    wm.focus_by_pointer = false;

    if (wm.quit) sink.quit();
}

/// Every window of every output is gone from the model, and so are the
/// outputs and seats. For the end of the session (and for tests).
pub fn shutdown(wm: *WindowManager, sink: Sink) void {
    var it = wm.windows.first();
    while (it) |w| {
        const next = types.nextWindow(w, wm);
        destroyWindow(wm, sink, w);
        it = next;
    }
    while (wm.dock_windows.first()) |w| destroyWindow(wm, sink, w);
    dockhost.deinit(wm);
    while (wm.outputs.first()) |out| {
        types.unlink(&out.link);
        wm.gpa.destroy(out);
    }
    while (wm.seats.first()) |s| {
        types.unlink(&s.link);
        wm.gpa.destroy(s);
    }
    wm.pending.deinit(wm.gpa);
    wm.pending = .empty;
}

// ---- removal ---------------------------------------------------------------------

fn reapWindows(wm: *WindowManager, sink: Sink) void {
    var it = wm.windows.first();
    while (it) |win| {
        const next = types.nextWindow(win, wm);
        if (win.closed) destroyWindow(wm, sink, win);
        it = next;
    }
    var dit = wm.dock_windows.first();
    while (dit) |win| {
        const next = types.nextDockWindow(win, wm);
        if (win.closed) destroyWindow(wm, sink, win);
        dit = next;
    }
}

/// Every window that carries the DockApp tag becomes a DockApp, before
/// anything places it. (The tag may arrive late; then the window is already
/// placed and leaves its strip.)
fn adoptDockApps(wm: *WindowManager, sink: Sink) void {
    var it = wm.windows.first();
    while (it) |win| {
        const next = types.nextWindow(win, wm);
        if (!win.closed and dockhost.isDockApp(win.app_id)) {
            forgetWindow(wm, sink, win);
            dockhost.adopt(wm, win);
            backend.manageDirty(wm.obj);
        }
        it = next;
    }
}

/// A seat has `win` focused, or no seat has anything focused (then whatever
/// is on the workspace is the best target).
fn hadFocus(wm: *WindowManager, win: *Window) bool {
    var any = false;
    var it = wm.seats.first();
    while (it) |s| : (it = types.nextSeat(s, wm)) {
        if (s.focused == win) return true;
        if (s.focused != null) any = true;
    }
    return !any or wm.focus_request == win;
}

fn destroyWindow(wm: *WindowManager, sink: Sink, win: *Window) void {
    log.debug("window `{s}` is gone", .{win.app_id orelse "?"});
    const ws = win.workspace;
    // Only the window that HAD the focus hands it on.
    const was_focus_target = if (ws) |w| w.output.ws() == w and hadFocus(wm, win) else false;

    workspace.unplace(wm, win);
    forgetWindow(wm, sink, win);

    if (wm.focus_request == win) wm.focus_request = null;
    if (wm.dock_activate == win) wm.dock_activate = null;
    if (wm.pending_fullscreen) |pf| if (pf.win == win) {
        wm.pending_fullscreen = null;
    };

    types.unlink(&win.link);
    sink.release(win);
    if (win.app_id) |s| wm.gpa.free(s);
    if (win.title) |s| wm.gpa.free(s);
    wm.gpa.destroy(win);

    // Something must keep the keyboard focus: the next window on the
    // workspace that just lost one.
    if (was_focus_target) {
        if (ws) |w| {
            wm.focus_request = workspace.defaultFocus(w);
            wm.follow_request = true;
        }
    }
}

/// A window is going away: drop every seat reference to it. A seat that had
/// it focused is told at once, not by the focus step of the pass: by then the
/// model no longer remembers that the compositor still points at it.
fn forgetWindow(wm: *WindowManager, sink: Sink, win: *Window) void {
    var it = wm.seats.first();
    while (it) |s| : (it = types.nextSeat(s, wm)) {
        if (s.focused == win) {
            s.focused = null;
            sink.focus(null);
        }
        if (s.previous == win) s.previous = null;
        if (s.hovered == win) s.hovered = null;
        pointer_op.forget(s, win);
    }
    placing.forget(wm, win);
}

fn reapOutputs(wm: *WindowManager) void {
    var it = wm.outputs.first();
    while (it) |out| {
        const next = types.nextOutput(out, wm);
        if (out.removed) {
            outputs.runHook(wm, out, .disconnect);
            const target = outputs.pickOther(wm, out);
            outputs.migrate(wm, out, target);
            if (wm.active_output == out) wm.active_output = target;
            types.unlink(&out.link);
            wm.gpa.destroy(out);
            wm.follow_request = true;
        }
        it = next;
    }
}

// ---- placement ---------------------------------------------------------------------

/// Should a new window float rather than tile? Dialogs (a parent is set) and
/// windows that cannot be resized (min == max) float.
fn wantsFloating(win: *const Window) bool {
    if (win.parent != null) return true;
    if (win.min_w > 0 and win.min_w == win.max_w and win.min_h > 0 and win.min_h == win.max_h) return true;
    return false;
}

/// Does a rule or a hint float this window whatever the layout (Floating,
/// Omnipresent, KeepOnTop, a dialog, a fixed size)?
fn floatsByRule(win: *const Window, attrs: anytype) bool {
    return attrs.floating orelse
        (wantsFloating(win) or attrs.is("omnipresent") or attrs.is("keep_on_top"));
}

/// `window_layout` changed (a reload; the first pass after start): move the
/// windows between the strip and the floating layer. A window the classic
/// layout floated (`forced_float`) goes back into the strip; one that floated
/// for another reason stays where it is.
fn syncLayout(wm: *WindowManager) void {
    const want = wm.cfg.window_layout;
    if (wm.layout_applied == want) return;
    wm.layout_applied = want;

    var it = wm.windows.first();
    while (it) |win| : (it = types.nextWindow(win, wm)) {
        if (win.closed or win.new or win.workspace == null or win.role != .normal) continue;
        const ws = win.workspace.?;
        const was_full = win.mode == .fullscreen;
        switch (want) {
            .classic => {
                if (!was_full and win.mode != .tiled) continue;
                if (was_full and win.restore != .tiled) continue;
                if (was_full) workspace.leaveFullscreen(win);
                if (win.mode == .tiled) {
                    workspace.floatWindow(wm, win);
                    win.forced_float = !floatsByRule(win, win.attrs);
                    // A window that was never on screen (another workspace
                    // before its first pass) has no place to keep.
                    if (win.target.w <= 0) win.has_float_rect = false;
                    if (win.forced_float and ws != ws.output.ws()) win.has_float_rect = false;
                }
                if (was_full) workspace.setFullscreen(wm, win);
            },
            .scrolling => {
                if (!win.forced_float) continue;
                if (floatsByRule(win, win.attrs)) {
                    win.forced_float = false;
                    continue;
                }
                if (was_full and win.restore != .floating) continue;
                if (!was_full and win.mode != .floating) continue;
                if (was_full) workspace.leaveFullscreen(win);
                workspace.tileWindow(wm, win);
                if (was_full) workspace.setFullscreen(wm, win);
            },
        }
    }
}

/// `maximize_keep_focus` applies: the focused tiled window of `ws` sits in a
/// maximized column.
fn holdsFocus(wm: *WindowManager, ws: *types.Workspace) bool {
    if (!wm.cfg.maximize_keep_focus) return false;
    const col = ws.strip.active orelse return false;
    if (!col.isMaximized()) return false;
    const s = wm.seats.first() orelse return false;
    const f = s.focused orelse return false;
    return !f.closed and f.column == col;
}

/// Place every window that is not placed yet, by its Window Maker
/// attributes (StartWorkspace, Omnipresent, KeepOnTop, Floating,
/// StartMaximized, Unfocusable).
pub fn placeNew(wm: *WindowManager) void {
    var it = wm.windows.first();
    while (it) |win| : (it = types.nextWindow(win, wm)) {
        if (!win.new or win.closed) continue;
        const out = types.workingOutput(wm) orelse continue;

        const attrs = wm.attrs.lookup(win.app_id);
        win.attrs = attrs;

        var ws = out.ws();
        if (attrs.start_workspace) |sw| switch (sw) {
            .index => |i| {
                if (i < out.workspace_count) {
                    ws = &out.workspaces[i];
                } else {
                    log.warn("StartWorkspace {d} for `{s}`: only {d} workspaces exist", .{ i + 1, win.app_id orelse "?", out.workspace_count });
                }
            },
            .name => |n| log.warn("StartWorkspace `{s}`: workspace names are not supported yet, use a number", .{n}),
        };

        win.new = false;
        const hold = holdsFocus(wm, ws);
        const prev_col = ws.strip.active;
        const prev_win: ?*Window = if (prev_col) |c| c.focused else null;
        const by_rule = floatsByRule(win, attrs);
        // The classic layout floats everything; the strip is what `scrolling` is.
        const classic = wm.cfg.window_layout == .classic;
        const floating = by_rule or classic;
        win.forced_float = classic and !by_rule;

        if (floating) {
            workspace.placeFloating(ws, win);
            if (win.min_w > 0 and win.min_w == win.max_w) {
                win.actual_w = win.min_w;
                win.actual_h = win.min_h;
            }
            win.sticky = attrs.is("omnipresent");
            placing.begin(wm, win);
        } else {
            workspace.placeTiled(wm, ws, win) catch |err| {
                log.err("cannot place window: {t}", .{err});
                win.new = true;
                continue;
            };
            if (attrs.is("start_maximized")) {
                if (win.column) |col| workspace.toggleMaximized(wm, col);
            }
        }

        if (hold and !floating) {
            ws.strip.active = prev_col;
            if (prev_col) |c| c.focused = prev_win;
            continue;
        }

        if (!attrs.is("unfocusable")) {
            workspace.activate(win);
            // `focus_new_windows = false`: open in the background while some
            // other window holds the focus.
            const background = !wm.cfg.focus_new_windows and blk: {
                const s = wm.seats.first() orelse break :blk false;
                const f = s.focused orelse break :blk false;
                break :blk !f.closed and f.workspace != null;
            };
            // A window opened on another workspace must not steal the view.
            if (ws == out.ws() and !background) {
                wm.focus_request = win;
                wm.follow_request = true;
            }
        }
    }
}

// ---- queued commands, reload ---------------------------------------------------------

fn runPending(wm: *WindowManager) void {
    // Actions may queue further requests (never further actions), so swap the
    // list out before running it.
    var batch = wm.pending;
    wm.pending = .empty;
    defer batch.deinit(wm.gpa);
    for (batch.items) |cmd| action.run(wm, cmd);
}

/// Queue the command bind number `index` triggers; the next pass runs it.
/// (Actions need the model in a settled state: a key press can arrive in the
/// middle of anything else.)
pub fn queueBind(wm: *WindowManager, index: usize) void {
    if (index >= wm.commands.len) return;
    wm.pending.append(wm.gpa, wm.commands[index]) catch {
        log.err("out of memory: key press dropped", .{});
        return;
    };
    backend.manageDirty(wm.obj);
}

/// Re-read config.lua and swap it into `wm`. A broken file never gets here:
/// `config.load` falls back to the built-in defaults with a warning.
pub fn reload(wm: *WindowManager) void {
    const new_cfg = config.load(wm.io, wm.gpa) catch |err| {
        log.err("config reload: {t}, keeping the current configuration", .{err});
        return;
    };

    // A key press just before the reload queued a Command whose argv lives in
    // the CURRENT config's arena. Run the queue now, on the config that made
    // it, before that arena is freed.
    runPending(wm);

    var old_cfg = wm.cfg;
    wm.cfg = new_cfg;
    if (boot.loadModel(wm)) |_| {
        boot.applyWorkspaceCount(wm, old_cfg.workspace_count);
        boot.applyEnvironment(wm.cfg.environment);
        old_cfg.deinit();
        outputs.applyAll(wm);
        log.info("config reloaded: {s} ({d} binds)", .{ wm.cfg.config_file, wm.cfg.binds.len });
    } else |err| {
        // Something under the new config's arena failed (out of memory, most
        // likely): revert wholesale rather than leave wm.commands, root_menu
        // and attrs pointing into an arena that is about to be freed.
        log.err("config reload: {t}", .{err});
        wm.cfg.deinit();
        wm.cfg = old_cfg;
        _ = boot.loadModel(wm) catch {
            wm.commands = &.{};
        };
    }
}

// ---- focus and layout ------------------------------------------------------------------

/// A window can take keyboard focus only if it is alive and sits on the
/// workspace that is currently shown on its output.
pub fn focusable(w: *const Window) bool {
    if (w.closed or w.attrs.is("unfocusable")) return false;
    const ws = w.workspace orelse return false;
    return ws.output.active == ws.index and !ws.output.removed;
}

/// Who gets keyboard focus after this pass.
fn resolveFocus(wm: *WindowManager) ?*Window {
    // 1. An explicit request wins.
    if (wm.focus_request) |w| if (focusable(w)) return w;

    // 2. Keep the current focus while it is still valid, and still on the
    //    output the user works on.
    const current: ?*Window = if (wm.seats.first()) |s| s.focused else null;
    const out = types.workingOutput(wm);
    if (current) |w| {
        if (focusable(w) and (wm.active_output == null or (w.workspace != null and w.workspace.?.output == out))) return w;
    }

    // 3. Fall back on the output the user was working on, so a second monitor
    //    does not suddenly steal focus from the first.
    return workspace.defaultFocus((out orelse return null).ws());
}

/// Give keyboard focus to `win` in the model (or clear it). Returns whether
/// the focus changed, i.e. whether the compositor has to be told.
fn setSeatFocus(seat: *Seat, win: ?*Window) bool {
    if (win) |w| {
        if (w.closed or w.workspace == null) return false;
        if (seat.focused == w) return false;
        if (seat.focused != null and seat.focused != w) seat.previous = seat.focused;
        seat.focused = w;
        return true;
    }
    if (seat.focused != null) {
        seat.focused = null;
        return true;
    }
    return false;
}

/// Per-output housekeeping that has to be settled before layout: the
/// `strut_*` options, and `dynamic_workspaces`.
fn prepareOutputs(wm: *WindowManager) void {
    const cfg = &wm.cfg;
    var oit = wm.outputs.first();
    while (oit) |out| : (oit = types.nextOutput(out, wm)) {
        if (out.removed) continue;
        out.struts = .{ .left = cfg.strut_left, .right = cfg.strut_right, .top = cfg.strut_top, .bottom = cfg.strut_bottom };
        out.mirror_insets = mirrorInsets(wm, out);
        if (cfg.dynamic_workspaces) workspace.maintainDynamic(wm, out, cfg.workspace_count);
    }
}

/// The room the layer-shell panels of the mirrors of `lead` take.
fn mirrorInsets(wm: *WindowManager, lead: *Output) Output.Insets {
    var in: Output.Insets = .{};
    if (lead.mirror) return in;
    var it = wm.outputs.first();
    while (it) |o| : (it = types.nextOutput(o, wm)) {
        if (o == lead or o.removed or !o.mirror or outputs.mirrorLeader(wm, o) != lead) continue;
        const u = o.usable orelse continue;
        in.left = @max(in.left, u.x - o.rect.x);
        in.top = @max(in.top, u.y - o.rect.y);
        in.right = @max(in.right, o.rect.x + o.rect.w - (u.x + u.w));
        in.bottom = @max(in.bottom, o.rect.y + o.rect.h - (u.y + u.h));
    }
    return in;
}

fn layoutAll(wm: *WindowManager) void {
    var oit = wm.outputs.first();
    while (oit) |out| : (oit = types.nextOutput(out, wm)) {
        if (!types.liveOutput(out)) continue;
        // Only the visible workspace needs geometry. Hidden workspaces keep
        // their scroll offset for when they come back.
        layout.compute(out.ws(), &wm.cfg, wm.follow_request);
    }
}

fn probeStart(wm: *WindowManager, probe: perf.Probe) ?perf.Span {
    return if (wm.probes) perf.start(wm.io, probe) else null;
}

fn probeEnd(wm: *WindowManager, span: ?perf.Span, win: ?*const Window) void {
    const ns = perf.stop(wm.io, span orelse return);
    if (win) |w| perf.noteWindow(ns, w.app_id orelse "?");
}

// ---- telling the compositor ----------------------------------------------------------------

fn isVisible(win: *const Window) bool {
    const ws = win.workspace orelse return false;
    if (win.closed) return false;
    if (win.isOmnipresent()) return true;
    return ws.output.active == ws.index;
}

/// Management state: size, tiled, fullscreen. Sent only on change.
fn applyManage(wm: *WindowManager, sink: Sink, win: *Window) void {
    const ws = win.workspace orelse return;
    const cfg = &wm.cfg;

    // Windows on a hidden workspace were not laid out this pass, so their
    // `target` is stale. They get a fresh proposal when their workspace is
    // shown.
    if (!win.isOmnipresent() and ws.output.active != ws.index) return;
    if (win.closed) return;

    var c: Configure = .{};

    const want_fs: ?*Output = if (win.mode == .fullscreen) ws.output else null;
    if (want_fs != win.sent_fullscreen) {
        c.fullscreen = want_fs != null;
        win.sent_fullscreen = want_fs;
        // Size and position are undefined after leaving fullscreen until we
        // propose again.
        win.sent_w = -1;
        win.sent_h = -1;
    }

    const tiled = win.mode == .tiled;
    if (win.sent_tiled != tiled) {
        c.tiled = tiled;
        win.sent_tiled = tiled;
    }

    // Propose only when the wanted size changed (or was never sent). A
    // fullscreen window is as big as its output.
    const Size = struct { w: i32, h: i32 };
    const size: Size = if (win.mode == .fullscreen)
        .{ .w = @max(1, ws.output.rect.w), .h = @max(1, ws.output.rect.h) }
    else blk: {
        const s = win.clampSize(win.target.w, win.target.h, cfg.min_window_size);
        break :blk .{ .w = s.w, .h = s.h };
    };
    if (win.mode != .fullscreen) {
        win.target.w = size.w;
        win.target.h = size.h;
    }
    if (size.w != win.sent_w or size.h != win.sent_h) {
        c.size = .{ .w = size.w, .h = size.h };
        win.sent_w = size.w;
        win.sent_h = size.h;
    }

    if (c.size != null or c.tiled != null or c.fullscreen != null) sink.configure(win, c);
}

/// Rendering state: visibility, position, borders, clip.
fn applyRender(wm: *WindowManager, sink: Sink, win: *Window, focused: bool) void {
    const cfg = &wm.cfg;

    if (!isVisible(win) or heldBack(wm, win)) {
        motion.stopAnimations(win);
        if (win.visible != false) {
            log.debug("window `{s}` hidden", .{win.app_id orelse "?"});
            win.visible = false;
            sink.place(win, .{ .visible = false });
        }
        return;
    }
    win.visible = true;

    const bw = win.borderWidth(cfg);
    const top = titlebar.top(cfg, win);
    const shaded = win.shaded and win.mode == .floating and top > 0;
    const bottom = if (shaded) 0 else titlebar.bottom(cfg, win);

    if (win.mode == .fullscreen) {
        // Fullscreen covers its output and has no border, and does not travel.
        motion.stopAnimations(win);
        if (win.ready) win.opened = true; // leaving fullscreen is not an opening
        sink.place(win, .{
            .visible = true,
            .rect = win.workspace.?.output.rect,
            .mode = .fullscreen,
            .raise = focused,
        });
        return;
    }

    // Where it is drawn now: its target, or on the way there.
    const vis = motion.visualState(wm, win);
    const rect: types.Rect = .{ .x = vis.x, .y = vis.y, .w = win.target.w, .h = win.target.h };

    const kind: types.BorderKind = if (bw == 0)
        .none
    else if (focused)
        .focused
    else if (win.mode == .floating)
        .floating
    else
        .unfocused;
    // A focused floating window keeps the floating tint so the layer stays
    // recognisable; the focused colour is only for the tiled strip.
    const shown: types.BorderKind = if (focused and win.mode == .floating) .floating else kind;

    // A tiled window scrolled sideways slides under the edge of the work area
    // (next to the Dock), not under the Dock. Floating windows are not clipped.
    const work: ?types.Rect = if (win.mode == .tiled) win.workspace.?.output.workArea() else null;

    // The clip is measured around the whole frame, then given relative to the
    // content's corner (the title bar lies above it).
    const frame: types.Rect = .{ .x = rect.x, .y = rect.y - top, .w = rect.w, .h = (if (shaded) 0 else rect.h) + top + bottom };
    var clip = motion.visibleBox(frame, bw, work, vis.reveal);
    if (clip) |*c| c.y -= top;

    const focus_win: ?*Window = if (wm.seats.first()) |s| s.focused else null;
    const title_state: TitleState = if (focused)
        .focused
    else if (focus_win) |f| (if (f.parent != null and f.parent.? == win.obj) .pfocused else .unfocused)
    else
        .unfocused;

    win.sent_x = rect.x;
    win.sent_y = rect.y;
    win.sent_border = shown;
    sink.place(win, .{
        .visible = true,
        .rect = rect,
        .top = top,
        .bottom = bottom,
        .title_state = title_state,
        .shaded = shaded,
        .stacking = if (win.mode == .floating) win.stacking else .normal,
        .left_button = !(win.attrs.is("no_miniaturize_button") or win.attrs.is("no_miniaturizable")),
        .right_button = !win.attrs.is("no_close_button"),
        .border = shown,
        .border_width = bw,
        .mode = win.mode,
        .raise = focused,
        .clip = clip,
        .maximized = if (win.column) |c| c.isMaximized() else false,
    });
}

// ---- miniaturize animation ------------------------------------------------------

// Window Maker's miniaturize / deminiaturize animation (miniaturize.zig): an
// outline that flies from the window to its Dock tile when it is minimized,
// and back when it is restored. The pass only decides WHAT flies WHERE and
// WHEN (`wm.mini_runs`); mini_scene.zig draws it.

fn boxOf(r: types.Rect) miniaturize.Box {
    return .{ .x = r.x, .y = r.y, .w = r.w, .h = r.h };
}

/// `iconify_style` as a style of the plan; null: no animation. `random`
/// picks one of the three for every window, by the time of the pass.
fn styleOf(wm: *const WindowManager) ?miniaturize.Style {
    return switch (wm.cfg.iconify_style) {
        .zoom => .zoom,
        .twist => .twist,
        .flip => .flip,
        .none => null,
        .random => switch ((wm.clock.last_seen orelse 0) % 3) {
            0 => .zoom,
            1 => .twist,
            else => .flip,
        },
    };
}

/// The Dock tile of a minimized window, in global coordinates: the box the
/// outline flies to. Without a tile of its own (`mini_dock` off, the Dock is
/// full) the Dock's first tile; without a Dock a tile-sized box at the
/// bottom middle of the primary output.
fn miniTarget(wm: *WindowManager, win: *const Window) ?types.Rect {
    const out = types.primaryOutput(wm) orelse return null;
    const side = dock_model.tile;
    if (wm.dock_shown) if (wm.dock) |m| {
        if (m.miniSlotFor(win.min_order)) |idx| {
            const gi = m.slots.items[idx].gi;
            return .{ .x = out.rect.x + gi.x_pos, .y = out.rect.y + gi.y_pos, .w = side, .h = side };
        }
        if (m.scr.dock) |d| if (d.icons[0]) |first| {
            return .{ .x = out.rect.x + first.x_pos, .y = out.rect.y + first.y_pos, .w = side, .h = side };
        };
    };
    return .{
        .x = out.rect.x + @divTrunc(out.rect.w - side, 2),
        .y = out.rect.y + out.rect.h - side,
        .w = side,
        .h = side,
    };
}

/// Where the window is on screen with its border, as of this pass.
pub fn frameOf(wm: *WindowManager, win: *const Window) types.Rect {
    if (win.mode == .fullscreen) {
        if (win.workspace) |ws| return ws.output.rect;
    }
    const bw = win.borderWidth(&wm.cfg);
    const top = titlebar.top(&wm.cfg, win);
    const bottom = titlebar.bottom(&wm.cfg, win);
    return .{ .x = win.shown_x - bw, .y = win.shown_y - bw - top, .w = win.target.w + 2 * bw, .h = win.target.h + 2 * bw + top + bottom };
}

/// Start the outline from `from` to `to`. The clock time at which it ends,
/// null when there is nothing to show (animations off, no box).
fn startMiniRun(wm: *WindowManager, from: types.Rect, to: types.Rect) ?f64 {
    if (!wm.cfg.animations) return null;
    const style = styleOf(wm) orelse return null;
    if (from.w <= 0 or from.h <= 0 or to.w <= 0 or to.h <= 0) return null;
    const now = wm.clock.now();
    const p = miniaturize.plan(style, boxOf(from), boxOf(to));
    if (p.n == 0) return null;
    // A free place, else one whose animation has finished, else the oldest.
    var slot: usize = 0;
    var oldest: f64 = std.math.inf(f64);
    for (&wm.mini_runs, 0..) |*r, i| {
        const cur = r.* orelse {
            slot = i;
            oldest = -std.math.inf(f64);
            break;
        };
        if (cur.frameAt(now) == null) {
            slot = i;
            oldest = -std.math.inf(f64);
            break;
        }
        if (cur.start < oldest) {
            oldest = cur.start;
            slot = i;
        }
    }
    wm.mini_runs[slot] = .{ .plan = p, .start = now };
    log.debug("miniaturize animation: {d} frames, {d} ms each", .{ p.n, p.delay_ms });
    return now + @as(f64, @floatFromInt(p.n)) * @as(f64, @floatFromInt(p.delay_ms));
}

/// Before the window is placed: did it get minimized or restored since the
/// last pass? `anim_min` / `anim_rect` still hold the state of that pass.
fn miniaturizeBegin(wm: *WindowManager, win: *Window) void {
    if (win.closed) return;
    if (win.minimized) {
        // The tile is only there while the window is minimized: remember
        // where it is, the restore flies out of it.
        if (miniTarget(wm, win)) |t| win.anim_tile = t;
    }
    if (win.minimized == win.anim_min) return;
    if (win.minimized) {
        // Minimized: the window flies to its tile (only a window that was
        // on screen has anything to fly from).
        _ = startMiniRun(wm, win.anim_rect, win.anim_tile);
    } else if (win.workspace != null and isVisible(win)) {
        // Restored: out of the tile, into the place it gets. Not placed this
        // pass yet, so its frame is what the layout decided.
        const bw = win.borderWidth(&wm.cfg);
        const to: types.Rect = if (win.mode == .fullscreen)
            win.workspace.?.output.rect
        else
            .{ .x = win.target.x - bw, .y = win.target.y - bw, .w = win.target.w + 2 * bw, .h = win.target.h + 2 * bw };
        // The window itself stays hidden until the outline has arrived.
        if (startMiniRun(wm, win.anim_tile, to)) |end| win.mini_hold_until = end;
    }
}

/// A restored window waits for the outline that brings it out of its tile.
fn heldBack(wm: *const WindowManager, win: *const Window) bool {
    return wm.clock.now() < win.mini_hold_until;
}

/// After the window is placed: remember what the next pass compares with.
fn miniaturizeEnd(wm: *WindowManager, win: *Window) void {
    win.anim_min = win.minimized;
    win.anim_rect = if (win.visible == true and win.workspace != null and !win.minimized) frameOf(wm, win) else .{};
    if (!win.minimized) win.anim_tile = .{};
}

/// End of the pass: drop what has finished, and keep the frames coming while
/// something still flies.
fn miniaturizeTick(wm: *WindowManager) void {
    const now = wm.clock.now();
    for (&wm.mini_runs) |*r| {
        const cur = r.* orelse continue;
        if (cur.frameAt(now) == null) {
            r.* = null;
        } else {
            wm.anim_active = true;
        }
    }
}

/// The overlap of two rectangles, null when they do not touch.
pub fn intersect(a: types.Rect, b: types.Rect) ?types.Rect {
    const x0 = @max(a.x, b.x);
    const y0 = @max(a.y, b.y);
    const x1 = @min(a.x + a.w, b.x + b.w);
    const y1 = @min(a.y + a.h, b.y + b.h);
    if (x1 <= x0 or y1 <= y0) return null;
    return .{ .x = x0, .y = y0, .w = x1 - x0, .h = y1 - y0 };
}

/// 0xRRGGBB of a border kind, from the config.
pub fn borderRgb(kind: types.BorderKind, cfg: *const config.Config) u32 {
    return switch (kind) {
        .focused => cfg.border_focused,
        .unfocused => cfg.border_unfocused,
        .floating => cfg.border_floating,
        .none => 0,
    };
}

/// 0xRRGGBB -> opaque RGBA in 0..1, what wlr_scene_rect takes.
pub fn rgba(rgb: u32) [4]f32 {
    return .{
        @as(f32, @floatFromInt((rgb >> 16) & 0xff)) / 255.0,
        @as(f32, @floatFromInt((rgb >> 8) & 0xff)) / 255.0,
        @as(f32, @floatFromInt(rgb & 0xff)) / 255.0,
        1.0,
    };
}

// ============================================================================
// Tests
// ============================================================================

const testing = std.testing;

var dummy_byte: u8 = 0;

const Rec = struct {
    const Event = union(enum) {
        configure: struct { win: *Window, c: Configure },
        place: struct { win: *Window, p: Placement },
        focus: ?*Window,
        release: *Window,
        quit,
        warp: [2]i32,
    };

    events: std.ArrayList(Event) = .empty,
    focused: ?*Window = null,

    fn sink(r: *Rec) Sink {
        return .{ .ctx = r, .vtable = &.{
            .configure = configure,
            .place = place,
            .focus = focus,
            .release = release,
            .quit = quit,
            .warp = warp,
        } };
    }

    fn me(ctx: *anyopaque) *Rec {
        return @ptrCast(@alignCast(ctx));
    }
    fn configure(ctx: *anyopaque, win: *Window, c: Configure) void {
        me(ctx).events.append(testing.allocator, .{ .configure = .{ .win = win, .c = c } }) catch unreachable;
    }
    fn place(ctx: *anyopaque, win: *Window, p: Placement) void {
        me(ctx).events.append(testing.allocator, .{ .place = .{ .win = win, .p = p } }) catch unreachable;
    }
    fn focus(ctx: *anyopaque, win: ?*Window) void {
        me(ctx).focused = win;
        me(ctx).events.append(testing.allocator, .{ .focus = win }) catch unreachable;
    }
    fn release(ctx: *anyopaque, win: *Window) void {
        me(ctx).events.append(testing.allocator, .{ .release = win }) catch unreachable;
    }
    fn quit(ctx: *anyopaque) void {
        me(ctx).events.append(testing.allocator, .quit) catch unreachable;
    }
    fn warp(ctx: *anyopaque, x: i32, y: i32) void {
        me(ctx).events.append(testing.allocator, .{ .warp = .{ x, y } }) catch unreachable;
    }

    fn warps(r: *const Rec) usize {
        var n: usize = 0;
        for (r.events.items) |e| switch (e) {
            .warp => n += 1,
            else => {},
        };
        return n;
    }

    /// The last placement the sink got for `win`.
    fn lastPlace(r: *const Rec, win: *Window) ?Placement {
        var i = r.events.items.len;
        while (i > 0) {
            i -= 1;
            switch (r.events.items[i]) {
                .place => |e| if (e.win == win) return e.p,
                else => {},
            }
        }
        return null;
    }

    fn lastConfigure(r: *const Rec, win: *Window) ?Configure {
        var i = r.events.items.len;
        while (i > 0) {
            i -= 1;
            switch (r.events.items[i]) {
                .configure => |e| if (e.win == win) return e.c,
                else => {},
            }
        }
        return null;
    }

    fn released(r: *const Rec, win: *Window) bool {
        for (r.events.items) |e| switch (e) {
            .release => |w| if (w == win) return true,
            else => {},
        };
        return false;
    }

    fn quit_seen(r: *const Rec) bool {
        for (r.events.items) |e| switch (e) {
            .quit => return true,
            else => {},
        };
        return false;
    }

    fn deinit(r: *Rec) void {
        r.events.deinit(testing.allocator);
    }
};

const Fixture = struct {
    wm: WindowManager,
    rec: Rec = .{},
    out: *Output = undefined,
    now: u64 = 1000,

    fn init(f: *Fixture) !void {
        const a = testing.allocator;
        f.* = .{
            .wm = .{
                .gpa = a,
                .io = testing.io, // `outputs.settle` times itself
                .cfg = .{ .arena = .init(a) },
                .obj = @ptrCast(&dummy_byte),
                .outputs = undefined,
                .windows = undefined,
                .dock_windows = undefined,
                .seats = undefined,
            },
        };
        f.wm.cfg.workspace_count = 2;
        f.wm.cfg.anim_window_open = .off; // windows appear at full size in the tests
        f.wm.outputs.init();
        f.wm.windows.init();
        f.wm.dock_windows.init();
        f.wm.seats.init();
        f.out = try createOutput(&f.wm, @ptrCast(&dummy_byte), 0);
        setOutputRect(&f.wm, f.out, .{ .x = 0, .y = 0, .w = 1920, .h = 1080 }, 0);
        _ = try createSeat(&f.wm, @ptrCast(&dummy_byte));
    }

    fn deinit(f: *Fixture) void {
        shutdown(&f.wm, f.rec.sink());
        f.wm.cfg.deinit();
        f.rec.deinit();
    }

    fn open(f: *Fixture, app_id: []const u8) !*Window {
        const w = try createWindow(&f.wm, @ptrCast(&dummy_byte), @ptrCast(&dummy_byte));
        setString(&f.wm, &w.app_id, app_id);
        return w;
    }

    fn pass(f: *Fixture) void {
        f.now += 16;
        run(&f.wm, f.rec.sink(), f.now);
    }

    fn press(f: *Fixture, cmd: types.Command) void {
        f.wm.pending.append(f.wm.gpa, cmd) catch unreachable;
    }
};

test "a new window is placed, sized to its column, focused and drawn with the focused border" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    const w = try f.open("foot");
    f.pass();

    try testing.expect(w.workspace == f.out.ws());
    try testing.expectEqual(types.Mode.tiled, w.mode);
    try testing.expect(f.rec.focused == w);
    try testing.expect(f.wm.seats.first().?.focused == w);

    const c = f.rec.lastConfigure(w).?;
    try testing.expect(c.size != null);
    try testing.expectEqual(@as(?bool, true), c.tiled);
    // Half the output wide (default_column_width = 0.5), inside the gaps.
    try testing.expect(c.size.?.w > 800 and c.size.?.w < 960);
    try testing.expect(c.size.?.h > 900 and c.size.?.h < 1080);

    const p = f.rec.lastPlace(w).?;
    try testing.expect(p.visible);
    try testing.expectEqual(types.BorderKind.focused, p.border);
    try testing.expectEqual(f.wm.cfg.border_width, p.border_width);
    try testing.expect(p.rect.x >= 0 and p.rect.right() <= 1920);
    try testing.expect(p.raise);
}

test "initialSize is what the first pass then configures for a plain new window" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    f.pass(); // the output settles

    const guess = initialSize(&f.wm, "foot", false, .{}).?;
    const w = try f.open("foot");
    f.pass();

    const c = f.rec.lastConfigure(w).?;
    try testing.expectEqual(guess.w, c.size.?.w);
    try testing.expectEqual(guess.h, c.size.?.h);
}

test "initialSize says nothing where the window will not get a plain column" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    f.pass();

    // A dialog, a window that cannot be resized.
    try testing.expectEqual(@as(?InitialSize, null), initialSize(&f.wm, "foot", true, .{}));
    try testing.expectEqual(@as(?InitialSize, null), initialSize(&f.wm, "foot", false, .{ .min_w = 300, .max_w = 300, .min_h = 200, .max_h = 200 }));

    // Hints are honoured the way `clampSize` does.
    const big = initialSize(&f.wm, "foot", false, .{ .min_w = 1500 }).?;
    try testing.expectEqual(@as(i32, 1500), big.w);
    const small = initialSize(&f.wm, "foot", false, .{ .max_w = 400 }).?;
    try testing.expectEqual(@as(i32, 400), small.w);

    // `new_window = stack` joins the column of the active window.
    _ = try f.open("a");
    f.pass();
    f.wm.cfg.new_window = .stack;
    try testing.expectEqual(@as(?InitialSize, null), initialSize(&f.wm, "foot", false, .{}));
}

test "nothing is sent twice: a second pass with no change configures nobody" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    const w = try f.open("foot");
    f.pass();
    const before = f.rec.events.items.len;
    f.pass();
    for (f.rec.events.items[before..]) |e| switch (e) {
        .configure => |c| {
            try testing.expect(c.win != w);
            return error.ConfiguredTwice;
        },
        else => {},
    };
}

test "key bindings move focus between columns" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    const a = try f.open("a");
    f.pass();
    const b = try f.open("b");
    f.pass();
    try testing.expect(f.rec.focused == b);

    f.press(.focus_left);
    f.pass();
    try testing.expect(f.rec.focused == a);
    try testing.expectEqual(types.BorderKind.focused, f.rec.lastPlace(a).?.border);
    try testing.expectEqual(types.BorderKind.unfocused, f.rec.lastPlace(b).?.border);

    f.press(.focus_right);
    f.pass();
    try testing.expect(f.rec.focused == b);
}

test "warp_mouse_to_focus: a keyboard focus change moves the pointer, a pointer one does not, off does nothing" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    const a = try f.open("a");
    f.pass();
    _ = try f.open("b");
    f.pass();

    // Off (the default): focusing by key warps nothing.
    f.press(.focus_left);
    f.pass();
    try testing.expectEqual(@as(usize, 0), f.rec.warps());

    // On: the focus goes back by key, and the pointer goes along.
    f.wm.cfg.warp_mouse_to_focus = true;
    f.press(.focus_right);
    f.pass();
    try testing.expectEqual(@as(usize, 1), f.rec.warps());

    // A focus request that came from the pointer must not move it.
    f.wm.focus_request = a;
    f.wm.focus_by_pointer = true;
    f.pass();
    try testing.expect(f.rec.focused == a);
    try testing.expectEqual(@as(usize, 1), f.rec.warps());
}

test "closing the focused window hands the focus on and frees it" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    const a = try f.open("a");
    f.pass();
    const b = try f.open("b");
    f.pass();
    try testing.expect(f.rec.focused == b);

    closeWindowObject(&f.wm, b);
    f.pass();
    try testing.expect(f.rec.released(b));
    try testing.expect(f.rec.focused == a);
    try testing.expect(f.wm.seats.first().?.focused == a);
}

test "closing the last window clears the focus" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    const a = try f.open("a");
    f.pass();
    closeWindowObject(&f.wm, a);
    f.pass();
    try testing.expect(f.rec.focused == null);
    try testing.expect(f.wm.windows.empty());
}

test "another workspace hides the window, coming back shows it" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    const w = try f.open("a");
    f.pass();
    try testing.expect(f.rec.lastPlace(w).?.visible);

    f.press(.{ .workspace = 1 });
    f.pass();
    try testing.expect(!f.rec.lastPlace(w).?.visible);
    try testing.expect(f.rec.focused == null);

    f.press(.{ .workspace = 0 });
    f.pass();
    try testing.expect(f.rec.lastPlace(w).?.visible);
    try testing.expect(f.rec.focused == w);
}

test "a dialog floats, and a client's fullscreen request covers the output" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    const base = try f.open("a");
    f.pass();
    const dlg = try f.open("dialog");
    dlg.parent = @ptrCast(&dummy_byte);
    f.pass();
    try testing.expectEqual(types.Mode.floating, dlg.mode);
    try testing.expectEqual(types.BorderKind.floating, f.rec.lastPlace(dlg).?.border);

    requestFullscreen(&f.wm, base, true);
    f.pass();
    try testing.expectEqual(types.Mode.fullscreen, base.mode);
    const p = f.rec.lastPlace(base).?;
    try testing.expectEqual(types.BorderKind.none, p.border);
    try testing.expectEqual(@as(i32, 1920), p.rect.w);
    const c = f.rec.lastConfigure(base).?;
    try testing.expectEqual(@as(?bool, true), c.fullscreen);
    try testing.expectEqual(@as(i32, 1080), c.size.?.h);

    requestFullscreen(&f.wm, base, false);
    f.pass();
    try testing.expectEqual(types.Mode.tiled, base.mode);
    try testing.expectEqual(@as(?bool, false), f.rec.lastConfigure(base).?.fullscreen);
}

test "window_layout classic: every window floats, a switch back tiles the ones it floated" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    f.wm.cfg.window_layout = .classic;

    const a = try f.open("a");
    f.pass();
    const b = try f.open("b");
    f.pass();
    try testing.expectEqual(types.Mode.floating, a.mode);
    try testing.expectEqual(types.Mode.floating, b.mode);
    try testing.expect(a.forced_float and b.forced_float);
    try testing.expectEqual(types.BorderKind.floating, f.rec.lastPlace(b).?.border);
    // Nothing tiles in the classic layout.
    f.press(.toggle_floating);
    f.pass();
    try testing.expectEqual(types.Mode.floating, b.mode);

    // Back to the strip.
    f.wm.cfg.window_layout = .scrolling;
    f.pass();
    try testing.expectEqual(types.Mode.tiled, a.mode);
    try testing.expectEqual(types.Mode.tiled, b.mode);
    try testing.expect(!a.forced_float and !b.forced_float);

    // A window the user floated stays floating through a round trip.
    f.press(.toggle_floating);
    f.pass();
    try testing.expectEqual(types.Mode.floating, b.mode);
    f.wm.cfg.window_layout = .classic;
    f.pass();
    try testing.expectEqual(types.Mode.floating, a.mode);
    try testing.expect(a.forced_float and !b.forced_float);
    f.wm.cfg.window_layout = .scrolling;
    f.pass();
    try testing.expectEqual(types.Mode.tiled, a.mode);
    try testing.expectEqual(types.Mode.floating, b.mode);
}

test "window_layout classic: initialSize leaves the size to the client" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try testing.expect(initialSize(&f.wm, "foot", false, .{}) != null);
    f.wm.cfg.window_layout = .classic;
    try testing.expect(initialSize(&f.wm, "foot", false, .{}) == null);
}

test "window_placement cascade: each new window lies lower and to the right of the one before" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    f.wm.cfg.window_layout = .classic;
    f.wm.cfg.window_placement = .cascade;

    const a = try f.open("a");
    f.pass();
    const b = try f.open("b");
    f.pass();
    const c = try f.open("c");
    f.pass();
    const dx = b.float_rect.x - a.float_rect.x;
    try testing.expect(dx > 0);
    try testing.expectEqual(dx, b.float_rect.y - a.float_rect.y);
    try testing.expectEqual(dx, c.float_rect.x - b.float_rect.x);
}

test "titlebar: the strip leaves room above the client area, the placement says how much" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    const a = try f.open("a");
    f.pass();
    const plain = f.rec.lastPlace(a).?;
    try testing.expectEqual(@as(i32, 0), plain.top);

    // Where the window ends up, not a frame of the way there: it would travel.
    f.wm.cfg.animations = false;
    f.wm.cfg.titlebar = true;
    f.pass();
    const framed = f.rec.lastPlace(a).?;
    try testing.expect(framed.top > 0);
    try testing.expectEqual(@as(i32, 0), framed.bottom); // tiled: no resize bar
    // The same slot: the client area gives up what the title bar takes.
    try testing.expectEqual(plain.rect.h - framed.top, framed.rect.h);
    try testing.expect(framed.rect.y - framed.top >= f.wm.cfg.border_width);
    try testing.expectEqual(TitleState.focused, framed.title_state);
}

test "titlebar: a floating window also gets the resize bar, NoTitlebar-less windows only" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    f.wm.cfg.titlebar = true;
    f.wm.cfg.window_layout = .classic;

    const a = try f.open("a");
    f.pass();
    const p = f.rec.lastPlace(a).?;
    try testing.expect(p.top > 0);
    try testing.expectEqual(@as(i32, 8), p.bottom);
    // The whole frame (title bar, content, resize bar) is on the output.
    try testing.expect(p.rect.y - p.top >= 0);
    try testing.expect(p.rect.bottom() + p.bottom <= 1080);

    f.wm.cfg.resizebar = false;
    f.pass();
    try testing.expectEqual(@as(i32, 0), f.rec.lastPlace(a).?.bottom);
}

test "maximizing a floating window: halves, back again, and a hand move forgets it" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    f.wm.cfg.window_layout = .classic;
    f.wm.cfg.classic_border = false;

    const a = try f.open("a");
    f.pass();
    f.pass();
    const before = a.float_rect;
    const work = a.workspace.?.output.workArea();

    action.windowOp(&f.wm, a, .{ .maximize = .left_half });
    f.pass();
    try testing.expectEqual(@divTrunc(work.w, 2), a.float_rect.w);
    try testing.expectEqual(work.h, a.float_rect.h);
    try testing.expectEqual(types.MaxKind.left_half, a.max_kind.?);

    // Another kind replaces it but keeps the first restore point.
    action.windowOp(&f.wm, a, .{ .maximize = .full });
    f.pass();
    try testing.expectEqual(work.w, a.float_rect.w);

    // The same kind again: back to the start.
    action.windowOp(&f.wm, a, .{ .maximize = .full });
    f.pass();
    try testing.expectEqual(before, a.float_rect);
    try testing.expect(a.max_kind == null);

    // The command, on the focused window.
    f.press(.maximize_top_left);
    f.pass();
    try testing.expectEqual(types.MaxKind.top_left, a.max_kind.?);
}

test "maximize_window on a tiled window maximizes its column" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const a = try f.open("a");
    _ = try f.open("b");
    f.pass();
    f.pass();
    try testing.expect(a.mode == .tiled);
    action.windowOp(&f.wm, a, .{ .maximize = .full });
    try testing.expect(a.column.?.isMaximized());
    // A half means nothing in the strip.
    action.windowOp(&f.wm, a, .{ .maximize = .left_half });
    try testing.expect(a.max_kind == null);
}

test "shade: only a floating window with a title bar; the client is not drawn, the frame is the title bar" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    f.wm.cfg.window_layout = .classic;

    const a = try f.open("a");
    f.pass();
    f.pass();
    // No title bar: nothing to roll up to.
    action.windowOp(&f.wm, a, .shade);
    try testing.expect(!a.shaded);

    f.wm.cfg.titlebar = true;
    f.pass();
    action.windowOp(&f.wm, a, .shade);
    f.pass();
    try testing.expect(a.shaded);
    const p = f.rec.lastPlace(a).?;
    try testing.expect(p.shaded);
    try testing.expectEqual(@as(i32, 0), p.bottom);

    action.windowOp(&f.wm, a, .shade);
    f.pass();
    try testing.expect(!a.shaded and !f.rec.lastPlace(a).?.shaded);
}

test "omnipresent and move to workspace through the window menu's operations" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    f.wm.cfg.window_layout = .classic;
    const a = try f.open("a");
    f.pass();
    f.pass();
    action.windowOp(&f.wm, a, .omnipresent);
    try testing.expect(a.sticky);
    action.windowOp(&f.wm, a, .omnipresent);
    try testing.expect(!a.sticky);
    action.windowOp(&f.wm, a, .{ .move_to_workspace = 1 });
    f.pass();
    try testing.expect(a.workspace.? == &a.workspace.?.output.workspaces[1]);
}

test "window menu: the rows follow the window's state" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    f.wm.cfg.window_layout = .classic;
    const a = try f.open("a");
    f.pass();
    f.pass();

    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const built = try @import("winmenu.zig").build(arena.allocator(), &f.wm, a);
    try testing.expectEqualStrings("Maximize", built.items[0].label);
    try testing.expect(built.items[0].enabled);
    try testing.expectEqualStrings("Other maximization", built.items[1].label);
    try testing.expect(built.items[1].enabled and built.items[1].sub.len == 12);
    // No title bar: Shade is greyed out.
    try testing.expectEqualStrings("Shade", built.items[3].label);
    try testing.expect(!built.items[3].enabled);
    try testing.expectEqualStrings("Close", built.items[built.items.len - 2].label);
    try testing.expectEqualStrings("Kill", built.items[built.items.len - 1].label);
    try testing.expectEqual(@as(usize, 1), built.items[built.items.len - 1].sub.len);

    action.windowOp(&f.wm, a, .{ .maximize = .full });
    const again = try @import("winmenu.zig").build(arena.allocator(), &f.wm, a);
    try testing.expectEqualStrings("Unmaximize", again.items[0].label);
}

test "keep on top and keep at bottom: toggles, one at a time, only while floating" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    f.wm.cfg.window_layout = .classic;
    const a = try f.open("a");
    f.pass();
    try testing.expectEqual(types.Stacking.normal, f.rec.lastPlace(a).?.stacking);

    action.windowOp(&f.wm, a, .keep_on_top);
    f.pass();
    try testing.expectEqual(types.Stacking.top, f.rec.lastPlace(a).?.stacking);

    action.windowOp(&f.wm, a, .keep_at_bottom);
    f.pass();
    try testing.expectEqual(types.Stacking.bottom, f.rec.lastPlace(a).?.stacking);

    action.windowOp(&f.wm, a, .keep_at_bottom);
    f.pass();
    try testing.expectEqual(types.Stacking.normal, f.rec.lastPlace(a).?.stacking);

    a.mode = .tiled;
    action.windowOp(&f.wm, a, .keep_on_top);
    try testing.expectEqual(types.Stacking.normal, a.stacking);
}

test "window_snapping: a drag to the left edge takes the left half, and unmaximize goes back" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    f.wm.cfg.window_layout = .classic;
    f.wm.cfg.window_snapping = true;
    const a = try f.open("a");
    f.pass();
    f.pass();

    const seat = f.wm.seats.first().?;
    seat.pointer_x = a.target.x + 1;
    seat.pointer_y = a.target.y + 1;
    try testing.expect(pointer_op.begin(&f.wm, seat, .move, a));
    f.pass();
    const start = seat.op_start_rect;

    seat.pointer_x = 0;
    seat.pointer_y = 500;
    pointer_op.setDelta(seat, -300, 0);
    f.pass();
    const work = a.workspace.?.output.workArea();
    try testing.expectEqual(@divTrunc(work.w, 2), pointer_op.snapPreview(&f.wm).?.w);
    try testing.expectEqual(null, a.max_kind); // only a preview so far

    pointer_op.release(seat);
    f.pass();
    try testing.expectEqual(types.MaxKind.left_half, a.max_kind.?);
    try testing.expectEqual(null, pointer_op.snapPreview(&f.wm));

    action.windowOp(&f.wm, a, .{ .maximize = .left_half });
    try testing.expectEqual(start, a.float_rect);
}

test "window_snapping is off by default: a window dropped on the edge stays as it is" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    f.wm.cfg.window_layout = .classic;
    const a = try f.open("a");
    f.pass();
    f.pass();

    const seat = f.wm.seats.first().?;
    try testing.expect(pointer_op.begin(&f.wm, seat, .move, a));
    f.pass();
    seat.pointer_x = 0;
    seat.pointer_y = 500;
    pointer_op.setDelta(seat, -300, 0);
    f.pass();
    try testing.expectEqual(null, pointer_op.snapPreview(&f.wm));
    pointer_op.release(seat);
    f.pass();
    try testing.expectEqual(null, a.max_kind);
}

test "the exit command ends the loop" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    f.press(.exit);
    f.pass();
    try testing.expect(f.rec.quit_seen());
}

test "a removed output gives its windows to the one that is left" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    const second = try createOutput(&f.wm, @ptrCast(&dummy_byte), 0);
    setOutputRect(&f.wm, second, .{ .x = 1920, .y = 0, .w = 1280, .h = 720 }, 0);

    const w = try f.open("a");
    f.pass();
    try testing.expect(w.workspace.?.output == f.out);

    removeOutput(&f.wm, f.out, 0);
    f.pass();
    try testing.expect(w.workspace.?.output == second);
    try testing.expect(f.wm.active_output == second);
    try testing.expect(f.rec.focused == w);
    try testing.expect(f.rec.lastPlace(w).?.rect.x >= 1920);
}

test "rgba splits 0xRRGGBB" {
    const c = rgba(0xff8000);
    try testing.expectEqual(@as(f32, 1.0), c[0]);
    try testing.expect(c[1] > 0.5 and c[1] < 0.51);
    try testing.expectEqual(@as(f32, 0), c[2]);
    try testing.expectEqual(@as(f32, 1.0), c[3]);
}

test "a column that makes room travels there frame by frame, then everything is still" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    const a = try f.open("a");
    f.pass();
    f.pass();
    try testing.expect(!f.wm.anim_active);
    const home_x = a.target.x;
    // The second window opens to the right and scrolls the first one aside.
    const b = try f.open("b");
    f.pass();
    _ = b;
    _ = home_x;

    // Whatever moved is on its way: positions are not the targets yet, and
    // the pass says it wants another frame.
    var frames: usize = 0;
    while (frames < 200) : (frames += 1) {
        const p = f.rec.lastPlace(a).?;
        // Never outside the output while travelling.
        try testing.expect(p.rect.x > -4000 and p.rect.x < 6000);
        if (!f.wm.anim_active) break;
        f.pass();
    }
    try testing.expect(frames < 200); // it stops by itself
    try testing.expect(!f.wm.anim_active);
    try testing.expectEqual(a.target.x, f.rec.lastPlace(a).?.rect.x);
}

fn configureCount(r: *const Rec) usize {
    var n: usize = 0;
    for (r.events.items) |e| switch (e) {
        .configure => n += 1,
        else => {},
    };
    return n;
}

test "an animation moves windows on screen but sends no request to a client whose size is unchanged" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    const a = try f.open("a");
    f.pass();
    const b = try f.open("b");
    f.pass();
    const c = try f.open("c");
    f.pass();
    var guard: usize = 0;
    while (f.wm.anim_active and guard < 200) : (guard += 1) f.pass();
    try testing.expect(!f.wm.anim_active);

    // Focus goes back two columns: the strip scrolls, every window moves.
    const before = configureCount(&f.rec);
    const x_before = f.rec.lastPlace(c).?.rect.x;
    f.press(.focus_left);
    f.pass();
    f.press(.focus_left);
    var frames: usize = 0;
    var moved = false;
    while (frames < 200) : (frames += 1) {
        f.pass();
        if (f.rec.lastPlace(c).?.rect.x != x_before) moved = true;
        if (!f.wm.anim_active) break;
    }
    try testing.expect(frames < 200);
    try testing.expect(moved); // it did travel on screen ...
    try testing.expect(f.rec.lastPlace(a).?.rect.x != f.rec.lastPlace(c).?.rect.x);
    // ... and no window was asked to change its size, tiled state or the like.
    try testing.expectEqual(before, configureCount(&f.rec));

    // At rest nothing more is sent, and nothing asks for another frame.
    for (0..3) |_| f.pass();
    try testing.expectEqual(before, configureCount(&f.rec));
    try testing.expect(!f.wm.anim_active);
    _ = b;
}

test "dragging a tiled window past the threshold floats it; the button ends it" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    const w = try f.open("a");
    f.pass();
    const seat = f.wm.seats.first().?;

    try testing.expect(pointer_op.begin(&f.wm, seat, .move, w));
    f.pass(); // requested -> running
    try testing.expectEqual(types.OpState.running, seat.op_state);

    // A small wiggle changes nothing.
    pointer_op.setDelta(seat, 3, 2);
    f.pass();
    try testing.expectEqual(types.Mode.tiled, w.mode);

    pointer_op.setDelta(seat, 200, 100);
    f.pass();
    try testing.expectEqual(types.Mode.floating, w.mode);
    const start_x = seat.op_start_rect.x;
    try testing.expectEqual(start_x + 200, w.float_rect.x);

    pointer_op.release(seat);
    f.pass();
    try testing.expectEqual(types.OpState.idle, seat.op_state);
    try testing.expectEqual(types.Mode.floating, w.mode);
}

test "tiled_drag = reorder: dragging a tiled window moves it between columns and does not float it" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    f.wm.cfg.tiled_drag = .reorder;

    const a = try f.open("a");
    f.pass();
    const b = try f.open("b");
    f.pass();
    const strip = &a.workspace.?.strip;
    try testing.expect(strip.columns.first().? == a.column.?);

    const seat = f.wm.seats.first().?;
    try testing.expect(pointer_op.begin(&f.wm, seat, .move, b));
    f.pass(); // requested -> running
    seat.pointer_x = a.target.x + 1; // the left edge of A
    seat.pointer_y = a.target.y + 5;

    // A small wiggle changes nothing.
    pointer_op.setDelta(seat, 3, 2);
    f.pass();
    try testing.expect(strip.columns.first().? == a.column.?);

    pointer_op.setDelta(seat, -200, 0);
    f.pass();
    try testing.expect(strip.columns.first().? == b.column.?);
    try testing.expectEqual(types.Mode.tiled, b.mode);

    pointer_op.release(seat);
    f.pass();
    try testing.expectEqual(types.OpState.idle, seat.op_state);
    try testing.expectEqual(types.Mode.tiled, b.mode);
    try testing.expect(strip.columns.first().? == b.column.?);
}

test "a client's maximize request fills the work area with its column" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    const w = try f.open("a");
    f.pass();
    try testing.expect(!w.column.?.isMaximized());
    requestMaximize(&f.wm, w, true);
    f.pass();
    try testing.expect(w.column.?.isMaximized());
    requestMaximize(&f.wm, w, false);
    f.pass();
    try testing.expect(!w.column.?.isMaximized());
}

test "a client's minimize request hides the window and moves focus on" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    const a = try f.open("a");
    f.pass();
    const b = try f.open("b");
    f.pass();
    requestMinimize(&f.wm, b);
    f.pass();
    try testing.expect(!f.rec.lastPlace(b).?.visible);
    try testing.expect(f.rec.focused == a);
}

test "intersect" {
    const a: types.Rect = .{ .x = 0, .y = 0, .w = 100, .h = 50 };
    try testing.expectEqual(@as(?types.Rect, .{ .x = 10, .y = 0, .w = 90, .h = 20 }), intersect(a, .{ .x = 10, .y = -30, .w = 500, .h = 50 }));
    try testing.expectEqual(@as(?types.Rect, null), intersect(a, .{ .x = 100, .y = 0, .w = 5, .h = 5 }));
}

// ---- monitors through the pass (outputs.zig) ----------------------------------------

/// A monitor that identifies itself, the way `Monitor.create` reports one.
fn plugIn(f: *Fixture, name: []const u8, x: i32) !*Output {
    const out = try createOutput(&f.wm, @ptrCast(&dummy_byte), f.now);
    setOutputRect(&f.wm, out, .{ .x = x, .y = 0, .w = 1280, .h = 720 }, f.now);
    setOutputInfo(&f.wm, out, name, "Acme", "M1", null, 1, f.now);
    return out;
}

/// Passes until the monitors have been quiet for `monitor_settle_ms`.
fn passUntilSettled(f: *Fixture) void {
    f.now += f.wm.monitors.settle.ms + 1;
    f.pass();
}

test "monitor changes settle only after a quiet time, then the rules apply once" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    const dp = try plugIn(&f, "DP-1", 1920);
    try testing.expect(f.wm.monitors.settle.pending());
    try testing.expect(!dp.settled);

    // Too early: nothing is applied, and the loop is told how long to sleep.
    f.pass();
    try testing.expect(!dp.settled);
    const wait = outputs.settleWaitMs(&f.wm, f.now).?;
    try testing.expect(wait > 0 and wait <= f.wm.monitors.settle.ms);

    passUntilSettled(&f);
    try testing.expect(dp.settled and f.out.settled);
    try testing.expect(!f.wm.monitors.settle.pending());
    try testing.expectEqual(@as(?i32, null), outputs.settleWaitMs(&f.wm, f.now));
    try testing.expectEqual(@as(u32, 1), f.wm.monitors.settles);

    // Nothing changed since: the next pass settles nothing again.
    f.pass();
    try testing.expectEqual(@as(u32, 1), f.wm.monitors.settles);
}

test "a monitor that returns gets its windows back, a different one does not" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    var dp = try plugIn(&f, "DP-1", 1920);
    passUntilSettled(&f);

    const w = try f.open("a");
    f.pass();
    try workspace.moveToWorkspace(&f.wm, w, &dp.workspaces[1]);
    f.pass();
    try testing.expect(w.workspace == &dp.workspaces[1]);

    // Unplugged: the window goes to the monitor that is left, same workspace
    // index, with a note where it lived.
    removeOutput(&f.wm, dp, f.now);
    f.pass();
    try testing.expect(w.workspace == &f.out.workspaces[1]);
    try testing.expect(w.home.isSet());

    // A monitor of another model comes: the note stays.
    const other = try createOutput(&f.wm, @ptrCast(&dummy_byte), f.now);
    setOutputRect(&f.wm, other, .{ .x = 1920, .y = 0, .w = 1280, .h = 720 }, f.now);
    setOutputInfo(&f.wm, other, "DP-1", "Other", "X9", null, 1, f.now);
    passUntilSettled(&f);
    try testing.expect(w.workspace == &f.out.workspaces[1]);
    try testing.expect(w.home.isSet());

    // The same monitor returns: the window goes home once it has settled.
    dp = try plugIn(&f, "DP-1", 3200);
    f.pass();
    try testing.expect(w.workspace == &f.out.workspaces[1]); // not settled yet
    passUntilSettled(&f);
    try testing.expect(w.workspace == &dp.workspaces[1]);
    try testing.expect(!w.home.isSet());
}

test "a monitor rule that switches a monitor off moves its windows, and a reload can switch it on again" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    const dp = try plugIn(&f, "DP-1", 1920);
    passUntilSettled(&f);
    const w = try f.open("a");
    f.pass();
    try workspace.moveToWorkspace(&f.wm, w, &dp.workspaces[0]);

    var rules = [_]model.monitors.Rule{.{ .match = "DP-1", .enabled = false }};
    f.wm.monitors.rules = &rules;
    f.wm.monitors.changed(f.now);
    passUntilSettled(&f);
    try testing.expect(dp.disabled);
    try testing.expect(w.workspace.?.output == f.out);

    // What a reload does after it has swapped the rules in.
    rules[0].enabled = true;
    outputs.applyAll(&f.wm);
    try testing.expect(!dp.disabled);
    try testing.expect(w.workspace.?.output == dp); // it had lived there
}

test "an output that is switched off by its rule is not given new windows" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    const dp = try plugIn(&f, "DP-1", 1920);
    var rules = [_]model.monitors.Rule{.{ .match = "DP-1", .enabled = false }};
    f.wm.monitors.rules = &rules;
    passUntilSettled(&f);
    try testing.expect(dp.disabled);
    try testing.expect(!types.liveOutput(dp));

    f.wm.active_output = dp;
    const w = try f.open("b");
    f.pass();
    try testing.expect(w.workspace != null);
    try testing.expect(w.workspace.?.output == f.out);
}

test "two monitors at the same place are one: the mirror keeps no windows, and gets them back when it moves away" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    // Same place and size as the first monitor (1920x1080 at 0,0).
    const m = try createOutput(&f.wm, @ptrCast(&dummy_byte), f.now);
    setOutputRect(&f.wm, m, .{ .x = 0, .y = 0, .w = 1920, .h = 1080 }, f.now);
    setOutputInfo(&f.wm, m, "HDMI-A-1", "Acme", "M2", null, 1, f.now);
    const w = try f.open("a");
    f.pass();
    try workspace.moveToWorkspace(&f.wm, w, &m.workspaces[1]);

    passUntilSettled(&f);
    try testing.expect(m.mirror);
    try testing.expect(!f.out.mirror);
    try testing.expect(!types.liveOutput(m));
    try testing.expect(types.primaryOutput(&f.wm) == f.out);
    try testing.expect(w.workspace == &f.out.workspaces[1]);
    try testing.expect(w.home.isSet());

    // It is put somewhere else: a screen of its own again, the window goes back.
    setOutputRect(&f.wm, m, .{ .x = 1920, .y = 0, .w = 1920, .h = 1080 }, f.now);
    passUntilSettled(&f);
    try testing.expect(!m.mirror);
    try testing.expect(types.liveOutput(m));
    try testing.expect(w.workspace == &m.workspaces[1]);
    try testing.expect(!w.home.isSet());
}

test "of two mirrored monitors the primary one leads" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    const m = try createOutput(&f.wm, @ptrCast(&dummy_byte), f.now);
    setOutputRect(&f.wm, m, .{ .x = 0, .y = 0, .w = 1920, .h = 1080 }, f.now);
    setOutputInfo(&f.wm, m, "HDMI-A-1", "Acme", "M2", null, 1, f.now);
    var rules = [_]model.monitors.Rule{.{ .match = "HDMI-A-1", .primary = true }};
    f.wm.monitors.rules = &rules;

    passUntilSettled(&f);
    try testing.expect(!m.mirror);
    try testing.expect(f.out.mirror);
    try testing.expect(types.primaryOutput(&f.wm) == m);
}

// ---- DockApps and the Dock through the pass (dockhost.zig) -----------------------------

test "a DockApp is adopted before it is placed: no column, no focus, drawn centred in its tile" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    const term = try f.open("foot");
    const clock = try f.open("dockapp:clock");
    setHints(clock, 48, 48, 48, 48);
    f.pass();

    try testing.expectEqual(types.Role.dockapp, clock.role);
    try testing.expect(clock.workspace == null and !clock.new);
    try testing.expect(types.nextWindow(term, &f.wm) == null); // the only normal window
    try testing.expect(f.wm.dock_windows.first() == clock);
    try testing.expect(f.rec.focused == term);

    const m = f.wm.dock.?;
    const gi = m.slots.items[m.dockSlotFor("dockapp:clock").?].gi;
    const p = f.rec.lastPlace(clock).?;
    try testing.expect(p.visible);
    try testing.expectEqual(types.Mode.floating, p.mode);
    try testing.expectEqual(types.BorderKind.none, p.border);
    try testing.expectEqual(@as(i32, 48), p.rect.w);
    try testing.expectEqual(gi.x_pos + 8, p.rect.x);
    try testing.expectEqual(gi.y_pos + 8, p.rect.y);

    const c = f.rec.lastConfigure(clock).?;
    try testing.expectEqual(@as(i32, 48), c.size.?.w);
    try testing.expectEqual(@as(?bool, false), c.tiled);

    // Nothing changed: the size is not proposed again (a placement is sent
    // every pass, like for a normal window; the compositor drops repeats).
    const sent = f.rec.events.items.len;
    f.pass();
    try testing.expectEqual(@as(usize, 0), configuresOf(&f.rec, clock, sent));
}

/// Configures after event `from` that are about `win`.
fn configuresOf(r: *const Rec, win: *Window, from: usize) usize {
    var n: usize = 0;
    for (r.events.items[from..]) |e| switch (e) {
        .configure => |c| if (c.win == win) {
            n += 1;
        },
        else => {},
    };
    return n;
}

test "a DockApp whose tag arrives late leaves its column and hands the focus on" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    const other = try f.open("foot");
    const late = try f.open("clock");
    f.pass();
    try testing.expect(late.workspace != null);

    setString(&f.wm, &late.app_id, "dockapp:clock");
    appIdChanged(&f.wm, late);
    f.pass();

    try testing.expectEqual(types.Role.dockapp, late.role);
    try testing.expect(late.workspace == null);
    try testing.expect(f.rec.focused == other);
    try testing.expect(f.wm.seats.first().?.focused == other);
    try testing.expect(f.rec.lastPlace(late).?.visible);
}

test "a DockApp's temporary tile goes with the program, and its window is freed" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    const clock = try f.open("dockapp:clock");
    f.pass();
    const m = f.wm.dock.?;
    const idx = m.dockSlotFor("dockapp:clock").?;
    try testing.expect(m.slots.items[idx].running and m.slots.items[idx].app.attached);

    closeWindowObject(&f.wm, clock);
    f.pass();
    try testing.expect(f.wm.dock_windows.first() == null);
    try testing.expect(m.dockSlotFor("dockapp:clock") == null);
}

test "a DockApp that drew at another size is not shown until it has its tile size" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    const clock = try f.open("dockapp:clock");
    setHints(clock, 48, 48, 48, 48);
    // Its first picture came in at its own size, not the 48 px we asked for.
    setActualSize(clock, 64, 64);
    f.pass();
    try testing.expect(!f.rec.lastPlace(clock).?.visible);
    f.pass();
    try testing.expect(!f.rec.lastPlace(clock).?.visible);

    // It redraws at the size of the tile: now it appears, there to stay.
    setActualSize(clock, 48, 48);
    f.pass();
    try testing.expect(f.rec.lastPlace(clock).?.visible);
    setActualSize(clock, 64, 64);
    f.pass();
    try testing.expect(f.rec.lastPlace(clock).?.visible);
}

test "a DockApp that never takes the size appears after hold_ms" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    const clock = try f.open("dockapp:clock");
    setHints(clock, 48, 48, 48, 48);
    setActualSize(clock, 64, 64);
    f.pass();
    try testing.expect(!f.rec.lastPlace(clock).?.visible);
    try testing.expect(dockhost.holdWaitMs(&f.wm, f.now) != null);

    var i: usize = 0;
    while (i < dockhost.hold_ms / 16 + 2) : (i += 1) f.pass();
    try testing.expect(f.rec.lastPlace(clock).?.visible);
    try testing.expect(dockhost.holdWaitMs(&f.wm, f.now) == null);
}

test "two DockApps of one name: only the older sits in the tile" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    const first = try f.open("dockapp:clock");
    const second = try f.open("dockapp:clock");
    f.pass();

    try testing.expect(f.rec.lastPlace(first).?.visible);
    try testing.expect(!f.rec.lastPlace(second).?.visible);

    // The older one goes: the other takes the tile.
    closeWindowObject(&f.wm, first);
    f.pass();
    try testing.expect(f.rec.lastPlace(second).?.visible);
}

test "without a Dock on an output the DockApps are hidden, not placed anywhere" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    f.wm.cfg.dock_enabled = false;

    const clock = try f.open("dockapp:clock");
    f.pass();
    try testing.expect(!f.rec.lastPlace(clock).?.visible);

    f.wm.cfg.dock_enabled = true;
    f.pass();
    try testing.expect(f.rec.lastPlace(clock).?.visible);
}

test "the Dock reserves its column on the primary output once it is shown" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    // Not drawn yet: no room is taken.
    f.pass();
    try testing.expectEqual(@as(i32, 0), f.out.reserved.right);

    f.wm.dock_shown = true;
    f.pass();
    try testing.expectEqual(@as(i32, 64), f.out.reserved.right);
    try testing.expectEqual(@as(i32, 0), f.out.reserved.left);

    f.wm.cfg.dock_edge = .left;
    f.pass();
    try testing.expectEqual(@as(i32, 64), f.out.reserved.left);
    try testing.expectEqual(@as(i32, 0), f.out.reserved.right);

    f.wm.cfg.dock_reserve_space = false;
    f.pass();
    try testing.expectEqual(types.Output.Insets{}, f.out.reserved);

    f.wm.cfg.dock_reserve_space = true;
    f.wm.cfg.dock_enabled = false;
    f.pass();
    try testing.expectEqual(types.Output.Insets{}, f.out.reserved);
}

test "the reserved column belongs to the primary output only" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    f.wm.dock_shown = true;
    const dp = try plugIn(&f, "DP-1", 1920);
    passUntilSettled(&f);

    const primary = types.primaryOutput(&f.wm).?;
    try testing.expectEqual(@as(i32, 64), primary.reserved.right);
    const other = if (primary == f.out) dp else f.out;
    try testing.expectEqual(types.Output.Insets{}, other.reserved);

    // The other one becomes primary: the column moves with the Dock.
    primary.primary = false;
    other.primary = true;
    f.pass();
    try testing.expectEqual(@as(i32, 64), other.reserved.right);
    try testing.expectEqual(types.Output.Insets{}, primary.reserved);
}

/// The part of a window's frame that is shown, in layout coordinates.
fn shownRect(p: Placement) types.Rect {
    if (p.clip) |c| return .{ .x = p.rect.x + c.x, .y = p.rect.y + c.y, .w = c.w, .h = c.h };
    return .{ .x = p.rect.x - p.border_width, .y = p.rect.y - p.border_width, .w = p.rect.w + 2 * p.border_width, .h = p.rect.h + 2 * p.border_width };
}

fn rectsIntersect(a: types.Rect, b: types.Rect) bool {
    return a.w > 0 and a.h > 0 and b.w > 0 and b.h > 0 and a.x < b.x + b.w and b.x < a.x + a.w and a.y < b.y + b.h and b.y < a.y + a.h;
}

test "tiled windows never show under the Dock's column: either side, with bars on any edge, while the strip scrolls" {
    const bars = [_]?types.Rect{
        null,
        .{ .x = 40, .y = 0, .w = 1880, .h = 1080 }, // a bar at the left
        .{ .x = 0, .y = 0, .w = 1880, .h = 1080 }, // at the right
        .{ .x = 0, .y = 30, .w = 1920, .h = 1050 }, // at the top
        .{ .x = 0, .y = 0, .w = 1920, .h = 1050 }, // at the bottom
    };
    var checked: usize = 0;
    var clipped: usize = 0;
    for ([_]config.DockEdge{ .left, .right }) |edge| for (bars) |usable| {
        var f: Fixture = undefined;
        try f.init();
        defer f.deinit();
        f.wm.dock_shown = true;
        f.wm.cfg.dock_edge = edge;
        f.out.usable = usable;

        var wins: [5]*Window = undefined;
        for (&wins) |*w| {
            w.* = try f.open("t");
            f.pass();
        }
        // Scroll to both ends and wait for the animations to end.
        for (0..6) |step| {
            f.press(if (step < 3) .focus_left else .focus_right);
            var guard: usize = 0;
            while (guard < 200) : (guard += 1) {
                f.pass();
                if (!f.wm.anim_active) break;
            }
            const col: types.Rect = if (edge == .left)
                .{ .x = f.out.rect.x, .y = f.out.rect.y, .w = dock_model.tile, .h = f.out.rect.h }
            else
                .{ .x = f.out.rect.x + f.out.rect.w - dock_model.tile, .y = f.out.rect.y, .w = dock_model.tile, .h = f.out.rect.h };
            for (wins) |w| {
                const p = f.rec.lastPlace(w) orelse continue;
                if (!p.visible or p.mode != .tiled) continue;
                checked += 1;
                if (p.clip != null) clipped += 1;
                if (rectsIntersect(shownRect(p), col)) {
                    std.debug.print("window shown under the Dock: edge={s} bar={any} step={d}: shown {any}, column {any}\n", .{ @tagName(edge), usable, step, shownRect(p), col });
                    return error.WindowUnderTheDock;
                }
            }
        }
    };
    // It did look at something: windows were shown, and some of them were
    // scrolled partly under the Dock (their `clip` hides that part).
    try testing.expect(checked > 100);
    try testing.expect(clipped > 0);
}

const dockapp_mod = @import("dockapp.zig");

test "a config load that changes the Dock rebuilds the model; the tiles keep following the programs" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    _ = try f.open("dockapp:clock");
    f.pass();
    try testing.expect(f.wm.dock.?.slots.items.len == 1);

    const apps = [_]dockapp_mod.DockApp{.{ .name = "terminal", .command = &.{"foot"}, .y = 1 }};
    f.wm.dockapps = .{ .apps = &apps };
    f.wm.dock_gen += 1;
    f.pass();

    const m = f.wm.dock.?;
    // The entry from the file and a temporary tile for the running DockApp.
    try testing.expect(m.dockSlotFor("dockapp:clock") != null);
    try testing.expect(m.hasApp("terminal"));
    f.wm.dockapps = .{};
}

test "a minimized window gets a Dock tile through the pass, and loses it when restored" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    const a = try f.open("foot");
    const b = try f.open("firefox");
    f.pass();

    requestMinimize(&f.wm, a);
    f.pass();
    const m = f.wm.dock.?;
    try testing.expect(a.minimized);
    try testing.expect(m.miniSlotFor(a.min_order) != null);
    try testing.expect(m.miniSlotFor(b.min_order) == null);

    const order = a.min_order;
    try workspace.restore(&f.wm, a, f.out.ws());
    f.pass();
    try testing.expect(m.miniSlotFor(order) == null);
}

test "minimizing and restoring start the miniaturize animation, which ends by itself" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    f.wm.cfg.anim_window_open = .off;
    f.wm.cfg.iconify_style = .zoom;

    const a = try f.open("foot");
    _ = try f.open("firefox");
    f.pass();
    f.pass();
    try testing.expect(f.wm.mini_runs[0] == null);
    try testing.expect(a.anim_rect.w > 0); // it was on screen: something to fly from

    // Minimize: an outline flies from the window towards its tile; the
    // window itself is gone at once.
    requestMinimize(&f.wm, a);
    f.pass();
    try testing.expect(f.wm.mini_runs[0] != null);
    try testing.expect(f.wm.anim_active);
    try testing.expect(a.anim_tile.w > 0);
    try testing.expect(a.visible != true);

    // It runs for its 170 ms (zoom) and then is gone; nothing asks for frames.
    var guard: usize = 0;
    while (f.wm.anim_active and guard < 100) : (guard += 1) f.pass();
    try testing.expect(f.wm.mini_runs[0] == null);
    try testing.expect(!f.wm.anim_active);

    // Restore: the outline flies back out of the tile, and the window shows
    // up when it has arrived.
    try workspace.restore(&f.wm, a, f.out.ws());
    f.pass();
    try testing.expect(f.wm.mini_runs[0] != null);
    try testing.expect(a.visible != true);
    guard = 0;
    while (f.wm.anim_active and guard < 100) : (guard += 1) f.pass();
    f.pass();
    try testing.expect(f.wm.mini_runs[0] == null);
    try testing.expect(a.visible == true);

    // `none` and `animations = false` turn it off: the window just goes.
    f.wm.cfg.iconify_style = .none;
    requestMinimize(&f.wm, a);
    f.pass();
    try testing.expect(f.wm.mini_runs[0] == null);
}

test "hovering or clicking a DockApp neither focuses it nor scrolls the view" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    const term = try f.open("foot");
    const clock = try f.open("dockapp:clock");
    f.pass();
    f.wm.follow_request = false;

    requestFocus(&f.wm, clock);
    try testing.expect(f.wm.focus_request == null);
    try testing.expect(!f.wm.follow_request);
    f.pass();
    try testing.expect(f.rec.focused == term);

    // It cannot be minimized, fullscreened or maximized either.
    requestMinimize(&f.wm, clock);
    requestFullscreen(&f.wm, clock, true);
    requestMaximize(&f.wm, clock, true);
    f.pass();
    try testing.expect(!clock.minimized and f.out.ws().fullscreen == null);
    try testing.expect(f.wm.pending_fullscreen == null);
}

test "drag_maximized_window: a click keeps it, a drag does what the option says" {
    for ([_]config.DragMaximized{ .move, .restore_geometry, .unmaximize, .no_move }) |how| {
        var f: Fixture = undefined;
        try f.init();
        defer f.deinit();
        f.wm.cfg.window_layout = .classic;
        f.wm.cfg.drag_maximized_window = how;
        const w = try f.open("foot");
        f.pass();
        const small = w.float_rect;
        action.windowOp(&f.wm, w, .{ .maximize = .full });
        const big = w.float_rect;
        f.pass();

        const seat = f.wm.seats.first().?;
        seat.pointer_x = big.x + 10;
        seat.pointer_y = big.y;
        try testing.expect(pointer_op.begin(&f.wm, seat, .move, w));
        f.pass();
        try testing.expectEqual(types.MaxKind.full, w.max_kind.?); // no motion yet

        seat.pointer_x += 100;
        pointer_op.setDelta(seat, 100, 0);
        f.pass();
        switch (how) {
            .move => try testing.expectEqual(types.MaxKind.full, w.max_kind.?),
            .restore_geometry => try testing.expectEqual(small.w, w.float_rect.w),
            .unmaximize => try testing.expectEqual(big.w, w.float_rect.w),
            .no_move => try testing.expectEqual(big.x, w.float_rect.x),
        }
    }
}

test "window_placement manual: the window follows the pointer, a click keeps it, Escape does not" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    f.wm.cfg.window_layout = .classic;
    f.wm.cfg.window_placement = .manual;
    const seat = f.wm.seats.first().?;

    const a = try f.open("a");
    seat.pointer_x = 300;
    seat.pointer_y = 200;
    f.pass();
    try testing.expect(f.wm.placing == a);
    const bw = a.borderWidth(&f.wm.cfg);
    try testing.expectEqual(300 + bw, a.float_rect.x);

    seat.pointer_x = 500;
    placing.commit(&f.wm);
    f.pass();
    try testing.expect(f.wm.placing == null);
    try testing.expectEqual(500 + bw, a.float_rect.x);

    const b = try f.open("b");
    f.pass();
    const fallback = f.wm.placing_fallback;
    placing.cancel(&f.wm);
    try testing.expectEqual(fallback, b.float_rect);
}

test "a panel on a mirrored monitor takes room on the leading one too" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    const m = try createOutput(&f.wm, @ptrCast(&dummy_byte), f.now);
    setOutputRect(&f.wm, m, .{ .x = 0, .y = 0, .w = 1920, .h = 1080 }, f.now);
    setOutputInfo(&f.wm, m, "HDMI-A-1", "Acme", "M2", null, 1, f.now);
    passUntilSettled(&f);
    try testing.expect(m.mirror);

    setOutputUsable(&f.wm, m, .{ .x = 0, .y = 30, .w = 1920, .h = 1050 });
    setOutputUsable(&f.wm, f.out, .{ .x = 0, .y = 0, .w = 1920, .h = 1040 });
    f.pass();
    try testing.expectEqual(@as(i32, 30), f.out.workArea().y);
    try testing.expectEqual(@as(i32, 1010), f.out.workArea().h);
}
