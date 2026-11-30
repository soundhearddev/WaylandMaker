# wl-battery

Kleiner Batterie-Monitor als DockApp (zeichnet in der Größe der Dock-Kachel, Standard 64 px) für wmaker-wl (Zig 0.16.0). Gleiche Optik wie die Dock-Kacheln und wl-krb (NeXTSTEP-Grau, Bevels, eingelassene Felder).

```
[Batterie-Bild]  87 %      Bild (data/battery.png), beim Laden mit Blitz (data/charging.png)
[ 1:23 h   12 W ]          eingelassenes Feld: Restzeit bis leer / bis voll, Leistung
[#########-------]         eingelassene Rinne mit dem Ladestand
```

Farbe von Zahl und Balken: dunkel normal, grün beim Laden, ab 20 % orange, ab 10 % rot (nicht beim Laden; `-w` / `-c`).
Ohne Akku ist das Bild abgedunkelt und das Feld sagt `no battery`.

Ein Linksklick liest sofort neu und schaltet das Feld weiter:
Restzeit + Leistung → Spannung (`12.1 V`) → Gesundheit (`health 94%`, volle Ladung gegen Designkapazität).

## Bilder und Schrift

Alles ist eingebaut, zur Laufzeit wird nichts gesucht:

- `data/battery.png` — Hauptbild, wird proportional in die Box oben links skaliert (beliebiges Seitenverhältnis, transparenter Hintergrund).
- `data/charging.png` — Overlay, mittig über dem Batteriebild, nur beim Laden.
- `data/font.ttf` — Ubuntu Bold (siehe `data/FONT-LICENSE.txt`).

Die beiden PNGs sind Platzhalter: einfach ersetzen und neu bauen. Dasselbe `battery.png` dient als Kachelbild, solange die App nicht läuft (`share/icons/hicolor/64x64/apps/wl-battery.png`).

## Update / Performance

- Der Kernel meldet Änderungen an Akku und Netzteil per uevent (netlink, ohne root):
  Stecker rein/raus und Prozentwechsel erscheinen sofort. Zusätzlich liest ein Timer
  spätestens alle `-i` Sekunden (Leistung/Restzeit ändern sich ohne Event).
- Verzeichnis wird nur einmal gescannt; die Dateien bleiben offen, ein Lesen sind ~10 `pread()`.
- Neu gezeichnet wird nur, wenn sich etwas **Sichtbares** ändert: verglichen werden die fertigen Texte
  und die Farbstufe, nicht die Rohwerte. Leistung, die innerhalb einer angezeigten Stelle zittert
  (12,3 W → 12,4 W), kostet keinen Frame.
- Kachel, Feld und Rinne werden einmal pro Größe gebaut und nur kopiert; die Bilder werden nur bei
  geänderter Kachelgröße neu skaliert. Textbreiten werden per Schätzung + kurzem Nachjustieren bestimmt,
  nicht Schritt für Schritt.
- Ohne Akku liest der Timer nur noch alle 60 s. Single-threaded, im Release gestrippt.
- Am kleinsten/schnellsten: `zig build -Doptimize=ReleaseSmall`.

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
        --page NAME      mit --snapshot: time, voltage oder health

Quelle: `/sys/class/power_supply`. Energie (µWh) oder Ladung (µAh) werden erkannt;
Leistung aus `power_now` oder `current_now * voltage_now`. AC = irgendeine
Nicht-Akku-Quelle mit `online=1`. Peripherie-Akkus (scope Device) werden übersprungen.
