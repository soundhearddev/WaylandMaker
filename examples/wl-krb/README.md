# wl-krb

Kerberos-5-Ticket-DockApp für wmaker-wl (Zig 0.16.0), gleiches Grundgerüst wie wl-battery / wl-clock.

Die Kachel zeigt, wie lange das TGT noch lebt. **Das Menü ist das von wmaker-wl**: Rechtsklick auf die
Kachel öffnet das Kachel-Menü des Compositors, und wl-krb liefert die Zeilen darüber
(`~/.config/wmaker-wl/dockapp-menus/<name>.menu`, siehe docs/DOCKAPPS.md). Die Datei wird beim Öffnen des
Menüs gelesen; wl-krb schreibt sie neu, sobald sich etwas ändert.

```
alice@EXAMPLE.ORG                        (zeigt klist im Terminal)
Gültig bis 14:13  (noch 7:42)
Erneuerbar bis 05.12. 08:20
Dienst-Tickets (5)  ▸                    (Untermenü mit Ablaufzeiten)
────────────────────────
Ticket erneuern                          (nur wenn erneuerbar und noch gültig)
Neues Ticket holen …                     (kinit in einem Terminal)
Tickets löschen                          (kdestroy)
────────────────────────
[x] Automatisch erneuern
Neu einlesen
 ... darunter die Standardeinträge von wmaker-wl (Show, Keep Icon, Kill, ...)
```

* **Linksklick** auf die Kachel: sofort erneuern (oder nur neu einlesen, wenn es nichts zu erneuern gibt).
  **Mittelklick**: neu einlesen. Der Rechtsklick gehört dem Compositor.
* Die Menübefehle laufen über `SHEXEC` mit deinem eigenen `kinit` / `kdestroy` und schicken danach ein
  Signal an das laufende wl-krb: `SIGUSR1` = Cache neu lesen, `SIGUSR2` = Auto-Erneuern umschalten
  (dafür braucht es `pkill`, Paket procps). Die Kachel folgt so sofort.
* Schlägt „Ticket erneuern“ fehl, kommt eine `notify-send`-Meldung (falls vorhanden).
* **Auto-Erneuern** (Häkchen im Menü oder `--auto-renew`): unter `--renew-before` Minuten (Standard 30)
  läuft `kinit -R` selbst; bei Fehlschlag erscheint die Meldung als Menüzeile, nächster Versuch nach 5 Minuten.
* Lesen per libkrb5 (MIT Kerberos), jeder ccache-Typ (FILE, KCM, KEYRING, DIR); alle 20 s (`-i`) und auf `SIGUSR1`.
* Kachelfarben: Zeit schwarz = gültig, orange = unter 15 min, rot = abgelaufen; Balken = Rest der Lebensdauer.

Der Name der Kachel ist der `app_id`-Suffix (`dockapp:<name>`, Standard `wl-krb`); die Menüdatei heißt genauso.
„Keep Icon“ speichert den Befehl `<name>`, also das Programm gleich benennen.

## Das Bild

Das Bild in der Kachel ist eine PNG-Datei, die du austauschst. Gesucht wird in dieser Reihenfolge:

1. `--image DATEI`
2. `$XDG_CONFIG_HOME/wl-krb/icon.png` (sonst `~/.config/wl-krb/icon.png`)
3. `/usr/local/share/wl-krb/icon.png`, `/usr/share/wl-krb/icon.png`
4. nichts gefunden: ein schlichter Platzhalter (graphitfarbener Schlüssel, mit Code gezeichnet)

Jede PNG-Größe geht (mit Transparenz); sie wird in den oberen Bereich der Kachel eingepasst, darunter sitzen
Zeitfeld und Balken. Ein 48×48-Icon im NeXT-Stil passt gut. `data/wl-krb.png` ist nur das Launcher-Icon.
(Das Icon der *nicht laufenden* Kachel kommt vom Dock-Eintrag, `Icon` in WMState, nicht von wl-krb.)

## Build

    zig build -Doptimize=ReleaseSafe
    zig build test
    ./zig-out/bin/wl-krb --demo valid --snapshot /tmp/tile.ppm   # Kachel ohne Compositor
    ./zig-out/bin/wl-krb --demo valid --print-menu               # die Menüdatei ansehen

Abhängigkeiten (Dev-Pakete): libwayland-client, wayland-protocols, libkrb5 (MIT), freetype2, libpng,
pkg-config; zur Laufzeit `pkill`. Schrift: Liberation Sans, FreeSans oder DejaVu Sans (oder `--font DATEI`);
ohne Schrift zeigt die Kachel keine Zeit. Mit nix: `nix-shell` (shell.nix) oder `guix shell -m manifest.scm`.

Autostart: `wl-krb &` in `~/.config/wmaker-wl/autostart`. Optionen: `wl-krb --help`.

## Dateien

    src/main.zig      Wayland-Fenster, Schleife, Signale, Auto-Erneuern
    src/menufile.zig  schreibt dockapp-menus/<name>.menu
    src/krb.zig       ccache lesen (libkrb5), Zusammenfassung, Demo-Daten
    src/face.zig      Kachel         src/icon.zig  PNG laden/skalieren (libpng)
    src/text.zig      FreeType       src/draw.zig  Pixel-Primitive
    src/job.zig       kinit -R im Hintergrund (Auto-Erneuern)
    src/shmbuf.zig    wl_shm-Doppelpuffer
    src/scale.zig     unverändert aus dem Repo (`diff src/scale.zig ../wl-clock/src/scale.zig`)
    src/options.zig   Kommandozeile

## Getestet / nicht getestet

* 43 Unit-Tests (`zig build test`), u. a. der Menütext. Dass wmaker-wls eigener Parser (`wm_menu.parse`) die
  erzeugte Datei ohne Warnung liest und die Shell-Befehle unverändert bekommt, ist geprüft.
* ccache lesen: gegen einen echten MIT-ccache (TGT erneuerbar + Service-Tickets) und „kein Cache“.
* Start gegen einen headless Weston (app_id, Configure, Buffer), Signale und Menüdatei im Lauf.
* **Nicht** im echten wmaker-wl ausprobiert (Rechtsklick → Menü → Befehl), und `kinit` nicht gegen einen echten KDC.
