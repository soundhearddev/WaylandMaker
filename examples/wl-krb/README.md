# wl-krb

Kerberos 5 ticket DockApp for wmaker-wl (Zig 0.16.0), built like wl-battery / wl-clock.

The tile shows how long the ticket-granting ticket (TGT) still lives. **The menu is wmaker-wl's own**: a
right click on the tile opens the compositor's tile menu, and wl-krb supplies the rows above its entries
(`~/.config/wmaker-wl/dockapp-menus/<name>.menu`, see docs/DOCKAPPS.md). The compositor reads that file each
time the menu opens; wl-krb rewrites it whenever something changes.

```
alice@EXAMPLE.ORG                        (click: klist in a terminal)
Valid until 14:13  (7:42 left)
Renewable until 12/05 08:20
Service tickets (5)  >                   (submenu with expiry times)
------------------------
Renew ticket                             (only if renewable and still valid)
Get new ticket ...                       (kinit in a terminal)
Destroy tickets                          (kdestroy)
------------------------
[x] Renew automatically
Refresh
 ... followed by wmaker-wl's standard entries (Show, Keep Icon, Kill, ...)
```

* **Left click** on the tile: renew now (or just re-read the tickets if there is nothing to renew).
  **Middle click**: re-read. The right click belongs to the compositor.
* Every menu entry runs `wl-krb --action NAME` (renew, new, destroy, refresh, auto). It runs your own
  `kinit` / `kdestroy`, **writes to the log**, shows the result as a **notification** (`notify-send`, if
  installed) and signals the running wl-krb (`SIGUSR1` = re-read, `SIGUSR2` = toggle auto-renew), so the tile
  follows at once.
* **Renew automatically** (menu checkbox or `--auto-renew`): when less than `--renew-before` minutes
  (default 30) are left, wl-krb runs `kinit -R` itself. If that fails, the message shows up as a menu row and
  the next try is five minutes later.
* The tickets are read by running `klist` (MIT Kerberos, started with `LC_ALL=C`) and parsing its output: any
  ccache type (FILE, KCM, KEYRING, DIR); every 20 s (`-i`) and on `SIGUSR1`. No Kerberos is linked in.
* Tile colours: black time = valid, orange = under 15 min, red = expired; the bar is what is left of the lifetime.

The tile's name is the `app_id` suffix (`dockapp:<name>`, default `wl-krb`); the menu file has the same name.
"Keep Icon" saves the command `<name>`, so name the program the same.

## Log: see what happens

Everything goes to stderr **and** to this file:

    ~/.local/state/wl-krb/wl-krb.log        (or $XDG_STATE_HOME/wl-krb/wl-krb.log)
    tail -f ~/.local/state/wl-krb/wl-krb.log

`daemon` lines come from the DockApp, `action` lines from the menu entries (the compositor starts those and
nobody sees their stderr, hence the log). `-v` adds DEBUG lines. Example:

    22:00:00 daemon INFO  start: name=wl-krb interval=30s auto-renew=off exe=/.../wl-krb
    22:00:00 daemon INFO  menu file: ~/.config/wmaker-wl/dockapp-menus/wl-krb.menu
    22:00:00 daemon INFO  window configured: tile 64x64, app_id dockapp:wl-krb
    22:00:00 daemon INFO  tickets: alice@REALM cache=KCM:1000 state=valid left=7:41 renewable=yes service-tickets=2
    22:00:00 daemon INFO  menu file written: ... (right click the tile to see it)
    22:00:02 action INFO  menu entry 'renew' started
    22:00:02 action INFO  running: kinit -R
    22:00:02 action INFO  result: Renew ticket: Valid until 05:41  (7:41 left)
    22:00:02 daemon INFO  SIGUSR1 (from the menu): reading the tickets now

What typical problems look like: `no wl_seat` = clicks on the tile do not arrive; `cannot write the menu file` =
the right click shows no wl-krb rows; `cannot run klist` = `klist` is not in PATH; `no running 'wl-krb' found` =
the menu action ran, but the DockApp is not running under that name.

## The picture

Put your PNG here, replacing the existing file:

    examples/wl-krb/data/icon.png

then rebuild (`zig build`). The picture is built into the program: no setting, no search paths, nothing at run
time. Any size works (with transparency); it is fitted into the upper part of the tile, the time field and the
bar sit below it. A 48x48 NeXT-style icon fits well. The `icon.png` that ships is only a plain placeholder key.
The same file is the launcher icon (`share/icons/hicolor/64x64/apps/wl-krb.png`).

The font is built in as well (`data/font.ttf`: Liberation Sans Bold cut down to ASCII, 9 KB, SIL OFL, see
`data/FONT-LICENSE.txt`), so nothing is looked up on the system.
(The icon of a tile whose program is *not* running comes from the Dock entry, `Icon` in WMState, not from wl-krb.)

## Build

    zig build -Doptimize=ReleaseSafe
    zig build test
    ./zig-out/bin/wl-krb --demo valid --snapshot /tmp/tile.ppm   # the tile, no compositor needed
    ./zig-out/bin/wl-krb --demo valid --print-menu               # look at the menu file

To build: libwayland-client, wayland-protocols, freetype2, libpng, pkg-config. **No Kerberos is needed to
build.** At run time in PATH: `klist`, `kinit`, `kdestroy` (package krb5, MIT); optionally `notify-send`
(libnotify). Without `klist` the menu says "klist not found". Heimdal's `klist` prints a different format and is
not understood. No system font needed. Nix: run `nix-shell` in this folder (`shell.nix`).
After changing the shell: `rm -rf .zig-cache`.

Autostart: `wl-krb &` in `~/.config/wmaker-wl/autostart`. Options: `wl-krb --help`.

## Files

    src/main.zig      Wayland window, event loop, signals, auto-renew
    src/menufile.zig  writes dockapp-menus/<name>.menu
    src/action.zig    `--action NAME`: run a menu entry, log, notify, signal the DockApp
    src/log.zig       log to stderr + file
    src/krb.zig       runs klist and parses it, summary, demo data
    src/face.zig      the tile        src/icon.zig  decode/scale the built-in PNG (libpng)
    src/text.zig      FreeType (built-in font)   src/draw.zig  pixel primitives
    src/job.zig       background commands (auto-renew, actions)
    src/shmbuf.zig    wl_shm double buffer
    src/scale.zig     unchanged from the repo (`diff src/scale.zig ../wl-clock/src/scale.zig`)
    src/options.zig   command line

## Tested / not tested

* 50 unit tests (`zig build test`), including the menu text. wmaker-wl's own parser (`wm_menu.parse`) reads the
  generated file without a warning and passes the shell commands through unchanged.
* Reading the cache: through the real MIT `klist` against a real ccache (renewable TGT + service tickets) and "no cache".
* Started against headless Weston (app_id, configure, buffers); signals, menu file, log and `--action` while running.
* **Not** tried in a real wmaker-wl (right click -> menu -> entry), and `kinit` not against a real KDC.
