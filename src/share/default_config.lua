-- wmaker-wl default configuration.

-- ---- layout -----------------------------------------------------------------
gap = 8                          -- between windows
outer_gap = 8                    -- between windows and the screen edge
default_column_width = 0.5       -- fraction of the usable width
width_presets = { 0.333, 0.5, 0.667, 1.0 }
width_step = 0.1
min_window_size = 120
center_focused_column = "on_overflow"   -- on_overflow | always | never
new_window = "new_column"               -- new_column | stack
window_layout = "classic"        -- classic: every window floats, as in Window Maker | scrolling: niri-style strip of columns
window_placement = "auto"        -- classic layout, where a new window opens: auto | smart | cascade | random | center | manual
classic_border = false           -- classic layout: false = no border at all (no floating colour), true = the border_* colours
grab_margin = 6                  -- pixels around title bar and resize bar that still grab them
focus_new_windows = true         -- a new window takes the keyboard focus (false: opens in the background)
-- ---- external monitors ------------------------------------------------------
output_order = "position"        -- position (left to right) | connection: order of focus_output_next/prev
monitor_settle_ms = 400          -- a change of the monitors counts after this many ms without another one
blank_after = 0                  -- seconds without input until the screens switch off (0: never); input wakes them, an idle inhibitor (video) keeps them on
-- ---- remote desktop (RDP), see docs/RDP.md ---------------------------------
rdp = false                      -- start the RDP service with the session (needs `wmaker-rdp --add-user NAME` once; toggle: bind "rdp_toggle")
rdp_port = 3389                  -- TCP port
rdp_address = "127.0.0.1"        -- 127.0.0.1: this machine only (use an SSH tunnel); "0.0.0.0" or a LAN address: the network
rdp_output = ""                  -- the output the remote side sees ("DP-1", ...); empty: the first
-- A monitor is named by its connector ("DP-1"), by "make model" or by a part
-- of its description; "*" means every monitor. The most specific rule wins.
--   monitor("DP-1", { primary = true, workspaces = 6, start_workspace = 1 })
--   monitor("HDMI-A-1", { workspace_names = { "TV", "", "Games" } })
--   monitor("eDP-1", { enabled = false })              -- ignore the laptop screen
--   monitor("*", { on_connect = "notify-send 'monitor connected'" })
-- Windows taken off a monitor that went away return when it comes back
-- (restore_windows = false turns that off). A rule can also set the video mode,
-- the scale and the place on the desk:
--   monitor("DP-2", { mode = "2560x1440@144", scale = 1.5, x = 0, y = 0 })
-- A profile runs a tool (kanshi, wlr-randr) when exactly this set of monitors is connected:
--   monitor_profile{ name = "docked", needs = { "eDP-1", "DP-1" },
--                    run = "kanshictl switch docked" }

-- ---- space and view -----------------------------------------------------------
strut_left = 0                   -- extra space kept free on each side of the work area
strut_right = 0
strut_top = 0
strut_bottom = 0
center_single_column = false     -- a lone column that does not fill the screen sits in the middle
maximize_follow = true           -- the view stays locked on a maximized column (maximize_column)
maximize_keep_focus = false      -- a new tiled window does not take the focus from a maximized window

-- ---- animations ---------------------------------------------------------------
-- A spring is "spring DAMPING_RATIO STIFFNESS EPSILON" (ratio 0.1 .. 10, 1 = no
-- overshoot; stiffness >= 1; epsilon 0.00001 .. 0.1: where it counts as arrived).
-- An easing is "CURVE DURATION_MS" with CURVE = linear | ease-out-quad |
-- ease-out-cubic | ease-out-expo. "off" turns that one animation off.
animations = true                -- false: everything jumps
anim_slowdown = 1.0              -- 2.0 = everything runs at half speed, 0.5 = twice as fast
anim_window_movement = "spring 1.0 1800 0.001"   -- a tiled window moves (scroll, a column opens/closes/resizes); niri: "spring 1.0 800 0.0001" (~0.33 s, here ~0.16 s)
anim_window_open = "ease-out-quad 80"            -- a new window is uncovered from its middle (was "ease-out-cubic 250"; niri: "ease-out-expo 150", abrupt; "off": it just appears)

-- ---- look -------------------------------------------------------------------
border_width = 2
border_focused = "#d8a657"
border_unfocused = "#3c3836"
border_floating = "#7daea3"
-- Window Maker's title bar (miniaturize button left, close button right) and resize bar
titlebar = true                  -- a title bar on every window (NoTitlebar in WMWindowAttributes: one application)
resizebar = true                 -- with titlebar: floating windows also get the 8 px resize bar (NoResizebar)
title_justify = "center"         -- left | center | right
title_clearance = 0              -- Window Maker's WindowTitleClearance
title_min_height = 0             -- WindowTitleMinHeight
title_max_height = 10000         -- WindowTitleMaxHeight
title_focused_back = "#000000"   -- FTitleBack
title_focused_text = "#ffffff"   -- FTitleColor
title_pfocused_back = "#666666"  -- PTitleBack (gray40): a window whose dialog has the focus
title_pfocused_text = "#ffffff"  -- PTitleColor
title_unfocused_back = "#aaaaaa" -- UTitleBack
title_unfocused_text = "#000000" -- UTitleColor
resizebar_back = "#aaaaaa"       -- ResizebarBack

-- ---- Dock, Clip and Drawers: the NeXT look ---------------------------------------
-- A tile is a diagonal gradient from `from` to `to`, framed by a two-line
-- bevel (light on top and left, dark below and right). `hot` is the tile
-- under the pointer. Themes (see the end of this file) set all of these.
tile_from = "#c6c2c6"            -- app, Clip and Drawer tiles
tile_to = "#9a969a"
tile_hot_from = "#dedade"        -- the same, under the pointer
tile_hot_to = "#aeaaae"
logo_from = "#5a5a62"            -- the first tile of the Dock ("WM") and the title bar of a placeholder icon
logo_to = "#1e1e24"
logo_text = "#ffffff"
tile_text = "#000000"            -- the workspace number and name in the Clip
bevel_light = "#ffffff"
bevel_dark = "#555555"
arrow = "#303030"                -- the Clip's workspace arrows and the Drawers' chevrons
arrow_hot = "#ffffff"            -- the arrow under the pointer

-- ---- fonts --------------------------------------------------------------------
-- Pango font descriptions: "Family [Style] Size". Applied on the next reload.
font_menu_title = "Sans Bold 9"    -- title bar of a menu (the menu is as high as its font)
font_menu = "Sans 9"               -- rows of a menu (about Window Maker's 12 px)
font_window_title = "Sans Bold 9"  -- title of a window (Window Maker's WindowTitleFont)
font_dock = "Sans 8"               -- the workspace name in the Clip
font_dock_logo = "Sans Bold 22"    -- the "WM" of the Dock's first tile
font_dock_number = "Sans Bold 20"  -- the workspace number in the Clip

-- ---- menus --------------------------------------------------------------------
menu_submenu_align = "right"       -- right | left: side of the parent a submenu opens on

-- ---- workspaces -------------------------------------------------------------
workspace_count = 4
workspace_wrap = true            -- workspace_next on the last one goes to the first
clip_scroll_workspaces = true    -- the mouse wheel over the Clip switches workspace
workspace_back_and_forth = false -- `workspace N` on the shown workspace goes back to the previous one
dynamic_workspaces = false       -- always one empty workspace at the end, empty ones behind it vanish
                                 -- (workspace_count is then the number that always exists)
-- Workspaces are modular: bind "workspace_add" / "workspace_remove_last" to grow and shrink the list
-- at run time, and `workspace 7` creates workspace 7 if it does not exist yet (up to 16).

-- ---- floating / mouse -------------------------------------------------------
drag_threshold = 24              -- px a tiled window is dragged before it floats (or is reordered)
tiled_drag = "float"             -- float | reorder: Super+LMB on a tiled window floats it, or moves it between/into columns
floating_size = 0.6              -- default size of a fresh floating window
window_snapping = false          -- drop a floating window on a screen edge / corner: it takes that half / quarter
snap_top_maximizes = false       -- true: the top edge maximizes instead of taking the top half
drag_maximized_window = "move"   -- move | restore_geometry | unmaximize | no_move
move_half_maximized_between_screens = false -- the same half again: on to the monitor on that side
alternative_half_maximized = false -- halves and quarters combine, asking again does not restore
snap_edge_detect = 1             -- px from an edge that count as on it
snap_corner_detect = 10          -- px from a corner that count as in it
mouse_mod = "Super"                -- Super+LMB moves, Super+RMB resizes
focus_follows_mouse = false
focus_follows_mouse_scroll = true -- with focus_follows_mouse: pointing at a window also scrolls the view to it
warp_mouse_to_focus = false      -- the pointer jumps into a window that got the focus by keyboard
prefer_no_csd = true             -- ask clients to leave out their own title bars

-- ---- programs ---------------------------------------------------------------
terminal = "alacritty"
launcher = "fuzzel"
browser = "firefox"

-- ---- WindowMaker compatibility (WMRootMenu, WMWindowAttributes, WMState) ------
enable_wmaker_compat = false

-- ---- startup (autostart) ---------------------------------------------------
-- `spawn_at_startup` is THE autostart: a list of programs started once when the
-- session comes up (never again on a reload). A string is split like a command
-- line (no shell), a table is the argv. A leading `~/` in an argument is expanded to $HOME.
-- For pipes or `&&` use `sh -c`:
--
--     spawn_at_startup = {
--         "mako",                                   -- notifications
--         "nm-applet --indicator",                  -- network
--         "foot -e htop",
--         { "swaybg", "-i", "/home/me/wall.png" },  -- argv, spaces are fine
--         { "sh", "-c", "wl-paste --watch cliphist store" },
--     }
--     table.insert(spawn_at_startup, "blueman-applet")   -- or add to it later
--
-- Order at start: `environment` is set, then (import_environment) D-Bus and
-- systemd --user learn about WAYLAND_DISPLAY & co, then the programs start.
-- A program that cannot be started is a warning in the log (`wmaker-wl --log info`).
spawn_at_startup = {}

-- Environment variables for every program wmaker-wl starts (and, with
-- import_environment, for D-Bus activated programs and systemd --user):
--     environment = { MOZ_ENABLE_WAYLAND = "1", QT_QPA_PLATFORM = "wayland" }
-- The keyboard layout is read from the XKB_DEFAULT_* variables when a keyboard
-- appears, so this is also where a German keyboard is set up:
--     environment = { XKB_DEFAULT_LAYOUT = "de", XKB_DEFAULT_OPTIONS = "caps:escape" }
--     environment = { XKB_DEFAULT_LAYOUT = "us,de", XKB_DEFAULT_OPTIONS = "grp:alt_shift_toggle" }
environment = {}

-- Tell D-Bus / systemd --user about WAYLAND_DISPLAY, XDG_CURRENT_DESKTOP & co at
-- start. Portals, notification daemons and user services need it.
import_environment = true

-- ---- dock apps ----------------------------------------------------------------
-- DockApps are programs that put themselves into the Dock (app_id
-- `dockapp:<name>`): start them with `spawn_at_startup` above, from a menu
-- or by hand -- no list to maintain. Dock and Clip contents are Window
-- Maker's own WMState property list: wmaker-wl saves it itself in
-- $XDG_STATE_HOME/wmaker-wl/WMState and, if enable_wmaker_compat = true,
-- reads ~/GNUstep/Defaults/WMState (entries with `AutoLaunch = Yes` are
-- started once at session start). Neither file needs to exist.
enable_dockapps = true

-- ---- Themes and includes ------------------------------------------------------
-- `theme("NAME")` reads Themes/NAME.lua (next to this file, or in
-- /usr/share/wmaker-wl/Themes): every colour (borders, Dock, Clip), the fonts,
-- the border width and the gaps -- and nothing else. A theme runs with an
-- empty environment, so it cannot bind a key or start a program. Shipped:
-- next (grey, the Window Maker look), gruvbox, nord, graphite.
-- Reload (Super+Shift+r) to see a new theme; single options after the theme()
-- line win over it.
-- `include("FILE")` runs any other file at that point (relative to this
-- file); lines after it override it, lines before it are overridden.
-- theme("nord")
-- include("local.lua")

-- ---- Keyboard ---------------------------------------------------------------
-- Bindings are translated with the layout that is active when a key is
-- pressed. To make `Super+q` mean the same physical key after switching between
-- layouts (e.g. us <-> de), pin them to one: 0 = the first layout of your
-- keyboard, 1 = the second, ... ("current" = follow the active layout.)
-- Keys can be written as characters: `bind("Super+ü", ...)`.
bind_layout = "current"
-- Auto-repeat of held keys. It is what clients get, and wmaker-wl repeats the
-- binds that make sense to repeat (focus, move, scroll, widen/narrow, float_move,
-- float_resize and the volume / brightness keys) the same way. repeat_rate = 0 turns it off.
repeat_rate = 25                 -- keys per second
repeat_delay = 600               -- ms until it starts
tap_to_click = true              -- touchpad: a tap is a click (and tap-and-drag drags)
natural_scroll = false           -- true: the page follows the fingers
disable_while_typing = true      -- touchpad: ignore the pointer while typing
accel_speed = 0                  -- pointer speed, -100 .. 100 (percent; 0 = libinput's default)
accel_profile = "default"        -- "flat" (1:1) | "adaptive" | "default" (what libinput chose)
click_method = "default"         -- touchpad: "button_areas" | "clickfinger" | "default"
left_handed = false              -- swap the left and the right button
repeat_binds = true              -- false: a bind fires once per press, however long it is held
-- The same settings for single devices. A device is named by part of its name
-- (see `libinput list-devices`), by its USB id `vvvv:pppp`, or `*`; `type` is
-- "touchpad" or "mouse"; `enabled = false` turns the device off. Rules apply in
-- order, a later one wins, and what a rule leaves out stays as set above.
--   pointer("TouchPad", { tap_to_click = true, natural_scroll = true })
--   pointer("046d:c52b", { accel_profile = "flat", accel_speed = -20 })
--   pointer("*", { type = "mouse", natural_scroll = false })
--   pointer("Logitech", { left_handed = true })

-- The keymap of the keyboards. Empty = not set: then XKB_DEFAULT_LAYOUT & co,
-- then the system's own setting (/etc/default/keyboard, 00-keyboard.conf,
-- vconsole.conf, a de_* locale), then us.
--     keyboard_layout = "de"                      -- QWERTZ
--     keyboard_variant = "nodeadkeys"
--     keyboard_options = "caps:escape"
--     keyboard_layout = "us,de"; keyboard_options = "grp:alt_shift_toggle"
keyboard_layout = ""
keyboard_variant = ""
keyboard_model = ""
keyboard_options = ""

-- ---- Dock and Clip ----------------------------------------------------------
-- The Dock is Window Maker's column of tiles (dock_size, 64 px by default) on a screen edge (a logo
-- tile, then the entries of WMState). The Clip is
-- the tile with the workspace number and two arrows (upper right: next
-- workspace, lower left: previous), plus the Clip entries of the current
-- workspace. Both are drawn on the first output.
--
-- Precedence: wmaker-wl also remembers what you change with the mouse (move
-- the Dock/Clip, "Keep on Top", Collapsed, ...) in
-- $XDG_STATE_HOME/wmaker-wl/WMState. An option you write in YOUR config.lua
-- (dock_edge, dock_offset, dock_on_top, dock_auto_raise, clip_corner,
-- clip_on_top, clip_collapsed, clip_auto_collapse, clip_auto_raise) always
-- wins over that saved state. An option you leave out takes the saved value
-- (or the default below if nothing was saved yet). The lines below are only
-- the defaults: they do not count as "written by you".
dock_enabled = true
dock_size = 64                   -- px per tile (16..256); the icon inside is 3/4 of it
dock_edge = "right"                -- left | right
dock_offset = 0                  -- px from the top of the screen
dock_on_top = true               -- false: below the windows (the Dock menu changes it at run time)
dock_auto_raise = false          -- with dock_on_top = false: up while the pointer is on it
dock_reserve_space = true        -- keep tiled windows out from under the Dock
dock_single_click = false        -- launch with one click (default: double click, like Window Maker)
dock_save_state = true           -- remember moved/added/removed tiles
clip_enabled = true
clip_corner = "top_left"           -- top_left | top_right | bottom_left | bottom_right
clip_on_top = true
clip_collapsed = false           -- only the workspace tile, without its launchers
clip_auto_collapse = false       -- fold up when the pointer leaves, unfold when it returns
clip_auto_raise = false          -- with clip_on_top = false: up while the pointer is on it
iconify_style = "twist"          -- minimize / restore: an outline flies between the window and its Dock tile: "zoom", "twist", "flip", "random" or "none" (Window Maker's IconificationStyle)
mini_dock = true                 -- every minimized window gets a tile in the Dock (a click brings it back)
-- Names shown in the Clip and in the workspace menu, one per workspace, in
-- order. An empty entry means "no name". Without this line the names stored
-- in Window Maker's WMState are used (if enable_wmaker_compat is on).
-- workspace_names = { "Main", "Web", "Code", "Mail" }

-- ---- key bindings -----------------------------------------------------------
-- Syntax: bind("Mod+Mod+Key", "command [arguments]")
-- Key names are xkbcommon keysym names and follow your active layout.
--
-- `spawn <program> [args...]` splits its argument on whitespace (with
-- "double quoted" pieces) and execs it directly -- no shell involved, so
-- no $VARS, ~, pipes, or &&. Use it for a plain program + flags.
--
-- `shell <anything>` (aliases: `exec`, `shexec`) hands the rest of the
-- line to `/bin/sh -c` verbatim, exactly like the root menu's SHEXEC
-- entries and `spawn_at_startup`. This is the general "run any command
-- on any key" escape hatch: pipes, &&/||, ~ and $VAR expansion, globs,
-- backgrounding with a trailing &, and chaining several programs on one
-- key all work, because the shell -- not wmaker-wl -- parses the line.
--
--     bind("Super+p", [[shell grim -g "$(slurp)" ~/Pictures/shot.png]])
--     bind("Super+l", "shell swaylock -f || pkill swaylock")
--     bind("Super+m", "shell playerctl play-pause &")
--     bind("Super+Shift+s", [[shell notify-send "$(date)" && pkill -RTMIN+8 waybar]])
--
-- (Lua long brackets [[ ... ]] need no escaping for the quotes inside.)

-- programs
bind("Super+Return", "spawn_terminal")
bind("Super+a", "spawn_launcher")
bind("Super+b", "spawn_browser")

-- A list of all key bindings in a terminal (the same as `wmaker-wl --binds | less`).
-- It uses $TERMINAL if that is set (any terminal that takes `-e`), else alacritty.
bind("Super+slash", "shell ${TERMINAL:-alacritty} -e sh -c 'wmaker-wl --binds | less'")
bind("Super+F1", "shell ${TERMINAL:-alacritty} -e sh -c 'wmaker-wl --binds | less'")

-- sound, brightness, media player. A key without a modifier is fine. Volume and
-- brightness repeat while held (repeat_binds). wpctl (PipeWire) first, pactl
-- (PulseAudio) as the fallback; brightnessctl first, then light.
bind("XF86AudioRaiseVolume", [[shell wpctl set-volume -l 1.0 @DEFAULT_AUDIO_SINK@ 5%+ || pactl set-sink-volume @DEFAULT_SINK@ +5%]])
bind("XF86AudioLowerVolume", [[shell wpctl set-volume @DEFAULT_AUDIO_SINK@ 5%- || pactl set-sink-volume @DEFAULT_SINK@ -5%]])
bind("XF86AudioMute", [[shell wpctl set-mute @DEFAULT_AUDIO_SINK@ toggle || pactl set-sink-mute @DEFAULT_SINK@ toggle]])
bind("XF86AudioMicMute", [[shell wpctl set-mute @DEFAULT_AUDIO_SOURCE@ toggle || pactl set-source-mute @DEFAULT_SOURCE@ toggle]])
bind("XF86MonBrightnessUp", "shell brightnessctl set 5%+ || light -A 5")
bind("XF86MonBrightnessDown", "shell brightnessctl set 5%- || light -U 5")
bind("XF86AudioPlay", "shell playerctl play-pause")
bind("XF86AudioPause", "shell playerctl pause")
bind("XF86AudioStop", "shell playerctl stop")
bind("XF86AudioNext", "shell playerctl next")
bind("XF86AudioPrev", "shell playerctl previous")
-- The same on a keyboard without those keys:
bind("Super+F11", [[shell wpctl set-volume @DEFAULT_AUDIO_SINK@ 5%- || pactl set-sink-volume @DEFAULT_SINK@ -5%]])
bind("Super+F12", [[shell wpctl set-volume -l 1.0 @DEFAULT_AUDIO_SINK@ 5%+ || pactl set-sink-volume @DEFAULT_SINK@ +5%]])
bind("Super+F10", [[shell wpctl set-mute @DEFAULT_AUDIO_SINK@ toggle || pactl set-sink-mute @DEFAULT_SINK@ toggle]])

-- session / window
bind("Super+q", "close")
bind("Super+Shift+e", "exit")
bind("Super+Shift+r", "reload_config")   -- re-read config.lua (same as pkill -HUP wmaker-wl)
bind("Menu", "menu_root")                      -- the root menu at the pointer (right click on the desktop)
-- bind("Super+Ctrl+l", "blank_screen")  -- switch the screens off now (input wakes them; see blank_after)
bind("Super+Menu", "menu_windows")              -- the window list (middle click on the desktop)
bind("Super+t", "toggle_floating", { layout = "scrolling" })
bind("Super+f", "toggle_fullscreen")
bind("Super+d", "maximize_column", { layout = "scrolling" })   -- fills the work area, others are pushed aside
bind("Super+Shift+f", "maximize_column", { layout = "scrolling" })
-- Which layout a key is for: `bind(keys, command, { layout = "scrolling" })` is only active with
-- window_layout = "scrolling", `{ layout = "classic" }` only with "classic"; without the table it is
-- active in both. The same key can be bound once per layout. (`unbind(keys, { layout = ... })` takes
-- one layout away.) Everything that moves columns is for the scrolling layout; Window Maker's
-- maximizing and shading is for the classic one, on the arrow keys the strip uses for focus.
bind("Super+Up", "maximize_window", { layout = "classic" })          -- the whole work area; the same key again: back
bind("Super+Left", "maximize_left_half", { layout = "classic" })
bind("Super+Right", "maximize_right_half", { layout = "classic" })
bind("Super+Down", "maximize_bottom_half", { layout = "classic" })
bind("Super+Shift+Up", "maximize_top_half", { layout = "classic" })
bind("Super+Shift+Down", "maximize_vertical", { layout = "classic" })
bind("Super+Shift+Left", "maximize_horizontal", { layout = "classic" })
bind("Super+s", "shade_window", { layout = "classic" })              -- roll up to the title bar
-- More of Window Maker's "other maximization" (none is bound in Window Maker itself):
-- bind("Super+Ctrl+y", "maximize_top_left", { layout = "classic" })     bind("Super+Ctrl+u", "maximize_top_right", { layout = "classic" })
-- bind("Super+Ctrl+i", "maximize_bottom_left", { layout = "classic" })  bind("Super+Ctrl+o", "maximize_bottom_right", { layout = "classic" })

-- focus
bind("Super+h", "focus_left", { layout = "scrolling" })
bind("Super+l", "focus_right", { layout = "scrolling" })
bind("Super+j", "focus_down", { layout = "scrolling" })
bind("Super+k", "focus_up", { layout = "scrolling" })
bind("Super+Left", "focus_left", { layout = "scrolling" })
bind("Super+Right", "focus_right", { layout = "scrolling" })
bind("Super+Down", "focus_down", { layout = "scrolling" })
bind("Super+Up", "focus_up", { layout = "scrolling" })
bind("Super+Home", "focus_first_column", { layout = "scrolling" })
bind("Super+End", "focus_last_column", { layout = "scrolling" })
bind("Super+Tab", "focus_previous")
bind("Super+space", "focus_toggle_floating", { layout = "scrolling" })

-- move
bind("Super+Shift+h", "move_column_left", { layout = "scrolling" })
bind("Super+Shift+l", "move_column_right", { layout = "scrolling" })
bind("Super+Shift+j", "move_window_down", { layout = "scrolling" })
bind("Super+Shift+k", "move_window_up", { layout = "scrolling" })
bind("Super+Shift+Left", "move_column_left", { layout = "scrolling" })
bind("Super+Shift+Right", "move_column_right", { layout = "scrolling" })
bind("Super+Shift+Down", "move_window_down", { layout = "scrolling" })
bind("Super+Shift+Up", "move_window_up", { layout = "scrolling" })
bind("Super+Shift+Home", "move_column_first", { layout = "scrolling" })
bind("Super+Shift+End", "move_column_last", { layout = "scrolling" })
bind("Super+comma", "consume_left", { layout = "scrolling" })
bind("Super+period", "expel_right", { layout = "scrolling" })

-- scrolling
bind("Super+bracketleft", "scroll_left", { layout = "scrolling" })
bind("Super+bracketright", "scroll_right", { layout = "scrolling" })
bind("Super+c", "center_column", { layout = "scrolling" })

-- column width
bind("Super+r", "cycle_column_width", { layout = "scrolling" })
bind("Super+minus", "narrow_column", { layout = "scrolling" })
bind("Super+equal", "widen_column", { layout = "scrolling" })

-- floating: nudge / resize with the keyboard
-- Minimize (Window Maker's miniaturize / hide). A minimized window leaves the
-- strip of columns, gets a tile (its application's icon) in the Dock and shows
-- in the Windows menu as (title); click the tile, choose it in the menu, or
-- press Super+Shift+n, to bring it back.
bind("Super+n", "minimize")
bind("Super+Shift+n", "restore")
bind("Super+Ctrl+n", "show_all")
bind("Super+o", "hide_others")
bind("Super+Shift+m", "toggle_mini_dock")    -- Dock tiles of minimized windows on / off

-- Several monitors: Super+Alt+Left/Right works on the previous/next output,
-- with Shift it takes the focused window along.
bind("Super+Alt+Left", "focus_output_prev")
bind("Super+Alt+Right", "focus_output_next")
bind("Super+Alt+Shift+Left", "move_to_output_prev")
bind("Super+Alt+Shift+Right", "move_to_output_next")

bind("Super+Ctrl+Left", "float_move -40 0")
bind("Super+Ctrl+Right", "float_move 40 0")
bind("Super+Ctrl+Up", "float_move 0 -40")
bind("Super+Ctrl+Down", "float_move 0 40")
bind("Super+Ctrl+Shift+Left", "float_resize -40 0")
bind("Super+Ctrl+Shift+Right", "float_resize 40 0")
bind("Super+Ctrl+Shift+Up", "float_resize 0 -40")
bind("Super+Ctrl+Shift+Down", "float_resize 0 40")

-- workspaces
bind("Super+1", "workspace 1")
bind("Super+2", "workspace 2")
bind("Super+3", "workspace 3")
bind("Super+4", "workspace 4")
bind("Super+Shift+1", "move_to_workspace 1")
bind("Super+Shift+2", "move_to_workspace 2")
bind("Super+Shift+3", "move_to_workspace 3")
bind("Super+Shift+4", "move_to_workspace 4")
bind("Super+Page_Down", "workspace_next")
bind("Super+Page_Up", "workspace_prev")
bind("Super+grave", "workspace_last")                       -- back to the previous workspace
bind("Super+Shift+Page_Down", "move_to_workspace_next")     -- takes the window along
bind("Super+Shift+Page_Up", "move_to_workspace_prev")
-- bind("Super+Ctrl+Page_Down", "workspace_add")            -- modular workspaces
-- bind("Super+Ctrl+Page_Up", "workspace_remove_last")
-- at the end of a column, go on to the next/previous workspace / output
-- bind("Super+Ctrl+j", "focus_window_or_workspace_down")
-- bind("Super+Ctrl+k", "focus_window_or_workspace_up")
-- bind("Super+Ctrl+h", "focus_column_or_output_left")
-- bind("Super+Ctrl+l", "focus_column_or_output_right")
-- bind("Super+Ctrl+r", "set_column_width 50%")

-- or:
-- workspace_count = 9
-- for i = 5, 9 do
--     bind("Super+" .. i, "workspace " .. i)
--     bind("Super+Shift+" .. i, "move_to_workspace " .. i)
-- end

-- Own variables are fine. Any name that is not an option is yours
-- 
--     local accent = "#d8a657"        -- `local` is the tidy way
--     my_term = "foot"                -- a global works as well
--     border_focused = accent
--
-- Every option can be read before you change it, so you can build on it:
--
--     gap = gap + 2
--     table.insert(width_presets, 0.25)
--     if os.getenv("HOSTNAME") == "laptop" then workspace_count = 2 end
--
-- A key can run a Lua function instead of a command. Inside it, run("...")
-- takes the same text as a bind (run("workspace 2")), spawn("foot -e htop")
-- starts a program and shell("a | b") runs a line through /bin/sh:
--
--     local n = 0
--     bind("Super+F5", function()
--         n = n + 1
--         if n % 2 == 1 then run("workspace 2") else run("workspace 1") end
--         shell("notify-send 'toggled " .. n .. " times'")
--     end)