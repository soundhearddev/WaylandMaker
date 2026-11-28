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
* Lesen über `klist` (MIT Kerberos, mit `LC_ALL=C` gestartet und die Ausgabe ausgewertet): jeder ccache-Typ
  (FILE, KCM, KEYRING, DIR); alle 20 s (`-i`) und auf `SIGUSR1`. Kein Kerberos wird eingelinkt.
* Kachelfarben: Zeit schwarz = gültig, orange = unter 15 min, rot = abgelaufen; Balken = Rest der Lebensdauer.

Der Name der Kachel ist der `app_id`-Suffix (`dockapp:<name>`, Standard `wl-krb`); die Menüdatei heißt genauso.
„Keep Icon“ speichert den Befehl `<name>`, also das Programm gleich benennen.

## Build

    zig build -Doptimize=ReleaseSafe
    zig build test
    ./zig-out/bin/wl-krb --demo valid --snapshot /tmp/tile.ppm   # Kachel ohne Compositor
    ./zig-out/bin/wl-krb --demo valid --print-menu               # die Menüdatei ansehen

Zum Bauen (Dev-Pakete): libwayland-client, wayland-protocols, freetype2, libpng, pkg-config.
**Kein Kerberos zum Bauen.** Zur Laufzeit im PATH: `klist`, `kinit`, `kdestroy` (Paket krb5, MIT) und `pkill`
(procps). Fehlt `klist`, steht im Menü „klist nicht gefunden“. Heimdal-`klist` hat ein anderes Format und
wird nicht verstanden. Keine Systemschrift nötig. Nix: im Ordner `nix-shell` (`shell.nix`).
Nach einer Änderung an der Shell `rm -rf .zig-cache`.