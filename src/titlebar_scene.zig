//! Window Maker's title bar, buttons and resize bar in the scene graph. The
//! numbers and the pictures come from titlebar.zig / framegeom.zig (a port of
//! framewin.c, new style); this file draws them with cairo into four scene
//! buffers (the title, the two buttons, the resize bar), like menu_scene.zig
//! does for menus, and finds out which part of them a pointer is over.
//!
//! The parts are children of one tree that sits at the window's content
//! corner (the title bar lies above, at negative y). A part that is cut by
//! the window's clip (a column that scrolled under the Dock) is cropped with
//! the buffer's source box, so it is cut exactly like the window.

const std = @import("std");

const wlr = @import("wlroots");

const model = @import("model.zig");
const types = model.types;
const config = model.config;
const gfx = @import("gfx.zig");
const manage = @import("manage.zig");
const titlebar = @import("titlebar.zig");
const dock_scene = @import("dock_scene.zig");

const wm_pixbuf_create = dock_scene.wm_pixbuf_create;
const Rect = types.Rect;
const Part = titlebar.Part;

/// The text of a window without a title (Window Maker's DEF_WINDOW_TITLE).
const untitled = "(untitled)";

const part_title = 0;
const part_left = 1;
const part_right = 2;
const part_resize = 3;

pub const Deco = struct {
    tree: *wlr.SceneTree,
    nodes: [4]*wlr.SceneBuffer,
    /// What each buffer shows now (a hash of everything it depends on).
    keys: [4]u64 = .{ 0, 0, 0, 0 },
    /// The button the pointer holds down (drawn pushed), or none.
    pressed: Part = .none,

    // The layout of the last `update`, in coordinates of the content's corner.
    th: i32 = 0,
    rb: i32 = 0,
    w: i32 = 0,
    h: i32 = 0,
    parts: titlebar.Parts = .{ .th = 0, .width = 0, .left = null, .right = null, .title = .{ .x = 0, .y = 0, .w = 0, .h = 0 } },

    pub fn create(gpa: std.mem.Allocator, parent: *wlr.SceneTree) !*Deco {
        const tree = try parent.createSceneTree();
        errdefer tree.node.destroy();
        var nodes: [4]*wlr.SceneBuffer = undefined;
        for (&nodes) |*n| n.* = try tree.createSceneBuffer(null);
        const d = try gpa.create(Deco);
        d.* = .{ .tree = tree, .nodes = nodes };
        return d;
    }

    pub fn destroy(d: *Deco, gpa: std.mem.Allocator) void {
        // The scene nodes go with the view's tree.
        gpa.destroy(d);
    }

    pub fn hide(d: *Deco) void {
        d.tree.node.setEnabled(false);
        d.th = 0;
        d.rb = 0;
    }

    /// Lay the parts out and redraw those that changed. `frame` is the size
    /// of the client area as drawn, `clip` the part of the frame to show.
    pub fn update(
        d: *Deco,
        gpa: std.mem.Allocator,
        cfg: *const config.Config,
        p: manage.Placement,
        frame: [2]i32,
        title: ?[]const u8,
        scale: i32,
    ) void {
        const th = p.top;
        const rb = p.bottom;
        if (th <= 0 and rb <= 0) {
            d.hide();
            return;
        }
        d.tree.node.setEnabled(true);
        d.tree.node.setPosition(0, 0);
        const w = @max(frame[0], 1);
        const h = frame[1];
        d.th = th;
        d.rb = rb;
        d.w = w;
        d.h = h;
        const sc: i32 = std.math.clamp(scale, 1, 4);

        const text = if (title) |t| (if (t.len > 0) t else untitled) else untitled;
        const st = p.title_state;
        const cols = colorsFor(cfg, st);

        if (th > 0) {
            d.parts = titlebar.parts(w, th, p.left_button, p.right_button);
            const pt = d.parts;

            // title
            {
                const r: Rect = .{ .x = pt.title.x, .y = -th, .w = @max(pt.title.w, 1), .h = th };
                var hs = std.hash.Wyhash.init(1);
                mix(&hs, .{ r.w, r.h, sc, @intFromEnum(st), cols.back, cols.text, @intFromEnum(cfg.title_justify), cfg.title_clearance });
                hs.update(cfg.font_window_title);
                hs.update("\x00");
                hs.update(text);
                d.drawPart(gpa, part_title, hs.final(), r, sc, p.clip, cfg, text, cols, false);
            }
            // miniaturize button (left)
            if (pt.left) |b| {
                const r: Rect = .{ .x = b.x, .y = -th, .w = b.w, .h = th };
                var hs = std.hash.Wyhash.init(2);
                mix(&hs, .{ r.w, r.h, sc, @intFromEnum(st), cols.back, cols.text, d.pressed == .left_button });
                d.drawPart(gpa, part_left, hs.final(), r, sc, p.clip, cfg, "", cols, d.pressed == .left_button);
            } else d.nodes[part_left].node.setEnabled(false);
            // close button (right): drawn `th` wide, its last column is cut off
            if (pt.right) |b| {
                const r: Rect = .{ .x = b.x, .y = -th, .w = b.w, .h = th };
                var hs = std.hash.Wyhash.init(3);
                mix(&hs, .{ r.w, r.h, sc, @intFromEnum(st), cols.back, cols.text, d.pressed == .right_button });
                d.drawPart(gpa, part_right, hs.final(), r, sc, p.clip, cfg, "", cols, d.pressed == .right_button);
            } else d.nodes[part_right].node.setEnabled(false);
        } else {
            for ([_]usize{ part_title, part_left, part_right }) |i| d.nodes[i].node.setEnabled(false);
        }

        if (rb > 0) {
            const r: Rect = .{ .x = 0, .y = h, .w = w, .h = rb };
            var hs = std.hash.Wyhash.init(4);
            mix(&hs, .{ r.w, r.h, sc, cfg.resizebar_back });
            d.drawPart(gpa, part_resize, hs.final(), r, sc, p.clip, cfg, "", cols, false);
        } else d.nodes[part_resize].node.setEnabled(false);
    }

    /// Redraw one part if its key changed, then put it where it belongs
    /// (cropped to `clip`).
    fn drawPart(
        d: *Deco,
        gpa: std.mem.Allocator,
        idx: usize,
        key: u64,
        r: Rect,
        sc: i32,
        clip: ?Rect,
        cfg: *const config.Config,
        text: []const u8,
        cols: Colors,
        pushed: bool,
    ) void {
        const node = d.nodes[idx];
        if (d.keys[idx] != key or !node.node.enabled) {
            if (!d.paint(gpa, idx, r, sc, cfg, text, cols, pushed)) {
                node.node.setEnabled(false);
                return;
            }
            d.keys[idx] = key;
        }
        const shown = (if (clip) |c| manage.intersect(r, c) else r) orelse {
            node.node.setEnabled(false);
            return;
        };
        node.node.setEnabled(true);
        node.node.setPosition(shown.x, shown.y);
        node.setDestSize(shown.w, shown.h);
        const f: f64 = @floatFromInt(sc);
        const src: wlr.FBox = .{
            .x = @as(f64, @floatFromInt(shown.x - r.x)) * f,
            .y = @as(f64, @floatFromInt(shown.y - r.y)) * f,
            .width = @as(f64, @floatFromInt(shown.w)) * f,
            .height = @as(f64, @floatFromInt(shown.h)) * f,
        };
        node.setSourceBox(&src);
    }

    fn paint(d: *Deco, gpa: std.mem.Allocator, idx: usize, r: Rect, sc: i32, cfg: *const config.Config, text: []const u8, cols: Colors, pushed: bool) bool {
        const w: usize = @intCast(@max(r.w, 1) * sc);
        const h: usize = @intCast(@max(r.h, 1) * sc);
        const stride = w * 4;
        const bytes = gpa.alloc(u8, stride * h) catch return false;
        defer gpa.free(bytes);
        @memset(bytes, 0);
        var cv = gfx.Canvas.initForData(bytes.ptr, @intCast(w), @intCast(h), @intCast(stride)) catch return false;
        defer cv.deinit();
        cv.scale(@floatFromInt(sc));

        switch (idx) {
            part_title => paintTitle(&cv, r.w, r.h, cfg, text, cols),
            part_left => paintButton(&cv, r.h, r.h, cols, &titlebar.iconify_mask, pushed),
            part_right => paintButton(&cv, r.h, r.h, cols, &titlebar.close_mask, pushed),
            else => paintResizebar(&cv, r.w, r.h, cfg),
        }
        cv.flush();
        const buf = wm_pixbuf_create(@intCast(w), @intCast(h), bytes.ptr, stride) orelse return false;
        d.nodes[idx].setBuffer(buf);
        buf.drop();
        return true;
    }

    // ---- hit testing ----------------------------------------------------------------

    /// Which part is `node` (one of ours), `nx` being the pointer's x inside it.
    pub fn partOfNode(d: *const Deco, node: *wlr.SceneNode, nx: f64) Part {
        if (node.parent != d.tree) return .none;
        if (node == &d.nodes[part_title].node) return .title;
        if (node == &d.nodes[part_left].node) return .left_button;
        if (node == &d.nodes[part_right].node) return .right_button;
        if (node == &d.nodes[part_resize].node) {
            const x: i32 = node.x + @as(i32, @intFromFloat(@floor(nx)));
            const cw = titlebar.cornerWidth(d.w);
            if (x <= cw) return .resize_left;
            if (x >= d.w - cw - 1) return .resize_right;
            return .resize_middle;
        }
        return .none;
    }

    /// The part at a point given relative to the content's corner (the
    /// title bar has negative y).
    pub fn partAt(d: *const Deco, x: i32, y: i32) Part {
        if (d.th <= 0 and d.rb <= 0) return .none;
        return titlebar.hit(d.parts, d.h, d.rb, x, y + d.th);
    }
};

const Colors = struct { back: u32, text: u32 };

fn colorsFor(cfg: *const config.Config, st: manage.TitleState) Colors {
    return switch (st) {
        .focused => .{ .back = cfg.title_focused_back, .text = cfg.title_focused_text },
        .pfocused => .{ .back = cfg.title_pfocused_back, .text = cfg.title_pfocused_text },
        .unfocused => .{ .back = cfg.title_unfocused_back, .text = cfg.title_unfocused_text },
    };
}

fn mix(hs: *std.hash.Wyhash, vals: anytype) void {
    inline for (vals) |v| hs.update(std.mem.asBytes(&v));
}

fn col(hex: u32) gfx.Color {
    return gfx.Color.rgb(hex);
}

/// texture.c wDrawBevel (WREL_RAISED) of a solid texture: dim inside at the
/// bottom and right, dark outside there, light at the top and left.
fn bevel(cv: *gfx.Canvas, w: i32, h: i32, back: u32) void {
    const s = titlebar.shades(back);
    const dim = col(s.dim);
    const dark = col(s.dark);
    const light = col(s.light);
    cv.fillRect(1, h - 2, w - 2, 1, dim);
    cv.fillRect(w - 2, 1, 1, h - 2, dim);
    cv.fillRect(0, h - 1, w, 1, dark);
    cv.fillRect(w - 1, 0, 1, h, dark);
    cv.fillRect(0, 0, w - 1, 1, light);
    cv.fillRect(0, 0, 1, h - 1, light);
}

fn paintMask(cv: *gfx.Canvas, x0: i32, y0: i32, mask: *const [titlebar.button_size][titlebar.button_size]u8, color: gfx.Color) void {
    for (mask, 0..) |row, y| {
        for (row, 0..) |ch, x| {
            if (ch == '#') cv.fillRect(x0 + @as(i32, @intCast(x)), y0 + @as(i32, @intCast(y)), 1, 1, color);
        }
    }
}

/// framewin.c paintButton, new style. A button is `bw` x `bh`; the picture
/// is a 10x10 mask drawn in the title colour in the middle.
fn paintButton(cv: *gfx.Canvas, bw: i32, bh: i32, cols: Colors, mask: *const [titlebar.button_size][titlebar.button_size]u8, pushed: bool) void {
    const size: i32 = @intCast(titlebar.button_size);
    const x = @divTrunc(bw - size, 2);
    const y = @divTrunc(bh - size, 2);
    if (pushed) {
        // Pushed in: white face, black outline, the picture black and one pixel down and right.
        cv.fillRect(0, 0, bw - 1, bh - 1, col(0xffffff));
        const k = col(0x000000);
        cv.fillRect(0, 0, bw - 1, 1, k);
        cv.fillRect(0, bh - 2, bw - 1, 1, k);
        cv.fillRect(0, 0, 1, bh - 1, k);
        cv.fillRect(bw - 2, 0, 1, bh - 1, k);
        paintMask(cv, x + 1, y + 1, mask, k);
        return;
    }
    cv.fillRect(0, 0, bw, bh, col(cols.back));
    bevel(cv, bw, bh, cols.back);
    paintMask(cv, x, y, mask, col(cols.text));
}

/// framewin.c: the title is cut to the room between the buttons and ends in
/// "..." when it does not fit (ShrinkString).
fn paintTitle(cv: *gfx.Canvas, w: i32, h: i32, cfg: *const config.Config, text: []const u8, cols: Colors) void {
    cv.fillRect(0, 0, w, h, col(cols.back));
    bevel(cv, w, h, cols.back);

    const lofs: i32 = 6;
    const rofs: i32 = 6;
    const avail = w - lofs - rofs;
    if (avail <= 0) return;

    var buf: [520:0]u8 = undefined;
    var n: usize = @min(text.len, 500);
    // Never cut a UTF-8 sequence in half.
    while (n > 0 and n < text.len and (text[n] & 0xc0) == 0x80) n -= 1;
    @memcpy(buf[0..n], text[0..n]);
    buf[n] = 0;
    var m = gfx.measureText(buf[0..n :0], cfg.font_window_title);

    if (m.w > avail) {
        // The longest prefix (cut between characters) that fits with "..."
        // after it, by bisection: a measurement costs a Pango layout.
        var tmp: [520:0]u8 = undefined;
        var lo: usize = 0; // fits (or nothing does: just "...")
        var hi: usize = n;
        while (lo < hi) {
            var mid = lo + (hi - lo + 1) / 2;
            while (mid > lo and (buf[mid] & 0xc0) == 0x80) mid -= 1;
            if (mid == lo) break;
            @memcpy(tmp[0..mid], buf[0..mid]);
            @memcpy(tmp[mid .. mid + 3], "...");
            tmp[mid + 3] = 0;
            if (gfx.measureText(tmp[0 .. mid + 3 :0], cfg.font_window_title).w <= avail) lo = mid else hi = mid - 1;
        }
        @memcpy(buf[lo .. lo + 3], "...");
        buf[lo + 3] = 0;
        n = lo + 3;
        m = gfx.measureText(buf[0..n :0], cfg.font_window_title);
    }

    const x: i32 = switch (cfg.title_justify) {
        .left => lofs,
        .center => lofs + @divTrunc(avail - m.w, 2),
        .right => w - rofs - m.w,
    };
    const y = @divTrunc(h - m.h, 2);
    cv.drawText(buf[0..n :0], x, y, cfg.font_window_title, col(cols.text));
}

/// framewin.c wFrameWindowPaint: the resize bar of a solid texture.
fn paintResizebar(cv: *gfx.Canvas, w: i32, h: i32, cfg: *const config.Config) void {
    cv.fillRect(0, 0, w, h, col(cfg.resizebar_back));
    const s = titlebar.shades(cfg.resizebar_back);
    const dim = col(s.dim);
    const light = col(s.light);
    const cw = titlebar.cornerWidth(w);
    cv.fillRect(0, 0, w, 1, dim);
    cv.fillRect(0, 1, w, 1, light);
    cv.fillRect(cw, 2, 1, h - 2, dim);
    cv.fillRect(cw + 1, 2, 1, h - 2, light);
    cv.fillRect(w - cw - 2, 2, 1, h - 2, dim);
    cv.fillRect(w - cw - 1, 2, 1, h - 2, light);
}
