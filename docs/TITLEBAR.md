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
height lower and to the right each time), `random`, `center`. `manual` is not ported.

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
- the border (`border_*`) goes around the whole frame.

Mouse: drag the title bar to move (a tiled window floats after `drag_threshold`, or is reordered with
`tiled_drag = "reorder"`); a double click maximizes the column of a tiled window; the buttons act when released over
the button they were pressed on, and are drawn pushed in meanwhile; the resize bar resizes.

`NoTitlebar` and `NoResizebar` in WMWindowAttributes turn the parts off for one application. Fullscreen windows and
DockApps have no frame.

Not done: the window menu, shading, `NoCloseButton` / `NoMiniaturizeButton`, the `old` and `next` styles, gradient
textures, `manual` placement, a wlprefs page (see [TODO.md](TODO.md)).
