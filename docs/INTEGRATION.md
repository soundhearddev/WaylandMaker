# Window Maker integration

The goal is a window manager that behaves like Window Maker where that makes sense on Wayland: the root
menu, the Dock and Clip, DockApps, per-application attributes, and the familiar files. This page says what
is taken over, what is implemented, and what is not.


## Files

| File | Module | Notes |
|---|---|---|
| any property list | `plist.zig` | Window Maker / GNUstep format: comments, escapes, data, line numbers in errors |
| `RootMenu` / `WMRootMenu` | `wm_menu.zig` | property-list and text (`menu`) format, nested menus, `SHORTCUT` |
| `WMWindowAttributes` | `wm_attr.zig` | all 30 attributes are parsed; resolution follows Window Maker |
| `WMState` | `dockapp.zig` | Dock, Clip, Drawers, workspace names; see [DOCKAPPS.md](DOCKAPPS.md) |
| `autostart` | `main.zig` | one shell script, run once at session start |

Search order and the broken-file behaviour are in `wm_files.zig`: `~/.config/wmaker-wl/` first, then
`~/GNUstep` (or `$WMAKER_USER_ROOT`) when `enable_wmaker_compat = true`. wmaker-wl never writes to
`~/GNUstep`; it saves its own `WMState` under `$XDG_STATE_HOME`. A broken file is skipped with a message
that includes the line number; the session still starts.

## Root menu

A right click on the empty desktop opens the root menu, a middle click opens the window list. Submenus
cascade, rows highlight under the pointer, and the keyboard works: Up/Down (Tab/Shift+Tab) step over the
rows, Right opens a submenu and lights its first row, Enter or Space opens or runs the lit row, Left closes
one level, Esc closes all, Home/End/PageUp/PageDown jump, and a letter or digit jumps to the next row that
starts with it. Pressing the button on the desktop, moving to a row and letting go chooses that row, as in
Window Maker. `SHORTCUT` text is shown right-aligned.

`SEPARATOR` (not in Window Maker) draws a line between two groups: `("-", SEPARATOR)` or `"-" SEPARATOR`.

Menus are as high as their fonts (`font_menu`, `font_menu_title`; default `Sans 9`, about Window Maker's
12 px): a row is the text height plus 4 px, the title bar plus 6 px, the margins follow. They are drawn at the
whole-number scale of the output they open on, so they are sharp on a scaled output.

An `OPEN_MENU` directory is read when its row is first shown, not when the menu opens, so opening the root
menu never touches the disk and a listing is never stale.

To catch clicks on the empty desktop, there is one transparent, output-sized shell surface per output.
Windows are stacked above it and keep their own clicks. A left click on it closes an open menu.

Entries that work: `EXEC`, `SHEXEC` (through `/bin/sh -c`), `OPEN_MENU`, `WORKSPACE_MENU`,
`WINDOWS_MENU` (both built from the live model), `EXIT`, `REFRESH`, `SHOW_ALL`, `HIDE_OTHERS`,
workspace next/previous, `SHUTDOWN`, `INFO_PANEL`, `LEGAL_PANEL`.

Shown disabled because there is nothing behind them yet: `RESTART`, `SAVE_SESSION`, `CLEAR_SESSION`,
`ARRANGE_ICONS`.

## Window attributes

Only some attributes have an effect. The others are parsed and ignored.

| Attribute | Effect |
|---|---|
| `StartWorkspace` | the window opens on this workspace (1-based number) |
| `Omnipresent` | floating, follows the user to every workspace |
| `KeepOnTop` | floating |
| `StartMaximized` | the new column fills the work area |
| `NoBorder` | no border; the slot is all content |
| `Unfocusable` | never takes keyboard focus |
| `Floating` | wmaker-wl's own addition: `Yes` floats the window, `No` tiles it |

`NoTitlebar` and `NoResizebar` take the title bar and the resize bar off one application (they only matter with
`titlebar = true`). `NoCloseButton` and `NoMiniaturizeButton` have no effect yet, and neither have the application
icon attributes (`Icon`, `NoAppIcon`, ...), because Dock tiles are not made from arbitrary windows.

## What the compositor serves

wmaker-wl is the compositor, so there is no separate window manager protocol. It serves `wl_compositor`,
`wl_subcompositor`, `wl_shm`, `wl_data_device_manager`, primary selection, `wl_seat`, `wl_output`,
`xdg_wm_base`, `xdg-decoration` (server side: it draws only the border), `xdg-output`, `viewporter`,
`single-pixel-buffer`, `linux-dmabuf` (and direct scanout of a fullscreen client through it),
`cursor-shape-v1` and `wlr-layer-shell` (panels, launchers, wallpapers and notification daemons; see
`src/layer.zig`).

Not served yet: `ext-session-lock`, idle notify and inhibit, `xdg-activation`,
foreign-toplevel, screencopy, `wlr-output-management`, pointer constraints. See
[TODO wlroots.md](TODO%20wlroots.md) for the order.

## Differences that stay

Some Window Maker ideas do not carry over:

- `WM_CLASS`, dragging a window's app icon onto the Dock, and X11 DockApps. Docking works through
  `app_id` instead, and DockApps are Wayland clients that tag themselves (see [DOCKAPPS.md](DOCKAPPS.md)).
  wlmaker's own DockApps (`wlmclock`, `wlmbattery`) would need a separate interface.
- Desktop icons and the icon yard, since windows live in columns.
- Most of WPrefs' X11-specific options (dithering, backing store, opaque move).

## Not done

- **Title bars**: done (`titlebar`, see [TITLEBAR.md](TITLEBAR.md)). Missing: the window menu, shading, `NoCloseButton`, `NoMiniaturizeButton`.
- **Themes** for menus and title bars (Dock, Clip, borders and fonts are themed, see [THEMES.md](THEMES.md)), and Window Maker's `~/GNUstep/Defaults/WindowMaker` keys
  (`FTitleBack`, `UTitleBack`, `MenuTitleBack`, ...). What exists now are `theme("NAME")` files that set
  colours, border width and gaps.
- **Sessions** (`SAVE_SESSION`).