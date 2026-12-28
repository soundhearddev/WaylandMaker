// SPDX-License-Identifier: GPL-3.0
//
// Commands: parsing of the text in `bind = Key, command args` and their
// execution. run() is only ever called from inside a manage sequence, so
// every window-management request an action needs is legal.
//
// Actions edit the model (workspace.zig) and record what they want in
// `focus_request`; main.zig then lays out, proposes dimensions and sends
// the focus in that order. Actions never talk to the compositor directly, except
// for `close`, which is a plain request that is legal in manage.

const std = @import("std");
const log = std.log.scoped(.action);

const types = @import("types.zig");
const config = @import("config.zig");
const layout = @import("layout.zig");
const workspace = @import("workspace.zig");
const proc = @import("process.zig");
const backend = @import("backend.zig");
const monitors = @import("monitors.zig");
const titlebar = @import("titlebar.zig");
const maxgeom = @import("maxgeom.zig");

const Command = types.Command;
const WindowManager = types.WindowManager;
const Window = types.Window;
const Strip = types.Strip;
const Output = types.Output;

/// Listener callbacks only get their own context, but a few (key
/// bindings) need the WindowManager. There is exactly one per process.
pub var global: ?*WindowManager = null;

/// Ask for focus on `win`. Safe from event callbacks: it only records the
/// wish and requests a manage sequence.
pub fn requestFocus(wm: *WindowManager, win: *Window) void {
    requestFocusFollow(wm, win, true);
}

/// `requestFocus`, with the choice whether the view scrolls to the window
/// (`focus_follows_mouse_scroll = false` asks for no scrolling).
pub fn requestFocusFollow(wm: *WindowManager, win: *Window, follow: bool) void {
    // Hovering or clicking a DockApp (the clock in the Dock) must not touch
    // the focus (a DockApp is no window: dockhost.zig) -- and not set follow_request either, which would scroll
    // the strip back to the focused window under the user's hands.
    if (win.attrs.is("unfocusable") or win.role == .dockapp) return;
    wm.focus_request = win;
    if (follow) wm.follow_request = true;
    wm.focus_by_pointer = true;
    backend.manageDirty(wm.obj);
}

/// What `run("workspace 2")`, `spawn("foot")` and `shell("...")` do inside a
/// Lua function of config.lua: the same commands as a key binding's text.
/// (Set as `config.runner` at start-up.)
pub fn runFromLua(text: []const u8) void {
    const wm = global orelse return;
    // A function calling `run("lua N")` could loop for ever.
    if (std.mem.startsWith(u8, std.mem.trimStart(u8, text, " \t"), "lua")) {
        log.warn("config.lua: run() cannot start a Lua function", .{});
        return;
    }
    var arena: std.heap.ArenaAllocator = .init(wm.gpa);
    defer arena.deinit();
    const cmd = parse(arena.allocator(), &wm.cfg, text) catch |err| {
        log.warn("config.lua: bad command `{s}`: {t}", .{ text, err });
        return;
    };
    run(wm, cmd);
}

// ----------------------------------------------------------------------------
// Parsing
// ----------------------------------------------------------------------------

pub const ParseError = error{ UnknownCommand, BadArguments, OutOfMemory };

/// Parse every configured bind's command text once at startup. Bad
/// commands become `.none` with a warning instead of aborting startup.
pub fn parseAll(a: std.mem.Allocator, cfg: *const config.Config) ![]const Command {
    const out = try a.alloc(Command, cfg.binds.len);
    for (cfg.binds, 0..) |b, i| {
        out[i] = parse(a, cfg, b.command) catch |err| blk: {
            log.warn("bind `{s}`: {t}", .{ b.command, err });
            break :blk .none;
        };
    }
    return out;
}

/// What `spawn_terminal`, `spawn_launcher` and `spawn_browser` try when the
/// configured program is not installed. The defaults of config.lua name
/// programs that are not on every machine (`alacritty`, `fuzzel`, `firefox`);
/// a key that silently starts nothing looks exactly like a key that does not
/// work. The first one found wins, in this order.
const Argv = []const []const u8;
const terminal_fallbacks = [_]Argv{
    &.{"foot"},       &.{"alacritty"},  &.{"kitty"},          &.{"wezterm"},
    &.{"ghostty"},    &.{"konsole"},    &.{"gnome-terminal"}, &.{"xfce4-terminal"},
    &.{"lxterminal"}, &.{"terminator"}, &.{"xterm"},
};
const launcher_fallbacks = [_]Argv{
    &.{"fuzzel"},                  &.{"wofi"},      &.{"tofi-drun"},    &.{"bemenu-run"},
    &.{ "rofi", "-show", "drun" }, &.{"wmenu-run"}, &.{"dmenu-wl_run"},
};
const browser_fallbacks = [_]Argv{
    &.{"librewolf"}, &.{"firefox"}, &.{"chromium"}, &.{"google-chrome-stable"},
    &.{"brave"},     &.{"vivaldi"}, &.{"epiphany"}, &.{"falkon"},
};

/// `argv` if its program exists, else the first of `fallbacks` that does (and
/// a warning that says which), else `argv` again: starting it will fail with
/// a message in the log, which is better than guessing.
fn resolveProgram(argv: Argv, fallbacks: []const Argv, what: []const u8) Argv {
    if (argv.len > 0 and proc.exists(argv[0])) return argv;
    for (fallbacks) |fb| {
        if (!proc.exists(fb[0])) continue;
        log.warn("{s} `{s}` is not installed, using `{s}` (set `{s} = ...` in config.lua to choose)", .{ what, if (argv.len > 0) argv[0] else "", fb[0], what });
        return fb;
    }
    log.warn("{s} `{s}` is not installed and no known alternative was found: the key will do nothing", .{ what, if (argv.len > 0) argv[0] else "" });
    return argv;
}

pub fn parse(a: std.mem.Allocator, cfg: *const config.Config, text: []const u8) ParseError!Command {
    var it = std.mem.tokenizeAny(u8, text, " \t");
    const name = it.next() orelse return error.UnknownCommand;
    const rest = std.mem.trim(u8, it.rest(), " \t");

    const eql = std.mem.eql;

    // Commands without arguments map 1:1 to union tags.
    inline for (@typeInfo(Command).@"union".fields) |f| {
        if (f.type == void and eql(u8, name, f.name)) {
            return @unionInit(Command, f.name, {});
        }
    }

    if (eql(u8, name, "spawn_terminal")) return .{ .spawn = resolveProgram(cfg.terminal, &terminal_fallbacks, "terminal") };
    if (eql(u8, name, "spawn_launcher")) return .{ .spawn = resolveProgram(cfg.launcher, &launcher_fallbacks, "launcher") };
    if (eql(u8, name, "spawn_browser")) return .{ .spawn = resolveProgram(cfg.browser, &browser_fallbacks, "browser") };
    if (eql(u8, name, "spawn")) {
        return .{ .spawn = config.parseCommand(a, rest) catch |e| return if (e == error.OutOfMemory)
            error.OutOfMemory
        else
            error.BadArguments };
    }

    // `shell`/`exec`/`shexec` (alias for the same thing) run the rest of
    // the line through `/bin/sh -c`, verbatim -- no word-splitting or
    // quote handling on our side, the shell does that. This is the
    // "bind any key to any command" escape hatch: pipes, `&&`, `~`/`$VAR`
    // expansion, backgrounding with `&`, multiple commands, all work.
    //
    //   bind = Super+p, shell grim -g "$(slurp)" ~/Pictures/shot.png
    //   bind = Super+l, shell swaylock -f || pkill swaylock
    //   bind = Super+m, shell playerctl play-pause &
    if (eql(u8, name, "shell") or eql(u8, name, "exec") or eql(u8, name, "shexec")) {
        if (rest.len == 0) return error.BadArguments;
        return .{ .shell = try a.dupe(u8, rest) };
    }

    // `lua N`: written by config.zig for `bind(combo, function)`, not by hand.
    if (eql(u8, name, "lua")) {
        return .{ .lua = std.fmt.parseInt(i32, rest, 10) catch return error.BadArguments };
    }

    if (eql(u8, name, "workspace")) return .{ .workspace = try workspaceArg(rest, cfg) };
    if (eql(u8, name, "move_to_workspace")) return .{ .move_to_workspace = try workspaceArg(rest, cfg) };

    if (eql(u8, name, "set_column_width")) return .{ .set_column_width = try fractionArg(rest) };

    if (eql(u8, name, "float_move")) {
        const p = try twoInts(rest);
        return .{ .float_move = .{ .dx = p[0], .dy = p[1] } };
    }
    if (eql(u8, name, "float_resize")) {
        const p = try twoInts(rest);
        return .{ .float_resize = .{ .dw = p[0], .dh = p[1] } };
    }

    return error.UnknownCommand;
}

/// Workspaces are 1-based in the config, 0-based internally.
fn workspaceArg(s: []const u8, cfg: *const config.Config) ParseError!u32 {
    const n = std.fmt.parseInt(u32, s, 10) catch return error.BadArguments;
    _ = cfg;
    // Up to the maximum: a workspace that does not exist yet is created when
    // the command runs (modular workspaces).
    if (n < 1 or n > config.max_workspaces) return error.BadArguments;
    return n - 1;
}

/// `0.5` or `50%`: a fraction of the work area, more than 0 and at most 1.
fn fractionArg(s: []const u8) ParseError!f64 {
    const t = std.mem.trim(u8, s, " \t");
    const pct = std.mem.endsWith(u8, t, "%");
    const num = if (pct) t[0 .. t.len - 1] else t;
    const v = std.fmt.parseFloat(f64, std.mem.trim(u8, num, " \t")) catch return error.BadArguments;
    const f = if (pct) v / 100.0 else v;
    if (!(f > 0 and f <= 1.0)) return error.BadArguments;
    return f;
}

fn twoInts(s: []const u8) ParseError![2]i32 {
    var it = std.mem.tokenizeAny(u8, s, " \t");
    const a = it.next() orelse return error.BadArguments;
    const b = it.next() orelse return error.BadArguments;
    return .{
        std.fmt.parseInt(i32, a, 10) catch return error.BadArguments,
        std.fmt.parseInt(i32, b, 10) catch return error.BadArguments,
    };
}

// ----------------------------------------------------------------------------
// Execution
// ----------------------------------------------------------------------------

/// The output actions apply to: the one that holds the focused window,
/// otherwise the first.
fn currentOutput(wm: *WindowManager) ?*Output {
    return types.workingOutput(wm);
}

fn focusedWindow(wm: *WindowManager) ?*Window {
    // No seat yet (start-up) or nothing focused: the workspace's own idea of
    // its active window is the best answer.
    if (wm.seats.first()) |s| {
        if (s.focused) |w| if (!w.closed and w.workspace != null) return w;
    }
    const out = currentOutput(wm) orelse return null;
    return workspace.defaultFocus(out.ws());
}

pub fn run(wm: *WindowManager, cmd: Command) void {
    log.debug("run {s}", .{@tagName(cmd)});
    const out = currentOutput(wm) orelse {
        // Nothing can be done without a monitor, but the key press must not
        // vanish without a trace.
        log.warn("`{s}` dropped: there is no usable output yet", .{@tagName(cmd)});
        return;
    };
    const ws = out.ws();
    const strip = &ws.strip;
    const cfg = &wm.cfg;
    const work = out.workArea();

    switch (cmd) {
        .none => {},
        .spawn => |argv| proc.spawn(wm, argv),
        .shell => |sh| proc.spawnShell(wm, sh),
        .lua => |ref| config.callLua(cfg, ref),
        .exit => wm.quit = true,

        .close => if (focusedWindow(wm)) |w| backend.closeWindow(w.obj),

        // ---- minimize / hide (Window Maker's miniaturize, HIDE, HIDE_OTHERS) ---
        .minimize => if (focusedWindow(wm)) |w| {
            workspace.minimize(wm, w);
            // The next window gets the focus (see resolveFocus); the strip
            // follows it.
            wm.follow_request = true;
        },
        .hide_app => if (focusedWindow(wm)) |w| {
            hideMatching(wm, w, .same_app);
            wm.follow_request = true;
        },
        .hide_others => if (focusedWindow(wm)) |w| {
            hideMatching(wm, w, .other_apps);
            wm.follow_request = true;
        },
        // The Dock follows in the same sequence (main.onManage 6b).
        .toggle_mini_dock => wm.cfg.mini_dock = !wm.cfg.mini_dock,
        // ---- several monitors -----------------------------------------------------
        .focus_output_next => focusOutput(wm, out, true),
        .focus_output_prev => focusOutput(wm, out, false),
        .move_to_output_next => moveToOutput(wm, out, true),
        .move_to_output_prev => moveToOutput(wm, out, false),
        .focus_output_left => focusOutputToward(wm, out, .left),
        .focus_output_right => focusOutputToward(wm, out, .right),
        .focus_output_up => focusOutputToward(wm, out, .up),
        .focus_output_down => focusOutputToward(wm, out, .down),
        .move_to_output_left => moveToOutputToward(wm, out, .left),
        .move_to_output_right => moveToOutputToward(wm, out, .right),
        .move_to_output_up => moveToOutputToward(wm, out, .up),
        .move_to_output_down => moveToOutputToward(wm, out, .down),

        .restore => if (workspace.lastMinimized(wm)) |w| restoreWindow(wm, w, out),
        .show_all => showAll(wm, out),

        // ---- mode changes ---------------------------------------------------
        .toggle_floating => if (focusedWindow(wm)) |w| toggleFloating(wm, w),

        .toggle_fullscreen => if (focusedWindow(wm)) |w| {
            if (w.mode == .fullscreen) {
                workspace.leaveFullscreen(w);
            } else {
                workspace.setFullscreen(wm, w);
            }
            wm.focus_request = w;
            wm.follow_request = true;
        },

        // Maximize column: the focused window's column takes the
        // whole work area (inside the gaps); its neighbours are pushed off
        // to the sides. Not fullscreen. Pressing again restores the width.
        // A floating window has no column, so this does nothing for it.
        .maximize_column => {
            const w = focusedWindow(wm) orelse return;
            const col = w.column orelse return;
            workspace.toggleMaximized(wm, col);
            wm.follow_request = true;
        },
        .maximize_window => if (focusedWindow(wm)) |w| windowOp(wm, w, .{ .maximize = .full }),
        .maximize_vertical => if (focusedWindow(wm)) |w| windowOp(wm, w, .{ .maximize = .vertical }),
        .maximize_horizontal => if (focusedWindow(wm)) |w| windowOp(wm, w, .{ .maximize = .horizontal }),
        .maximize_left_half => if (focusedWindow(wm)) |w| windowOp(wm, w, .{ .maximize = .left_half }),
        .maximize_right_half => if (focusedWindow(wm)) |w| windowOp(wm, w, .{ .maximize = .right_half }),
        .maximize_top_half => if (focusedWindow(wm)) |w| windowOp(wm, w, .{ .maximize = .top_half }),
        .maximize_bottom_half => if (focusedWindow(wm)) |w| windowOp(wm, w, .{ .maximize = .bottom_half }),
        .maximize_top_left => if (focusedWindow(wm)) |w| windowOp(wm, w, .{ .maximize = .top_left }),
        .maximize_top_right => if (focusedWindow(wm)) |w| windowOp(wm, w, .{ .maximize = .top_right }),
        .maximize_bottom_left => if (focusedWindow(wm)) |w| windowOp(wm, w, .{ .maximize = .bottom_left }),
        .maximize_bottom_right => if (focusedWindow(wm)) |w| windowOp(wm, w, .{ .maximize = .bottom_right }),
        .maximize_central => if (focusedWindow(wm)) |w| windowOp(wm, w, .{ .maximize = .central }),
        .maximize_tiled => if (focusedWindow(wm)) |w| windowOp(wm, w, .{ .maximize = .tiled }),
        .shade_window => if (focusedWindow(wm)) |w| windowOp(wm, w, .shade),

        // ---- focus ------------------------------------------------------------
        .focus_left => focusColumn(wm, strip, types.prevCol),
        .focus_right => focusColumn(wm, strip, types.nextCol),
        .focus_first_column => if (strip.columns.first()) |c| setActiveColumn(wm, strip, c),
        .focus_last_column => if (strip.columns.last()) |c| setActiveColumn(wm, strip, c),

        // Floating windows: previous / next in the order they were opened (a
        // stable order: stepping through the z-order would only swap the top
        // two windows, because focusing one raises it).
        .focus_up => if (focusedWindow(wm)) |w| {
            if (w.mode == .floating) {
                focusFloatingStep(wm, w, false);
            } else if (types.prevWin(w)) |t| focusWindow(wm, t);
        },
        .focus_down => if (focusedWindow(wm)) |w| {
            if (w.mode == .floating) {
                focusFloatingStep(wm, w, true);
            } else if (types.nextWin(w)) |t| focusWindow(wm, t);
        },

        .focus_previous => if (wm.seats.first()) |s| {
            if (s.previous) |p| if (!p.closed and p.workspace != null) {
                switchToWindowWorkspace(wm, p);
                focusWindow(wm, p);
            };
        },

        // Jump between the tiled strip and the floating layer.
        .focus_toggle_floating => if (focusedWindow(wm)) |w| {
            if (w.mode == .floating) {
                if (strip.activeWindow()) |t| focusWindow(wm, t);
            } else if (ws.floating.last()) |t| focusWindow(wm, t);
        },

        // ---- moving columns / windows ----------------------------------------
        .move_column_left => if (workspace.moveColumn(strip, .left)) {
            wm.follow_request = true;
        },
        .move_column_right => if (workspace.moveColumn(strip, .right)) {
            wm.follow_request = true;
        },
        .move_column_first => if (workspace.moveColumn(strip, .first)) {
            wm.follow_request = true;
        },
        .move_column_last => if (workspace.moveColumn(strip, .last)) {
            wm.follow_request = true;
        },
        .move_window_up => if (strip.activeWindow()) |w| {
            _ = workspace.moveWindowVertical(w, .up);
        },
        .move_window_down => if (strip.activeWindow()) |w| {
            _ = workspace.moveWindowVertical(w, .down);
        },
        .consume_left => if (workspace.consumeLeft(wm, strip)) {
            wm.follow_request = true;
        },
        .expel_right => if (workspace.expelRight(wm, strip)) {
            wm.follow_request = true;
        },

        // ---- scrolling ---------------------------------------------------------
        .scroll_left => layout.scrollBy(strip, -@divTrunc(work.w, 3), work.w, cfg),
        .scroll_right => layout.scrollBy(strip, @divTrunc(work.w, 3), work.w, cfg),
        .center_column => if (strip.active) |c| layout.centerColumn(strip, c, work.w, cfg),

        // ---- column width ------------------------------------------------------
        .cycle_column_width => if (strip.active) |col| {
            col.unmaximized_width = 0;
            col.width = nextPreset(work.w, col.width, cfg);
            wm.follow_request = true;
        },
        .widen_column => resize(wm, strip, work.w, cfg.width_step, cfg),
        .narrow_column => resize(wm, strip, work.w, -cfg.width_step, cfg),

        // ---- floating geometry via keyboard ------------------------------------
        .float_move => |d| if (focusedWindow(wm)) |w| {
            if (w.mode == .floating) {
                w.float_rect.x += d.dx;
                w.float_rect.y += d.dy;
            }
        },
        .float_resize => |d| if (focusedWindow(wm)) |w| {
            if (w.mode == .floating) {
                const c = w.clampSize(w.float_rect.w + d.dw, w.float_rect.h + d.dh, cfg.min_window_size);
                w.float_rect.w = c.w;
                w.float_rect.h = c.h;
            }
        },

        // ---- workspaces --------------------------------------------------------
        .workspace => |i| {
            // A workspace that does not exist yet is created (modular workspaces).
            if (i >= out.workspace_count) _ = workspace.setWorkspaceCount(wm, out, i + 1);
            if (i == out.active and cfg.workspace_back_and_forth) {
                if (out.prev_active) |p| switchWorkspace(wm, out, p);
            } else switchWorkspace(wm, out, i);
        },
        .workspace_last => if (out.prev_active) |p| switchWorkspace(wm, out, p),
        .workspace_add => if (!workspace.addWorkspace(wm, out)) {
            log.warn("workspace_add: already {d} workspaces", .{out.workspace_count});
        },
        .workspace_remove_last => if (workspace.removeLastWorkspace(wm, out)) {
            wm.focus_request = workspace.defaultFocus(out.ws());
            wm.follow_request = true;
        },
        .move_to_workspace_next, .move_to_workspace_prev => {
            const fwd = cmd == .move_to_workspace_next;
            const target = stepWorkspace(cfg, out, fwd) orelse return;
            const w = focusedWindow(wm) orelse return;
            w.home = .{}; // moved on purpose: it no longer belongs to the monitor it was taken from
            workspace.moveToWorkspace(wm, w, &out.workspaces[target]) catch |err| {
                log.err("move window to workspace failed: {t}", .{err});
                return;
            };
            switchWorkspace(wm, out, target);
            workspace.activate(w);
            wm.focus_request = w;
        },
        .focus_window_or_workspace_up => if (focusedWindow(wm)) |w| {
            if (w.mode != .floating and types.prevWin(w) != null) {
                focusWindow(wm, types.prevWin(w).?);
            } else if (stepWorkspace(cfg, out, false)) |t| switchWorkspace(wm, out, t);
        },
        .focus_window_or_workspace_down => if (focusedWindow(wm)) |w| {
            if (w.mode != .floating and types.nextWin(w) != null) {
                focusWindow(wm, types.nextWin(w).?);
            } else if (stepWorkspace(cfg, out, true)) |t| switchWorkspace(wm, out, t);
        },
        .focus_column_or_output_left => if (strip.active != null and types.prevCol(strip.active.?) != null) {
            focusColumn(wm, strip, types.prevCol);
        } else focusOutput(wm, out, false),
        .focus_column_or_output_right => if (strip.active != null and types.nextCol(strip.active.?) != null) {
            focusColumn(wm, strip, types.nextCol);
        } else focusOutput(wm, out, true),
        .set_column_width => |f| if (strip.active) |col| {
            col.unmaximized_width = 0;
            col.width = layout.columnWidthFor(work.w, f, cfg);
            wm.follow_request = true;
        },
        .reload_config => wm.reload_pending = true,
        .menu_root => wm.menu_request = .root,
        .menu_windows => wm.menu_request = .windows,
        .blank_screen => wm.blank_request = true,
        .rdp_toggle => wm.rdp_request = true,
        // `workspace_wrap = false`: stop at the last / first workspace.
        .workspace_next => if (stepWorkspace(cfg, out, true)) |t| switchWorkspace(wm, out, t),
        .workspace_prev => if (stepWorkspace(cfg, out, false)) |t| switchWorkspace(wm, out, t),
        .move_to_workspace => |i| sendToWorkspace(wm, out, i),
    }
}

// ----------------------------------------------------------------------------
// Helpers
// ----------------------------------------------------------------------------

/// Work on the next/previous output. Focus goes to the window that was
/// active there, or nowhere if the output is empty: the point is that the
/// next workspace/spawn/move command then applies to THAT output.
fn focusOutput(wm: *WindowManager, from: *Output, forward: bool) void {
    const target = types.cycleOutput(wm, from, forward) orelse return;
    focusOutputTarget(wm, from, target);
}

fn focusOutputTarget(wm: *WindowManager, from: *Output, target: *Output) void {
    if (target == from) return;
    wm.active_output = target;
    wm.focus_request = workspace.defaultFocus(target.ws());
    wm.follow_request = true;
}

/// The monitor next to `from` in `dir`; nothing happens when there is none
/// (no wrap-around: "left" of the leftmost monitor is nowhere).
fn focusOutputToward(wm: *WindowManager, from: *Output, dir: monitors.Direction) void {
    const target = types.outputToward(wm, from, dir) orelse return;
    focusOutputTarget(wm, from, target);
}

/// Send the focused window to the next/previous output's current workspace
/// and follow it there.
fn moveToOutput(wm: *WindowManager, from: *Output, forward: bool) void {
    const target = types.cycleOutput(wm, from, forward) orelse return;
    moveToOutputTarget(wm, from, target);
}

fn moveToOutputToward(wm: *WindowManager, from: *Output, dir: monitors.Direction) void {
    const target = types.outputToward(wm, from, dir) orelse return;
    moveToOutputTarget(wm, from, target);
}

fn moveToOutputTarget(wm: *WindowManager, from: *Output, target: *Output) void {
    const w = focusedWindow(wm) orelse return;
    if (target == from) return;
    w.home = .{}; // moved on purpose: it no longer belongs to the monitor it was taken from
    workspace.moveToWorkspace(wm, w, target.ws()) catch |err| {
        log.warn("cannot move window to the other output: {t}", .{err});
        return;
    };
    wm.active_output = target;
    wm.focus_request = w;
    wm.follow_request = true;
}

const HideWhich = enum { same_app, other_apps };

/// Is `w` a window the user would call "an application window" -- not a
/// DockApp (they live in the Dock and have no title bar to restore from)?
fn hideable(w: *const Window) bool {
    if (w.closed or w.minimized or w.workspace == null) return false;
    return !(w.attrs.is("unfocusable") or w.attrs.is("skip_window_list"));
}

/// Window Maker's HIDE / HIDE_OTHERS. Applications are told apart by app_id;
/// a window without one counts as an application of its own.
fn hideMatching(wm: *WindowManager, keep: *Window, which: HideWhich) void {
    var it = wm.windows.first();
    while (it) |w| : (it = types.nextWindow(w, wm)) {
        if (!hideable(w)) continue;
        const same = w == keep or (w.app_id != null and keep.app_id != null and
            std.mem.eql(u8, w.app_id.?, keep.app_id.?));
        const hide = switch (which) {
            .same_app => same,
            .other_apps => !same,
        };
        if (hide) workspace.minimize(wm, w);
    }
}

/// Put a minimized window onto the workspace the user is on, and focus it.
pub fn restoreWindow(wm: *WindowManager, w: *Window, out: *Output) void {
    workspace.restore(wm, w, out.ws()) catch |err| {
        log.warn("cannot restore window: {t}", .{err});
        return;
    };
    wm.focus_request = w;
    wm.follow_request = true;
}

fn showAll(wm: *WindowManager, out: *Output) void {
    // Oldest first, so the one minimized last ends up focused.
    var n: usize = 0;
    var it = wm.windows.first();
    while (it) |w| : (it = types.nextWindow(w, wm)) {
        if (w.minimized and !w.closed) n += 1;
    }
    while (n > 0) : (n -= 1) {
        var oldest: ?*Window = null;
        var it2 = wm.windows.first();
        while (it2) |w| : (it2 = types.nextWindow(w, wm)) {
            if (!w.minimized or w.closed) continue;
            if (oldest == null or w.min_order < oldest.?.min_order) oldest = w;
        }
        const w = oldest orelse break;
        restoreWindow(wm, w, out);
    }
}

/// Toggle between tiled and floating. Fullscreen is left first, because a
/// fullscreen window has to be a normal window again before it can change
/// layer.
pub fn toggleFloating(wm: *WindowManager, w: *Window) void {
    // `window_layout = "classic"`: every window floats, there is nothing to toggle.
    if (wm.cfg.window_layout == .classic) return;
    workspace.leaveFullscreen(w);
    switch (w.mode) {
        .tiled => workspace.floatWindow(wm, w),
        .floating => workspace.tileWindow(wm, w),
        .fullscreen => unreachable, // leaveFullscreen() above
    }
    workspace.activate(w);
    wm.focus_request = w;
    wm.follow_request = true;
}

// ----------------------------------------------------------------------------
// What the window menu (and a few commands) do to one window
// ----------------------------------------------------------------------------

/// Something done to one given window, not to the focused one: the entries of
/// Window Maker's window menu.
pub const WindowOp = union(enum) {
    /// Window Maker's Maximize (`.full`) and "Other maximization".
    maximize: types.MaxKind,
    minimize,
    /// Window Maker's Hide: every window of the application.
    hide,
    shade,
    omnipresent,
    /// Window Maker's "Keep on top" / "Keep at bottom"; again: back to normal.
    keep_on_top,
    keep_at_bottom,
    move_to_workspace: u32,
};

/// Is `w` still a window of the manager (a menu may outlive its window)?
pub fn windowAlive(wm: *WindowManager, w: *const Window) bool {
    var it = wm.windows.first();
    while (it) |x| : (it = types.nextWindow(x, wm)) {
        if (x == w) return !x.closed;
    }
    return false;
}

/// Do `op` to `w` now. The caller asks for a manage pass.
pub fn windowOp(wm: *WindowManager, w: *Window, op: WindowOp) void {
    switch (op) {
        .maximize => |kind| maximizeWindow(wm, w, kind),
        .minimize => if (w.workspace != null) {
            workspace.minimize(wm, w);
            wm.follow_request = true;
        },
        .hide => {
            hideMatching(wm, w, .same_app);
            wm.follow_request = true;
        },
        .shade => toggleShade(wm, w),
        .omnipresent => if (w.mode == .floating) {
            w.sticky = !w.sticky;
        },
        .keep_on_top => toggleStacking(w, .top),
        .keep_at_bottom => toggleStacking(w, .bottom),
        .move_to_workspace => |i| sendWindowToWorkspace(wm, w, i),
    }
    backend.manageDirty(wm.obj);
}

/// Window Maker's wMaximizeWindow for a floating window; for a tiled one only
/// `.full` means something (its column fills the work area).
fn maximizeWindow(wm: *WindowManager, w: *Window, kind: types.MaxKind) void {
    switch (w.mode) {
        .fullscreen => return,
        .tiled => {
            if (kind != .full) return;
            const col = w.column orelse return;
            workspace.toggleMaximized(wm, col);
            wm.follow_request = true;
            return;
        },
        .floating => {},
    }
    const ws = w.workspace orelse return;
    const out = ws.output;
    const cfg = &wm.cfg;

    // The same half again: on to the monitor on that side, as its other half.
    if (cfg.move_half_maximized_between_screens and w.max_kind == kind) {
        const across: ?struct { dir: monitors.Direction, kind: types.MaxKind } = switch (kind) {
            .left_half => .{ .dir = .left, .kind = .right_half },
            .right_half => .{ .dir = .right, .kind = .left_half },
            .top_half => .{ .dir = .up, .kind = .bottom_half },
            .bottom_half => .{ .dir = .down, .kind = .top_half },
            else => null,
        };
        if (across) |x| if (types.outputToward(wm, out, x.dir)) |target| {
            w.home = .{};
            w.max_kind = x.kind; // moveToWorkspace fits it to the new monitor
            workspace.moveToWorkspace(wm, w, target.ws()) catch |err| {
                w.max_kind = kind;
                log.warn("cannot move window to the other output: {t}", .{err});
                return;
            };
            wm.active_output = target;
            wm.focus_request = w;
            wm.follow_request = true;
            return;
        };
    }

    const want = maxgeom.next(w.max_kind, kind, cfg.alternative_half_maximized) orelse {
        // Back to what it was.
        w.float_rect = w.max_restore;
        w.has_float_rect = true;
        w.max_kind = null;
        return;
    };
    if (w.max_kind == null) {
        w.max_restore = if (w.has_float_rect) w.float_rect else .{
            .x = w.target.x - out.rect.x,
            .y = w.target.y - out.rect.y,
            .w = w.target.w,
            .h = w.target.h,
        };
    }
    w.max_kind = want;
    w.shaded = false;
    fitMaximized(wm, w);
}

/// The frame around the client area `r` of `w` (title bar, border, resize bar).
fn frameAround(cfg: *const config.Config, w: *const Window, r: types.Rect) maxgeom.Box {
    const bw = w.borderWidth(cfg);
    const th = titlebar.top(cfg, w);
    return .{
        .x = r.x - bw,
        .y = r.y - th - bw,
        .w = r.w + 2 * bw,
        .h = r.h + th + titlebar.bottom(cfg, w) + 2 * bw,
    };
}

/// Give a maximized floating window the room its `max_kind` stands for, on the
/// output it is on now.
pub fn fitMaximized(wm: *WindowManager, w: *Window) void {
    const kind = w.max_kind orelse return;
    if (w.mode != .floating) return;
    const ws = w.workspace orelse return;
    const out = ws.output;
    const cfg = &wm.cfg;
    const work = out.workArea();
    const area: maxgeom.Box = .{ .x = work.x - out.rect.x, .y = work.y - out.rect.y, .w = work.w, .h = work.h };

    // "Central" and "Tiled" start from the size before; the others from now.
    const from_restore = kind == .central or kind == .tiled or !w.has_float_rect;
    const cur = frameAround(cfg, w, if (from_restore) w.max_restore else w.float_rect);

    var f = maxgeom.frame(kind, area, cur);
    if (kind == .tiled) {
        var buf: [64]maxgeom.Box = undefined;
        var n: usize = 0;
        var it = wm.windows.first();
        while (it) |o| : (it = types.nextWindow(o, wm)) {
            if (o == w or o.closed or o.mode != .floating or !o.has_float_rect or n >= buf.len) continue;
            const ows = o.workspace orelse continue;
            if (ows.output != out or (ows != ws and !o.isOmnipresent())) continue;
            buf[n] = frameAround(cfg, o, o.float_rect);
            if (o.shaded) buf[n].h = titlebar.top(cfg, o) + 2 * o.borderWidth(cfg);
            n += 1;
        }
        f = maxgeom.tiled(area, cur, buf[0..n]);
    }

    const bw = w.borderWidth(cfg);
    const th = titlebar.top(cfg, w);
    const rb = titlebar.bottom(cfg, w);
    w.float_rect = .{
        .x = f.x + bw,
        .y = f.y + bw + th,
        .w = @max(1, f.w - 2 * bw),
        .h = @max(1, f.h - 2 * bw - th - rb),
    };
    w.has_float_rect = true;
}

fn toggleStacking(w: *Window, level: types.Stacking) void {
    if (w.mode != .floating) return;
    w.stacking = if (w.stacking == level) .normal else level;
}

/// Window Maker's Shade: only a floating window that has a title bar to stay behind.
fn toggleShade(wm: *WindowManager, w: *Window) void {
    if (w.mode != .floating) return;
    if (!w.shaded and titlebar.top(&wm.cfg, w) <= 0) return;
    w.shaded = !w.shaded;
}

/// `sendToWorkspace` for a given window (the window menu's "Move To").
fn sendWindowToWorkspace(wm: *WindowManager, w: *Window, index: u32) void {
    const cur = w.workspace orelse return;
    const out = cur.output;
    if (index >= out.workspace_count) _ = workspace.setWorkspaceCount(wm, out, index + 1);
    if (index >= out.workspace_count) return;
    const dest = &out.workspaces[index];
    if (dest == cur) return;
    w.home = .{};
    const was_active = out.ws() == cur;
    workspace.moveToWorkspace(wm, w, dest) catch |err| {
        log.err("move to workspace failed: {t}", .{err});
        return;
    };
    if (was_active) {
        wm.focus_request = workspace.defaultFocus(out.ws());
        wm.follow_request = true;
    }
}

fn focusWindow(wm: *WindowManager, w: *Window) void {
    workspace.activate(w);
    wm.focus_request = w;
    wm.follow_request = true;
}

fn setActiveColumn(wm: *WindowManager, strip: *Strip, col: *types.Column) void {
    strip.active = col;
    if (col.active()) |w| {
        workspace.activate(w);
        wm.focus_request = w;
    }
    wm.follow_request = true;
}

fn focusColumn(wm: *WindowManager, strip: *Strip, step: *const fn (*types.Column) ?*types.Column) void {
    const cur = strip.active orelse return;
    const target = step(cur) orelse return;
    setActiveColumn(wm, strip, target);
}

/// The floating window after (`forward`) or before `w` among the floating
/// windows of its workspace, in the order they were opened, wrapping around.
fn focusFloatingStep(wm: *WindowManager, w: *Window, forward: bool) void {
    const ws = w.workspace orelse return;
    var first: ?*Window = null;
    var last: ?*Window = null;
    var before: ?*Window = null;
    var after: ?*Window = null;
    var seen = false;
    var it = wm.windows.first();
    while (it) |o| : (it = types.nextWindow(o, wm)) {
        if (o.workspace != ws or o.mode != .floating or o.closed or o.attrs.is("unfocusable")) {
            if (o != w) continue;
        }
        if (first == null) first = o;
        last = o;
        if (o == w) {
            seen = true;
        } else if (!seen) {
            before = o;
        } else if (after == null) {
            after = o;
        }
    }
    const t = (if (forward) after orelse first else before orelse last) orelse return;
    if (t == w) return;
    focusWindow(wm, t);
}

/// The workspace after / before the shown one (wrapping if `workspace_wrap`),
/// or null at the end when it does not wrap, or with only one workspace.
fn stepWorkspace(cfg: *const config.Config, out: *Output, forward: bool) ?u32 {
    return stepIndex(out.workspace_count, out.active, forward, cfg.workspace_wrap);
}

/// The arithmetic of `stepWorkspace` on plain numbers: `n` workspaces, `active`
/// shown.
fn stepIndex(n: u32, active: u32, forward: bool, wrap: bool) ?u32 {
    if (n < 2) return null;
    if (forward) {
        if (active + 1 < n) return active + 1;
        return if (wrap) 0 else null;
    }
    if (active > 0) return active - 1;
    return if (wrap) n - 1 else null;
}

fn nextPreset(work_w: i32, current: i32, cfg: *const config.Config) i32 {
    // First preset strictly wider than the current width, else wrap.
    for (cfg.width_presets) |f| {
        const w = layout.columnWidthFor(work_w, f, cfg);
        if (w > current + 2) return w;
    }
    return layout.columnWidthFor(work_w, cfg.width_presets[0], cfg);
}

fn resize(wm: *WindowManager, strip: *Strip, work_w: i32, step: f64, cfg: *const config.Config) void {
    const col = strip.active orelse return;
    col.unmaximized_width = 0;
    const full = layout.columnWidthFor(work_w, 1.0, cfg);
    const delta: i32 = @intFromFloat(@as(f64, @floatFromInt(full)) * step);
    col.width = std.math.clamp(col.width + delta, layout.minOuterWidth(cfg), full);
    wm.follow_request = true;
}

fn switchWorkspace(wm: *WindowManager, out: *Output, index: u32) void {
    if (index >= out.workspace_count or index == out.active) return;
    const from = out.ws();
    out.prev_active = out.active;
    out.active = index;
    carryOmnipresent(wm, from, out.ws());
    wm.focus_request = workspace.defaultFocus(out.ws());
    wm.follow_request = true;
}

/// Window Maker's Omnipresent windows follow the user: move them from the
/// workspace being left to the one being entered.
fn carryOmnipresent(wm: *WindowManager, from: *types.Workspace, to: *types.Workspace) void {
    var it = from.floating.first();
    while (it) |w| {
        const next = types.nextFloating(w); // read before the window moves
        if (w.isOmnipresent()) {
            w.home = .{}; // moved on purpose: it no longer belongs to the monitor it was taken from
            workspace.moveToWorkspace(wm, w, to) catch |err| {
                log.err("omnipresent window could not follow: {t}", .{err});
            };
        }
        it = next;
    }
}

/// Focusing a window on another workspace must show that workspace.
fn switchToWindowWorkspace(wm: *WindowManager, w: *Window) void {
    const ws = w.workspace orelse return;
    switchWorkspace(wm, ws.output, ws.index);
}

/// Show the workspace `ws` is on its output (from the root menu, a Dock tile):
/// the same switch as `workspace N`, so omnipresent windows come along.
pub fn showWorkspace(wm: *WindowManager, ws: *types.Workspace) void {
    switchWorkspace(wm, ws.output, ws.index);
}

fn sendToWorkspace(wm: *WindowManager, out: *Output, index: u32) void {
    if (index >= out.workspace_count) _ = workspace.setWorkspaceCount(wm, out, index + 1);
    if (index >= out.workspace_count or index == out.active) return;
    const w = focusedWindow(wm) orelse return;
    w.home = .{}; // moved on purpose: it no longer belongs to the monitor it was taken from
    workspace.moveToWorkspace(wm, w, &out.workspaces[index]) catch |err| {
        log.err("move_to_workspace failed: {t}", .{err});
        return;
    };
    // The window leaves the visible workspace; focus what remains here.
    wm.focus_request = workspace.defaultFocus(out.ws());
    wm.follow_request = true;
}

// ----------------------------------------------------------------------------
// Tests
// ----------------------------------------------------------------------------

test "workspaceArg: 1-based in the config, 0-based inside, 1..max_workspaces only" {
    var cfg: config.Config = .{ .arena = .init(std.testing.allocator) };
    defer cfg.deinit();
    try std.testing.expectEqual(@as(u32, 0), try workspaceArg("1", &cfg));
    try std.testing.expectEqual(@as(u32, 4), try workspaceArg("5", &cfg));
    try std.testing.expectEqual(@as(u32, config.max_workspaces - 1), try workspaceArg("16", &cfg));
    for ([_][]const u8{ "0", "17", "-1", "", "x", "1.5", "2 3" }) |bad| {
        try std.testing.expectError(error.BadArguments, workspaceArg(bad, &cfg));
    }
}

test "fractionArg: 0.5 and 50% are the same, more than 0 and at most 1" {
    try std.testing.expectApproxEqAbs(@as(f64, 0.5), try fractionArg("0.5"), 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 0.5), try fractionArg("50%"), 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 0.25), try fractionArg("  25 % "), 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 1.0), try fractionArg("1"), 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 1.0), try fractionArg("100%"), 1e-9);
    for ([_][]const u8{ "0", "0%", "-0.1", "1.5", "101%", "", "%", "abc", "nan", "inf" }) |bad| {
        try std.testing.expectError(error.BadArguments, fractionArg(bad));
    }
}

test "twoInts: two whole numbers, signs allowed, anything else is a bad argument" {
    const a = try twoInts("3 -4");
    try std.testing.expectEqual(@as(i32, 3), a[0]);
    try std.testing.expectEqual(@as(i32, -4), a[1]);
    const b = try twoInts("  \t10\t  20  ");
    try std.testing.expectEqual(@as(i32, 10), b[0]);
    try std.testing.expectEqual(@as(i32, 20), b[1]);
    for ([_][]const u8{ "", "7", "7 x", "x 7", "1.5 2", "99999999999 1" }) |bad| {
        try std.testing.expectError(error.BadArguments, twoInts(bad));
    }
}

test "parse: the numeric commands go through the same checks" {
    var cfg: config.Config = .{ .arena = .init(std.testing.allocator) };
    defer cfg.deinit();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const ws = try parse(a, &cfg, "workspace 3");
    try std.testing.expectEqual(@as(u32, 2), ws.workspace);
    const mv = try parse(a, &cfg, "move_to_workspace 1");
    try std.testing.expectEqual(@as(u32, 0), mv.move_to_workspace);
    try std.testing.expectApproxEqAbs(@as(f64, 0.5), (try parse(a, &cfg, "set_column_width 50%")).set_column_width, 1e-9);
    const fm = try parse(a, &cfg, "float_move 10 -20");
    try std.testing.expectEqual(@as(i32, 10), fm.float_move.dx);
    try std.testing.expectEqual(@as(i32, -20), fm.float_move.dy);
    const fr = try parse(a, &cfg, "float_resize -5 8");
    try std.testing.expectEqual(@as(i32, -5), fr.float_resize.dw);
    try std.testing.expectEqual(@as(i32, 8), fr.float_resize.dh);
    try std.testing.expectEqual(@as(i32, 7), (try parse(a, &cfg, "lua 7")).lua);

    try std.testing.expectError(error.BadArguments, parse(a, &cfg, "workspace 0"));
    try std.testing.expectError(error.BadArguments, parse(a, &cfg, "workspace"));
    try std.testing.expectError(error.BadArguments, parse(a, &cfg, "set_column_width 2"));
    try std.testing.expectError(error.BadArguments, parse(a, &cfg, "float_move 1"));
    try std.testing.expectError(error.BadArguments, parse(a, &cfg, "lua x"));
    try std.testing.expectError(error.UnknownCommand, parse(a, &cfg, "no_such_command"));
    try std.testing.expectError(error.UnknownCommand, parse(a, &cfg, ""));
    try std.testing.expectError(error.UnknownCommand, parse(a, &cfg, "   \t "));
}

test "stepIndex: next and previous workspace, with and without wrapping" {
    // One workspace (or none): nowhere to go.
    try std.testing.expectEqual(@as(?u32, null), stepIndex(0, 0, true, true));
    try std.testing.expectEqual(@as(?u32, null), stepIndex(1, 0, true, true));
    try std.testing.expectEqual(@as(?u32, null), stepIndex(1, 0, false, true));
    // In the middle.
    try std.testing.expectEqual(@as(?u32, 2), stepIndex(4, 1, true, false));
    try std.testing.expectEqual(@as(?u32, 0), stepIndex(4, 1, false, false));
    // At the ends: wrap around, or stop.
    try std.testing.expectEqual(@as(?u32, 0), stepIndex(4, 3, true, true));
    try std.testing.expectEqual(@as(?u32, null), stepIndex(4, 3, true, false));
    try std.testing.expectEqual(@as(?u32, 3), stepIndex(4, 0, false, true));
    try std.testing.expectEqual(@as(?u32, null), stepIndex(4, 0, false, false));
    // Two workspaces bounce between each other.
    try std.testing.expectEqual(@as(?u32, 1), stepIndex(2, 0, true, true));
    try std.testing.expectEqual(@as(?u32, 0), stepIndex(2, 1, true, true));
}

test "nextPreset: the next wider preset, wrapping to the first one" {
    var cfg: config.Config = .{ .arena = .init(std.testing.allocator) };
    defer cfg.deinit();
    const work_w: i32 = 1000;
    const presets = cfg.width_presets;
    try std.testing.expect(presets.len >= 2);

    // Walking up through the presets visits them in order ...
    var current: i32 = 0;
    for (presets) |f| {
        const want = layout.columnWidthFor(work_w, f, &cfg);
        const got = nextPreset(work_w, current, &cfg);
        try std.testing.expectEqual(want, got);
        current = got;
    }
    // ... and after the widest one it starts over.
    try std.testing.expectEqual(
        layout.columnWidthFor(work_w, presets[0], &cfg),
        nextPreset(work_w, current + 1000, &cfg),
    );
}
