// SPDX-License-Identifier: GPL-3.0
//
// `window_placement = "manual"` (Window Maker's manual placement): a new
// window of the classic layout follows the pointer until a click puts it
// down. Escape puts it where `auto` would have. Only one window at a time:
// one that opens meanwhile is placed like `auto`. No wlroots here.

const model = @import("model.zig");
const types = model.types;
const layout = model.layout;
const workspace = model.workspace;
const titlebar = @import("titlebar.zig");

const Window = types.Window;
const WindowManager = types.WindowManager;

/// A window was just placed on its workspace: does the user place it?
pub fn begin(wm: *WindowManager, win: *Window) void {
    if (wm.cfg.window_placement != .manual or wm.placing != null) return;
    // Only what the classic layout floats by itself: dialogs and windows a
    // rule floats keep their own place.
    if (!win.forced_float or win.parent != null) return;
    const ws = win.workspace orelse return;
    if (ws.output.active != ws.index) return; // nobody would see it
    wm.placing = win;
    wm.placing_has_fallback = false;
}

fn stillPlaceable(win: *const Window) bool {
    if (win.closed or win.minimized or win.mode != .floating) return false;
    const ws = win.workspace orelse return false;
    return win.isOmnipresent() or ws.output.active == ws.index;
}

/// Put the window's frame under the pointer. Every pass, before the layout.
pub fn follow(wm: *WindowManager) void {
    const win = wm.placing orelse return;
    const seat = wm.seats.first() orelse {
        wm.placing = null;
        return;
    };
    if (!stillPlaceable(win)) {
        wm.placing = null;
        return;
    }
    var ws = win.workspace.?;

    if (!wm.placing_has_fallback) {
        if (!win.has_float_rect) layout.placeClassic(ws, win, &wm.cfg);
        wm.placing_fallback = win.float_rect;
        wm.placing_fallback_output = ws.output;
        wm.placing_has_fallback = true;
    }

    if (types.outputAt(wm, seat.pointer_x, seat.pointer_y)) |out| {
        if (out != ws.output) {
            workspace.moveToWorkspace(wm, win, out.ws()) catch return;
            workspace.activate(win);
            wm.active_output = out;
            ws = win.workspace.?;
        }
    }

    const out = ws.output;
    const bw = win.borderWidth(&wm.cfg);
    win.float_rect.x = seat.pointer_x - out.rect.x + bw;
    win.float_rect.y = seat.pointer_y - out.rect.y + bw + titlebar.top(&wm.cfg, win);
}

/// The click: it stays where the pointer is.
pub fn commit(wm: *WindowManager) void {
    follow(wm);
    wm.placing = null;
}

/// Escape: where `auto` would have put it, on the monitor where it opened.
pub fn cancel(wm: *WindowManager) void {
    const win = wm.placing orelse return;
    wm.placing = null;
    if (!wm.placing_has_fallback or !stillPlaceable(win)) return;
    // The monitor it opened on may be gone by now: then it stays on this one.
    var it = wm.outputs.first();
    while (it) |o| : (it = types.nextOutput(o, wm)) {
        if (o != wm.placing_fallback_output or o == win.workspace.?.output) continue;
        workspace.moveToWorkspace(wm, win, o.ws()) catch return;
        workspace.activate(win);
        wm.active_output = o;
    }
    win.float_rect = wm.placing_fallback;
}

/// The window is being destroyed.
pub fn forget(wm: *WindowManager, win: *const Window) void {
    if (wm.placing == win) wm.placing = null;
}
