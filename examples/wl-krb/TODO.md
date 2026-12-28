TODO
## 1. Icon nimmt zu viel Platz

- [x] Zeit groß als Hauptsache, Icon klein in der Ecke.

## 2. Passwortfenster sieht zu „generisch“ aus

- [x] Ein Feld, der Prompt von kinit als Beschriftung, Principal nur über `--principal`.
- [x] Ohne Buttons und Hinweistext, nur Enter und Esc.
- [x] Fehler als eine Zeile in der Beschriftung.
- [x] Schmaler, normale Schrift, NeXT-Rahmen.
- [x] kinit läuft weiter auf einem echten PTY (siehe README, „The password window“). Fallback: --prompt-cmd / fuzzel.

## 3. Linksklick soll nichts auslösen

- [x] Links- und Mittelklick tun standardmäßig nichts.
- [x] `--left-click none|renew|password|refresh`.

## 4. Infozeilen im Menü sollen nicht klickbar sein

- [x] Sind jetzt `LABEL`-Zeilen (ausgegraut).

## 5. Sonstiges
- [x] Passwortfenster: Tastenwiederholung (Rate und Verzögerung vom Compositor, wl_keyboard.repeat_info).

