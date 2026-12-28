// SPDX-License-Identifier: GPL-3.0
//
// The compositor: owns the wlroots objects, the protocol globals and the
// event loop, and is the `Sink` the manage pass (manage.zig) talks to.
//
// Everything that happens is one of two things: an event handler edits the
// model and calls `backend.manageDirty`, or the manage pass runs (once per
// turn of the loop, from an idle callback) and tells this file what to do.

const std = @import("std");
const posix = std.posix;
const log = std.log.scoped(.server);

const wayland = @import("wayland");
const wl = wayland.server.wl;
const wlr = @import("wlroots");

const model = @import("model.zig");
const dockhost = @import("dockhost.zig");
const types = model.types;
const backend = @import("backend.zig");
const manage = @import("manage.zig");
const boot = @import("boot.zig");
const diag = @import("diag.zig");
const perf = @import("perf.zig");

const Monitor = @import("output.zig").Monitor;
const View = @import("view.zig").View;
const Popup = @import("view.zig").Popup;
const Decoration = @import("view.zig").Decoration;
const Keyboard = @import("keyboard.zig").Keyboard;
const Cursor = @import("cursor.zig").Cursor;
const Dnd = @import("dnd.zig").Dnd;
const DockUi = @import("dock_scene.zig").DockUi;
const layer = @import("layer.zig");
const LayerSurface = layer.LayerSurface;
const libinput = @import("libinput.zig");
const Protocols = @import("protocols.zig").Protocols;
const Power = @import("power.zig").Power;
const Lock = @import("lock.zig").Lock;
const MenuUi = @import("menu_scene.zig").MenuUi;
const MiniUi = @import("mini_scene.zig").MiniUi;
const build_options = @import("build_options");
/// `zig build -Drdp=true` builds the RDP supervisor in; without it a stub with
/// the same interface stands in (rdp_off.zig).
const Rdp = if (build_options.rdp) @import("rdp.zig").Rdp else @import("rdp_off.zig").Rdp;

pub const Server = struct {
    gpa: std.mem.Allocator,
    wm: *types.WindowManager,

    wl_server: *wl.Server,
    loop: *wl.EventLoop,
    backend: *wlr.Backend,
    /// Null on the nested (wayland/x11) and headless backends.
    session: ?*wlr.Session = null,
    renderer: *wlr.Renderer,
    allocator: *wlr.Allocator,

    scene: *wlr.Scene,
    output_layout: *wlr.OutputLayout,
    scene_output_layout: *wlr.SceneOutputLayout,
    /// Bottom to top: tiled windows, floating windows, fullscreen windows.
    layers: [3]*wlr.SceneTree,
    /// Floating windows kept at the bottom / on top: directly under and over
    /// `layers[1]`, both under the raised Dock.
    floating_bottom: *wlr.SceneTree,
    floating_top: *wlr.SceneTree,
    /// Where the Dock, the Clip and the Drawers are, by their level: `below`
    /// under every window, `above` over the tiled and floating ones but
    /// under a fullscreen window (dock_scene.zig).
    dock_below: *wlr.SceneTree,
    dock_above: *wlr.SceneTree,
    /// Where the DockApp windows are: directly over the Dock tiles of the
    /// same level, so a DockApp is never hidden by the tile it sits in.
    /// `dockapp_below` is over `dock_below` and under every window,
    /// `dockapp_above` over `dock_above` and under a fullscreen window.
    dockapp_below: *wlr.SceneTree,
    dockapp_above: *wlr.SceneTree,
    dock_ui: *DockUi = undefined,
    /// Fractional scale, idle, activation, capture ... (protocols.zig).
    protocols: *Protocols = undefined,
    /// Screens off after `blank_after` seconds without input (power.zig).
    power: *Power = undefined,
    /// The screen locker (ext-session-lock).
    lock: *Lock = undefined,
    /// The root menu and the window list (menu_scene.zig).
    menu_ui: *MenuUi = undefined,
    mini_ui: *MiniUi = undefined,
    /// The RDP service (wmaker-rdp) and the virtual devices it types and
    /// points with (rdp.zig).
    rdp: *Rdp = undefined,
    vkbd_mgr: *wlr.VirtualKeyboardManagerV1 = undefined,
    vptr_mgr: *wlr.VirtualPointerManagerV1 = undefined,

    /// wlr-layer-shell: one scene tree per layer (background, bottom, top,
    /// overlay). Background and bottom lie under the windows, top over the
    /// windows but under a fullscreen one, overlay over everything.
    layer_trees: [layer.layer_count]*wlr.SceneTree,
    /// Popups of layer surfaces, above all of it.
    layer_popups: *wlr.SceneTree,
    layer_shell: *wlr.LayerShellV1,
    layer_surfaces: wl.list.Head(LayerSurface, .link) = undefined,
    /// The layer surface that holds the keyboard (a launcher), if any. While
    /// it does, the model's focused window stays `focused` but is not given
    /// the keyboard.
    layer_focus: ?*LayerSurface = null,

    xdg_shell: *wlr.XdgShell,
    seat: *wlr.Seat,
    cursor: Cursor = undefined,
    /// Drag and drop between clients (dnd.zig).
    dnd: Dnd = undefined,
    keyboards: wl.list.Head(Keyboard, .link) = undefined,
    pointers: libinput.Pointer.List = undefined,
    monitors: wl.list.Head(Monitor, .link) = undefined,

    /// The view that has the keyboard focus (the model's `seat.focused`, as
    /// the compositor last set it).
    focused: ?*View = null,
    manage_idle: ?*wl.EventSource = null,
    /// A pass the pointer wants during a move/resize: it runs at the next
    /// frame, once for all the motion events since the last one.
    manage_on_frame: bool = false,
    /// `wm.config_gen` as last applied to the devices (see `applyConfig`).
    applied_config_gen: u32 = 0,
    /// Wakes the loop when monitor changes have been quiet long enough to
    /// apply the rules (`outputs.settle`); armed only while one is pending.
    settle_timer: ?*wl.EventSource = null,
    /// Safety net of the start-up (`beginStartup`): if the environment import
    /// never reports back, the session starts anyway.
    startup_timer: ?*wl.EventSource = null,
    /// Wakes the loop when a DockApp's wait for its tile size runs out.
    dock_hold_timer: ?*wl.EventSource = null,
    startup_done: bool = false,
    quitting: bool = false,

    new_output: wl.Listener(*wlr.Output) = .init(onNewOutput),
    new_input: wl.Listener(*wlr.InputDevice) = .init(onNewInput),
    new_toplevel: wl.Listener(*wlr.XdgToplevel) = .init(onNewToplevel),
    new_popup: wl.Listener(*wlr.XdgPopup) = .init(onNewPopup),
    new_decoration: wl.Listener(*wlr.XdgToplevelDecorationV1) = .init(onNewDecoration),
    new_virtual_keyboard: wl.Listener(*wlr.VirtualKeyboardV1) = .init(onNewVirtualKeyboard),
    new_virtual_pointer: wl.Listener(*wlr.VirtualPointerManagerV1.event.NewPointer) = .init(onNewVirtualPointer),
    new_layer_surface: wl.Listener(*wlr.LayerSurfaceV1) = .init(onNewLayerSurface),
    layout_change: wl.Listener(*wlr.OutputLayout) = .init(onLayoutChange),
    /// The session became active or inactive (VT switch, suspend).
    session_active: wl.Listener(void) = .init(onSessionActive),
    request_set_cursor: wl.Listener(*wlr.Seat.event.RequestSetCursor) = .init(onRequestSetCursor),
    request_set_selection: wl.Listener(*wlr.Seat.event.RequestSetSelection) = .init(onRequestSetSelection),
    request_set_primary: wl.Listener(*wlr.Seat.event.RequestSetPrimarySelection) = .init(onRequestSetPrimary),

    // ---- life cycle ------------------------------------------------------------

    pub fn create(gpa: std.mem.Allocator, wm: *types.WindowManager) !*Server {
        const server = try gpa.create(Server);
        errdefer gpa.destroy(server);

        const wl_server = try wl.Server.create();
        errdefer wl_server.destroy();
        const loop = wl_server.getEventLoop();

        var session: ?*wlr.Session = null;
        const wlr_backend = try wlr.Backend.autocreate(loop, &session);
        errdefer wlr_backend.destroy();
        const renderer = try wlr.Renderer.autocreate(wlr_backend);
        const output_layout = try wlr.OutputLayout.create(wl_server);
        const scene = try wlr.Scene.create();
        // Created first, so they lie under everything else.
        const layer_background = try scene.tree.createSceneTree();
        const layer_bottom = try scene.tree.createSceneTree();

        server.* = .{
            .gpa = gpa,
            .wm = wm,
            .wl_server = wl_server,
            .loop = loop,
            .backend = wlr_backend,
            .session = session,
            .renderer = renderer,
            .allocator = try wlr.Allocator.autocreate(wlr_backend, renderer),
            .scene = scene,
            .output_layout = output_layout,
            .scene_output_layout = try scene.attachOutputLayout(output_layout),
            .dock_below = try scene.tree.createSceneTree(),
            .dockapp_below = try scene.tree.createSceneTree(),
            .layers = .{
                try scene.tree.createSceneTree(),
                try scene.tree.createSceneTree(),
                try scene.tree.createSceneTree(),
            },
            .floating_bottom = try scene.tree.createSceneTree(),
            .floating_top = try scene.tree.createSceneTree(),
            .dock_above = try scene.tree.createSceneTree(),
            .dockapp_above = try scene.tree.createSceneTree(),
            .layer_trees = .{
                layer_background,
                layer_bottom,
                try scene.tree.createSceneTree(),
                try scene.tree.createSceneTree(),
            },
            .layer_popups = try scene.tree.createSceneTree(),
            .layer_shell = try wlr.LayerShellV1.create(wl_server, 4),
            .xdg_shell = try wlr.XdgShell.create(wl_server, 6),
            .seat = try wlr.Seat.create(wl_server, "seat0"),
        };
        server.keyboards.init();
        server.pointers.init();
        server.monitors.init();
        server.layer_surfaces.init();

        try renderer.initServer(wl_server);
        _ = try wlr.Compositor.create(wl_server, 6, renderer);
        _ = try wlr.Subcompositor.create(wl_server);
        _ = try wlr.DataDeviceManager.create(wl_server);
        _ = try wlr.PrimarySelectionDeviceManagerV1.create(wl_server);
        const decoration = try wlr.XdgDecorationManagerV1.create(wl_server);

        // GPU clients hand over dmabufs; with this the scene can also show a
        // fullscreen client's buffer on the display plane directly (direct
        // scanout: no copy, no compositing, the biggest win for games and video).
        // A renderer without a DRM device (pixman, a VM without a GPU) cannot
        // offer it: that is not a reason to refuse to start, clients then
        // share memory (wl_shm) only.
        if (wlr.LinuxDmabufV1.createWithRenderer(wl_server, 4, renderer)) |dmabuf| {
            scene.setLinuxDmabufV1(dmabuf);
        } else |err| {
            log.warn("no linux-dmabuf ({t}): clients can only share memory", .{err});
        }
        _ = try wlr.Viewporter.create(wl_server);
        _ = try wlr.SinglePixelBufferManagerV1.create(wl_server);
        _ = try wlr.XdgOutputManagerV1.create(wl_server, output_layout);

        // Input from a remote session (wmaker-rdp). Both are privileged
        // globals: sandboxed clients never see them (protocols.zig).
        server.vkbd_mgr = try wlr.VirtualKeyboardManagerV1.create(wl_server);
        server.vptr_mgr = try wlr.VirtualPointerManagerV1.create(wl_server);
        server.rdp = try Rdp.create(server);
        errdefer server.rdp.destroy();

        server.protocols = try Protocols.create(server);
        errdefer server.protocols.destroy();
        server.power = try Power.create(server);
        errdefer server.power.destroy();
        server.lock = try Lock.create(server);
        errdefer server.lock.destroy();
        try server.cursor.init(server);
        server.dnd.init(server);
        // Created last in the scene, so raised into its place: above the
        // floating windows, below the fullscreen ones.
        server.floating_bottom.node.placeBelow(&server.layers[1].node);
        server.floating_top.node.placeAbove(&server.layers[1].node);
        server.dock_above.node.placeAbove(&server.floating_top.node);
        server.dockapp_above.node.placeAbove(&server.dock_above.node);
        // The top layer (panels) is over the windows and the Dock but under
        // a fullscreen window; the overlay layer and the popups stay on top.
        server.layer_trees[2].node.placeAbove(&server.dockapp_above.node);
        server.dock_ui = try DockUi.create(server);
        errdefer server.dock_ui.destroy();
        // The miniaturize outline flies over the windows and the Dock; the
        // menus are created after it and stay above.
        server.mini_ui = try MiniUi.create(server);
        errdefer server.mini_ui.destroy();
        // Created last in the scene: above everything except a screen lock.
        server.menu_ui = try MenuUi.create(server);
        errdefer server.menu_ui.destroy();

        wlr_backend.events.new_output.add(&server.new_output);
        wlr_backend.events.new_input.add(&server.new_input);
        output_layout.events.change.add(&server.layout_change);
        if (session) |s| s.events.active.add(&server.session_active);
        server.layer_shell.events.new_surface.add(&server.new_layer_surface);
        server.xdg_shell.events.new_toplevel.add(&server.new_toplevel);
        server.xdg_shell.events.new_popup.add(&server.new_popup);
        decoration.events.new_toplevel_decoration.add(&server.new_decoration);
        server.vkbd_mgr.events.new_virtual_keyboard.add(&server.new_virtual_keyboard);
        server.vptr_mgr.events.new_virtual_pointer.add(&server.new_virtual_pointer);
        server.seat.events.request_set_cursor.add(&server.request_set_cursor);
        server.seat.events.request_set_selection.add(&server.request_set_selection);
        server.seat.events.request_set_primary_selection.add(&server.request_set_primary);

        // The model's view of the compositor.
        wm.obj = backend.handle(backend.WindowManager, server);
        backend.hooks = .{ .manage_dirty = hookManageDirty, .close_window = hookCloseWindow, .kill_window = hookKillWindow };
        _ = try manage.createSeat(wm, backend.handle(backend.Seat, server));

        try server.addSignals();
        return server;
    }

    /// Order matters: clients first (their windows close in the model), then the
    /// devices and outputs while the model still exists (their destroy handlers
    /// edit it), and only then the model's objects.
    pub fn destroy(server: *Server) void {
        if (server.manage_idle) |s| s.remove();
        server.manage_idle = null;
        if (server.settle_timer) |t| t.remove();
        server.settle_timer = null;
        if (server.dock_hold_timer) |t| t.remove();
        server.dock_hold_timer = null;
        if (server.startup_timer) |t| t.remove();
        server.startup_timer = null;
        // The RDP helper is a client: it goes before the others.
        server.rdp.destroy();
        server.wl_server.destroyClients();

        server.new_output.link.remove();
        server.new_input.link.remove();
        server.layout_change.link.remove();
        if (server.session != null) server.session_active.link.remove();
        server.new_toplevel.link.remove();
        server.new_popup.link.remove();
        server.new_decoration.link.remove();
        server.new_virtual_keyboard.link.remove();
        server.new_virtual_pointer.link.remove();
        server.new_layer_surface.link.remove();
        server.request_set_cursor.link.remove();
        server.request_set_selection.link.remove();
        server.request_set_primary.link.remove();
        server.dnd.deinit();
        server.cursor.deinit();

        server.dock_ui.destroy();
        server.mini_ui.destroy();
        server.menu_ui.destroy();
        server.lock.destroy();
        server.power.destroy();
        server.protocols.destroy();
        server.scene.tree.node.destroy();
        server.backend.destroy();

        manage.shutdown(server.wm, server.sink());
        server.wl_server.destroy();
        const gpa = server.gpa;
        gpa.destroy(server);
    }

    /// Open the socket clients connect to and export what they (and the
    /// programs we start) need to find it.
    pub fn listen(server: *Server) ![:0]const u8 {
        var buf: [11]u8 = undefined;
        const name = try server.wl_server.addSocketAuto(&buf);
        const stored = try server.gpa.dupeZ(u8, name);
        boot.exportVar("WAYLAND_DISPLAY", stored);
        boot.exportVar("XDG_SESSION_TYPE", "wayland");
        boot.exportVar("XDG_CURRENT_DESKTOP", "wmaker-wl");
        return stored;
    }

    pub fn run(server: *Server) !void {
        try server.backend.start();
        server.scheduleManage();
        server.beginStartup();
        server.wl_server.run();
    }

    // ---- start-up ----------------------------------------------------------------

    /// How long the session waits for the environment import before it starts
    /// without it (the shell has its own `timeout 5`).
    const startup_timeout_ms: i32 = 6000;

    /// The backend is running: the outputs are coming up and the first frame
    /// is on its way. Only now does the D-Bus / systemd environment import
    /// start, in a shell of its own; this process goes on to the event loop
    /// instead of waiting for it. `spawn_at_startup` and READY=1 follow when
    /// it reports back (SIGUSR2, `onStartupDone`), or when
    /// `startup_timeout_ms` has passed.
    fn beginStartup(server: *Server) void {
        if (server.wm.cfg.import_environment and boot.beginEnvironmentImport(server.wm)) {
            const timer = server.loop.addTimer(*Server, onStartupTimer, server) catch {
                // No safety net: the signal is all there is.
                return;
            };
            server.startup_timer = timer;
            timer.timerUpdate(startup_timeout_ms) catch |err| log.warn("start-up timer: {t}", .{err});
            return;
        }
        server.finishStartup();
    }

    /// Once: the programs of `spawn_at_startup`, then READY=1.
    fn finishStartup(server: *Server) void {
        if (server.startup_done) return;
        server.startup_done = true;
        if (server.startup_timer) |t| t.remove();
        server.startup_timer = null;
        boot.finishStartup(server.wm);
    }

    fn onStartupDone(_: c_int, server: *Server) c_int {
        server.finishStartup();
        return 0;
    }

    fn onStartupTimer(server: *Server) c_int {
        if (!server.startup_done) log.warn("the environment import did not report back in {d} ms, starting anyway", .{startup_timeout_ms});
        server.finishStartup();
        return 0;
    }

    // ---- signals -----------------------------------------------------------------

    fn addSignals(server: *Server) !void {
        _ = try server.loop.addSignal(*Server, @intFromEnum(posix.SIG.INT), onTerminate, server);
        _ = try server.loop.addSignal(*Server, @intFromEnum(posix.SIG.TERM), onTerminate, server);
        _ = try server.loop.addSignal(*Server, @intFromEnum(posix.SIG.HUP), onHangup, server);
        _ = try server.loop.addSignal(*Server, @intFromEnum(posix.SIG.USR1), onDump, server);
        // The environment import (boot.beginEnvironmentImport) is done.
        _ = try server.loop.addSignal(*Server, @intFromEnum(posix.SIG.USR2), onStartupDone, server);
    }

    fn onTerminate(_: c_int, server: *Server) c_int {
        log.info("terminating", .{});
        server.wl_server.terminate();
        return 0;
    }

    /// `pkill -HUP wmaker-wl`: reload config.lua in the next manage pass.
    fn onHangup(_: c_int, server: *Server) c_int {
        server.wm.reload_pending = true;
        server.scheduleManage();
        return 0;
    }

    /// `pkill -USR1 wmaker-wl`: write a state dump in the next manage pass.
    fn onDump(_: c_int, server: *Server) c_int {
        diag.requestDump();
        server.scheduleManage();
        return 0;
    }

    // ---- the manage pass ---------------------------------------------------------

    /// At most one pass per turn of the event loop, after the events of that
    /// turn have all been seen.
    pub fn scheduleManage(server: *Server) void {
        if (server.manage_idle != null) return;
        server.manage_idle = server.loop.addIdle(*Server, runManage, server) catch {
            log.err("out of memory: cannot schedule a manage pass", .{});
            return;
        };
    }

    /// A move or resize follows the pointer, which reports up to 1000 times a
    /// second while the screen shows 60 to 240 pictures: the pass (layout of
    /// every output, the Dock) runs once per frame instead of once per event.
    pub fn manageOnFrame(server: *Server) void {
        server.manage_on_frame = true;
        // Also when the flag is up already: a frame asked for earlier may
        // never come (its monitor went dark). wlroots merges the requests.
        server.requestFrames();
    }

    /// First thing in `Monitor.onFrame`: the pass the pointer asked for runs
    /// now, so that this frame already shows it. One monitor does it; the
    /// others see the flag down.
    pub fn runPendingManage(server: *Server) void {
        if (!server.manage_on_frame) return;
        server.manage_on_frame = false;
        if (server.manage_idle) |idle| {
            idle.remove();
            server.manage_idle = null;
        }
        server.runManage();
    }

    fn runManage(server: *Server) void {
        server.manage_idle = null;
        // The whole pass, what the user waits for: the model (layout and
        // all), the config, the Dock. Feeds `perf` (SIGUSR1 dump) and the
        // slow-pass warning, which had no caller until now.
        const span = perf.start(server.wm.io, .manage);
        defer _ = perf.stop(server.wm.io, span);
        manage.run(server.wm, server.sink(), server.nowMs());
        server.applyConfig();
        // A bind asked for a menu (`menu_root`, `menu_windows`).
        if (server.wm.menu_request) |req| {
            server.wm.menu_request = null;
            server.menu_ui.openAtPointer(req);
        }
        // The `rdp_toggle` command.
        if (server.wm.rdp_request) {
            server.wm.rdp_request = false;
            server.rdp.toggle();
        }
        // The `blank_screen` command.
        if (server.wm.blank_request) {
            server.wm.blank_request = false;
            server.power.blankNow();
        }
        // The `monitor()` rules on the real outputs (mode, scale, place, on/off).
        var mit = server.monitors.iterator(.forward);
        while (mit.next()) |m| m.applyRule();
        // The Dock shows what the pass decided (tiles, workspace, config).
        const dock_span = perf.start(server.wm.io, .dock_ui);
        server.dock_ui.update();
        _ = perf.stop(server.wm.io, dock_span);
        // The miniaturize outline, as far as the clock has got.
        const mini_span = perf.start(server.wm.io, .mini_ui);
        server.mini_ui.update();
        _ = perf.stop(server.wm.io, mini_span);
        // Something still moves: the next pass runs at the start of the next
        // frame (Monitor.onFrame), so what is shown is computed for that
        // frame and not one frame old. Nothing runs once it ends.
        if (server.wm.anim_active) server.manageOnFrame();
        server.armSettleTimer();
        server.armDockHoldTimer();
    }

    /// What of config.lua lives in the devices and not in the model: the keymap,
    /// the key repeat the clients are told about and the libinput settings. Runs after every pass, but does
    /// something only when a (re)load happened since the last time.
    fn applyConfig(server: *Server) void {
        if (server.applied_config_gen == server.wm.config_gen) return;
        server.applied_config_gen = server.wm.config_gen;
        var it = server.keyboards.iterator(.forward);
        while (it.next()) |kb| {
            kb.applyKeymap();
            kb.applyRepeatInfo();
        }
        libinput.reconfigure(&server.pointers, &server.wm.cfg);
        server.power.configChanged();
        server.rdp.configChanged();
    }

    /// Monitor changes wait for a quiet time before the rules apply: sleep
    /// until then, and nothing at all when no change is pending.
    fn armSettleTimer(server: *Server) void {
        const ms = model.outputs.settleWaitMs(server.wm, server.nowMs()) orelse {
            // Nothing pending (any more): an armed timer would wake the loop for nothing.
            if (server.settle_timer) |t| t.timerUpdate(0) catch {};
            return;
        };
        const timer = server.settle_timer orelse blk: {
            const t = server.loop.addTimer(*Server, onSettleTimer, server) catch {
                log.err("out of memory: cannot arm the monitor timer", .{});
                return;
            };
            server.settle_timer = t;
            break :blk t;
        };
        // A delay of 0 would disarm the timer.
        timer.timerUpdate(@max(ms, 1)) catch |err| log.warn("monitor timer: {t}", .{err});
    }

    /// A DockApp that has not drawn at its tile size yet is invisible for a
    /// short time at most: a pass must run when that time is up.
    fn armDockHoldTimer(server: *Server) void {
        const ms = dockhost.holdWaitMs(server.wm, server.nowMs()) orelse {
            if (server.dock_hold_timer) |t| t.timerUpdate(0) catch {};
            return;
        };
        const timer = server.dock_hold_timer orelse blk: {
            const t = server.loop.addTimer(*Server, onDockHoldTimer, server) catch {
                log.err("out of memory: cannot arm the DockApp timer", .{});
                return;
            };
            server.dock_hold_timer = t;
            break :blk t;
        };
        timer.timerUpdate(@max(@as(i32, @intCast(ms)), 1)) catch |err| log.warn("DockApp timer: {t}", .{err});
    }

    fn onDockHoldTimer(server: *Server) c_int {
        server.scheduleManage();
        return 0;
    }

    fn onSettleTimer(server: *Server) c_int {
        server.scheduleManage();
        return 0;
    }

    pub fn requestFrames(server: *Server) void {
        var it = server.monitors.iterator(.forward);
        while (it.next()) |m| m.wlr_output.scheduleFrame();
    }

    fn hookManageDirty(wm_handle: *backend.WindowManager) void {
        backend.from(Server, wm_handle).scheduleManage();
    }

    fn hookCloseWindow(w: *backend.Window) void {
        const view = backend.from(View, w);
        if (view.toplevel) |t| t.sendClose();
    }

    fn hookKillWindow(w: *backend.Window) void {
        const view = backend.from(View, w);
        // Like XKillClient: the connection is closed, the process is not signalled.
        if (view.toplevel) |t| t.resource.getClient().destroy();
    }

    pub fn nowMs(server: *const Server) u64 {
        _ = server;
        var ts: posix.timespec = undefined;
        _ = posix.system.clock_gettime(posix.CLOCK.MONOTONIC, &ts);
        return @as(u64, @intCast(ts.sec)) * 1000 + @as(u64, @intCast(ts.nsec)) / 1_000_000;
    }

    // ---- Sink ----------------------------------------------------------------------

    pub fn sink(server: *Server) manage.Sink {
        return .{ .ctx = server, .vtable = &sink_vtable };
    }

    const sink_vtable: manage.Sink.VTable = .{
        .configure = sinkConfigure,
        .place = sinkPlace,
        .focus = sinkFocus,
        .release = sinkRelease,
        .quit = sinkQuit,
        .warp = sinkWarp,
    };

    fn sinkConfigure(_: *anyopaque, win: *types.Window, c: manage.Configure) void {
        backend.from(View, win.obj).configure(c);
    }

    fn sinkPlace(ctx: *anyopaque, win: *types.Window, p: manage.Placement) void {
        const server: *Server = @ptrCast(@alignCast(ctx));
        backend.from(View, win.obj).place(&server.wm.cfg, p);
    }

    fn sinkFocus(ctx: *anyopaque, win: ?*types.Window) void {
        const server: *Server = @ptrCast(@alignCast(ctx));
        server.focusView(if (win) |w| backend.from(View, w.obj) else null);
    }

    /// The model let go of the window. The view stays: it belongs to the
    /// client's toplevel, which may map again.
    fn sinkRelease(_: *anyopaque, _: *types.Window) void {}

    fn sinkWarp(ctx: *anyopaque, x: i32, y: i32) void {
        const server: *Server = @ptrCast(@alignCast(ctx));
        server.cursor.warpTo(@floatFromInt(x), @floatFromInt(y));
    }

    fn sinkQuit(ctx: *anyopaque) void {
        const server: *Server = @ptrCast(@alignCast(ctx));
        if (server.quitting) return;
        server.quitting = true;
        server.wl_server.terminate();
    }

    /// Keyboard focus to `view` (or nobody), and the activated state of the
    /// toplevels that goes with it.
    pub fn focusView(server: *Server, view: ?*View) void {
        if (server.focused == view) return;
        if (server.focused) |old| {
            if (old.toplevel) |t| _ = t.setActivated(false);
        }
        server.focused = view;

        // A launcher holding the keyboard keeps it; the window is only
        // remembered (and given the keyboard when the launcher goes).
        if (server.layer_focus != null) return;

        const v = view orelse {
            server.clearKeyboardFocus();
            return;
        };
        const toplevel = v.toplevel orelse return;
        _ = toplevel.setActivated(true);
        server.enterKeyboard(toplevel.base.surface);
    }

    /// A layer surface takes the keyboard (null: it lets go and the focused
    /// window gets it back).
    pub fn setLayerFocus(server: *Server, ls: ?*LayerSurface) void {
        if (server.layer_focus == ls) return;
        server.layer_focus = ls;
        if (ls) |l| {
            if (server.focused) |v| if (v.toplevel) |t| {
                _ = t.setActivated(false);
            };
            server.enterKeyboard(l.surface.surface);
            return;
        }
        const v = server.focused orelse {
            server.clearKeyboardFocus();
            return;
        };
        const toplevel = v.toplevel orelse {
            server.clearKeyboardFocus();
            return;
        };
        _ = toplevel.setActivated(true);
        server.enterKeyboard(toplevel.base.surface);
    }

    /// Nobody has the keyboard (not while locked: the locker keeps it).
    fn clearKeyboardFocus(server: *Server) void {
        if (server.lock.locked) return;
        server.seat.keyboardNotifyClearFocus();
    }

    /// After an unlock: the keyboard goes back to a layer surface that held
    /// it, else to the focused window.
    pub fn restoreKeyboardFocus(server: *Server) void {
        if (server.layer_focus) |l| {
            server.enterKeyboard(l.surface.surface);
            return;
        }
        const v = server.focused orelse return server.clearKeyboardFocus();
        const toplevel = v.toplevel orelse return server.clearKeyboardFocus();
        _ = toplevel.setActivated(true);
        server.enterKeyboard(toplevel.base.surface);
    }

    /// Clicking a window ends a keyboard focus a layer surface was given by a
    /// click; an exclusive grab (launcher, lock) stays.
    pub fn releaseOnDemandFocus(server: *Server) void {
        const ls = server.layer_focus orelse return;
        if (ls.surface.current.keyboard_interactive == .exclusive) return;
        server.setLayerFocus(null);
    }

    /// Hand the keyboard to `surface` (also when a keyboard appears after the
    /// focus was decided).
    pub fn enterKeyboard(server: *Server, surface: *wlr.Surface) void {
        // Locked: the locker has the keyboard, whoever asks.
        if (server.lock.locked) {
            server.lock.focus();
            return;
        }
        const kb = server.seat.getKeyboard() orelse return;
        server.seat.keyboardNotifyEnter(surface, kb.keycodes[0..kb.num_keycodes], &kb.modifiers);
    }

    // ---- outputs, input, shell -------------------------------------------------------

    fn onNewOutput(listener: *wl.Listener(*wlr.Output), wlr_output: *wlr.Output) void {
        const server: *Server = @fieldParentPtr("new_output", listener);
        Monitor.create(server, wlr_output) catch |err| {
            log.err("cannot use output {s}: {t}", .{ wlr_output.name, err });
        };
    }

    /// The desk changed (output added, removed, moved): tell the model.
    fn onLayoutChange(listener: *wl.Listener(*wlr.OutputLayout), _: *wlr.OutputLayout) void {
        const server: *Server = @fieldParentPtr("layout_change", listener);
        server.syncOutputRects();
        server.lock.layoutChanged();
    }

    /// After Ctrl+Alt+F<N> and back, or a resume from sleep: wlroots brings
    /// the outputs and input devices back by itself; what is left is to draw
    /// again and to run a pass, so nothing stale is on the screen.
    fn onSessionActive(listener: *wl.Listener(void)) void {
        const server: *Server = @fieldParentPtr("session_active", listener);
        const active = if (server.session) |s| s.active else true;
        log.info("session {s}", .{if (active) "active" else "inactive"});
        if (!active) return;
        server.requestFrames();
        server.cursor.refresh();
        server.protocols.notifyActivity();
        server.scheduleManage();
    }

    pub fn syncOutputRects(server: *Server) void {
        var it = server.monitors.iterator(.forward);
        while (it.next()) |m| m.syncRect();
        // Where an output lies changed: bars and panels follow.
        layer.arrangeAll(server);
        server.scheduleManage();
    }

    fn onNewInput(listener: *wl.Listener(*wlr.InputDevice), device: *wlr.InputDevice) void {
        const server: *Server = @fieldParentPtr("new_input", listener);
        switch (device.type) {
            .keyboard => Keyboard.create(server, device) catch |err| {
                log.err("cannot use keyboard {?s}: {t}", .{ device.name, err });
                return;
            },
            .pointer => {
                server.cursor.attach(device);
                libinput.Pointer.track(server.gpa, &server.pointers, &server.wm.cfg, device) catch |err| {
                    log.warn("pointer {?s} will not follow config reloads: {t}", .{ device.name, err });
                };
            },
            .touch => {
                server.cursor.attach(device);
                server.cursor.has_touch = true;
            },
            else => return,
        }
        server.seat.setCapabilities(.{
            .pointer = true,
            .keyboard = server.keyboards.length() > 0,
            .touch = server.cursor.has_touch,
        });
    }

    fn updateCapabilities(server: *Server) void {
        server.seat.setCapabilities(.{
            .pointer = true,
            .keyboard = server.keyboards.length() > 0,
            .touch = server.cursor.has_touch,
        });
    }

    /// A keyboard of a remote session. It goes through the same path as a
    /// real one, so the binds of config.lua work from the remote side too.
    fn onNewVirtualKeyboard(listener: *wl.Listener(*wlr.VirtualKeyboardV1), vk: *wlr.VirtualKeyboardV1) void {
        const server: *Server = @fieldParentPtr("new_virtual_keyboard", listener);
        Keyboard.create(server, &vk.keyboard.base) catch |err| {
            log.err("cannot use the virtual keyboard: {t}", .{err});
            return;
        };
        server.updateCapabilities();
        log.info("virtual keyboard attached (remote session)", .{});
    }

    /// A pointer of a remote session. Its absolute motion covers the output
    /// the client asked for, not the whole desk.
    fn onNewVirtualPointer(listener: *wl.Listener(*wlr.VirtualPointerManagerV1.event.NewPointer), event: *wlr.VirtualPointerManagerV1.event.NewPointer) void {
        const server: *Server = @fieldParentPtr("new_virtual_pointer", listener);
        const device = &event.new_pointer.pointer.base;
        server.cursor.attach(device);
        if (event.suggested_output) |out| server.cursor.wlr_cursor.mapInputToOutput(device, out);
        server.updateCapabilities();
        log.info("virtual pointer attached (remote session)", .{});
    }

    fn onNewToplevel(listener: *wl.Listener(*wlr.XdgToplevel), toplevel: *wlr.XdgToplevel) void {
        const server: *Server = @fieldParentPtr("new_toplevel", listener);
        View.create(server, toplevel) catch |err| log.err("cannot create a window: {t}", .{err});
    }

    fn onNewLayerSurface(listener: *wl.Listener(*wlr.LayerSurfaceV1), wlr_ls: *wlr.LayerSurfaceV1) void {
        const server: *Server = @fieldParentPtr("new_layer_surface", listener);
        layer.create(server, wlr_ls);
    }

    fn onNewPopup(listener: *wl.Listener(*wlr.XdgPopup), popup: *wlr.XdgPopup) void {
        const server: *Server = @fieldParentPtr("new_popup", listener);
        Popup.create(server, popup) catch |err| log.err("cannot create a popup: {t}", .{err});
    }

    /// `prefer_no_csd`: we draw the (border) decoration; otherwise the client does.
    fn onNewDecoration(listener: *wl.Listener(*wlr.XdgToplevelDecorationV1), decoration: *wlr.XdgToplevelDecorationV1) void {
        const server: *Server = @fieldParentPtr("new_decoration", listener);
        Decoration.create(server, decoration) catch |err| log.err("cannot create a decoration: {t}", .{err});
    }

    fn onRequestSetCursor(listener: *wl.Listener(*wlr.Seat.event.RequestSetCursor), event: *wlr.Seat.event.RequestSetCursor) void {
        const server: *Server = @fieldParentPtr("request_set_cursor", listener);
        server.cursor.clientSetsCursor(event);
    }

    fn onRequestSetSelection(listener: *wl.Listener(*wlr.Seat.event.RequestSetSelection), event: *wlr.Seat.event.RequestSetSelection) void {
        const server: *Server = @fieldParentPtr("request_set_selection", listener);
        server.seat.setSelection(event.source, event.serial);
    }

    fn onRequestSetPrimary(listener: *wl.Listener(*wlr.Seat.event.RequestSetPrimarySelection), event: *wlr.Seat.event.RequestSetPrimarySelection) void {
        const server: *Server = @fieldParentPtr("request_set_primary", listener);
        server.seat.setPrimarySelection(event.source, event.serial);
    }
};
