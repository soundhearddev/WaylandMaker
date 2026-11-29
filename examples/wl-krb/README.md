# wl-krb

Kerberos 5 ticket DockApp for wmaker-wl (Zig 0.16.0), built like wl-battery / wl-clock.

The tile shows how long the ticket-granting ticket (TGT) still lives. **The menu is wmaker-wl's own**: a
right click on the tile opens the compositor's tile menu, and wl-krb supplies the rows above its entries
(`~/.config/wmaker-wl/dockapp-menus/<name>.menu`, see docs/DOCKAPPS.md). The compositor reads that file each
time the menu opens; wl-krb rewrites it whenever something changes.

```
alice@EXAMPLE.ORG
Valid until 14:13  (7:42 left)
Renewable until 12/05 08:20
Service tickets (5)  >                   (submenu with expiry times)
------------------------
Renew ticket                             (only if renewable and still valid)
Get new ticket ...                       (opens the password window)
Destroy tickets                          (kdestroy)
------------------------
[x] Renew automatically
Refresh
 ... followed by wmaker-wl's standard entries (Show, Keep Icon, Kill, ...)
```

* **Left click** on the tile: renew now if the ticket is renewable; if there is no valid ticket, open the
  password window; otherwise just re-read. **Middle click**: re-read. The right click belongs to the compositor.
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

## Build

    zig build -Doptimize=ReleaseSafe
    zig build test
    ./zig-out/bin/wl-krb --demo valid --snapshot /tmp/tile.ppm   # the tile, no compositor needed
    ./zig-out/bin/wl-krb --demo valid --print-menu               # look at the menu file

To build: libwayland-client, wayland-protocols, freetype2, libpng, libxkbcommon, pkg-config. **No Kerberos is needed to
build.** At run time in PATH: `klist`, `kinit`, `kdestroy` (package krb5, MIT); optionally `notify-send`
(libnotify). Without `klist` the menu says "klist not found". Heimdal's `klist` prints a different format and is
not understood. No system font needed. Nix: run `nix-shell` in this folder (`shell.nix`).
After changing the shell: `rm -rf .zig-cache`.

Autostart: `wl-krb &` in `~/.config/wmaker-wl/autostart`. Options: `wl-krb --help`.