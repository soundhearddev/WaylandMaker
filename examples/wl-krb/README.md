# wl-krb

Kerberos-5-Ticket-DockApp für wmaker-wl (Zig 0.16.0), gleiches Grundgerüst wie wl-battery / wl-clock.

Die kleine Kachel zeigt, wie lange das TGT noch lebt. Ein Klick öffnet ein Menü im NeXTSTEP-Stil
(grau, schwarze Titelleiste, Bevel) mit den Tickets und den Aktionen:

```
┌──────────────────────────────┐
│ Kerberos-Tickets             │   Titel
│ alice@EXAMPLE.ORG            │   Principal
│ Gültig bis 14:13  (noch 7:42)│
│ Erneuerbar bis 01.12. 04:13  │
│ ──────────────────────────── │
│ Dienst-Tickets (5)           │   Service-Tickets mit Ablaufzeit
│ host/files.example.org 14:13 │
│ ...                          │
│ ──────────────────────────── │
│ Ticket erneuern     kinit -R │
│ Neues Ticket holen …  kinit  │
│ Tickets löschen    kdestroy  │
│ ──────────────────────────── │
│ ☑ Automatisch erneuern       │
│ Neu einlesen                 │
│ Beenden                      │
└──────────────────────────────┘
```

* **Linke oder rechte Maustaste** auf die Kachel: Menü auf/zu. **Mittlere Taste**: sofort erneuern.
* Im Menü: Maus, oder Pfeiltasten + Return/Leertaste, Escape schließt. Klick daneben schließt ebenfalls.
* Das Menü ist ein `xdg_popup`, den das Programm selbst zeichnet. Es öffnet links von der Kachel und
  klappt von selbst auf die andere Seite, wenn kein Platz ist (Dock links am Bildschirmrand).
* Kachelfarben: Zeit schwarz = gültig, orange = weniger als 15 min, rot = abgelaufen; Balken = Rest der Lebensdauer.
  Ohne Ticket / abgelaufen wird das Bild abgedunkelt.

## Wie es arbeitet

* **Lesen** per libkrb5 (MIT Kerberos), also jeder ccache-Typ (FILE, KCM, KEYRING, DIR). Standard: alle 20 s
  (`-i`), außerdem beim Öffnen des Menüs und nach jeder Aktion.
* **Aktionen** rufen dein eigenes `kinit` / `kdestroy` per `/bin/sh -c` auf. So gelten krb5.conf, Pre-Auth,
  Smartcard usw. wie auf der Kommandozeile. Fehlermeldungen (erste stderr-Zeile) erscheinen rot im Menü.
  * Erneuern: `kinit -R` (`--renew-cmd`). Nur aktiv, wenn das TGT erneuerbar und noch gültig ist
    und die Erneuerungsfrist nicht vorbei ist.
  * Neues Ticket: braucht ein Passwort, deshalb in einem Terminal: `${TERMINAL:-xterm} -e kinit`
    (`--kinit-cmd`, z. B. `--kinit-cmd 'foot kinit'` oder `'alacritty -e kinit'`).
  * Löschen: `kdestroy` (`--destroy-cmd`).
* **Automatisch erneuern** (Menü-Häkchen oder `--auto-renew`): sobald weniger als `--renew-before` Minuten
  (Standard 30) übrig sind, läuft `kinit -R`. Schlägt es fehl, wird frühestens nach 5 Minuten neu versucht.

## Das Bild (wichtig)

Das Bild in der Kachel ist **keine** eingebaute Grafik, sondern eine PNG-Datei, die du austauschst.
Gesucht wird in dieser Reihenfolge:

1. `--image DATEI`
2. `$XDG_CONFIG_HOME/wl-krb/icon.png` (sonst `~/.config/wl-krb/icon.png`)
3. `/usr/local/share/wl-krb/icon.png`, `/usr/share/wl-krb/icon.png`
4. nichts gefunden: ein schlichter **Platzhalter** (graphitfarbener Schlüssel, mit Code gezeichnet, kein Bild)

Jede PNG-Größe geht (Transparenz wird beachtet); sie wird in den oberen Bereich der Kachel eingepasst
(38 von 64 Einheiten), darunter sitzen Zeitfeld und Balken. Ein 48×48-Icon im NeXT-Stil passt gut.
Es wurde bewusst **kein** fremdes oder generiertes Icon mitgeliefert (Lizenz!): such dir eins mit
passender Lizenz (z. B. aus GNUstep- oder Window-Maker-Icon-Sets) und leg es nach
`~/.config/wl-krb/icon.png`. Ein Neustart des DockApps genügt.

`data/wl-krb.png` ist nur das Launcher-Icon (ein Abbild der Kachel) für die `.desktop`-Datei,
nicht das Bild in der Kachel.

## Build

    zig build -Doptimize=ReleaseSafe
    zig build test
    ./zig-out/bin/wl-krb --demo valid --snapshot /tmp/tile.ppm        # ohne Compositor
    ./zig-out/bin/wl-krb --demo valid --snapshot-menu /tmp/menu.ppm   # das Menü als Bild

Abhängigkeiten (Dev-Pakete): libwayland-client, wayland-protocols, **libkrb5 (MIT)**, **freetype2**,
**libpng**, pkg-config. Debian/Ubuntu:
`apt install libwayland-dev wayland-protocols libkrb5-dev libfreetype-dev libpng-dev pkg-config`.
`zig-pkg/` enthält zig-wayland schon, der Build geht offline.

Schrift: Liberation Sans (Helvetica-ähnlich, passt zu NeXT), sonst FreeSans oder DejaVu Sans; oder `--font DATEI`.
Ohne Schrift gibt es weder Zeit in der Kachel noch Menü.

Autostart: `wl-krb &` in `~/.config/wmaker-wl/autostart`.

## Optionen

    -n, --name NAME        app_id-Suffix (Default: wl-krb)
    -i, --interval SEC     Cache spätestens alle SEC Sekunden lesen, 1..3600 (Default: 20)
        --image FILE       PNG für die Kachel
        --font FILE        TrueType-Schrift
        --font-size PX     Menüschrift 9..32 (Default: 13)
        --lang de|en       Menüsprache (Default: nach $LANG)
        --renew-cmd CMD    Default: kinit -R
        --kinit-cmd CMD    Default: ${TERMINAL:-xterm} -e kinit
        --destroy-cmd CMD  Default: kdestroy
        --auto-renew       automatisch erneuern, von Anfang an an
        --renew-before MIN Zeitpunkt für Auto-Erneuern, 1..600 (Default: 30)
    -v, --verbose
        --demo STATE       none | valid | expiring | expired (Fantasie-Tickets, Aktionen laufen ins Leere)
        --snapshot FILE    Kachel als PPM, dann Ende      (--size PX: 16..256)
        --snapshot-menu FILE  Menü als PPM, dann Ende

## Dateien

    src/main.zig     Wayland, Event-Schleife, Popup, Aktionen
    src/krb.zig      ccache lesen (libkrb5), Zusammenfassung, Demo-Daten
    src/menu.zig     Menü-Inhalt, Größe, Zeichnen (NeXT-Stil), Tastatur-Navigation
    src/face.zig     Kachel
    src/icon.zig     PNG laden (libpng) und skalieren
    src/text.zig     FreeType
    src/draw.zig     Pixel-Primitive, Polygone/Ringe mit Antialiasing
    src/job.zig      kinit/kdestroy im Hintergrund starten, Ergebnis + Fehlertext holen
    src/shmbuf.zig   wl_shm-Doppelpuffer
    src/scale.zig    Skalierung auf dock_size (aus wl-battery)
    src/options.zig  Kommandozeile

## Was getestet ist

* 43 Unit-Tests (`zig build test`): Ticket-Zusammenfassung, Menü-Aufbau/-Layout, Optionen, Job-Start/-Ende,
  PNG-Skalierung, Kachel bei allen Größen 16..256.
* ccache lesen: gegen einen echten MIT-ccache mit TGT (erneuerbar, forwardable) und Service-Tickets, außerdem „kein Cache“.
* Start gegen einen headless Weston: app_id, Configure, Buffer, Popup mit Positioner (Weston ohne Seat,
  daher ohne Klick). Dabei kam kein Protokollfehler.

## Nicht getestet

* Echtes wmaker-wl: Klick → Popup-Grab → Aktion. Der Grab braucht ein echtes Eingabegerät; mein Testaufbau hatte keins.
  Falls das Menü nicht aufgeht, schau mit `-v` und `WAYLAND_DEBUG=1` nach.
* `kinit -R` / `kinit` gegen einen echten KDC (die Testumgebung ließ keine Netzwerk-Sockets zu).
* Andere Kerberos-Implementierung als MIT (Heimdal): nicht probiert.
