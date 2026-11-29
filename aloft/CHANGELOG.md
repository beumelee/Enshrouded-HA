# Changelog

## 0.1.3

- Nutzt zuerst die gespeicherte Steam-Anmeldung: kein Steam-Guard-Popup mehr bei jedem Start,
  auch wenn steam_password noch eingetragen ist.
- Schlägt der Login fehl, startet der Server mit der vorhandenen Version statt abzubrechen.
- Steam-Guard-Anfrage wird zusätzlich als HA-Benachrichtigung gemeldet.
- Standard-RAM-Limit 10 GB (eine frische Welt braucht schon gut 6 GB).

## 0.1.2

- Steam-Anmeldung bleibt nach App-Updates erhalten (auch ~/Steam/config wird gesichert).

## 0.1.1

- Virtueller Bildschirm (Xvfb): Unity brach unter Wine mit "Failed to create batch
  mode window" ab, bevor die Welt erzeugt wurde.

## 0.1.0

- Erste Version: Aloft (Steam-App 1660080) per SteamCMD mit Steam-Login, Servermodus
  unter GE-Proton, Welt wird automatisch erzeugt, Friend Code als HA-Benachrichtigung,
  Spielstände in `addon_configs` und im Backup, RAM-Wächter, Neustart nach Absturz.
