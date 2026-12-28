// SPDX-License-Identifier: GPL-3.0
//
// Every structural change to the window tree lives here, so the
// invariants documented in types.zig hold by construction. No Wayland
// requests are made in this file: it only edits our own model. main.zig /
// action.zig decide what to tell the compositor afterwards.
//
// All functions that can fail to allocate leave the model unchanged when
// they return an error.

const std = @import("std");
const types = @import("types.zig");
const action = @import("action.zig");
const layout = @import("layout.zig");

const Window = types.Window;
const Column = types.Column;
const Strip = types.Strip;
const Workspace = types.Workspace;
const Output = types.Output;
const WindowManager = types.WindowManager;
const unlink = types.unlink;

// ----------------------------------------------------------------------------
// Low-level list surgery. wl.list only has "insert after". These are the
// only places that touch prev/next of columns and windows.
// ----------------------------------------------------------------------------

fn insertColumnAfter(strip: *Strip, after: ?*Column, col: *Column) void {
    if (after) |a| {
        a.link.insert(&col.link);
    } else {
        // Before everything: insert directly after the head sentinel.
        strip.columns.prepend(col);
    }
}

fn insertWindowAfter(col: *Column, after: ?*Window, win: *Window) void {
    if (after) |a| {
        a.column_link.insert(&win.column_link);
    } else {
        col.windows.prepend(win);
    }
    win.column = col;
}

/// Insert `col` so it ends up at position `index` (0 = leftmost); indices
/// past the end append.
fn insertColumnAtIndex(strip: *Strip, col: *Column, index: usize) void {
    var i: usize = 0;
    var prev: ?*Column = null;
    var it = strip.columns.first();
    while (it) |c| : (it = types.nextCol(c)) {
        if (i == index) break;
        prev = c;
        i += 1;
    }
    insertColumnAfter(strip, prev, col);
}

pub fn columnIndex(strip: *Strip, target: *Column) usize {
    var i: usize = 0;
    var it = strip.columns.first();
    while (it) |c| : (it = types.nextCol(c)) {
        if (c == target) return i;
        i += 1;
    }
    return i;
}

// ----------------------------------------------------------------------------
// Column creation / destruction
// ----------------------------------------------------------------------------

fn newColumn(wm: *WindowManager, strip: *Strip, width: i32) !*Column {
    const col = try wm.gpa.create(Column);
    col.* = .{
        .strip = strip,
        .windows = undefined,
        .width = width,
    };
    col.windows.init();
    return col;
}

/// Destroy `col` (must be empty). Repairs `strip.active`.
fn destroyColumn(wm: *WindowManager, col: *Column) void {
    std.debug.assert(col.windows.empty());
    const strip = col.strip;
    if (strip.active == col) {
        strip.active = types.nextCol(col) orelse types.prevCol(col);
    }
    unlink(&col.link);
    wm.gpa.destroy(col);
}

fn defaultWidth(wm: *WindowManager, out: *Output) i32 {
    return layout.columnWidthFor(out.workArea().w, wm.cfg.default_column_width, &wm.cfg);
}

// ----------------------------------------------------------------------------
// Placement
// ----------------------------------------------------------------------------

/// Place a brand-new (unplaced) window as tiled on `ws`, honouring
/// `new_window` mode. Makes it the active window of that workspace.
pub fn placeTiled(wm: *WindowManager, ws: *Workspace, win: *Window) !void {
    std.debug.assert(win.workspace == null);
    const strip = &ws.strip;

    if (wm.cfg.new_window == .stack) {
        if (strip.active) |col| {
            insertWindowAfter(col, col.active(), win);
            col.focused = win;
            win.mode = .tiled;
            win.workspace = ws;
            return;
        }
    }

    const col = try newColumn(wm, strip, defaultWidth(wm, ws.output));
    insertWindowAfter(col, null, win);
    col.focused = win;
    insertColumnAfter(strip, strip.active, col);
    strip.active = col;

    win.mode = .tiled;
    win.workspace = ws;
}

pub fn placeFloating(ws: *Workspace, win: *Window) void {
    std.debug.assert(win.workspace == null or win.workspace == ws);
    ws.floating.append(win);
    win.mode = .floating;
    win.workspace = ws;
    win.column = null;
}

/// Take `win` out of the layout entirely. After this call the window is
/// in no column, no floating list and is not fullscreen
/// (`win.workspace == null`). Safe to call on an unplaced window.
pub fn unplace(wm: *WindowManager, win: *Window) void {
    const ws = win.workspace orelse return;

    if (ws.fullscreen == win) ws.fullscreen = null;
    if (ws.last_focused == win) ws.last_focused = null;

    // A window is a member of a column (tiled, or fullscreen that came
    // from tiled) or of the floating list (floating, or fullscreen that
    // came from floating) -- never both. Removing from both is harmless
    // because unlink()/detach are no-ops for a window that isn't in one.
    detachFromColumn(wm, win);
    unlink(&win.floating_link);

    win.workspace = null;
    win.column = null;
}

/// Remove `win` from its column, destroying the column if it becomes
/// empty and repairing focus pointers. Does not touch `win.workspace`.
fn detachFromColumn(wm: *WindowManager, win: *Window) void {
    const col = win.column orelse return;

    const neighbour = types.nextWin(win) orelse types.prevWin(win);
    if (col.focused == win) col.focused = neighbour;

    unlink(&win.column_link);
    win.column = null;

    if (col.windows.empty()) destroyColumn(wm, col);
}

// ----------------------------------------------------------------------------
// Mode changes
// ----------------------------------------------------------------------------

/// tiled -> floating. The window keeps the size it had on screen, so it
/// does not visibly jump, unless the caller already gave it a rect.
pub fn floatWindow(wm: *WindowManager, win: *Window) void {
    if (win.mode != .tiled) return;
    const ws = win.workspace orelse return;
    const out = ws.output;

    // Remember where to go back to.
    if (win.column) |col| {
        win.saved_column_index = columnIndex(&ws.strip, col);
        win.saved_column_width = col.width;
    }

    // Start floating exactly where the tiled window is now, so toggling
    // does not make it jump. `target` is the content rect in global
    // coordinates; float_rect is the content rect relative to the output.
    win.float_rect = .{
        .x = win.target.x - out.rect.x,
        .y = win.target.y - out.rect.y,
        .w = win.target.w,
        .h = win.target.h,
    };
    win.has_float_rect = true;

    detachFromColumn(wm, win);
    ws.floating.append(win);
    win.mode = .floating;
}

/// floating -> tiled. Goes back to the column it left if that position
/// still exists, otherwise opens a new column at the remembered index.
pub fn tileWindow(wm: *WindowManager, win: *Window) void {
    if (win.mode != .floating) return;
    // `window_layout = "classic"`: every window floats, there is no strip.
    if (wm.cfg.window_layout == .classic) return;
    const ws = win.workspace orelse return;
    const strip = &ws.strip;

    unlink(&win.floating_link);

    const col = newColumn(wm, strip, if (win.saved_column_width > 0)
        win.saved_column_width
    else
        defaultWidth(wm, ws.output)) catch {
        // Could not allocate: stay floating instead of losing the window.
        ws.floating.append(win);
        return;
    };
    insertWindowAfter(col, null, win);
    col.focused = win;
    insertColumnAtIndex(strip, col, win.saved_column_index);
    strip.active = col;

    win.mode = .tiled;
    win.forced_float = false;
    win.max_kind = null;
    win.shaded = false;
}

pub fn setFullscreen(wm: *WindowManager, win: *Window) void {
    _ = wm;
    if (win.mode == .fullscreen) return;
    const ws = win.workspace orelse return;

    // Only one fullscreen window per workspace: the previous one drops
    // back to where it came from.
    if (ws.fullscreen) |old| leaveFullscreen(old);

    switch (win.mode) {
        .tiled => {
            // Stay a *member* of the column so the strip keeps its shape;
            // fullscreen is a display state on top of it.
            win.restore = .tiled;
        },
        .floating => {
            win.restore = .floating;
        },
        .fullscreen => unreachable,
    }
    // Keep column / floating membership; only the mode flag and the
    // workspace's pointer change. (I2 relaxes for fullscreen: see below.)
    win.mode = .fullscreen;
    ws.fullscreen = win;
}

pub fn leaveFullscreen(win: *Window) void {
    if (win.mode != .fullscreen) return;
    const ws = win.workspace orelse return;
    if (ws.fullscreen == win) ws.fullscreen = null;
    win.mode = switch (win.restore) {
        .tiled => .tiled,
        .floating => .floating,
    };
}

// ----------------------------------------------------------------------------
// Minimizing
// ----------------------------------------------------------------------------

/// Take `win` out of the layout and hide it (the render pass hides every
/// window that is not placed). It remembers whether it was floating -- with
/// its rectangle -- or which column and width it had, so `restore` can put
/// it back the same way. Does nothing for an unplaced or already minimized
/// window.
pub fn minimize(wm: *WindowManager, win: *Window) void {
    if (win.minimized or win.closed) return;
    const ws = win.workspace orelse return;

    win.min_floating = win.mode == .floating or (win.mode == .fullscreen and win.restore == .floating);
    if (!win.min_floating) {
        if (win.column) |col| {
            win.saved_column_index = columnIndex(&ws.strip, col);
            win.saved_column_width = col.width;
        }
    }

    leaveFullscreen(win);
    unplace(wm, win);

    wm.min_counter +%= 1;
    win.min_order = wm.min_counter;
    win.minimized = true;
}

/// Bring a minimized window back onto `dest`, as it was: floating windows
/// keep their rectangle, tiled ones open a column at their old position
/// (or at the end if there are fewer columns now).
pub fn restore(wm: *WindowManager, win: *Window, dest: *Workspace) !void {
    if (!win.minimized or win.closed) return;

    // The layout may have changed while it was minimized (manage.syncLayout
    // only looks at windows that are placed).
    const classic = wm.cfg.window_layout == .classic;
    var as_floating = win.min_floating;
    if (classic and !as_floating) {
        as_floating = true;
        win.forced_float = true;
        win.has_float_rect = false;
    } else if (!classic and as_floating and win.forced_float) {
        as_floating = false;
    }

    if (as_floating) {
        placeFloating(dest, win);
    } else {
        win.forced_float = false;
        const strip = &dest.strip;
        const col = try newColumn(wm, strip, if (win.saved_column_width > 0)
            win.saved_column_width
        else
            defaultWidth(wm, dest.output));
        insertWindowAfter(col, null, win);
        col.focused = win;
        insertColumnAtIndex(strip, col, win.saved_column_index);
        strip.active = col;
        win.mode = .tiled;
        win.workspace = dest;
    }
    win.minimized = false;
}

/// The minimized window that was minimized last, if any.
pub fn lastMinimized(wm: *WindowManager) ?*Window {
    var best: ?*Window = null;
    var it = wm.windows.first();
    while (it) |w| : (it = types.nextWindow(w, wm)) {
        if (!w.minimized or w.closed) continue;
        if (best == null or w.min_order > best.?.min_order) best = w;
    }
    return best;
}

// ----------------------------------------------------------------------------
// Moving between workspaces / outputs
// ----------------------------------------------------------------------------

pub fn moveToWorkspace(wm: *WindowManager, win: *Window, dest: *Workspace) !void {
    const src = win.workspace orelse return;
    if (src == dest) return;

    const was_floating = win.mode == .floating or (win.mode == .fullscreen and win.restore == .floating);
    const rect = win.float_rect;
    const had_rect = win.has_float_rect;
    // A tiled window keeps the width of its column when it stays on the same
    // output (on another one the work areas differ: the default width fits).
    const keep_width: i32 = if (!was_floating and src.output == dest.output)
        (if (win.column) |c| (if (c.isMaximized()) c.unmaximized_width else c.width) else 0)
    else
        0;

    leaveFullscreen(win);
    unplace(wm, win);

    if (was_floating) {
        placeFloating(dest, win);
        win.float_rect = rect;
        win.has_float_rect = had_rect;
        // A maximized window takes the same share of the other monitor.
        if (src.output != dest.output) action.fitMaximized(wm, win);
    } else {
        try placeTiled(wm, dest, win);
        if (keep_width > 0) {
            if (win.column) |c| if (c.count() == 1) {
                c.width = keep_width;
            };
        }
    }
}

// ----------------------------------------------------------------------------
// Modular workspaces: the number of workspaces of an output can change while
// the session runs. Only the END of the array grows and shrinks, so the
// address of a workspace (Strip and Column keep pointers to it) never changes.
// ----------------------------------------------------------------------------

/// First window still attached to `ws`, tiled or floating.
fn anyWindowOn(ws: *Workspace) ?*Window {
    if (ws.strip.columns.first()) |c| if (c.windows.first()) |w| return w;
    return ws.floating.first();
}

/// Make `out` have `n` workspaces (1..max_workspaces). Growing adds empty
/// ones. Shrinking moves the windows of the removed workspaces to the last
/// one that stays. Returns false if nothing had to change.
pub fn setWorkspaceCount(wm: *WindowManager, out: *Output, n_wanted: u32) bool {
    const config = @import("config.zig");
    const n = std.math.clamp(n_wanted, 1, config.max_workspaces);
    if (n == out.workspace_count) return false;

    if (n > out.workspace_count) {
        var i = out.workspace_count;
        while (i < n) : (i += 1) out.workspaces[i].init(out, i);
        out.workspace_count = n;
        return true;
    }

    const dest = &out.workspaces[n - 1];
    var i = out.workspace_count;
    while (i > n) {
        i -= 1;
        const src = &out.workspaces[i];
        while (anyWindowOn(src)) |win| {
            leaveFullscreen(win);
            moveToWorkspace(wm, win, dest) catch {
                // Could not allocate a column: the window is not lost, it is
                // placed again by the next manage pass.
                unplace(wm, win);
                win.new = true;
            };
        }
    }
    out.workspace_count = n;
    if (out.active >= n) out.active = n - 1;
    if (out.prev_active) |p| if (p >= n or p == out.active) {
        out.prev_active = null;
    };
    return true;
}

/// Append one workspace. False when the output already has the maximum.
pub fn addWorkspace(wm: *WindowManager, out: *Output) bool {
    return setWorkspaceCount(wm, out, out.workspace_count + 1);
}

/// Delete the last workspace (Window Maker's "Destroy Last"); its windows go
/// to the one before it. False when only one workspace is left.
pub fn removeLastWorkspace(wm: *WindowManager, out: *Output) bool {
    if (out.workspace_count <= 1) return false;
    return setWorkspaceCount(wm, out, out.workspace_count - 1);
}

/// `dynamic_workspaces`: keep exactly one empty workspace at the end, and drop
/// the empty ones behind it. `min` workspaces always exist and the one that is
/// shown is never dropped. Runs once per manage pass.
pub fn maintainDynamic(wm: *WindowManager, out: *Output, min: u32) void {
    const config = @import("config.zig");
    // Something moved into the last workspace: there must be a fresh one.
    if (out.workspace_count < config.max_workspaces and !out.workspaces[out.workspace_count - 1].isEmpty()) {
        _ = setWorkspaceCount(wm, out, out.workspace_count + 1);
    }
    // Empty ones at the end, beyond the single spare one, go.
    while (out.workspace_count > @max(1, min) and out.workspace_count >= 2) {
        const last = out.workspace_count - 1;
        if (out.active == last or !out.workspaces[last].isEmpty() or !out.workspaces[last - 1].isEmpty()) break;
        _ = setWorkspaceCount(wm, out, last);
    }
}

// ----------------------------------------------------------------------------
// Column / window rearrangement (tiled only)
// ----------------------------------------------------------------------------

pub fn moveColumn(strip: *Strip, dir: enum { left, right, first, last }) bool {
    const col = strip.active orelse return false;
    switch (dir) {
        .left => {
            const prev = types.prevCol(col) orelse return false;
            unlink(&col.link);
            insertColumnAfter(strip, types.prevCol(prev), col);
        },
        .right => {
            const next = types.nextCol(col) orelse return false;
            unlink(&col.link);
            insertColumnAfter(strip, next, col);
        },
        .first => {
            if (types.prevCol(col) == null) return false;
            unlink(&col.link);
            insertColumnAfter(strip, null, col);
        },
        .last => {
            if (types.nextCol(col) == null) return false;
            unlink(&col.link);
            strip.columns.append(col);
        },
    }
    return true;
}

pub fn moveWindowVertical(win: *Window, dir: enum { up, down }) bool {
    const col = win.column orelse return false;
    switch (dir) {
        .up => {
            const prev = types.prevWin(win) orelse return false;
            unlink(&win.column_link);
            insertWindowAfter(col, types.prevWin(prev), win);
        },
        .down => {
            const next = types.nextWin(win) orelse return false;
            unlink(&win.column_link);
            insertWindowAfter(col, next, win);
        },
    }
    return true;
}

/// Pull the active window into the column on its left (stacking it).
pub fn consumeLeft(wm: *WindowManager, strip: *Strip) bool {
    const col = strip.active orelse return false;
    const win = col.active() orelse return false;
    const left = types.prevCol(col) orelse return false;

    const neighbour = types.nextWin(win) orelse types.prevWin(win);
    if (col.focused == win) col.focused = neighbour;
    unlink(&win.column_link);

    insertWindowAfter(left, left.windows.last(), win);
    left.focused = win;
    strip.active = left;

    if (col.windows.empty()) destroyColumn(wm, col);
    return true;
}

/// Push the active window out of a stacked column into a new column on
/// its right.
pub fn expelRight(wm: *WindowManager, strip: *Strip) bool {
    const col = strip.active orelse return false;
    if (col.count() < 2) return false;
    const win = col.active() orelse return false;

    const new_col = newColumn(wm, strip, col.width) catch return false;

    const neighbour = types.nextWin(win) orelse types.prevWin(win);
    if (col.focused == win) col.focused = neighbour;
    unlink(&win.column_link);

    insertWindowAfter(new_col, null, win);
    new_col.focused = win;
    insertColumnAfter(strip, col, new_col);
    strip.active = new_col;
    return true;
}

// ----------------------------------------------------------------------------
// Dragging a tiled window to another place (`tiled_drag = "reorder"`)
// ----------------------------------------------------------------------------

/// Where a dragged tiled window would land.
pub const Drop = union(enum) {
    /// Nowhere new: it is where the pointer says already.
    none,
    /// Into `col`, right after `after` (null: at the top).
    stack: struct { col: *Column, after: ?*Window },
    /// Into a new column right after the given one (null: leftmost).
    column: ?*Column,
};

/// The horizontal extent of a column as of the last layout: the content
/// rectangle of its first window that has one.
fn columnSpan(col: *Column) ?struct { x0: i32, x1: i32 } {
    var it = col.windows.first();
    while (it) |w| : (it = types.nextWin(w)) {
        if (w.target.w > 0) return .{ .x0 = w.target.x, .x1 = w.target.x + w.target.w };
    }
    return null;
}

/// A new column after `after` is a change unless `own`, the column of the
/// dragged window, holds only that window and `after` leaves it in place.
fn newColumnDrop(own: *Column, after: ?*Column) Drop {
    if (own.count() < 2 and (after == own or after == types.prevCol(own))) return .none;
    return .{ .column = after };
}

/// Into `col` at the height of `py`: after the last window whose middle is
/// above it. Dropping into the window's own column at the place it has is
/// not a change.
fn stackDrop(col: *Column, win: *Window, py: i32) Drop {
    var after: ?*Window = null;
    var it = col.windows.first();
    while (it) |w| : (it = types.nextWin(w)) {
        if (w == win) continue;
        if (w.target.y + @divTrunc(w.target.h, 2) < py) after = w else break;
    }
    if (win.column == col and types.prevWin(win) == after) return .none;
    return .{ .stack = .{ .col = col, .after = after } };
}

/// Where the dragged tiled window `win` goes when the pointer is at
/// (`px`, `py`) (layout coordinates, like `Window.target`): the outer quarters
/// of a column, and the gaps between columns, make a new column there; the
/// middle of a column stacks the window into it, at the height of the pointer.
/// Reads the geometry of the last layout, changes nothing.
pub fn dropTarget(strip: *Strip, win: *Window, px: i32, py: i32) Drop {
    const own = win.column orelse return .none;
    var prev: ?*Column = null;
    var it = strip.columns.first();
    while (it) |c| : (it = types.nextCol(c)) {
        const span = columnSpan(c) orelse continue;
        // Left of this column, or in the gap before it.
        if (px < span.x0) return newColumnDrop(own, prev);
        if (px <= span.x1) {
            const quarter = @divTrunc(span.x1 - span.x0, 4);
            if (px < span.x0 + quarter) return newColumnDrop(own, prev);
            if (px > span.x1 - quarter) return newColumnDrop(own, c);
            return stackDrop(c, win, py);
        }
        prev = c;
    }
    return newColumnDrop(own, prev);
}

/// Carry out a `dropTarget`. The window keeps the focus and its column
/// becomes the active one; a column that is left empty is removed. False
/// when nothing changed (or a new column could not be allocated: then the
/// model is as it was).
pub fn dropWindow(wm: *WindowManager, win: *Window, drop: Drop) bool {
    const old = win.column orelse return false;
    const strip = old.strip;
    switch (drop) {
        .none => return false,
        .stack => |s| {
            const neighbour = types.nextWin(win) orelse types.prevWin(win);
            if (old.focused == win) old.focused = neighbour;
            unlink(&win.column_link);
            insertWindowAfter(s.col, s.after, win);
            s.col.focused = win;
            strip.active = s.col;
            if (old != s.col and old.windows.empty()) destroyColumn(wm, old);
            return true;
        },
        .column => |after| {
            const new_col = newColumn(wm, strip, old.width) catch return false;
            const neighbour = types.nextWin(win) orelse types.prevWin(win);
            if (old.focused == win) old.focused = neighbour;
            unlink(&win.column_link);
            insertWindowAfter(new_col, null, win);
            new_col.focused = win;
            insertColumnAfter(strip, after, new_col);
            strip.active = new_col;
            if (old.windows.empty()) destroyColumn(wm, old);
            return true;
        },
    }
}

// ----------------------------------------------------------------------------
// Column width
// ----------------------------------------------------------------------------

/// Maximize column: the column takes the whole work area (inside the
/// gaps); calling it again restores the previous width.
pub fn toggleMaximized(wm: *WindowManager, col: *Column) void {
    if (col.unmaximized_width != 0) {
        col.width = col.unmaximized_width;
        col.unmaximized_width = 0;
        return;
    }
    const out = col.strip.workspace.output;
    col.unmaximized_width = col.width;
    col.width = layout.columnWidthFor(out.workArea().w, 1.0, &wm.cfg);
}

// ----------------------------------------------------------------------------
// Focus helpers
// ----------------------------------------------------------------------------

/// Make `win` the active window of its workspace in our model (the strip's
/// active column / the workspace's last-focused floating window). Does not
/// talk to the compositor; see manage.run.
pub fn activate(win: *Window) void {
    const ws = win.workspace orelse return;
    ws.last_focused = win;
    switch (win.mode) {
        .tiled => if (win.column) |col| {
            col.focused = win;
            col.strip.active = col;
        },
        .floating => raise(win),
        .fullscreen => if (win.restore == .tiled) {
            if (win.column) |col| {
                col.focused = win;
                col.strip.active = col;
            }
        } else raise(win),
    }
}

/// Move a floating window to the top of the z-order.
pub fn raise(win: *Window) void {
    const ws = win.workspace orelse return;
    if (!types.isLinked(&win.floating_link)) return;
    if (ws.floating.last() == win) return;
    unlink(&win.floating_link);
    ws.floating.append(win);
}

// ----------------------------------------------------------------------------
// Finding things
// ----------------------------------------------------------------------------

/// The window that should have keyboard focus on `ws` when nothing better
/// is known.
pub fn defaultFocus(ws: *Workspace) ?*Window {
    if (ws.fullscreen) |f| return f;
    if (ws.last_focused) |w| return w;
    if (ws.strip.activeWindow()) |w| return w;
    return ws.floating.last();
}
