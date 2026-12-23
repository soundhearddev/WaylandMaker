//! Window Maker's window frame: title bar, buttons and resize bar. The
//! numbers are those of Window Maker's framewin.c (new style, the default
//! `NewStyle = new`); texture.c and wrlib/color.c give the bevel colours
//! (framegeom.zig, the part without config and fonts).
//!
//! Nothing here draws: this tells the layout how much room the frame needs
//! and which parts a click hit. titlebar_scene.zig paints it.
//!
//! The frame of a window is, from the top: the title bar (`titleHeight`),
//! the client area (what `Window.target` is) and, on a floating window, the
//! resize bar (`resizebar_height`). The border (`border_width`) surrounds all of it.

const std = @import("std");
const types = @import("types.zig");
const config = @import("config.zig");
const gfx = @import("gfx.zig");
const g = @import("framegeom.zig");

pub const resizebar_height = g.resizebar_height;
pub const resizebar_corner = g.resizebar_corner;
pub const Box = g.Box;
pub const Parts = g.Parts;
pub const Part = g.Part;
pub const Shades = g.Shades;
pub const parts = g.parts;
pub const hit = g.hit;
pub const shades = g.shades;
pub const cornerWidth = g.cornerWidth;
pub const heightFor = g.heightFor;
pub const close_mask = g.close_mask;
pub const iconify_mask = g.iconify_mask;
pub const button_size = g.button_size;

/// Height of the text line of the title font (Window Maker's WMFontHeight).
pub fn fontHeight(cfg: *const config.Config) i32 {
    return gfx.measureText("Ag", cfg.font_window_title).h;
}

/// The height of a title bar with the configured font, whether titlebars
/// are shown or not (a cascade steps by it).
pub fn titleHeight(cfg: *const config.Config) i32 {
    return g.heightFor(fontHeight(cfg), cfg.title_clearance, cfg.title_min_height, cfg.title_max_height);
}

/// Does this window get a title bar now? Fullscreen windows and the DockApps
/// never do.
pub fn wantsTitlebar(cfg: *const config.Config, attrs: anytype, mode: types.Mode, role: types.Role) bool {
    return cfg.titlebar and role == .normal and mode != .fullscreen and !attrs.is("no_titlebar");
}

/// Pixels the frame adds above the client area.
pub fn top(cfg: *const config.Config, win: *const types.Window) i32 {
    if (!cfg.titlebar) return 0; // do not measure the font for nothing
    if (!wantsTitlebar(cfg, win.attrs, win.mode, win.role)) return 0;
    return titleHeight(cfg);
}

/// `top` for a window that is not in the model yet (`manage.initialSize`).
pub fn topFor(cfg: *const config.Config, attrs: anytype) i32 {
    if (!cfg.titlebar or attrs.is("no_titlebar")) return 0;
    return titleHeight(cfg);
}

/// Pixels the frame adds below the client area: Window Maker's resize bar, on
/// floating windows that can change their size.
pub fn bottom(cfg: *const config.Config, win: *const types.Window) i32 {
    if (!cfg.titlebar or !cfg.resizebar) return 0;
    if (win.mode != .floating or win.role != .normal) return 0;
    if (win.attrs.is("no_resizebar") or win.attrs.is("no_titlebar")) return 0;
    // A window that cannot change its size has no resize bar (WM: no WFLAGS resizable).
    if (win.min_w > 0 and win.min_w == win.max_w and win.min_h > 0 and win.min_h == win.max_h) return 0;
    return resizebar_height;
}
