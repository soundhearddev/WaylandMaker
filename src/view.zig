// SPDX-License-Identifier: GPL-3.0
//
// An xdg toplevel and its popups.
//
// A `View` belongs to the client's toplevel and lives as long as it. The
// model's `Window` exists only while the toplevel is mapped: `map` creates it,
// `unmap` and `destroy` close it (manage.closeWindowObject). The model decides
// where the view goes and how big it is; the view only carries that out.
//
// Scene layout of one view:
//
//   tree            positioned at the content's top-left, in layer `layers[..]`
//    |- surface_tree   the client's surfaces, shifted by their xdg geometry
//    `- borders[4]     top, bottom, left, right rectangles around the content

const std = @import("std");
const log = std.log.scoped(.view);

const wayland = @import("wayland");
const wl = wayland.server.wl;
const wlr = @import("wlroots");

const model = @import("model.zig");
const types = model.types;
const config = model.config;
const backend = @import("backend.zig");
const manage = @import("manage.zig");
const dockhost = @import("dockhost.zig");
const titlebar_scene = @import("titlebar_scene.zig");

const Server = @import("server.zig").Server;
const LayerSurface = @import("layer.zig").LayerSurface;
const Rect = types.Rect;
const intersect = manage.intersect;

const all_edges: wlr.Edges = .{ .top = true, .bottom = true, .left = true, .right = true };

/// Everything `place` depends on; equal means nothing to do.
const Drawn = struct {
    p: manage.Placement,
    geo_x: i32,
    geo_y: i32,
    /// The three border colours (a reload changes them).
    colors: [3]u32,
    /// The content size the borders are drawn around (`View.frameSize`).
    frame: [2]i32,
    /// What the title bar shows besides the placement: the title, the
    /// colours, the font and the scale of the output (a hash).
    deco_key: u64,
};

pub const View = struct {
    server: *Server,
    /// Null once the client destroyed it.
    toplevel: ?*wlr.XdgToplevel,
    tree: *wlr.SceneTree,
    surface_tree: *wlr.SceneTree,
    borders: [4]*wlr.SceneRect,
    /// The model's window while mapped.
    win: ?*types.Window = null,
    layer: ?types.Mode = null,
    stacking: types.Stacking = .normal,
    /// A DockApp: in the tree over the raised (true) or lowered (false) Dock.
    dock_up: ?bool = null,
    /// What `place` did last. A pass places every visible window; most of
    /// them have not changed, and the scene calls are skipped for those.
    last: ?Drawn = null,
    sent_maximized: bool = false,
    /// What the first configure (answering the initial commit) already said:
    /// the size and the tiled state a new window is given before it is
    /// mapped. The first pass skips what it would only repeat, so the client
    /// is not asked to draw twice for the same thing. Consumed by `configure`.
    first_size: ?manage.InitialSize = null,
    first_tiled: bool = false,
    /// The configure carrying the last new size, until the client has
    /// answered it. While set, the borders follow what is really on screen.
    pending_serial: ?u32 = null,
    /// The entry of this window in the toplevel list for taskbars (while mapped).
    foreign: ?*wlr.ExtForeignToplevelHandleV1 = null,
    /// Window Maker's title bar, buttons and resize bar (titlebar_scene.zig);
    /// made when the window first gets a frame.
    deco: ?*titlebar_scene.Deco = null,

    commit: wl.Listener(*wlr.Surface) = .init(onCommit),
    map: wl.Listener(void) = .init(onMap),
    unmap: wl.Listener(void) = .init(onUnmap),
    destroy: wl.Listener(void) = .init(onDestroy),
    request_move: wl.Listener(*wlr.XdgToplevel.event.Move) = .init(onRequestMove),
    request_resize: wl.Listener(*wlr.XdgToplevel.event.Resize) = .init(onRequestResize),
    request_maximize: wl.Listener(void) = .init(onRequestMaximize),
    request_fullscreen: wl.Listener(void) = .init(onRequestFullscreen),
    request_minimize: wl.Listener(void) = .init(onRequestMinimize),
    set_title: wl.Listener(void) = .init(onSetTitle),
    set_app_id: wl.Listener(void) = .init(onSetAppId),
    set_parent: wl.Listener(void) = .init(onSetParent),

    pub fn create(server: *Server, toplevel: *wlr.XdgToplevel) !void {
        const view = try server.gpa.create(View);
        errdefer server.gpa.destroy(view);

        // Starts in the tiled layer, hidden until the model has placed it.
        const tree = try server.layers[0].createSceneTree();
        errdefer tree.node.destroy();
        const surface_tree = try tree.createSceneXdgSurface(toplevel.base);
        var borders: [4]*wlr.SceneRect = undefined;
        const black = [4]f32{ 0, 0, 0, 1 };
        for (&borders) |*b| b.* = try tree.createSceneRect(0, 0, &black);

        view.* = .{
            .server = server,
            .toplevel = toplevel,
            .tree = tree,
            .surface_tree = surface_tree,
            .borders = borders,
        };
        tree.node.data = view;
        tree.node.setEnabled(false);
        toplevel.base.data = surface_tree;

        const surface = toplevel.base.surface;
        surface.events.commit.add(&view.commit);
        surface.events.map.add(&view.map);
        surface.events.unmap.add(&view.unmap);
        toplevel.events.destroy.add(&view.destroy);
        toplevel.events.request_move.add(&view.request_move);
        toplevel.events.request_resize.add(&view.request_resize);
        toplevel.events.request_maximize.add(&view.request_maximize);
        toplevel.events.request_fullscreen.add(&view.request_fullscreen);
        toplevel.events.request_minimize.add(&view.request_minimize);
        toplevel.events.set_title.add(&view.set_title);
        toplevel.events.set_app_id.add(&view.set_app_id);
        toplevel.events.set_parent.add(&view.set_parent);
    }

    // ---- what the manage pass asks for ----------------------------------------------

    pub fn configure(view: *View, c: manage.Configure) void {
        const toplevel = view.toplevel orelse return;
        if (!toplevel.base.initialized) return;
        // What the first configure said is not said again (`first_size`).
        const first_size = view.first_size;
        const first_tiled = view.first_tiled;
        view.first_size = null;
        view.first_tiled = false;
        if (c.tiled) |t| {
            if (!(t and first_tiled)) _ = toplevel.setTiled(if (t) all_edges else .{});
        }
        if (c.fullscreen) |f| _ = toplevel.setFullscreen(f);
        if (c.size) |s| {
            const same = if (first_size) |fs| fs.w == s.w and fs.h == s.h else false;
            if (!same) view.pending_serial = toplevel.setSize(s.w, s.h);
        }
    }

    pub fn place(view: *View, cfg: *const config.Config, p: manage.Placement) void {
        const toplevel = view.toplevel orelse return;
        if (!p.visible) {
            if (view.last != null) view.tree.node.setEnabled(false);
            view.last = null;
            return;
        }

        const geo = toplevel.base.geometry;
        const drawn: Drawn = .{
            .p = p,
            .geo_x = geo.x,
            .geo_y = geo.y,
            .colors = .{ cfg.border_focused, cfg.border_unfocused, cfg.border_floating },
            .frame = view.frameSize(p),
            .deco_key = view.decoKey(cfg, p),
        };
        if (view.last) |l| if (std.meta.eql(l, drawn)) return;
        const was_hidden = view.last == null;
        view.last = drawn;

        if (was_hidden) view.tree.node.setEnabled(true);

        // The layer decides what is drawn over what.
        if (p.dockapp_up) |up| {
            // A DockApp is an icon of the Dock: it lives right over the Dock's
            // own tiles, whichever level they are at.
            if (view.dock_up == null or view.dock_up.? != up) {
                view.tree.node.reparent(if (up) view.server.dockapp_above else view.server.dockapp_below);
                view.dock_up = up;
                view.layer = null;
            }
        } else if (view.layer != p.mode or view.stacking != p.stacking or view.dock_up != null) {
            view.tree.node.reparent(switch (p.stacking) {
                .normal => view.server.layers[layerIndex(p.mode)],
                .top => view.server.floating_top,
                .bottom => view.server.floating_bottom,
            });
            view.stacking = p.stacking;
            view.layer = p.mode;
            view.dock_up = null;
        }
        if (p.raise or p.dockapp_up != null) view.tree.node.raiseToTop();

        if (view.sent_maximized != p.maximized) {
            view.sent_maximized = p.maximized;
            _ = toplevel.setMaximized(p.maximized);
        }

        view.tree.node.setPosition(p.rect.x, p.rect.y);

        // The client draws its geometry box (shadows and the like lie outside
        // it); that box is what fills the content rectangle. wlroots already
        // shifts the surface inside `surface_tree` by -geometry on every
        // commit (wlr_scene_xdg_surface), so this tree itself stays at the
        // corner. Shifting it as well moved every client with a shadow margin
        // (GTK, LibreWolf, Firefox) up and left by twice its margin.
        // `clip` (relative to the content's corner) cuts it further.
        view.surface_tree.node.setPosition(0, 0);
        const content: Rect = .{ .x = 0, .y = 0, .w = p.rect.w, .h = p.rect.h };
        // A shaded window shows its title bar only.
        const shown = if (p.shaded) null else if (p.clip) |c| intersect(content, c) else content;
        if (shown) |r| {
            const clip: wlr.Box = .{ .x = geo.x + r.x, .y = geo.y + r.y, .width = r.w, .height = r.h };
            view.surface_tree.node.setEnabled(true);
            view.surface_tree.node.subsurfaceTreeSetClip(&clip);
        } else {
            view.surface_tree.node.setEnabled(false);
        }

        view.placeBorders(cfg, p, drawn.frame);
        view.placeDeco(cfg, p, drawn.frame);
    }

    /// Everything the title bar looks like that is not in the placement.
    fn decoKey(view: *const View, cfg: *const config.Config, p: manage.Placement) u64 {
        if (p.top <= 0 and p.bottom <= 0) return 0;
        var hs = std.hash.Wyhash.init(0x7469746c);
        if (view.win) |w| if (w.title) |t| hs.update(t);
        hs.update("\x00");
        hs.update(cfg.font_window_title);
        inline for (.{
            cfg.title_focused_back,   cfg.title_focused_text,   cfg.title_pfocused_back,
            cfg.title_pfocused_text,  cfg.title_unfocused_back, cfg.title_unfocused_text,
            cfg.resizebar_back,       @intFromEnum(cfg.title_justify), cfg.title_clearance,
            view.outputScale(p),
        }) |v| hs.update(std.mem.asBytes(&v));
        return hs.final();
    }

    /// The whole-number scale of the output the window is on (the pictures
    /// of the title bar have the output's pixels, like the menus').
    fn outputScale(view: *const View, p: manage.Placement) i32 {
        const cx: f64 = @floatFromInt(p.rect.x + @divTrunc(p.rect.w, 2));
        const cy: f64 = @floatFromInt(p.rect.y + @divTrunc(p.rect.h, 2));
        const out = view.server.output_layout.outputAt(cx, cy) orelse
            view.server.output_layout.outputAt(0, 0) orelse return 1;
        return std.math.clamp(@as(i32, @intFromFloat(@ceil(out.scale))), 1, 4);
    }

    fn placeDeco(view: *View, cfg: *const config.Config, p: manage.Placement, frame: [2]i32) void {
        if (p.top <= 0 and p.bottom <= 0) {
            if (view.deco) |d| d.hide();
            return;
        }
        const d = view.deco orelse blk: {
            const n = titlebar_scene.Deco.create(view.server.gpa, view.tree) catch |err| {
                log.err("title bar: {t}", .{err});
                return;
            };
            view.deco = n;
            break :blk n;
        };
        const title: ?[]const u8 = if (view.win) |w| w.title else null;
        d.update(view.server.gpa, cfg, p, frame, title, view.outputScale(p));
    }

    /// Redraw the title bar as it is (a button was pressed or let go).
    pub fn refreshDeco(view: *View) void {
        const l = view.last orelse return;
        view.placeDeco(&view.server.wm.cfg, l.p, l.frame);
    }

    /// The borders belong to the picture, not to the wish: a window that was
    /// just told a bigger size (maximize) keeps its frame around the old
    /// buffer until the new one is there, and both change in the same frame.
    /// A smaller size crops the old buffer at once.
    fn frameSize(view: *const View, p: manage.Placement) [2]i32 {
        const full = [2]i32{ p.rect.w, if (p.shaded) 0 else p.rect.h };
        if (view.pending_serial == null or p.mode == .fullscreen or p.dockapp_up != null) return full;
        const toplevel = view.toplevel orelse return full;
        const geo = toplevel.base.geometry;
        if (geo.width <= 0 or geo.height <= 0) return full;
        return .{ @min(full[0], geo.width), @min(full[1], geo.height) };
    }

    /// On a client commit: move the borders along right away, without waiting
    /// for a manage pass, so that the next frame has both.
    fn syncFrame(view: *View) void {
        const last = if (view.last) |*l| l else return;
        const frame = view.frameSize(last.p);
        if (std.meta.eql(frame, last.frame)) return;
        last.frame = frame;
        view.placeBorders(&view.server.wm.cfg, last.p, frame);
        view.placeDeco(&view.server.wm.cfg, last.p, frame);
    }

    fn layerIndex(mode: types.Mode) usize {
        return switch (mode) {
            .tiled => 0,
            .floating => 1,
            .fullscreen => 2,
        };
    }

    fn placeBorders(view: *View, cfg: *const config.Config, p: manage.Placement, frame: [2]i32) void {
        const bw = p.border_width;
        if (p.border == .none or bw <= 0) {
            for (view.borders) |b| b.node.setEnabled(false);
            return;
        }
        const color = manage.rgba(manage.borderRgb(p.border, cfg));
        const w = frame[0];
        const h = frame[1];
        // The border goes around the whole Window Maker frame: the title bar
        // above the content and the resize bar below it.
        const top = p.top;
        const bot = p.bottom;
        // top, bottom, left, right
        const boxes = [4]Rect{
            .{ .x = -bw, .y = -top - bw, .w = w + 2 * bw, .h = bw },
            .{ .x = -bw, .y = h + bot, .w = w + 2 * bw, .h = bw },
            .{ .x = -bw, .y = -top, .w = bw, .h = h + top + bot },
            .{ .x = w, .y = -top, .w = bw, .h = h + top + bot },
        };
        for (view.borders, boxes) |b, box| {
            const r = (if (p.clip) |c| intersect(box, c) else box) orelse {
                b.node.setEnabled(false);
                continue;
            };
            b.node.setEnabled(true);
            b.node.setPosition(r.x, r.y);
            b.setSize(r.w, r.h);
            b.setColor(&color);
        }
    }

    // ---- toplevel events -----------------------------------------------------------------

    fn onCommit(listener: *wl.Listener(*wlr.Surface), _: *wlr.Surface) void {
        const view: *View = @fieldParentPtr("commit", listener);
        const toplevel = view.toplevel orelse return;
        const base = toplevel.base;
        if (base.initial_commit) {
            // The first configure must answer the initial commit. The size
            // comes from the manage pass once the window is placed; 0x0 lets
            // the client pick until then.
            _ = toplevel.setWmCapabilities(.{ .fullscreen = true, .maximize = true, .minimize = true });
            // Tell the client the size (and the tiled state) it will get
            // anyway, so that its first buffer is already the right one
            // (`manage.initialSize`). 0x0 where that is not known: it picks.
            const cur = toplevel.current;
            const app_id: ?[]const u8 = if (toplevel.app_id) |s| std.mem.span(s) else null;
            // A DockApp gets the size of its tile, not a column.
            if (dockhost.initialSize(view.server.wm, app_id, cur.min_width, cur.min_height, cur.max_width, cur.max_height)) |ds| {
                _ = toplevel.setTiled(.{});
                _ = toplevel.setSize(ds.w, ds.h);
                view.first_size = .{ .w = ds.w, .h = ds.h };
                view.first_tiled = false;
                return;
            }
            const guess = manage.initialSize(
                view.server.wm,
                if (toplevel.app_id) |s| std.mem.span(s) else null,
                toplevel.parent != null,
                .{ .min_w = cur.min_width, .min_h = cur.min_height, .max_w = cur.max_width, .max_h = cur.max_height },
            );
            if (guess) |g| {
                _ = toplevel.setTiled(all_edges);
                _ = toplevel.setSize(g.w, g.h);
                view.first_size = g;
                view.first_tiled = true;
            } else {
                _ = toplevel.setSize(0, 0);
            }
            return;
        }
        if (view.pending_serial) |serial| {
            // Serials wrap around: "at least as new as", not ">=".
            if (@as(i32, @bitCast(base.current.configure_serial -% serial)) >= 0) view.pending_serial = null;
        }
        view.syncFrame();
        if (view.win) |win| {
            const geo = base.geometry;
            const old_w = win.actual_w;
            const old_h = win.actual_h;
            manage.setActualSize(win, geo.width, geo.height);
            const cur = toplevel.current;
            manage.setHints(win, cur.min_width, cur.min_height, cur.max_width, cur.max_height);
            // The geometry box can move without changing its size (a client
            // that drops its shadow in maximized or tiled state): the clip is
            // cut from it, so it has to be placed again.
            const moved = if (view.last) |l| (l.geo_x != geo.x or l.geo_y != geo.y) else false;
            if (old_w != geo.width or old_h != geo.height or moved) view.server.scheduleManage();
        }
    }

    fn onMap(listener: *wl.Listener(void)) void {
        const view: *View = @fieldParentPtr("map", listener);
        const toplevel = view.toplevel orelse return;
        const server = view.server;
        const wm = server.wm;

        const win = manage.createWindow(
            wm,
            backend.handle(backend.Window, view),
            backend.handle(backend.Node, &view.tree.node),
        ) catch |err| {
            log.err("cannot add a window to the model: {t}", .{err});
            return;
        };
        view.win = win;
        view.layer = null;
        view.dock_up = null;
        view.last = null;

        manage.setString(wm, &win.app_id, if (toplevel.app_id) |s| std.mem.span(s) else null);
        manage.setString(wm, &win.title, if (toplevel.title) |s| std.mem.span(s) else null);
        view.syncParent();
        view.foreignCreate();
        const geo = toplevel.base.geometry;
        manage.setActualSize(win, geo.width, geo.height);
        const cur = toplevel.current;
        manage.setHints(win, cur.min_width, cur.min_height, cur.max_width, cur.max_height);

        // A client that maps already fullscreen keeps asking for it.
        if (toplevel.requested.fullscreen) manage.requestFullscreen(wm, win, true);
        server.scheduleManage();
    }

    fn onUnmap(listener: *wl.Listener(void)) void {
        const view: *View = @fieldParentPtr("unmap", listener);
        view.closeModelWindow();
    }

    fn closeModelWindow(view: *View) void {
        const win = view.win orelse return;
        view.win = null;
        view.pending_serial = null;
        view.foreignDestroy();
        view.tree.node.setEnabled(false);
        if (view.server.focused == view) view.server.focused = null;
        manage.closeWindowObject(view.server.wm, win);
    }

    fn onDestroy(listener: *wl.Listener(void)) void {
        const view: *View = @fieldParentPtr("destroy", listener);
        view.closeModelWindow();
        view.toplevel = null;

        view.commit.link.remove();
        view.map.link.remove();
        view.unmap.link.remove();
        view.destroy.link.remove();
        view.request_move.link.remove();
        view.request_resize.link.remove();
        view.request_maximize.link.remove();
        view.request_fullscreen.link.remove();
        view.request_minimize.link.remove();
        view.set_title.link.remove();
        view.set_app_id.link.remove();
        view.set_parent.link.remove();

        view.server.cursor.forgetView(view);
        if (view.deco) |d| d.destroy(view.server.gpa);
        view.tree.node.destroy();
        view.server.gpa.destroy(view);
    }

    // ---- client requests ---------------------------------------------------------------------

    /// Client-initiated move/resize (a CSD title bar, a resize handle). Honoured
    /// only while a pointer button is down, as the protocol says.
    fn onRequestMove(listener: *wl.Listener(*wlr.XdgToplevel.event.Move), _: *wlr.XdgToplevel.event.Move) void {
        const view: *View = @fieldParentPtr("request_move", listener);
        const win = view.win orelse return;
        view.server.cursor.beginClientOp(.move, win, null);
    }

    fn onRequestResize(listener: *wl.Listener(*wlr.XdgToplevel.event.Resize), event: *wlr.XdgToplevel.event.Resize) void {
        const view: *View = @fieldParentPtr("request_resize", listener);
        const win = view.win orelse return;
        view.server.cursor.beginClientOp(.resize, win, event.edges);
    }

    /// Maximize in a tiling layout is the column filling the work area. The
    /// protocol wants an answer either way.
    fn onRequestMaximize(listener: *wl.Listener(void)) void {
        const view: *View = @fieldParentPtr("request_maximize", listener);
        const toplevel = view.toplevel orelse return;
        if (view.win) |win| manage.requestMaximize(view.server.wm, win, toplevel.requested.maximized);
        if (toplevel.base.initialized) _ = toplevel.base.scheduleConfigure();
    }

    fn onRequestFullscreen(listener: *wl.Listener(void)) void {
        const view: *View = @fieldParentPtr("request_fullscreen", listener);
        const toplevel = view.toplevel orelse return;
        if (view.win) |win| {
            manage.requestFullscreen(view.server.wm, win, toplevel.requested.fullscreen);
        } else if (toplevel.base.initialized) {
            _ = toplevel.base.scheduleConfigure();
        }
    }

    fn onRequestMinimize(listener: *wl.Listener(void)) void {
        const view: *View = @fieldParentPtr("request_minimize", listener);
        const toplevel = view.toplevel orelse return;
        if (view.win) |win| manage.requestMinimize(view.server.wm, win);
        if (toplevel.base.initialized) _ = toplevel.base.scheduleConfigure();
    }

    fn onSetTitle(listener: *wl.Listener(void)) void {
        const view: *View = @fieldParentPtr("set_title", listener);
        const win = view.win orelse return;
        const toplevel = view.toplevel orelse return;
        manage.setString(view.server.wm, &win.title, if (toplevel.title) |s| std.mem.span(s) else null);
        view.foreignUpdate();
        // The title bar shows it: draw again (the placement does not change).
        view.server.scheduleManage();
    }

    fn onSetAppId(listener: *wl.Listener(void)) void {
        const view: *View = @fieldParentPtr("set_app_id", listener);
        const win = view.win orelse return;
        const toplevel = view.toplevel orelse return;
        manage.setString(view.server.wm, &win.app_id, if (toplevel.app_id) |s| std.mem.span(s) else null);
        manage.appIdChanged(view.server.wm, win);
        view.foreignUpdate();
    }

    // ---- toplevel list (taskbars, switchers) ----------------------------------------------

    fn foreignState(toplevel: *wlr.XdgToplevel) wlr.ExtForeignToplevelHandleV1.State {
        return .{ .title = toplevel.title, .app_id = toplevel.app_id };
    }

    /// Announce the mapped window to taskbars. Failing to is no reason to
    /// refuse the window: it is only missing from them.
    fn foreignCreate(view: *View) void {
        const toplevel = view.toplevel orelse return;
        if (view.foreign != null) return;
        const state = foreignState(toplevel);
        view.foreign = wlr.ExtForeignToplevelHandleV1.create(view.server.protocols.foreign_list, &state) catch |err| {
            log.warn("cannot add a window to the toplevel list: {t}", .{err});
            return;
        };
    }

    fn foreignUpdate(view: *View) void {
        const handle = view.foreign orelse return;
        const toplevel = view.toplevel orelse return;
        const state = foreignState(toplevel);
        handle.updateState(&state);
    }

    fn foreignDestroy(view: *View) void {
        const handle = view.foreign orelse return;
        view.foreign = null;
        handle.destroy();
    }

    fn onSetParent(listener: *wl.Listener(void)) void {
        const view: *View = @fieldParentPtr("set_parent", listener);
        view.syncParent();
    }

    /// A dialog names its parent; the model floats windows that have one.
    fn syncParent(view: *View) void {
        const win = view.win orelse return;
        const toplevel = view.toplevel orelse return;
        win.parent = null;
        if (toplevel.parent) |p| {
            if (View.fromSurfaceTree(p.base.data)) |pv| win.parent = backend.handle(backend.Window, pv);
        }
    }

    /// The view an xdg surface's scene tree (`xdg_surface.data`) belongs to.
    pub fn fromSurfaceTree(data: ?*anyopaque) ?*View {
        const tree: *wlr.SceneTree = @ptrCast(@alignCast(data orelse return null));
        return fromNode(&tree.node);
    }

    /// The view whose tree contains `node`, found by walking up.
    pub fn fromNode(node: *wlr.SceneNode) ?*View {
        var it: ?*wlr.SceneNode = node;
        while (it) |n| : (it = if (n.parent) |p| &p.node else null) {
            if (n.data) |d| return @ptrCast(@alignCast(d));
        }
        return null;
    }
};

pub const Popup = struct {
    server: *Server,
    xdg_popup: *wlr.XdgPopup,
    /// The layer surface this is a popup of (a bar's menu); null for the
    /// popup of a window.
    layer: ?*LayerSurface = null,

    commit: wl.Listener(*wlr.Surface) = .init(onCommit),
    destroy: wl.Listener(void) = .init(onDestroy),

    /// xdg_shell.new_popup. A popup of a layer surface has no xdg parent at
    /// this point (it is named by `zwlr_layer_surface_v1.get_popup` a moment
    /// later and arrives through `createForLayer`).
    pub fn create(server: *Server, xdg_popup: *wlr.XdgPopup) !void {
        const parent_surface = xdg_popup.parent orelse return;
        const parent = wlr.XdgSurface.tryFromWlrSurface(parent_surface) orelse return;
        const parent_tree: *wlr.SceneTree = @ptrCast(@alignCast(parent.data orelse return));
        try attach(server, xdg_popup, parent_tree, null);
    }

    /// layer_surface.new_popup.
    pub fn createForLayer(server: *Server, xdg_popup: *wlr.XdgPopup, ls: *LayerSurface) !void {
        try attach(server, xdg_popup, ls.popups, ls);
    }

    fn attach(server: *Server, xdg_popup: *wlr.XdgPopup, parent_tree: *wlr.SceneTree, ls: ?*LayerSurface) !void {
        const xdg_surface = xdg_popup.base;
        const popup = try server.gpa.create(Popup);
        errdefer server.gpa.destroy(popup);
        const scene_tree = try parent_tree.createSceneXdgSurface(xdg_surface);
        xdg_surface.data = scene_tree;

        popup.* = .{ .server = server, .xdg_popup = xdg_popup, .layer = ls };
        xdg_surface.surface.events.commit.add(&popup.commit);
        xdg_popup.events.destroy.add(&popup.destroy);
    }

    fn onCommit(listener: *wl.Listener(*wlr.Surface), _: *wlr.Surface) void {
        const popup: *Popup = @fieldParentPtr("commit", listener);
        if (!popup.xdg_popup.base.initial_commit) return;
        popup.unconstrain();
        _ = popup.xdg_popup.base.scheduleConfigure();
    }

    /// Keep the popup on the monitor its window (or its bar) is on.
    fn unconstrain(popup: *Popup) void {
        const server = popup.server;

        // The popup's parent surface sits at (lx, ly) on the desk; the box
        // is given relative to it.
        var lx: c_int = 0;
        var ly: c_int = 0;
        var wlr_output: ?*wlr.Output = null;
        if (popup.layer) |ls| {
            _ = ls.scene.tree.node.coords(&lx, &ly);
            wlr_output = ls.monitor.wlr_output;
        } else {
            const parent_surface = popup.xdg_popup.parent orelse return;
            const parent = wlr.XdgSurface.tryFromWlrSurface(parent_surface) orelse return;
            const tree: *wlr.SceneTree = @ptrCast(@alignCast(parent.data orelse return));
            const view = View.fromNode(&tree.node) orelse return;
            _ = view.tree.node.coords(&lx, &ly);
            wlr_output = server.output_layout.outputAt(@floatFromInt(lx), @floatFromInt(ly));
        }
        const out = wlr_output orelse return;
        var box: wlr.Box = undefined;
        server.output_layout.getBox(out, &box);
        const rel: wlr.Box = .{ .x = box.x - lx, .y = box.y - ly, .width = box.width, .height = box.height };
        popup.xdg_popup.unconstrainFromBox(&rel);
    }

    fn onDestroy(listener: *wl.Listener(void)) void {
        const popup: *Popup = @fieldParentPtr("destroy", listener);
        popup.commit.link.remove();
        popup.destroy.link.remove();
        popup.server.gpa.destroy(popup);
    }
};

/// The decoration mode of one toplevel (xdg-decoration). A client asks for it
/// before its first commit, and wlroots cannot configure a surface that has
/// not been initialized yet (it aborts), so the mode is set at the initial
/// commit, or at once when that has already happened.
pub const Decoration = struct {
    server: *Server,
    decoration: *wlr.XdgToplevelDecorationV1,

    commit: wl.Listener(*wlr.Surface) = .init(onCommit),
    request_mode: wl.Listener(*wlr.XdgToplevelDecorationV1) = .init(onRequestMode),
    destroy: wl.Listener(*wlr.XdgToplevelDecorationV1) = .init(onDestroy),

    pub fn create(server: *Server, decoration: *wlr.XdgToplevelDecorationV1) !void {
        const d = try server.gpa.create(Decoration);
        d.* = .{ .server = server, .decoration = decoration };
        decoration.toplevel.base.surface.events.commit.add(&d.commit);
        decoration.events.request_mode.add(&d.request_mode);
        decoration.events.destroy.add(&d.destroy);
        d.apply();
    }

    /// `prefer_no_csd`: we draw the (border) decoration; otherwise the client does.
    fn apply(d: *Decoration) void {
        if (!d.decoration.toplevel.base.initialized) return;
        _ = d.decoration.setMode(if (d.server.wm.cfg.prefer_no_csd) .server_side else .client_side);
    }

    fn onCommit(listener: *wl.Listener(*wlr.Surface), _: *wlr.Surface) void {
        const d: *Decoration = @fieldParentPtr("commit", listener);
        if (d.decoration.toplevel.base.initial_commit) d.apply();
    }

    /// The protocol wants an answer; ours does not depend on what was asked.
    fn onRequestMode(listener: *wl.Listener(*wlr.XdgToplevelDecorationV1), _: *wlr.XdgToplevelDecorationV1) void {
        const d: *Decoration = @fieldParentPtr("request_mode", listener);
        d.apply();
    }

    fn onDestroy(listener: *wl.Listener(*wlr.XdgToplevelDecorationV1), _: *wlr.XdgToplevelDecorationV1) void {
        const d: *Decoration = @fieldParentPtr("destroy", listener);
        d.commit.link.remove();
        d.request_mode.link.remove();
        d.destroy.link.remove();
        d.server.gpa.destroy(d);
    }
};
