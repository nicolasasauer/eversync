# Plan: Erster nutzbarer Stand

Stand: 10.12.2026. Status: Vorschlag, nichts davon angefangen. Baut auf PR #15 auf (laufende Sicherung des Relays, `eversync_flutter`).

## Ziel

Erster nutzbarer Stand heißt: **streitkarte** (erster Nutzer, Konzept Abschnitt 9) synchronisiert im Alltag zwischen Handy, Laptop und dem Pi, ohne dass Daten verloren gehen. Dazu gehört, dass das Ganze auf echten Geräten läuft und nicht nur in der CI.

## Was schon da ist

- Kern, SQLite-Speicher, Geräte koppeln, Relay mit Weboberfläche, Docker-Image, laufende Sicherung mit `restore` (#15).
- `eversync_flutter`: `EverSync.open`, Lebenszyklus, Netzwechsel als Hook (`networkChanges`), Status- und Geräteseite, „Powered by EverSync“.

## Was fehlt

### A. Entscheidungen (vor allem anderen)

| # | Frage | Warum vorher |
|---|---|---|
| A1 | Ablage des Geräteschlüssels: Datei oder sicherer Speicher des Systems (Konzept, Abschnitt 8, **Offen**) | bestimmt, ob `identity.json` in C2 verschwindet |
| A2 | Systemsicherung (Android Auto Backup, iCloud): Verzeichnis von `EverSync.open` ausschließen, und wenn ja, nur die Identität oder auch `eversync.db`? | sonst zwei Geräte mit gleicher Identität und Speicher-Kennung (siehe `packages/eversync_flutter/README.md`) |
| A3 | `restore` und Geräteliste: Ein Gerät, das nach der Sicherung entfernt wurde, gilt nach `restore` wieder als Mitglied, bis ein anderes Gerät das Relay neu befüllt hat. Ein Gerät, das nach der Sicherung gekoppelt wurde, wird bis dahin abgewiesen (ist es das einzige, muss es neu gekoppelt werden). Hinnehmen oder angehen (z. B. Relay nimmt nach `restore` bis zur ersten Neubefüllung nur Pushes an)? | Sicherheitsfrage, ändert das Protokoll |
| A4 | streitkarte v1 mit oder ohne Tonaufnahmen? Blobs (Konzept, Abschnitt 6) sind noch nicht umgesetzt. | Blobs sind der größte Einzelposten |
| A5 | Hintergrund-Sync in v1 oder erst danach? | neue Abhängigkeit (`workmanager`), auf iOS kaum planbar |

### B. Pflicht für den ersten Stand

| # | Aufgabe | Aufwand (Tokens) | ≈ % Wochenlimit |
|---|---|---|---|
| B1 | streitkarte anbinden: `EventLog` → `appendOnly`-Sammlung, änderbare Felder (Sprechernamen, Belege) als LWW, einmalige Übernahme der vorhandenen lokalen Daten, Einstellungen mit `EverSyncStatusTile`/`EverSyncDevicesPage`, „Powered by EverSync“ auf der Info-Seite | 1,5–2,5 Mio. | 25–40 % |
| B2 | Prüfliste für echte Geräte (Android, Windows, Pi mit Docker): Koppeln per QR-Code, Offline-Änderungen auf zwei Geräten, Pi aus und wieder an, `backup`/`restore` auf dem Pi. Durchführen muss Nicolas; Claude schreibt die Liste und wertet Logs aus | 0,2–0,4 Mio. | 3–7 % |
| B3 | Was B2 findet beheben (Erfahrungswert: Berechtigungen, Netzwerk, Plattformpfade) | 0,5–1,5 Mio. | 8–25 % |
| B4 | Systemsicherung nach A2 umsetzen (Android-Regeln, iOS `isExcludedFromBackup` über einen kleinen Plattformkanal) und testen | 0,3–0,6 Mio. | 5–10 % |

Summe B: **2,5–5 Mio. Tokens, etwa 40–80 % eines Wochenlimits**, also gut eine Woche.

### C. Je nach Entscheidung

| # | Aufgabe | Aufwand (Tokens) | ≈ % Wochenlimit |
|---|---|---|---|
| C1 | Blobs (A4): Hochladen in Stücken mit Prüfsumme, Verweis in der Änderung, Abruf bei Bedarf, Speicher auf Relay und Gerät, Aufräumen | 2–3,5 Mio. | 35–60 % |
| C2 | Geräteschlüssel im sicheren Speicher (A1), mit Umzug vorhandener `identity.json` | 0,4–0,8 Mio. | 7–13 % |
| C3 | `restore` und Geräteliste (A3) | 0,4–0,8 Mio. | 7–13 % |
| C4 | Hintergrund-Sync (A5): Android über WorkManager mit `SyncScheduler.runOnce`, iOS über `BGAppRefreshTask` | 1–2 Mio. | 15–35 % |
| C5 | Gerätesuche im WLAN (mDNS) | 0,8–1,5 Mio. | 13–25 % |

### D. Später (nicht für den ersten Stand)

Rate-Limit pro Gerät, Verdichtung des Protokolls, gzip, `/v1/digest`, `/v1/live`, Wechsel auf `sqlite3` 3.x (mit Anheben der Mindestversion auf Dart 3.10, dann auch weg von `sqlite3_flutter_libs`), JS/TS-Client für studiplan (Konzept, Abschnitt 4, **Offen**).

## Reihenfolge

1. A1–A5 klären.
2. B1 (streitkarte ohne Ton, wenn A4 „ohne“), parallel B2 vorbereiten.
3. B2 auf echten Geräten, dann B3 und B4.
4. C-Punkte nach den Entscheidungen, zuerst C1, falls Ton in v1 soll.

## Zu den Aufwandszahlen

- Gemeint sind alle Tokens einer Claude-Code-Sitzung (Lesen des Codes, Tests, Korrekturen, wiederholt gelesener Kontext), nicht nur der geschriebene Code. Zum Vergleich: Review und Weiterführung von #15 lagen in dieser Größenordnung bei rund 1–2 Mio.
- **Annahme für die Prozentangaben:** etwa 6 Mio. Tokens als wöchentliches Nutzungslimit im Claude-Pro-Abo. Anthropic nennt dafür keine feste Zahl; das Limit hängt vom Modell und der Auslastung ab. Die Prozentangaben bitte mit der tatsächlichen Anzeige unter „Nutzung“ abgleichen und notfalls umrechnen.
