# Plan: eversync 1.0

Stand: 10.12.2026. Status: **entschieden** (10.12.2026, Nicolas hat allen Empfehlungen in Abschnitt 3 zugestimmt), Umsetzung läuft. Baut auf PR #15 auf (laufende Sicherung des Relays, `eversync_flutter`, gemergt).

## 1. Was „1.0“ heißt

Eine App (zuerst **focus-flow**, dann **studiplan**, beides Flutter mit lokaler Datenbank) bindet eversync nach `docs/INTEGRATION.md` in wenigen Tagen ein und synchronisiert im Alltag zwischen Handy, Laptop und dem Pi im Tailnet, ohne dass Änderungen verloren gehen. Im Einzelnen:

| Bereich | 1.0 heißt | Stand heute |
|---|---|---|
| **Local-first** | Jede App funktioniert ohne Sync vollständig; Sync ist ein Zusatz, nie Voraussetzung für Lesen oder Schreiben | gegeben (`Replica` lokal, Sync im Hintergrund) |
| **Protokoll und Format** | `Change`-JSON und HTTP-API v1 schriftlich festgelegt (`docs/PROTOKOLL.md`), mit Goldendateien getestet. Änderungen nur abwärtskompatibel (unbekannte Felder und Operationen bleiben erhalten), sonst `protocol: 2` | umgesetzt, aber nur im Code und im Konzept beschrieben; keine Goldendateien |
| **Konfliktregeln** | Feld-LWW über HLC, Grabsteine, `appendOnly`, Quarantäne bei Zukunftsdaten; kommutativ, assoziativ, idempotent, eigenschaftsbasiert getestet | umgesetzt |
| **Fehler und offline** | Outbox, Cursor je Gegenstelle, Neubefüllung bei neuer Server-Kennung, Backoff, Teil-Erfolg, Sync-Status für die Oberfläche | umgesetzt |
| **Server** | Ein Programm bzw. ein Container auf dem Pi (`eversync-server`), SQLite, laufende Sicherung, Weboberfläche im Tailnet | umgesetzt (#15: Sicherung); es fehlen Rate-Limit und Kontingente |
| **Anmeldung** | Kopplung per QR-Code oder Code (Einmal-Schlüssel, wenige Minuten, einmal nutzbar), Gerät beweist seinen Schlüssel per signierter Challenge, TLS mit Fingerabdruck auch im Tailnet, Geräteliste mit Entfernen. Kein Vertrauen allein ins Netz. Deckt focus-flow Issue #1 ab | umgesetzt (`eversync_device`, `server/`); Prüfung des Ablaufs in Schritt 3 |
| **Flutter-Client** | `EverSync.open`, Lebenszyklus, Netzwechsel, fertige Seiten für Status und „Gerät koppeln“ (mit Scanner, wo es einen gibt), Gerätesuche im WLAN, Geräteschlüssel im sicheren Speicher, eversync-Dateien von der Systemsicherung ausgeschlossen | teilweise (#15); es fehlen Scanner, mDNS, sicherer Speicher, Ausschluss von der Systemsicherung |
| **Drift** | Bestehende Drift-Datenbanken bleiben die Quelle der Oberfläche; eversync hält die synchronisierten Sammlungen und schreibt in Drift zurück. Einmalige Übernahme vorhandener Daten | fehlt |
| **Blobs** | Bilder und große Dateien, inhaltsadressiert, fortsetzbar, bei Bedarf geladen (Meilenstein 5) | fehlt |
| **Migrationen** | Schema-Version je App (`SyncSchema.version`), Speicher-Schema im Dateikopf, Upgrade-Tests von jeder veröffentlichten Version | Speicher: umgesetzt; App-Schema-Upgrades: nur Grundlage |
| **Doku** | README je Paket, `docs/PROTOKOLL.md`, `docs/INTEGRATION.md` am Beispiel focus-flow, Beispiel-App | README vorhanden; Rest fehlt |
| **Transport austauschbar** | Tailnet-HTTPS jetzt; die Schnittstelle (`SyncTransport`) erlaubt später einen öffentlichen Relay mit Ende-zu-Ende-Verschlüsselung | Schnittstelle vorhanden |

Nicht in 1.0: Ende-zu-Ende-Verschlüsselung (nur vorbereitet, siehe 3.3), öffentlicher Relay/Cloudflare Worker (3.2), Hintergrund-Sync (A5), Behebung von A3, Web-Client für studiplan (Konzept, Abschnitt 4, **Offen**), Verdichtung des Protokolls.

## 2. Schritte

Jeder Schritt ist ein eigener kleiner PR auf `main` (oder gestapelt), mit Tests und Gegenprobe (ohne Fix bzw. Funktion rot, mit grün), CI grün, nicht selbst gemergt.

| # | Schritt | hängt ab von | Aufwand (Tokens) | ≈ % Wochenlimit |
|---|---|---|---|---|
| 0 | PR #15 abschließen (Review, Fehler behoben, Netzwechsel) | – | erledigt (gemergt) | – |
| 1 | **Protokoll v1 festschreiben:** `docs/PROTOKOLL.md` (Change, Endpunkte, Fehlercodes, Fähigkeiten, Kompatibilitätsregeln, reserviertes `enc`), Goldendateien für `Change`, `hello`, Push/Pull-Antworten, Test „unbekannte Felder bleiben erhalten“ über alle Wege; A3 dokumentieren | – (PR #16) | 0,4–0,7 Mio. | 7–12 % |
| 2 | **Kopplung prüfen und abrunden** (PR #17, gemergt): bestehenden Ablauf testen (Ablauf der Gültigkeit, Wiederverwendung, Fehlversuche begrenzt, falscher Fingerabdruck), `eversync-server invite` gibt QR-Code und Code im Terminal aus, optionales Paket `eversync_flutter_scanner` (Kamera auf Android/iOS/macOS) für `EverSyncDevicesPage` | – | 0,6–1,2 Mio. | 10–20 % |
| 3 | **Drift-Anbindung** (Kern PR #18 gemergt, `eversync_drift` PR #19) (eigene `eversync.db` neben Drift, siehe 3.5): Abbildung Sammlung ↔ Tabelle, Rückschreiben nach Drift über `Replica.updates` mit eigenem Cursor (idempotent, jederzeit neu aufbaubar), Übernahme vorhandener Zeilen (mit `updatedAt` als HLC, wie im Konzept für focus-flow vorgesehen) | – | 1–1,8 Mio. | 17–30 % |
| 4 | **Blobs, Teil 1 – Kern und Speicher:** Verweis in der Änderung (SHA-256, Größe, Typ), lokaler Blob-Speicher mit Blöcken und Hash je Block, temporäre Datei → prüfen → atomar umbenennen, Duplikate einmal speichern | – | 0,8–1,3 Mio. | 13–22 % |
| 5 | **Blobs, Teil 2 – Übertragung:** `PUT/GET /v1/blobs/<sha256>` in Blöcken, fortsetzbar, Prüfung je Block, gleichzeitiger Upload desselben Blobs, Relay und Gerät, Kontingent am Relay | 4 | 1–1,5 Mio. | 17–25 % |
| 6 | **Blobs, Teil 3 – Richtlinien und Aufräumen:** Abruf bei Bedarf, Vorschau als kleiner Blob, Richtlinie je Sammlung/Gerät (nur WLAN, nur Vorschau, Größenlimit), Speicherbereinigung nicht mehr referenzierter Blobs mit Wartefrist | 5 | 0,7–1,2 Mio. | 12–20 % |
| 7 | **Gerätesuche im WLAN (mDNS)** für gekoppelte und koppelbereite Geräte | – | 0,8–1,5 Mio. | 13–25 % |
| ~~8~~ | ~~Hintergrund-Sync~~ – nach 1.0 (A5) | | | |
| 9 | **Schlüssel und Systemsicherung:** Geräteschlüssel in den sicheren Speicher (`flutter_secure_storage` o. ä., mit Umzug vorhandener `identity.json`), eversync-Dateien von Android Auto Backup und iCloud ausschließen (A1, A2) | – | 0,4–0,9 Mio. | 7–15 % |
| ~~10~~ | ~~`restore` und Geräteliste beheben~~ – nach 1.0 (A3); dokumentiert in Schritt 1 | | | |
| 3c | **`sqlite3` 3.x zulassen:** `eversync_sqlite` (und `eversync_flutter`) auch mit `sqlite3` 3.x, damit Apps auf aktuellem Dart neuere Drift-Versionen nutzen können; CI mit beiden Hauptversionen | – | 0,3–0,6 Mio. | 5–10 % |
| 11 | **Relay härten:** Rate-Limit je Gerät, Größen- und Platzgrenzen, Kontingente je Namensraum | – | 0,4–0,8 Mio. | 7–13 % |
| 12 | **Migrationen der App-Schemata:** Regeln und Tests für `SyncSchema.version` (neue Felder, umbenannte Sammlungen, ältere Geräte im Verbund) | 1 | 0,4–0,8 Mio. | 7–13 % |
| 13 | **Beispiel-App** (`packages/eversync_flutter/example`) und `docs/INTEGRATION.md` am Beispiel focus-flow (Drift, Übernahme vorhandener Daten, Kopplung, „Powered by EverSync“) | 2, 3 | 0,6–1 Mio. | 10–17 % |
| 14 | **Echte Geräte:** Prüfliste (Android, Windows, macOS/iOS falls vorhanden, Pi mit Docker); durchführen muss Nicolas, Claude wertet aus und behebt | 2–7, 9 | 0,7–1,9 Mio. | 12–32 % |

**Summe 1.0: etwa 8–13 Mio. Tokens, also 1,3 bis 2,2 Wochenlimits** (ohne Hintergrund-Sync und A3). Reihenfolge: 1, 2, 3, 4–6, 9, 7, 11, 12, 13, 14.

Danach (1.x): Hintergrund-Sync (1–2 Mio., 17–35 %), `restore` und Geräteliste (0,4–0,8 Mio., 7–13 %), Ende-zu-Ende-Verschlüsselung (2–3,5 Mio., 35–60 %), öffentlicher Relay auf Cloudflare (3–5 Mio., 50–85 %), streitkarte (braucht Blobs), JS/TS-Client.

## 3. Grundsatzfragen (entschieden 10.12.2026: jeweils wie empfohlen)

### 3.1 Protokoll
**Entschieden (wie empfohlen):** beim eigenen Protokoll bleiben (HTTP/JSON, Änderungsprotokoll mit `seq`, Feld-LWW über HLC) und es als v1 festschreiben (Schritt 1). Es ist umgesetzt, eigenschaftsbasiert getestet und passt zu Relay und Mesh. Ein Wechsel auf eine fremde CRDT-Bibliothek (Automerge, Yjs) brächte Abhängigkeiten ohne Dart-Unterstützung und würde Kopplung und Relay nicht ersetzen.

### 3.2 Server-Plattform
**Entschieden für 1.0 (wie empfohlen):** der Pi im Tailnet mit dem vorhandenen Container, kein öffentlicher Endpunkt.

**Cloudflare Worker geprüft, für 1.0 nicht geeignet:**
- Der Server nutzt `dart:io` (Sockets, eigenes TLS, Dateien, SQLite über FFI). Das gibt es in Workers nicht. Die Relay-Logik selbst (`Relay`, `SyncApi` in `packages/eversync`) ist reines Dart und ließe sich nach JS/Wasm übersetzen; die Datenhaltung müsste auf D1 oder Durable Objects umziehen (`RelayStore` ist schon eine Schnittstelle).
- Die Anmeldung beruht darauf, dass das Gerät das Relay am Fingerabdruck seines eigenen TLS-Zertifikats erkennt. Cloudflare beendet TLS mit eigenem Zertifikat; das ist derselbe Grund, aus dem schon `tailscale serve` ausgeschlossen wurde (Konzept, Abschnitt 8). Ein Worker-Relay bräuchte deshalb eine Anmeldung auf Anwendungsebene (signierte Challenge, Antwort vom Relay-Schlüssel signiert) **und** Ende-zu-Ende-Verschlüsselung, weil Cloudflare den Inhalt sonst lesen kann.
- Fazit: als 1.x-Option „öffentlicher Relay mit Pflicht-E2E“ machbar, dank `SyncTransport` und `RelayStore` ohne Umbau der Apps. Ob er neben dem Belegscanner-Worker laufen kann, hängt dann nur an D1/Durable Objects und den Kosten (kostenlose Stufe dürfte für eigene Geräte reichen, noch nicht geprüft).

### 3.3 Ende-zu-Ende-Verschlüsselung
**Entschieden (wie empfohlen):** nicht in 1.0, aber in Schritt 1 vorbereiten: ein reserviertes Feld für verschlüsselte `fields` (z. B. `enc` mit Schlüssel-ID und Chiffrat) und die Regel „was ein Gerät nicht entschlüsseln kann, bleibt erhalten und wird weitergereicht“. Dann ist E2E später ohne `protocol: 2` möglich. Im Tailnet mit eigenem TLS und eigenem Relay schützt E2E nur gegen jemanden, der den Pi oder seine Sicherungen liest; Pflicht wird es erst mit einem fremden Relay (3.2).

### 3.4 Blobs: Hash über Klartext oder Chiffrat
**Entschieden (wie empfohlen):** Adresse = SHA-256 über den **Klartext**, solange ohne E2E. Mit E2E später Adresse = SHA-256 über das Chiffrat, verschlüsselt mit einem Schlüssel je Namensraum (konvergent nur innerhalb des Namensraums): Duplikate werden dann innerhalb eines Namensraums weiter erkannt, über Namensräume hinweg nicht, und das Relay erfährt nicht, ob zwei Nutzer dieselbe Datei haben. Klartext-Hashes am Relay verrieten genau das. Die Blob-Referenz in der Änderung bekommt dafür schon jetzt ein Feld für das Verfahren (`sha256` bzw. später `sha256-enc`).

### 3.5 Drift-Anbindung
Zwei Wege:
- **A (entschieden): eigene Datei `eversync.db` neben der Drift-Datenbank.** Die App schreibt über eversync (`replica.set`/`delete`), eine Abbildung schreibt das Ergebnis nach Drift (aus `Replica.updates`, mit eigenem Cursor, idempotent, bei Bedarf komplett neu aufbaubar). Kein Eingriff in Drift, keine Versionskonflikte bei `sqlite3`; die App liest weiter aus Drift mit ihren Abfragen und Streams. Nachteil: zwei Dateien, Drift hinkt nach einem Absturz kurz hinterher (wird beim Start nachgezogen).
- **B: `Store` auf Drift**, eversync-Tabellen in derselben Datenbank, eine Transaktion für beides. Strenger, aber mehr Arbeit, und eversync hinge an der Drift-Version der App.

### 3.6 Lizenz und Veröffentlichung
**Entschieden:** MIT bleibt. Seit 11.12.2026 ist das Repo öffentlich; Apps beziehen die Pakete über die Git-URL ohne Token (`docs/INTEGRATION.md`, Abschnitt 2). Früherer Stand: vorerst privat. Das Repo trägt bereits die MIT-Lizenz, laut `CLAUDE.md` soll es später öffentlich werden. Vorher die Historie prüfen: Der Merge-Commit `a88e128` (PR #14, über die GitHub-Oberfläche) trägt als Autor eine persönliche Adresse statt der noreply-Adresse. Abhilfe: in den GitHub-Einstellungen „Keep my email addresses private“ setzen; bereits vorhandene Commits blieben ohne Umschreiben der Historie sichtbar.

### Weitere Punkte

| # | Frage | Entscheidung (10.12.2026) |
|---|---|---|
| A1 | Ablage des Geräteschlüssels: Datei im App-Verzeichnis oder sicherer Speicher des Systems (Konzept, Abschnitt 8, **Offen**) | sicherer Speicher (Schritt 9) |
| A2 | Systemsicherung (Android Auto Backup, iCloud): das Verzeichnis von `EverSync.open` ausschließen, und wenn ja, nur die Identität oder auch `eversync.db`? Sonst entstehen zwei Geräte mit gleicher Identität und Speicher-Kennung (siehe `packages/eversync_flutter/README.md`) | ausschließen (Schritt 9) |
| A3 | `restore` und Geräteliste: Ein Gerät, das nach der Sicherung entfernt wurde, gilt nach `restore` wieder als Mitglied, bis ein anderes Gerät das Relay neu befüllt hat; eines, das nach der Sicherung gekoppelt wurde, wird bis dahin abgewiesen. Hinnehmen oder angehen? | in 1.0 dokumentieren (`server/README.md`), beheben nach 1.0 |
| A5 | Hintergrund-Sync in 1.0 (neue Abhängigkeit `workmanager`) oder erst 1.x? | nach 1.0 |

## 4. Zu den Aufwandszahlen

- Gemeint sind alle Tokens einer Claude-Code-Sitzung (Lesen des Codes, Tests, Korrekturen, wiederholt gelesener Kontext), nicht nur der geschriebene Code. Zum Vergleich: Review und Weiterführung von #15 lagen bei rund 1–2 Mio.
- **Annahme für die Prozentangaben:** etwa 6 Mio. Tokens als wöchentliches Nutzungslimit im Claude-Pro-Abo. Anthropic nennt dafür keine feste Zahl; das Limit hängt vom Modell und der Auslastung ab. Die Prozentangaben bitte mit der Anzeige unter „Nutzung“ abgleichen und notfalls umrechnen.
