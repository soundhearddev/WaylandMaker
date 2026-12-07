TODO
## 1. Icon nimmt zu viel Platz

Zurzeit belegt das Bild den oberen Teil der Kachel (38 von 64 Einheiten) und tut nichts. Zeit und Status sind dagegen das, was zählt.

- [ ] Layout umdrehen: Zeit groß als Hauptsache, Icon klein oder in die Ecke.
- [ ] Alternative: gar kein Icon in der Kachel, nur Zeit und Balken. Das Bild wäre dann nur noch das Launcher-Icon.
Entscheidung von dir: kleines Icon in der Ecke oder kein Icon?
## 2. Passwortfenster sieht zu „generisch“ aus

- [ ] Auf das Nötigste kürzen: ein Feld. Der Principal steht als Beschriftung („Password for alice@REALM“) und ist nur über eine Option änderbar.
- [ ] Ohne Buttons und Hinweistext, nur Enter und Esc.
- [ ] Fehler kommen als eine Zeile in der Beschriftung statt als roter Block.
- [ ] Schmaler, normale Schrift, strenger Window-Maker-/NeXT-Rahmen.
- [x] Origineller sein: erledigt, kinit läuft jetzt auf einem echten PTY im NeXT-Rahmen (siehe README, „The password window“). Fallback: --prompt-cmd / fuzzel.


## 3. Linksklick soll nichts auslösen
- [ ] Standard: Linksklick und Mittelklick tun nichts.
- [ ] Optional per --left-click none|renew|password|refresh (Standard none).
- [ ] README und Hilfetext anpassen.
Frage: Soll der Mittelklick (neu einlesen) bleiben oder auch weg?
## 4. Infozeilen im Menü sollen nicht klickbar sein

Das geht mit dem jetzigen Compositor nicht. Das DockApp-Menü kennt nur EXEC, SHEXEC, Untermenüs und Trennlinien. Zeilen mit einem unbekannten Befehl wirft itemsAt() in dock_menu.zig weg. Deshalb habe ich die Infos als EXEC true gebaut: klickbar, aber ohne Wirkung.

- [ ] Variante A (sauberste): kleine Änderung am Compositor. Ein neuer Zeilentyp, zum Beispiel "Valid until 14:13" INFO, kommt als ausgegraute Zeile durch. Ausgegraute Zeilen zeichnet das Kachelmenü schon, etwa bei „Show“ und „Close“. Das wäre ein Patch in wm_menu.zig und dock_menu.zig in deinem Repo.
- [ ] Variante B: ohne Compositor-Änderung. Die Infos nur noch im Untermenü „Details“, damit das Hauptmenü sauber bleibt. Die Zeilen bleiben dort klickbar.
Entscheidung von dir: A (Compositor anfassen) oder B?
## 5. Sonstiges
- [x] Passwortfenster: Tastenwiederholung (Rate und Verzögerung vom Compositor, wl_keyboard.repeat_info).

