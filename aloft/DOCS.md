# Aloft Dedicated Server

Aloft hat keinen eigenen Server-Download. Diese App lädt das Spiel selbst (Steam-App
1660080) über SteamCMD herunter und startet es im Servermodus unter GE-Proton.

## Erster Start

1. In den Optionen `steam_username` und `steam_password` eines Kontos eintragen, das
   **Aloft besitzt**. Familienbibliothek reicht nicht.
2. App starten und das Protokoll öffnen.
   - **Steam Guard per Handy-App:** Steam fragt in der App nach, ob du dich anmelden willst.
     Bestätige das.
   - **Steam Guard per E-Mail:** Der Start bricht ab. Trag den Code aus der Mail als
     `steam_guard_code` ein und starte die App neu.
3. Der Download dauert einige Minuten. Danach legt der Server die Welt `world_name`
   an und startet.
4. Ist der Server bereit, kommt in Home Assistant eine Benachrichtigung mit dem
   **Friend Code**. Der Code steht auch im Protokoll und in `friend_code.txt`.
5. Nach der ersten erfolgreichen Anmeldung kannst du `steam_password` und
   `steam_guard_code` aus den Optionen löschen. SteamCMD merkt sich die Anmeldung.
   Ist sie irgendwann abgelaufen, meldet das Protokoll das, und du trägst das Passwort
   noch einmal ein.

## Beitreten

Aloft → Mehrspieler → Spiel beitreten → **Friend Code** eingeben. Der Code ändert sich
bei jedem Neustart.

Über den Server-Browser geht es nur mit `visible: true`. Neue Server tauchen dort erst
nach 15–30 Minuten auf. Aloft kennt **kein Server-Passwort**. Mit `visible: false` ist
der Friend Code also der einzige Schutz vor Fremden.

Ob Aloft eine Portweiterleitung braucht, ist nicht dokumentiert. Friend Codes laufen in
der Regel über einen Relay-Dienst. Klappt der Beitritt von außen nicht, den
`server_port` (Standard 7777) als zusätzlichen UDP-Tunnel in playit.gg eintragen.

## Im Wechsel mit Enshrouded

Die App startet nicht automatisch mit (`boot: manual`). Zum Wechseln unter
Einstellungen → Apps die eine App stoppen und die andere starten. Vorher sollte niemand
online sein. Beim Stoppen speichert der Server die Welt.

## Dateien (Samba: `addon_configs/…_aloft`)

- `aloft_data/`: Aloft-Daten inklusive `…/Saves/w_<Welt>`. Sie sind im HA-Backup.
- `friend_code.txt`: der aktuelle Friend Code.

Die Spieldateien (`steam_server`) und der Proton-Prefix sind nicht im Backup. Sie werden
bei Bedarf neu geladen.

## Grenzen

- Neue Welten: `island_count`, `corruption_count` und `creative` gelten nur beim Erzeugen.
  Für eine neue Welt einen neuen `world_name` wählen. Die alte bleibt erhalten.
- Linux/Proton ist für Aloft nicht offiziell unterstützt. Läuft der Server nicht, steht
  der Grund meist im Protokoll (`server.log` bzw. `create.log`).
