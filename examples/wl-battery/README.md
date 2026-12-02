# wl-battery

Kleiner Batterie-Monitor als DockApp (zeichnet in der Größe der Dock-Kachel, Standard 64 px) für wmaker-wl.

## Build

Abhängigkeiten: wayland, FreeType, libpng (`nix-shell` bzw. `manifest.scm` in diesem Ordner).

    zig build -Doptimize=ReleaseSafe
    zig build test
    ./zig-out/bin/wl-battery --snapshot /tmp/bat.ppm   # ohne Compositor

Autostart: `wl-battery &` in `~/.config/wmaker-wl/autostart`.

## Optionen

    -n, --name NAME      app_id-Suffix (Default: wl-battery)
    -b, --battery NAME   Akku, z.B. BAT1 (Default: erster Akku)
    -i, --interval SEC   spätestens alle SEC Sekunden lesen, 1..3600 (Default: 5)
    -w, --warn PCT       orange ab PCT Prozent, 0..100 (Default: 20)
    -c, --crit PCT       rot ab PCT Prozent, höchstens --warn (Default: 10)
    -v, --verbose        jeden Redraw auf stderr ausgeben
        --snapshot FILE  ein Frame als PPM, dann Ende
        --size PX        mit --snapshot: Kachelgröße 16..256 (Default: 64)
        --page NAME      mit --snapshot: time, power, voltage oder health
