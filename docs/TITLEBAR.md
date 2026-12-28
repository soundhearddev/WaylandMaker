# Window layout and title bars

## `window_layout`

| Value | What it is |
|---|---|
| `"classic"` (default config) | Every window floats, like in Window Maker. `window_placement` says where a new one opens. `toggle_floating` and tiling commands do nothing. |
| `"scrolling"` | The niri-style strip of columns. Dialogs and windows of fixed size still float. |

Changing it and reloading (`SIGHUP`, `reload_config`) moves the open windows: those the classic layout floated go
back into the strip (their old column and width, if the column still exists); windows that float for another
reason (a rule, a dialog, floated by hand) stay floating. A window minimized meanwhile is placed by the layout of
the moment it is restored.

`window_placement` (classic layout only) is Window Maker's `WindowPlacement` (`placement.c`): `auto` (the middle if
nothing lies there, else the first free place, else cascade), `smart` (least overlap), `cascade` (a title bar's
height lower and to the right each time), `random`, `center`, `manual`.

With `manual` a new window follows the pointer, its frame's top left corner at the tip. A click (any button) puts it
there; neither that press nor its release reaches a program. Escape puts it where `auto` would have, on the monitor
where it opened. Dialogs and windows a rule floats are not asked about, and a window that opens while another one is
being placed is placed like `auto` (`placing.zig`).

## `titlebar`

A port of Window Maker's `framewin.c`, new style (`TitleBarStyle = new`), so numbers and look are Window Maker's:

- title bar height = font height + (`title_clearance` + 4) * 2, between `title_min_height` and `title_max_height`;
- miniaturize button left (needs a window at least 4 title bars wide), close button right (2 wide), square, as high
  as the title bar; the close button's last column lies under the frame, as in Window Maker;
- solid textures with Window Maker's bevel: light 1.6 x and dim 0.5 x the colour's HSV value, black gets fixed greys;
- colours: focused `title_focused_*` (black / white), the window whose dialog has the focus `title_pfocused_*`
  (gray40 / white), unfocused `title_unfocused_*` (#aaaaaa / black); font `font_window_title`; `title_justify`;
  a title that is too long ends in `...`;
- resize bar (`resizebar`): 8 px below floating windows, corner handles 28 px wide (less on narrow windows), the middle
  changes only the height; tiled windows have none;
- the border (`border_*`) goes around the whole frame; in the classic layout there is none unless
  `classic_border = true` (the title bar is the frame, and no colour marks a window as floating).

## Window menu, maximizing, shade

A right click on a title bar (or on one of its buttons) opens Window Maker's window menu (`winmenu.zig`):
Maximize / Unmaximize, Other maximization > (Vertical, Horizontal, Left half, Right half, Top half, Bottom half, the
four corners, Central, Tiled), Miniaturize, Shade / Unshade, Hide, Move To > (the workspaces of the output), Options > Keep on top, Keep at bottom, Omnipresent,
Close, Kill (a submenu asks first; it closes the program's connection, for one that hangs). Rows that make no sense for the window are greyed out (a tiled window has no halves and no shade).

Maximizing a floating window takes part of the work area for its whole frame (`maxgeom.zig`, Window Maker's
`MAX_VERTICAL`, `MAX_LEFTHALF`, ...); choosing the same kind again goes back to where the window was; moving or
resizing it by hand forgets that. A tiled window's Maximize is `maximize_column`. A maximized window that moves to
another monitor or workspace of another monitor takes the same share there.

- **Central** puts the window, at the size it had before, in the middle of the work area (shrunk if it does not fit).
- **Tiled** (Window Maker's MAXIMUS) grows the window up to the floating windows around it: first up and down, then
  left and right. Windows that already lie on it limit nothing. Unlike Window Maker, going from "Tiled" to another
  kind and back does not return to the tiled frame by itself.

| Option (default) | Window Maker | What it does |
|---|---|---|
| `drag_maximized_window` (`"move"`) | `DragMaximizedWindow` | dragging a maximized window: `move` (stays maximized), `restore_geometry` (old size, under the pointer), `unmaximize` (keeps the size), `no_move` |
| `move_half_maximized_between_screens` (`false`) | `MoveHalfMaximizedWindowsBetweenScreens` | the same half again moves the window to the monitor on that side, as the opposite half |
| `alternative_half_maximized` (`false`) | `AlternativeHalfMaximized` | the same kind again does not restore (except Maximize); left + right half give the whole area, two quarters of one side give that half |

Shade rolls a floating window up to its title bar (the client is hidden, it keeps its size). A double click on the
title bar does it, as in Window Maker; on a tiled window a double click maximizes its column instead.

The same operations as commands for `bind(...)` (none bound by default, as in Window Maker; see the commented
examples in `default_config.lua`): `maximize_window`, `maximize_vertical`, `maximize_horizontal`,
`maximize_left_half`, `maximize_right_half`, `maximize_top_half`, `maximize_bottom_half`, `maximize_top_left`,
`maximize_top_right`, `maximize_bottom_left`, `maximize_bottom_right`, `maximize_central`, `maximize_tiled`, `shade_window`.

With `window_snapping = true` (Window Maker's `WindowSnapping`, off by default) a floating window that is dropped with
the pointer on a screen edge takes that half of the work area, in a corner that quarter; an outline shows it while you
drag. `snap_top_maximizes` makes the top edge maximize; `snap_edge_detect` (1) and `snap_corner_detect` (10) say how
near counts. "Unmaximize" or the same maximize key brings the window back to where the drag began.

Mouse: drag the title bar to move (a tiled window floats after `drag_threshold`, or is reordered with
`tiled_drag = "reorder"`); a double click shades a floating window and maximizes the column of a tiled one; a middle click opens the window list; the wheel shades (up) and unshades (down) a floating window; the buttons act when released over
the button they were pressed on, and are drawn pushed in meanwhile; the resize bar resizes.

The bars are thin, so a press up to `grab_margin` pixels (default 6) beside one still grabs it, and the resize
cursor shows there too.

`NoTitlebar` and `NoResizebar` in WMWindowAttributes turn the parts off for one application. Fullscreen windows and
DockApps have no frame.

Not in the window menu: Resize/Move, Select, Attributes..., Launch.

`NoTitlebar`, `NoResizebar`, `NoCloseButton`, `NoMiniaturizeButton` (and `NoMiniaturizable`) work.

Not done: the `old` and `next` styles, gradient textures, `manual`
placement, snapping to the screen edge, a wlprefs page (see [TODO.md](TODO.md)).
