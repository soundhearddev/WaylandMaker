# wl-battery

Kleiner Batterie-Monitor als DockApp (zeichnet in der Größe der Dock-Kachel, Standard 64 px) für wmaker-wl.

## Build

Abhängigkeiten: wayland, FreeType, libpng (`nix-shell` bzw. `manifest.scm` in diesem Ordner).
libpng braucht nur der Build (siehe „Bilder“), das fertige Programm lädt und dekodiert keine PNGs.

    zig build -Doptimize=ReleaseSmall
    zig build test
    ./zig-out/bin/wl-battery --snapshot /tmp/bat.ppm   # ohne Compositor
    ./zig-out/bin/wl-battery --snapshot /tmp/bat.ppm --percent 15 --status charging

Autostart: `wl-battery &` in `~/.config/wmaker-wl/autostart`.

## Bilder

Die Kachel zeigt je nach Zustand eines der Bilder aus `data/`:

| Zustand                                   | Bild                  |
|-------------------------------------------|-----------------------|
| Status „full“ oder ab 85 %                | `battery-full.png`    |
| ab 55 %                                   | `battery-good.png`    |
| über `--warn`                             | `battery-low.png`     |
| über `--crit`, bis `--warn`               | `battery-caution.png` |
| bis `--crit`                              | `battery-empty.png`   |
| kein Akku                                 | `battery.png`         |
| lädt (zusätzlich, neben dem Akkubild)     | `charging.png`        |

Beim Build wandelt `tools/bake.zig` die PNGs in Konstanten um (ohne transparente Ränder, vormultipliziert).
Zur Laufzeit gibt es deshalb keine Datei, keinen Decoder und keinen Heap: das passende Bild wird in Ganzzahl-Arithmetik direkt
in den Frame skaliert. Ein PNG in `data/` ersetzen und neu bauen genügt; die Reihenfolge und Namen stehen in `build.zig`.

Die Schrift `data/font.ttf` ist ein Auszug aus Ubuntu Bold (ASCII, —, …; 24 statt 270 kB), erzeugt mit
`tools/subset-font.py`. Das Schriftbild ist pixelgleich zur vollen Schrift.

## Sparsamkeit

* Gezeichnet wird nur, wenn sich etwas Sichtbares ändert (die Anzeige-Strings sind der Schlüssel, nicht die Rohwerte).
* Zwischen den Lesezeiten schläft das Programm in `poll()`; Stecker/Akku-Änderungen kommen als Kernel-Event.
* sysfs-Dateien bleiben offen (`pread`), Buffer sind `xrgb8888` (der Compositor muss nicht blenden), zwei Stück in einem Pool.
* Kein Allocator zur Laufzeit außer FreeType/libwayland selbst.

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
        --percent PCT    mit --snapshot: erfundener Akku mit PCT Prozent (0..100)
        --status NAME    mit --snapshot: discharging (Default), charging, full oder idle
