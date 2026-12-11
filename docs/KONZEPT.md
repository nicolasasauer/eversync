# eversync – Konzept

Eine generische, robuste Sync-Engine für alle eigenen Apps: offline-first, über Tailscale, mit einem Raspberry Pi als Relay und optional direkt zwischen Geräten.

Dieses Dokument ist der Startpunkt für die Umsetzung. Offene Entscheidungen sind als **Offen:** markiert.

---

## 1. Ziele

1. **Nie Daten verlieren.** Kein Absturz, kein Verbindungsabbruch, keine falsch gehende Uhr darf Änderungen kosten.
2. **Offline-first.** Jede App arbeitet vollständig lokal. Sync passiert im Hintergrund, wann immer eine Verbindung da ist.
3. **Generisch.** Eine Bibliothek für alle Apps. Die App beschreibt ihre Daten, eversync kümmert sich um Transport, Speicherung und Zusammenführung.
4. **Einfach zu betreiben.** Ein kleiner Dienst auf dem Pi, erreichbar nur im Tailnet. Kein Cloud-Konto.
5. **Nachvollziehbar.** Jede Änderung ist protokolliert: wer, wann, von welchem Gerät.

Nicht-Ziele (vorerst): Echtzeit-Zusammenarbeit mehrerer Personen im selben Textabsatz, Mandantenfähigkeit für fremde Nutzer, öffentliche Erreichbarkeit aus dem Internet.

---

## 2. Anforderungen aus den bestehenden Apps

| App | Daten | Muster | Besonderheit |
|---|---|---|---|
| **streitkarte** | Transkript-Segmente, Karten-Patches, Snapshots, Tonaufnahmen | fast nur *anhängen* | unveränderliches Ereignisprotokoll mit IDs (`lib/core/event_log.dart`), dazu wenige änderbare Felder (Sprechernamen, Belege), große Blobs (Opus-Audio) |
| **focus-flow** | Lern-Sessions, Fächer | änderbare Datensätze | viele kleine Datensätze, Bearbeiten und Löschen, mehrere Geräte |
| **studiplan** | ein Studienplan pro Nutzer (Semester, Vorlesungen) | ein großes Dokument | Flutter-App **und** React-Web-App auf denselben Daten, Benutzerkonten mit Passwort |

eversync muss also mindestens abdecken: unveränderliche Ereignisse, änderbare Datensätze mit Löschen, verschachtelte Dokumente und große Dateien.

---

## 3. Was die bestehenden Lösungen lehren

### focus-flow: Mesh-Sync (gute Basis)

So funktioniert es: Jedes Gerät startet einen HTTP-Server (Port 8080). `SyncService` holt reihum von jedem bekannten Peer alle Sessions (`GET /api/sessions`), führt sie lokal zusammen und schickt dann alle eigenen Sessions zurück (`POST /api/sessions`). Die Zusammenführung ist Last-Write-Wins pro Datensatz über `updatedAt`, bei Gleichstand gewinnt die größere `deviceId`. Löschungen sind Grabsteine (`isDeleted`).

**Übernehmen:**
- UUIDs statt fortlaufender IDs (sauber begründet im Code)
- Grabsteine statt echtem Löschen
- deterministischer Tie-Breaker, dadurch konvergiert das Mesh
- Zusammenführung idempotent und in einer Datenbank-Transaktion
- Routing ohne Socket (`SyncApi`), dadurch ohne Netzwerk testbar
- Schutz vor Sync mit sich selbst (`device-id`-Abfrage)
- **Die Konflikttests** (`test/services/sync_conflict_test.dart`): zwei und drei Geräte, offline und zurück, Löschen ohne Wiederauferstehung, Konvergenz unabhängig von der Reihenfolge, gleichzeitige Schreibvorgänge mit identischem Zeitstempel. Diese Szenarien werden die Basis der eversync-Konformitätstests.

**Verbessern:**

| Schwachstelle | Folge | eversync-Lösung |
|---|---|---|
| Jede Runde überträgt *alle* Datensätze in beide Richtungen (der `since`-Parameter existiert, wird aber nicht genutzt) | Aufwand wächst mit der Datenmenge, nicht mit den Änderungen | Cursor pro Gegenstelle, nur neue Änderungen |
| LWW über die Wanduhr (`updatedAt`) | Ein Gerät mit vorgehender Uhr gewinnt dauerhaft, auch mit älteren Änderungen | Hybrid Logical Clock (HLC) |
| LWW pro *Datensatz* | Ändert Gerät A die Notiz und Gerät B gleichzeitig die Dauer, geht eine Änderung verloren | LWW pro *Feld* |
| Server lauscht auf allen Schnittstellen (`anyIPv4`), `Access-Control-Allow-Origin: *`, ohne Anmeldung | Jeder im selben WLAN kann Sessions lesen, ändern und löschen | nur Tailnet-Schnittstelle bzw. Tailscale-Identität prüfen, sonst Token |
| Grabsteine werden nach 90 Tagen gelöscht (`purgeTombstones`) | Ein Gerät, das länger offline war, bringt gelöschte Datensätze zurück | Grabsteine erst entfernen, wenn alle bekannten Geräte sie bestätigt haben |
| Fächer werden nicht synchronisiert, nur Sessions | Uneinheitliche Fächerlisten je Gerät | alle Sammlungen einer App über denselben Mechanismus |
| Sync-Code ist fest auf `sessions` zugeschnitten | nicht wiederverwendbar | generische Sammlungen mit Schema |

### studiplan: Client-Server mit ganzem Dokument

So funktioniert es: Ein Node-Server (Express, better-sqlite3) speichert pro Nutzer den kompletten Plan als JSON (`plans.plan_data`). Die Flutter-App speichert bei jeder Änderung lokal und schickt den ganzen Plan per `POST /api/plan/:username`. Alle 30 Sekunden holt sie den Plan vom Server und **ersetzt** den lokalen damit (`refreshPlanFromServer`). Anmeldung mit Benutzername/Passwort (bcrypt), Tokens liegen nur im Arbeitsspeicher des Servers (24 h gültig).

**Übernehmen:**
- SQLite im WAL-Modus auf dem Server
- Validierung und Normalisierung eingehender Daten (`isValidStudyPlan`, `normalizeStudyPlan`)
- Rate-Limiting, Passwort-Hashing
- lokaler Modus ohne Server

**Verbessern:**

| Schwachstelle | Folge | eversync-Lösung |
|---|---|---|
| Schlägt das Speichern fehl (offline), wird es nicht wiederholt. Der nächste erfolgreiche Abruf überschreibt den lokalen Plan mit dem Serverstand | **Offline-Änderungen gehen verloren** | Outbox: Änderungen bleiben in der Warteschlange, bis der Server sie bestätigt |
| Das ganze Dokument wird überschrieben (letzter Schreiber gewinnt) | Ändert man gleichzeitig am Handy und im Browser verschiedene Vorlesungen, geht eine Änderung verloren | Dokument in Datensätze zerlegen (Semester, Vorlesungen) mit LWW pro Feld |
| Abruf alle 30 s, immer das komplette Dokument | unnötiger Verkehr, Änderungen erscheinen verzögert | Cursor + Push-Benachrichtigung (WebSocket/SSE) |
| Tokens nur im Arbeitsspeicher | Nach jedem Server-Neustart sind alle abgemeldet | Tokens persistent (gehasht) speichern, im Tailnet ggf. Tailscale-Identität |
| Keine Versionierung | Konflikte werden nicht erkannt | jede Änderung trägt HLC und Gerät |

---

## 4. Architektur

```
┌──────────── App (Flutter) ─────────────┐
│  Repository / UI                       │
│      │ lesen: materialisierte Tabellen │
│      │ schreiben: Mutationen           │
│  ┌───▼──────────────────────────────┐  │
│  │ eversync (Dart-Paket)            │  │
│  │  Schema  ·  HLC  ·  Merge        │  │
│  │  Change-Log + Outbox (SQLite)    │  │
│  │  Sync-Client  ·  Blob-Store      │  │
│  └───┬──────────────────────────────┘  │
└──────┼─────────────────────────────────┘
       │ HTTP + WebSocket über Tailscale
┌──────▼────────── Raspberry Pi ─────────┐
│  eversync-server                       │
│  Change-Log (SQLite, WAL) · Blobs      │
│  vergibt seq, kennt keine App-Logik    │
└────────────────────────────────────────┘
```

**Kernidee: Der Server ist dumm, die Clients sind schlau.** Der Server speichert Änderungen unverändert, vergibt eine fortlaufende Nummer (`seq`) und verteilt sie. Die Zusammenführung passiert deterministisch auf jedem Client. Dadurch
- funktioniert derselbe Server für alle Apps ohne App-spezifischen Code,
- ist Ende-zu-Ende-Verschlüsselung später möglich,
- kann jedes Gerät auch selbst als Gegenstelle dienen (Mesh wie in focus-flow).

### Pakete

| Paket | Inhalt |
|---|---|
| `packages/eversync` | reines Dart: Datenmodell, HLC, Merge-Regeln, Protokoll, Client, Speicher-Schnittstelle. In-Memory-Speicher für Tests |
| `packages/eversync_sqlite` | Speicher-Implementierung (sqflite bzw. sqlite3 für Desktop/Server) |
| `packages/eversync_flutter` | `EverSync.open` (SQLite, Identität, Server auf dem Gerät, Planer), Lebenszyklus, Widgets für Status, Geräte koppeln und „Powered by EverSync“. Später Netzwechsel und Hintergrund-Sync |
| `packages/eversync_device` | Geräte als Gegenstelle: Identität, TLS, Kopplung, Geräteliste, Anmeldung (`PeerGate`) |
| `server/` | Relay `eversync-server` (Dart mit `dart:io`, AOT-kompiliert, Docker-Image für arm64/amd64) |

**Server in Dart (entschieden 04.10.2026).** Protokoll, Kopplung, SQLite-Speicher und Tests werden mit den Paketen geteilt. Statt `shelf` reicht `dart:io` wie beim Server auf dem Gerät.

**Offen:** studiplan hat eine React-Web-App. Ein JS/TS-Client wäre später nötig, oder die Web-App nutzt weiter eine serverseitige API, die auf eversync-Daten aufsetzt.

---

## 5. Datenmodell

### Änderung (Change)

Alles, was synchronisiert wird, ist eine unveränderliche Änderung:

```json
{
  "id": "01J8Z…",               // weltweit eindeutig, zeitlich sortierbar
  "app": "focus-flow",          // Namensraum
  "collection": "sessions",     // Sammlung innerhalb der App
  "entity": "3f2c…",            // ID des Datensatzes
  "op": "set",                  // set | delete | append | (später: add, remove, inc)
  "fields": {"note": "…"},      // bei set: nur die geänderten Felder
  "hlc": "2026-09-28T09:15:02.123Z-0003-a1b2",
  "device": "a1b2…",
  "schema": 3                   // Schemaversion der App
}
```

Der Server ergänzt beim Empfang `seq` (fortlaufend pro Server, nur in der Antwort von `GET /v1/changes`, nicht Teil der Änderung) sowie `receivedAt` und `maxDrift` (einmalig, siehe Abschnitt 7, **Uhren und Quarantäne**).

### Zusammenführungsregeln pro Feld

Die App deklariert pro Sammlung ein Schema:

```dart
final schema = SyncSchema(app: 'focus-flow', version: 3, collections: {
  'sessions': Collection(fields: {
    'subject': Field.lww(),
    'durationSeconds': Field.lww(),
    'note': Field.lww(),
  }),
  'subjects': Collection(fields: {'name': Field.lww(), 'color': Field.lww()}),
});

final streitkarte = SyncSchema(app: 'streitkarte', version: 1, collections: {
  'events': Collection.appendOnly(),                     // Ereignisprotokoll
  'speakerNames': Collection(fields: {'name': Field.lww()}),
});
```

| Regel | Verhalten | Beispiel |
|---|---|---|
| `appendOnly` | Vereinigungsmenge, nie ändern | Streitkarte-Ereignisse, Messwerte |
| `Field.lww` | pro Feld gewinnt die höchste HLC, Gleichstand über `device` | Titel, Notiz, Dauer |
| Grabstein (`delete`) | Datensatz gilt als gelöscht, wenn die Löschung eine höhere HLC hat als die letzte Änderung | Session löschen |
| `Field.orSet` (später) | Hinzufügen/Entfernen einzelner Elemente | Tags |
| `Field.counter` (später) | Inkremente addieren | Zähler |
| Blob-Referenz | Feld enthält SHA-256, Inhalt liegt im Blob-Store | Tonaufnahme, Foto |

**Grabsteine im Detail (entschieden):** Ein `set` mit höherer HLC als die letzte Löschung belebt den Datensatz wieder, sichtbar sind dann aber nur Felder, die *nach* der Löschung gesetzt wurden. Ältere Feldwerte werden beim Löschen aus dem materialisierten Zustand entfernt (sie können nie wieder sichtbar werden), bleiben aber im Änderungsprotokoll. Gleichstände zwischen Änderungen werden über HLC (inkl. Gerät) und zuletzt die Änderungs-ID aufgelöst, die Ordnung ist damit total.

**appendOnly im Detail:** Ein Eintrag ist ein `append` mit der Ereignis-ID als `entity`. Gibt es (fehlerhaft) mehrere Anhänge mit derselben ID, gilt überall der älteste (kleinste HLC), die anderen bleiben im Protokoll. `set`/`delete` auf einer `appendOnly`-Sammlung werden lokal abgelehnt, empfangene bleiben nur im Protokoll.

**Unbekanntes:** Empfangene Änderungen mit unbekannten Feldern einer bekannten Sammlung werden per LWW materialisiert. Unbekannte Sammlungen, unbekannte Operationen und Änderungen anderer Apps bleiben nur im Protokoll und werden weitergereicht. Nach einem Schema-Update baut `Replica.rebuild()` den Zustand aus dem Protokoll neu auf.

Anforderung an jede Regel: **kommutativ, assoziativ, idempotent**. Dann konvergieren alle Geräte, egal in welcher Reihenfolge und wie oft Änderungen ankommen. Das wird mit eigenschaftsbasierten Tests geprüft.

### Lokale Tabellen im Client

- `changes`: alle Änderungen (eigene und empfangene), eindeutig über `id`
- `outbox`: IDs aller Änderungen ohne Serverstempel, die der Server noch nicht bestätigt hat: eigene und direkt von anderen Geräten empfangene. So erreicht auch eine Änderung aus dem Mesh das Relay, wenn ihr Autor selbst nie mit dem Relay spricht. Eine gestempelte Kopie, die auf anderem Weg ankommt, erledigt den Eintrag ebenfalls.
- `cursors`: letzte empfangene `seq` pro Gegenstelle
- `state_<collection>`: materialisierter aktueller Zustand inkl. HLC pro Feld, daraus liest die App
- `blobs`: Hash, Größe, lokal vorhanden ja/nein, hochgeladen ja/nein

### Verschachtelte Dokumente (studiplan)

Ein Plan wird nicht als ein JSON-Feld gespeichert, sondern zerlegt: `plans`, `semesters` (mit `planId`), `lectures` (mit `semesterId`). Reihenfolgen werden über ein Sortierfeld abgebildet (z. B. fraktionale Indizes), nicht über Array-Positionen. Dann überschreiben sich Änderungen an verschiedenen Vorlesungen nie gegenseitig.

---

## 6. Protokoll

```
GET  /v1/hello                          -> {serverId, protocol, time, maxDrift}
POST /v1/changes                        body: {changes: [...]}  (gzip, max. 500 pro Stapel)
                                        -> {accepted: [ids], duplicate: [ids], rejected: [{id, reason}]}
GET  /v1/changes?app=…&after=<seq>&limit=500
                                        -> {changes: [...], lastSeq, more: bool}
GET  /v1/digest?app=…&collection=…      -> {count, hash}   (Abgleich, siehe Robustheit)
PUT  /v1/blobs/<sha256>                 (Stücke, fortsetzbar)
GET  /v1/blobs/<sha256>
WS   /v1/live?app=…                     -> {lastSeq}  sobald neue Änderungen da sind
```

Ablauf einer Sync-Runde:
1. **Push:** Outbox in Stapeln senden. Bestätigte IDs aus der Outbox entfernen. Doppelte gelten als bestätigt.
2. **Pull:** ab `cursor` abholen, lokal in *einer* Transaktion einfügen und materialisieren, **danach** den Cursor speichern.
3. Wiederholen, solange `more: true`.

Auslöser: App-Start, eigene Änderung (kurz entprellt), WebSocket-Hinweis, Netzwechsel, sonst periodisch.

**Mesh-Modus:** Jedes Gerät kann dieselbe API anbieten (`ReplicaPeer`). `hello` meldet dann `role: device` und die Gerätekennung; ohne `role` gilt die Gegenstelle als Relay. Der Client führt je Gegenstelle einen eigenen Cursor. Weil die Zusammenführung reihenfolgeunabhängig ist, funktionieren Relay, Mesh und Mischformen mit derselben Logik. Unterschiede zu einem Relay (umgesetzt):
- `seq` ist die Position im lokalen Protokoll des Geräts. Jede neue Änderung und jeder nachgetragene Serverstempel belegt eine neue Position. Nur so bekommt eine Gegenstelle, deren Cursor schon hinter der Änderung steht, den Stempel auch mit.
- Push an ein Gerät: das ganze lokale Protokoll ab einem eigenen Push-Cursor, also auch Weitergereichtes (A – B – C). Push an das Relay: die Outbox.
- Ein Gerät stempelt nicht und ist keine Zeitquelle. Der Client misst den Versatz nur und meldet ihn; seine Uhr korrigiert er allein nach dem Relay.
- `serverId` eines Geräts ist die Kennung seines Speichers. Nach gelöschten App-Daten ist es eine neue Gegenstelle und wird neu befüllt.
- Sync mit sich selbst wird abgelehnt (wie in focus-flow).
- **Fähigkeiten statt Rollen (umgesetzt 10.10.2026).** `hello` meldet `capabilities`: `stamps` (vergibt `seq`, `receivedAt`, `maxDrift` und bestätigt dauerhaft, die Outbox leert sich) und `timeSource` (Clients korrigieren ihre Uhr danach). Fehlt das Feld, ergeben sie sich aus `role` (Relay: beide, Gerät: keine), unbekannte bleiben erhalten. `SyncClient` richtet sich danach (Push der Outbox, Neubefüllung, Status `pending`, Uhrkorrektur), aber nur nach Fähigkeiten, die ihm zugestanden sind (`trustedCapabilities`). Im Mesh gesteht die Geräteliste sie zu (`DeviceRecord.capabilities`: Relay beide, Gerät keine), nicht die Gegenstelle selbst. Ein Gerät, das Stempeln nur behauptet, leert also nicht die Outbox und stellt nicht die Uhr. Die Geräteliste kennt weiter nur `role: relay`; „Relay zuerst“ meint die dort eingetragenen stempelnden Gegenstellen. Ein immer laufender Rechner mit dem Server könnte dieselbe Rolle übernehmen, sobald auch der Geräteeintrag Fähigkeiten trägt (**Offen**).
- **Schnelle Verteilung (umgesetzt 10.10.2026, Plan in `docs/PLAN-VERTEILUNG.md`).** Streng bleibt streng; zusätzlich: (1) Neu empfangene Änderungen werden sofort weitergereicht (`SyncSchedule.afterArrival`). (2) Hat ein Gerät dem Relay Neues gebracht, schickt es den übrigen erreichbaren Geräten `POST /v1/poke` (ohne Daten). Die Antwort `{"relay": true|false}` sagt, ob das Gerät ein Relay erreicht (sofort aus seiner letzten Runde, wenn sie höchstens `peerFallbackTtl` alt ist, sonst Prüfung mit halber Frist, damit die Antwort vor Ablauf von `probeTimeout` beim Absender ist): dann holt es dort selbst (Runde nach `afterPoke`), sonst versorgt der Absender es sofort direkt und nimmt es für `peerFallbackTtl` in seine Runden auf. Das deckt auch den Fall ab, dass der Absender das Gerät erreicht, es den Absender aber nicht. Noch nicht: Relay → Geräte per `/v1/live`.
- **Höchstens ein Relay je Verbund (entschieden 11.10.2026).** Die Outbox gilt für alle Relays zusammen: Was ein Relay bestätigt hat, bekäme ein zweites nie, auch nicht das Entfernen eines Geräts (es ließe ein entferntes Gerät weiter herein). Deshalb: `DeviceMesh.pair` lehnt ein zweites Relay mit `RelayAlreadyPaired` ab, bevor es angefragt wird (das Relay nennt seine Rolle in `GET /v1/challenge`). Stehen trotzdem zwei in der Geräteliste (zwei Verbünde mit je eigenem Relay werden gekoppelt), nutzen alle Geräte dasselbe, das mit dem kleinsten Fingerabdruck (`activeRelayOf`); die übrigen werden nicht synchronisiert und stehen in `MeshRound.ignoredRelays`, damit die Oberfläche anbietet, sie zu entfernen. Mehrere Relays bräuchten eine Outbox je Relay.
- **Relay zuerst, sonst p2p (umgesetzt 10.10.2026, `DeviceMesh.syncRound`, Plan in `docs/PLAN-RELAY-ZUERST.md`).** Ein Gerät fragt jedes Relay der Geräteliste kurz an (`GET /v1/challenge`, 3 s). Erreichbare Relays werden synchronisiert; war eine Runde erfolgreich, laufen direkte Runden nur noch für Geräte, die zuletzt selbst ohne Relay angefragt haben (Kopfzeile `x-eversync-fallback`, 10 min) oder von denen länger nichts kam (eine Probe je 30 min). Ohne erreichbares Relay wird mit allen Geräten direkt synchronisiert. Der Wechsel ist verlustfrei: Beim Rückfall holt der Push-Cursor je Gerät nach, was übersprungen wurde; beim Zurückkehren lädt die Outbox hoch, was nur direkt weitergereicht wurde. Ein Relay, das erst nach langer p2p-Zeit dazukommt (neue Server-Kennung), bekommt das ganze Protokoll. Relays und Geräte werden vor ihrer Runde gleichzeitig kurz angefragt (3 s), tote Gegenstellen halten eine Runde also höchstens um diese Frist auf. Ein Relay-Ausfall bei funktionierendem p2p gilt für den Planer nicht als Fehler, ebenso wenig ein einzelnes unerreichbares Gerät, solange ein anderes erreicht wurde.
- Noch offen für den Mesh-Betrieb in Apps: HTTP-Server auf dem Gerät (mit Meilenstein 4), Geräte finden und Anfragen prüfen (Tailscale-Identität), dazu die beiden **Offen**-Punkte zu Uhren ohne Server in Abschnitt 7.

---

## 7. Robustheit

**Nichts geht verloren**
- Änderung, Outbox-Eintrag und materialisierter Zustand werden in **einer** SQLite-Transaktion geschrieben.
- Der Server bestätigt erst nach dem dauerhaften Schreiben (WAL, `synchronous=FULL`).
- Den Cursor erst nach dem lokalen Commit speichern.
- Unbekannte Sammlungen, Felder oder Operationen (neuere App-Version auf einem anderen Gerät) werden gespeichert und weitergereicht, nicht verworfen.

**Wiederholen ist immer sicher**
- Idempotenz über die Änderungs-ID auf Server und Client. Zustellung „mindestens einmal“ genügt.
- Exponentielles Backoff mit Zufallsanteil.
- Blobs in Stücken, am Ende per SHA-256 geprüft.

**Fehler bemerken**
- Prüfsumme pro Stapel.
- Regelmäßiger Abgleich über `/v1/digest` (Anzahl + Hash über IDs). Bei Abweichung Merkle-artige Suche über Zeitbereiche, fehlende Änderungen nachladen.
- HLC begrenzt den Einfluss falsch gehender Uhren. Änderungen mit einer HLC weit in der Zukunft (z. B. mehr als 1 Tag) werden markiert und angezeigt, nicht still übernommen.
  Entschieden (28.09.2026), siehe **Uhren und Quarantäne** unten.
- Sync-Status für die UI: synchron / n Änderungen ausstehend / Server seit x nicht erreichbar / Fehler / Uhrversatz / offene Quarantäne.

**Uhren und Quarantäne (entschieden, gilt vor der ersten App-Anbindung)**
- *Versatz messen:* Der Client misst bei `/v1/hello` den Versatz zur Serverzeit (Mitte der Anfragedauer). Ab etwa 1 Minute Versatz nutzt die HLC die korrigierte Zeit, und der Sync-Status meldet den Versatz. Liegt die eigene HLC danach noch mehr als `maxDrift` vor der korrigierten Zeit (das Gerät hat vorher mit falscher Uhr geschrieben), wird sie auf die korrigierte Zeit zurückgesetzt. Das ist sicher, weil alle vorher erzeugten Zukunftsänderungen ohnehin in Quarantäne landen. Ohne diesen Schritt würde auch ein Bestätigen auf diesem Gerät wieder eine Zukunftsänderung erzeugen.
- *HLC begrenzen:* Beim Empfang zieht ein Gerät seine HLC höchstens bis `jetzt + maxDrift` nach (Standard 5 Minuten, lokal konfigurierbar). Ein Gerät mit vorgehender Uhr kann die HLC anderer Geräte also nicht vorziehen. Zukunftsdatierte Änderungen (siehe unten) ziehen die HLC gar nicht nach. Sonst lägen die eigenen Änderungen danach genau an der Quarantäne-Grenze, und eine leicht vorgehende Uhr würde sie ebenfalls in Quarantäne schicken.
- *Quarantäne:* Der Server stempelt jede Änderung beim ersten Empfang mit `receivedAt` und seinem `maxDrift` (Standard 5 Minuten, am Server konfigurierbar, auch in `/v1/hello` gemeldet). Beides wird nie überschrieben, auch nicht von einem neuen Server. Eine Änderung ist *zukunftsdatiert*, wenn `hlc > receivedAt + maxDrift`. Die Entscheidung hängt damit nur an der Änderung selbst, und alle Geräte entscheiden gleich (auch beim Neuaufbau).
  - LWW-Änderungen (`set`/`delete` auf Datensätzen): speichern und weiterreichen, aber **nicht materialisieren**. Das Autorengerät sieht seine eigene Änderung, bis die gestempelte Kopie vom Server zurückkommt; dann verschwindet sie auch dort in Quarantäne.
  - *Bestätigen* erzeugt eine neue Änderung mit aktueller HLC und gleichem Inhalt. *Verwerfen* lässt die Änderung dauerhaft in Quarantäne. Beide Entscheidungen werden als Änderung (`resolve` in der reservierten Sammlung `_eversync`) an alle Geräte verteilt; die jüngste Entscheidung gilt. Das Original bleibt in jedem Fall in Quarantäne. Es gibt keine automatische Freigabe.
  - `appendOnly`: anwenden und markieren.
  - Änderungen ohne Serverstempel (nur lokal oder direkt zwischen Geräten) kommen nie in Quarantäne. **Offen:** Quarantäne im Mesh-Modus ohne Server.
  - **Offen:** Grenze ohne Server: Eine nachgehende Uhr (mehr als `maxDrift`) darf die HLC nicht auf empfangene Stände nachziehen. Ändert dieses Gerät danach denselben Wert, verliert seine Änderung gegen die gesehene. Mit Server passiert das nicht, weil `hello` den Versatz vor jedem Empfang korrigiert. Im Mesh-Modus bräuchte es einen Zeitabgleich zwischen den Geräten.

**Der Pi ist ersetzbar**
- Jedes Gerät hat seine Änderungen vollständig lokal. Ein neuer Server wird einfach von den Geräten neu befüllt.
- Trotzdem: SSD statt SD-Karte, laufende Sicherung. Umgesetzt (11.10.2026): Der Server sichert alle 24 h `relay.db` (im laufenden Betrieb, geprüft), Schlüssel und Passwort-Hash und behält 7 Sicherungen (`server/README.md`, „Sicherung“). `restore` vergibt eine neue Server-Kennung: Mit der alten hielten die Geräte das zurückgespielte Relay für unverändert, ihre Cursor stünden hinter dem Ende der Sicherung, und Änderungen danach gingen verloren (Test in `eversync_sqlite/test/relay_backup_test.dart`).
- Grabsteine und Änderungen werden nur verdichtet, wenn alle bekannten Geräte über den betreffenden Stand hinaus sind.

**Tests**
- Konformitätssuite, portiert aus den focus-flow-Konflikttests (zwei/drei Geräte, offline, Löschen, Konvergenz, identische Zeitstempel).
- Fehlerinjektion: Abbruch mitten im Push/Pull, doppelte und vertauschte Zustellung, verstellte Uhren, Server-Neustart, volle Platte.
- Eigenschaftsbasierte Tests: zufällige Änderungsfolgen auf n simulierten Geräten, zufällige Zustellreihenfolge, am Ende identischer Zustand.
- Alles läuft ohne Netzwerk über eine In-Memory-Transportschicht (wie `SyncApi` in focus-flow).

---

## 8. Sicherheit

- **Relay mit eigenem TLS (entschieden 04.10.2026).** Das Relay hat ein eigenes Schlüsselpaar wie jedes Gerät und lauscht selbst auf allen Schnittstellen (Tailscale und Heimnetz), im Container mit Host-Netz. Nicht hinter `tailscale serve`: Das beendet TLS mit eigenem Zertifikat, und der Fingerabdruck aus der Kopplung passte nicht mehr. Anmeldung wie bei Geräten (signierte Challenge, Sitzung je Namensraum); die frühere Idee mit Tailscale-Identität im Header und Token pro Gerät entfällt damit.
- **Weboberfläche über HTTPS (entschieden 04.10.2026)** mit demselben selbst signierten Zertifikat: Das Admin-Passwort geht nie im Klartext durchs Heimnetz. Der Browser warnt einmal; der Fingerabdruck steht im Log zum Vergleichen.
- Kein `Access-Control-Allow-Origin: *`. Web-Clients bekommen eine explizite Liste.
- Eingehende Änderungen werden auf Größe und Form geprüft (wie `isValidStudyPlan` in studiplan). Rate-Limit pro Gerät: noch nicht umgesetzt (die Weboberfläche begrenzt Fehlversuche beim Passwort).
- Ende-zu-Ende-Verschlüsselung der `fields`: siehe **Geräte koppeln** unten (zunächst optional).

### Geräte koppeln (entschieden 03.10.2026)

Ziel: Nur gekoppelte Geräte synchronisieren miteinander, im Tailnet und auch im lokalen WLAN ohne Tailscale. Die Kopplung ist die Grundlage für die spätere Verschlüsselung der Daten.

**Identität.** Jedes Gerät erzeugt beim ersten Start ein eigenes Schlüsselpaar (samt selbst signiertem Zertifikat). Der private Schlüssel verlässt das Gerät nie und liegt im sicheren Speicher des Betriebssystems, soweit vorhanden. Der Fingerabdruck des öffentlichen Schlüssels ist die Geräteidentität.

**Einmal-Schlüssel.** Für jede Kopplung erzeugt ein bereits gekoppeltes Gerät einen frischen Einmal-Schlüssel: gültig für genau eine Kopplung und wenige Minuten, danach verbraucht. Er wird angezeigt
- als QR-Code mit Adresse(n) des Geräts, Fingerabdruck seines Schlüssels und dem Einmal-Geheimnis, oder
- als Code zum Abtippen für Geräte ohne Kamera (Format siehe **Offen** unten).

Der Einmal-Schlüssel dient nur der Kopplung. Die dauerhaften Geräteschlüssel werden nicht nach jeder Nutzung gewechselt: Ein Gerät, das einen Wechsel verpasst (offline), wäre sonst ausgesperrt. Frische Sitzungsschlüssel pro Verbindung liefert TLS ohnehin.

**Ablauf.** Das neue Gerät verbindet sich, prüft den Fingerabdruck der Gegenstelle und beweist die Kenntnis des Einmal-Geheimnisses. Danach kennen beide Geräte gegenseitig ihre öffentlichen Schlüssel.

**Beide Richtungen, alle Geräte.** Nach der Kopplung ist der Sync in beiden Richtungen eingerichtet, ohne zweiten Schritt auf dem anderen Gerät. Die Liste der gekoppelten Geräte wird selbst über eversync synchronisiert (reservierte Sammlung `_eversync`). Wer ein neues Gerät mit irgendeinem bereits gekoppelten Gerät koppelt, ist damit nach dem nächsten Sync mit allen gekoppelt. Ein Gerät zu entfernen wirkt genauso überall.

**Verbindung.** Immer TLS, auch im Tailnet. So gibt es nur einen Weg, und das lokale WLAN ohne Tailscale ist gleich abgesichert. Umgesetzt (04.10.2026):
- Der Client prüft den Server am Fingerabdruck aus der Kopplung (keine Zertifizierungsstelle).
- Der Server prüft den Client nicht per Client-Zertifikat, weil `dart:io` unbekannte Client-Zertifikate schon beim Verbindungsaufbau abweist und die Liste vertrauter Zertifikate nicht im laufenden Betrieb ändern kann. Stattdessen signiert der Client eine frische Challenge des Servers mit seinem Geräteschlüssel und bekommt ein Sitzungs-Token (1 Stunde). Das kommt ohne Uhrzeit aus, verstellte Uhren stören also nicht. Bei jeder Anfrage prüft der Server, ob das Gerät noch in der Liste steht.

**Ende-zu-Ende-Verschlüsselung (später, zunächst optional).** Pro Namensraum ein Datenschlüssel, der nach der Kopplung über die gesicherte Verbindung weitergegeben wird, nie im QR-Code. Verschlüsselt werden die `fields`; die Metadaten bleiben lesbar und werden mitgeschützt. Zunächst abschaltbar und erst Standard, wenn sie nachweislich stabil läuft. Was ein Gerät nicht entschlüsseln kann, wird wie alles Unbekannte aufbewahrt und weitergereicht.

**Grenzen.** Ein entferntes Gerät behält, was es schon hatte. Jedes gekoppelte Gerät darf weitere Geräte koppeln (für eigene Geräte gewollt).

**Code zum Abtippen (entschieden 03.10.2026):** 16 Zeichen in Vierergruppen (z. B. `K7Q2-9MXA-3HDP-R8TV`, Crockford-Base32 ohne Verwechsler). Er enthält einen Teil des Fingerabdrucks der Gegenstelle und das Einmal-Geheimnis und ist damit so sicher wie der QR-Code: Wer sich dazwischenschalten will, müsste in wenigen Minuten einen Schlüssel mit passendem Fingerabdruck erzeugen.

**Gegenstelle finden:** Im lokalen WLAN machen sich gekoppelte und koppelbereite Geräte per mDNS/Bonjour bekannt; das neue Gerät findet die Gegenstelle damit auch beim abgetippten Code automatisch. Im Tailnet zusätzlich über den Tailscale-Gerätenamen. Gefundene Adressen werden zu den gekoppelten Geräten gespeichert und bei Änderung aktualisiert.

### Nutzerabläufe (durchgespielt 04.10.2026)

Als Tests in `packages/eversync_device/test/user_journey_test.dart`.

**Ablauf 1: zwei Geräte direkt verbinden.** Beide Geräte laufen zunächst allein (lokaler Modus). Laptop: „Gerät hinzufügen“ zeigt QR-Code und Code. Handy scannt, die Kopplung synchronisiert sofort, beide haben die Daten beider Geräte. Auf dem Laptop ist nichts weiter einzurichten. Offline geänderte Daten werden beim nächsten Sync feldweise zusammengeführt. *Funktioniert.*

**Ablauf 2: zwei Geräte über das Relay.** In der Weboberfläche des Relays „Gerät hinzufügen“, in der App den QR-Code scannen (oder Code plus Adresse eintippen). Das Relay steht danach in der Geräteliste; jedes Gerät, das mit diesem gekoppelt ist, synchronisiert nach seinem nächsten Sync ebenfalls über den Pi. *Funktioniert* (seit Meilenstein 4, Tests in `server/test/relay_server_test.dart`).

**Ablauf 3: von direkt zum Relay wechseln.** Sobald ein Gerät das Relay kennt, lädt es alles hoch, auch die Änderungen der anderen Geräte, die es direkt bekommen hat (Outbox). Die Stempel des Relays erreichen die übrigen Geräte auch auf dem direkten Weg. Danach kann der direkte Sync abgeschaltet oder parallel weiterbenutzt werden, ohne Verlust und ohne doppeltes Hochladen. *Funktioniert.*

**Lücken, die dabei sichtbar wurden:**
- **Relay in der Geräteliste (entschieden 04.10.2026).** Das Relay wird wie ein Gerät gekoppelt und steht mit Rolle `relay` in der synchronisierten Geräteliste: auf einem Gerät eingetragen, gilt es für alle. Es prüft Anfragen mit derselben Challenge-Anmeldung; entfernte Geräte verlieren auch dort sofort den Zugang. Das **ersetzt** die Anmeldung mit Benutzername und Passwort aus Abschnitt 9.
  - Der Pi läuft meist ohne Bildschirm. `eversync-server` bietet deshalb eine kleine Weboberfläche auf einem eigenen Port, die Einladung als QR-Code und als Code zeigt. Ohne Kamera koppelt man über IP und Port plus Code.
  - Die Einladung des Relays enthält **alle** Adressen (Tailscale zuerst, dann Heimnetz). Nach der Kopplung steht der Relay-Eintrag mit allen Adressen in der Geräteliste, auch wenn man beim Koppeln nur eine IP eingegeben hat. Die zuletzt erfolgreiche Adresse wird zuerst probiert, die anderen bleiben immer erhalten: Daheim läuft der Sync übers Heimnetz, unterwegs fällt er auf Tailscale zurück (umgesetzt in `DeviceTransport`).
  - Die Weboberfläche ist mit einem Admin-Passwort geschützt (entschieden 04.10.2026), sonst könnte jeder im Heimnetz den Code ablesen und sich koppeln. Das Passwort wird beim ersten Start erzeugt und im Log ausgegeben (änderbar) und gehasht gespeichert.
- **Code ohne QR-Code.** Er enthält weder Adresse noch Namensraum. Das neue Gerät muss das Konto vorher wählen, und die Adresse kommt aus der Suche im WLAN (mDNS, `eversync_flutter`) oder von Hand.
- **Sync-Anlässe.** Erledigt (04.10.2026): `SyncScheduler` (siehe unten).
- **Benachrichtigung der Oberfläche.** Erledigt (04.10.2026): `Replica.updates` meldet nach jeder festgeschriebenen Transaktion, welche Datensätze sich geändert haben.

### Sync-Anlässe und Hintergrund-Sync (entschieden 04.10.2026)

Aufteilung:
- **`eversync` (reines Dart):** ein `SyncScheduler` für alle Gegenstellen (Relay und Geräte). Anlässe: App-Start, kurz nach einer eigenen Änderung (entprellt, z. B. 2 s), regelmäßig während die App offen ist (z. B. alle 5 min), auf Anforderung; nach Fehlern Backoff. Dazu ein Änderungs-Stream der `Replica` (welche Sammlungen und Datensätze sich geändert haben), damit die Oberfläche sich selbst aktualisiert.
- **`eversync_flutter`:** Lebenszyklus (beim Zurückkehren in die App sofort syncen, im Hintergrund Timer stoppen), Netzwechsel, Hintergrund-Sync. Android über WorkManager (frühestens alle 15 min, nur mit Netz, nicht bei niedrigem Akku), iOS über `BGAppRefreshTask` (vom System bestimmt), Desktop solange die App läuft. Im Hintergrund ist das Gerät nur Client: Ein Handy kann den Laptop oder das Relay abfragen, aber nicht selbst als Server erreichbar bleiben (dafür bräuchte es einen Vordergrunddienst).
- **Umgesetzt in `eversync_flutter` (11.10.2026):** `EverSync.open` öffnet `SqliteStore` und Identität im App-Verzeichnis, startet den Server auf dem Gerät mit gemerktem Port und den Planer (`mesh.outcomeJob`, Hinweise über `mesh.pokes`). `AppLifecycleState.paused` hält den Planer an, `resumed` startet sofort eine Runde. Widgets: `EverSyncStatusTile`, `EverSyncDevicesPage` (Koppeln per Code; den QR-Scanner gibt die App als Rückruf hinein, weil die üblichen Scanner nicht unter Windows und Linux laufen), `PoweredByEverSync`. Noch nicht: Netzwechsel, Hintergrund-Sync, mDNS.
- **Entschieden (10.12.2026): Ablage des Geräteschlüssels im sicheren Speicher** (`SecureIdentityVault`, unter Linux weiter die Datei). Früherer Stand: `EverSync.open` legt `identity.json` als Datei ins App-Verzeichnis (Desktop: nur für den Besitzer lesbar, Android/iOS: privates App-Verzeichnis). Die README von `eversync_device` sah den sicheren Speicher des Systems vor (Keystore/Keychain, z. B. `flutter_secure_storage`). Das schützt den Schlüssel besser, bringt aber eine weitere Abhängigkeit und unter Linux einen Schlüsselbund-Dienst als Voraussetzung.
- **App:** Einstellungen (Intervall, nur im WLAN, Hintergrund-Sync an/aus) und die Anzeige. Beim Start zeigt die App sofort die lokalen Daten (offline-first, nie auf das Netz warten), startet im Hintergrund einen Sync und aktualisiert die Anzeige über den Änderungs-Stream, sobald etwas Neues da ist. Der Sync-Status (`SyncStatus`) liefert „wird aktualisiert“, „aktualisiert vor x min“ oder „offline“.

Standardwerte (anpassbar über `SyncSchedule`): Vordergrund alle 5 min und 2 s nach jeder Änderung; nach Fehlern 15 s, dann doppelt so lange, höchstens bis zum Intervall; Hintergrund alle 30 min, nur mit Netz, nicht bei niedrigem Akku.

Umgesetzt in `eversync` (04.10.2026):
- `Replica.updates`: eine `ReplicaUpdate` pro festgeschriebener Transaktion, die den sichtbaren Zustand verändert hat, mit Sammlungen und Datensätzen, `remote` (empfangen oder eigene Änderung) und `rebuilt` (Neuaufbau, alles kann sich geändert haben). Zurückgerollte Transaktionen, Duplikate, verlierende LWW-Änderungen und Änderungen in Quarantäne melden nichts.
- `SyncScheduler` mit Aufträgen (`SyncScheduler.client(...)` für Relay oder einzelnes Gerät, `DeviceMesh.job` für alle gekoppelten Geräte). Runden laufen nie gleichzeitig, Anlässe während einer Runde ergeben genau eine weitere. Eigene Änderungen lösen eine Runde aus (nach 2 s), ebenso **neu** empfangene (nach 1 s, `Replica.arrivals`, damit eine Änderung entlang einer Kette von Geräten in Sekunden wandert) und ein Hinweis „es gibt Neues“ (`triggers`, z. B. `DeviceMesh.pokes`, nach 0,2 s). Bereits bekannte Änderungen lösen nichts aus, sonst würden sich zwei Geräte gegenseitig anstoßen. Ein Auftrag kann `SyncOutcome.partial` melden (etwas ging durch, ein Gerät fehlt): kein Fehler, aber Wiederholung nach der kurzen Pause statt erst im Intervall. `pause()`/`resume()` für den Lebenszyklus, `runOnce()` für den Hintergrund-Sync des Betriebssystems. Die Hintergrund-Werte in `SyncSchedule` wertet erst `eversync_flutter` aus.

**Hintergrund-Sync im Mesh-Modus (entschieden 04.10.2026):** ja. Im Hintergrund fragt das Gerät als Client die erreichbaren Geräte ab (z. B. das gesperrte Tablet daheim den Laptop). Eine Verzögerung von 15–30 Minuten ist in Ordnung. Die Häufigkeit ist in eversync konfigurierbar.

---

## 9. Migration der Apps

**Hinweis in jeder App (entschieden 04.10.2026).** Jede App, die eversync nutzt, zeigt „Powered by EverSync“ an, mindestens auf der Info-Seite („Über“) und bei den Sync-Einstellungen bzw. „Gerät hinzufügen“, möglichst als Link auf die Projektseite. Text und Link kommen aus dem Kern (`poweredByEverSync`, `everSyncUrl`), damit sie überall gleich sind. Die Weboberfläche des Relays zeigt den Hinweis in der Fußzeile.

| App | Schritte |
|---|---|
| **streitkarte** | Erster Nutzer. `EventLog` wird zur `appendOnly`-Sammlung, Tonaufnahmen werden Blobs. Kaum Umbau, weil schon ereignisbasiert |
| **focus-flow** | `sessions` und `subjects` als Sammlungen mit Feld-LWW. Bestehende Daten einmalig als Änderungen mit ihrer `updatedAt` als HLC importieren. Mesh bleibt möglich, Relay kommt dazu. Server nur noch im Tailnet |
| **studiplan** | Plan in `plans`/`semesters`/`lectures` zerlegen. Outbox behebt den Verlust von Offline-Änderungen. Der Node-Server kann bis zum JS-Client parallel weiterlaufen |

**studiplan im Detail (Stand 04.10.2026):**
- Bereits vorbereitet: Ausstehende Speichervorgänge werden wiederholt, bevor der Abruf den lokalen Plan ersetzt (Flutter wie Web). Neue Pläne bekommen zufällige Semester-IDs, sodass unabhängig angelegte Pläne nicht zusammenfallen. Ältere Pläne tragen weiterhin `semester-1` … `semester-n`. Innerhalb eines Plans ist das eindeutig und genügt für den Import.
- Felder: Vorlesungen sind flach (`name`, `ects`, `examDate`, `season`, `color`, `passed`, `grade`, `oralExam`, `description`) und werden je ein `Field.lww()`. Der Parkplatz ist kein eigenes Array mehr, sondern `semesterId = null`. Verschieben ändert damit nur ein Feld.
- Reihenfolge: Heute zählt die Array-Position (`sortSemesterLectures` sortiert sie dauerhaft um). Beim Import wird daraus ein Sortierfeld.
- Verwaiste Vorlesungen: Löscht ein Gerät ein Semester, während ein anderes eine Vorlesung hineinlegt, zeigt die Vorlesung auf einen Grabstein. Regel in der App: Vorlesungen ohne existierendes Semester erscheinen im Parkplatz.
- `importJson` und `initializePlan` ersetzen heute den ganzen Plan. Sie müssen in `set`/`delete` gegen den aktuellen Stand übersetzt werden.
- **Pläne statt Konten (entschieden 04.10.2026, ersetzt die Konto- und Anmeldeentscheidung vom 02.10.2026).** In der Regel plant eine Person ein bis zwei Studiengänge (Bachelor, Master). „Konto anlegen“ verwirrt dabei eher.
  - Die App startet ohne Konto und ohne Anmeldung direkt mit einem Plan. Mehrere Pläne liegen nebeneinander, man wechselt zwischen ihnen wie zwischen Dokumenten.
  - Alle Pläne einer Person liegen in **einem** Namensraum `studiplan`. Ein Plan ist ein Datensatz in `plans`; `semesters` und `lectures` tragen eine `planId`. Der Parkplatz bleibt `semesterId = null`, die Vorlesung behält dabei ihre `planId`.
  - Planweite Einstellungen sind Felder von `plans` (Name, Regelstudienzeit, Startsemester, Ziel-ECTS, Gewichtung der Durchschnittsnote, Sortierung) und werden einzeln per LWW zusammengeführt.
  - Einen Plan löschen setzt nur den Grabstein in `plans`. Semester und Vorlesungen eines gelöschten Plans blendet die App aus; sie bleiben im Protokoll. Ein späteres `set` am Plan belebt ihn wieder: Semester und Vorlesungen erscheinen erneut, weil sie nie gelöscht waren. Die Felder des Plans selbst (Name, Regelstudienzeit, Ziel-ECTS …) bleiben aber gelöscht, sichtbar sind nur die Felder, die das `set` selbst setzt (Abschnitt 5). Wiederherstellen muss deshalb alle Felder des Plans neu setzen, etwa aus dem letzten Stand vor dem Löschen.
  - Synchronisieren gilt für die Person, nicht für einen Plan: Geräte und Relay werden gekoppelt (Abschnitt 8), danach sind alle Pläne überall gleich. Eine Anmeldung mit Benutzername und Passwort gibt es in der eversync-Welt nicht mehr; damit entfällt auch die Übernahme der bcrypt-Hashes.
  - Teilen einzelner Pläne mit anderen Personen ist nicht vorgesehen. Später ginge es über einen eigenen Namensraum je geteiltem Plan, ohne das Datenmodell zu ändern.
- **Umbau in studiplan (Plan, Stand 04.10.2026):**
  1. Oberfläche ohne eversync vorziehen: Planliste statt Benutzerliste im lokalen Modus (anlegen, umbenennen, löschen, wechseln). Beim Update werden lokale Benutzer zu Plänen (Name = bisheriger Planname, sonst Benutzername), lokale Passwörter entfallen. Das Archiv aus „Mit Server synchronisieren“ wird zu normalen Plänen.
  2. Datenhaltung auf eversync umstellen: `Replica` mit `SqliteStore`, Provider liest aus `plans`/`semesters`/`lectures` und schreibt einzelne `set`/`delete`. Einmaliger Import der bestehenden Pläne als Änderungen; Sortierfeld und Parkplatz-Regel wie oben. `importJson` legt einen neuen Plan an, statt den aktuellen zu ersetzen. Abhängigkeit: `eversync_sqlite` verlangt `sqlite3: ^2.6.0` (3.x setzt Dart ≥ 3.10 voraus). studiplan nutzt sqlite3 bisher nicht. Zieht es später 3.x herein (direkt oder über `sqlite3_flutter_libs`), wird in eversync die Mindestversion von Dart angehoben oder die Einschränkung gelockert.
  3. Geräte koppeln einbauen (`eversync_device`): „Gerät hinzufügen“ mit QR-Code/Code, Geräteliste, Sync-Status. Relay optional als weiteres Gerät.
  4. Alter Node-Server: bleibt für die Web-App, bis über deren Zukunft entschieden ist (siehe **Offen** in Abschnitt 4). Die Flutter-App braucht ihn nach Schritt 3 nicht mehr; „Mit Server synchronisieren“ wird dann durch „Gerät hinzufügen“ ersetzt. Bis dahin gilt dort die Passwortpflicht (studiplan#48).
  Schritt 1 und 2 ändern dieselben Dateien (Provider, Modelle, Anmeldeseite). Sie sollten nur von einer Session bearbeitet werden, nicht parallel zu anderen Umbauten der Oberfläche.
- Dart-Version: studiplan baut seit studiplan#42 mit Flutter 3.44 (Dart ≥ 3.10) und kann eversync direkt einbinden.
- Web-App: Solange sie über `/api/plan/:username` ganze Pläne schreibt, überschreibt sie zusammengeführte Änderungen (siehe **Offen** in Abschnitt 4).

---

## 10. Erste Meilensteine

1. **Kern ohne Netzwerk:** Datenmodell, HLC, Feld-LWW, Grabsteine, appendOnly, In-Memory-Speicher. Konformitätstests aus focus-flow portiert und grün.
2. **Protokoll:** Push/Pull mit Cursor über In-Memory-Transport, dann HTTP. Fehlerinjektionstests.
3. **SQLite-Speicher** mit Transaktionen und Outbox.
4. **Server** + Docker-Image für arm64, Deployment auf den Pi (eigenes TLS, siehe Abschnitt 8).
5. **Blobs.**
6. **Erste App anbinden:** Streitkarte (einfachster Fall), danach focus-flow.

**Vor Meilenstein 1 entschieden (28.09.2026):**
- Lizenz: MIT
- Server-Binary `eversync-server`, Docker-Image `ghcr.io/nicolasasauer/eversync-server`
- Mindestversion: Dart 3.5 (`sdk: ^3.5.0`) für die reinen Dart-Pakete und den Server. `eversync_flutter` (und `eversync_flutter_scanner`) verlangen seit 11.12.2026 Flutter 3.38 (Dart 3.10), weil sie `sqlite3` 3.x nutzen (SQLite über Build-Hooks, ohne `sqlite3_flutter_libs`). Die CI prüft jeweils die Mindestversion und die aktuelle stabile Version.
- Grabstein-Semantik: späteres `set` belebt wieder, nur mit neuen Feldern (siehe Abschnitt 5)

**Stand:**
- Meilenstein 1 ist umgesetzt (`packages/eversync`).
- Meilenstein 2 ist umgesetzt, einschließlich Geräten als Gegenstelle (`ReplicaPeer`, siehe **Mesh-Modus** in Abschnitt 6): `Relay` (Server-Logik ohne Socket, im Speicher), `SyncApi` (Routing ohne Socket), `InMemoryTransport`, `HttpTransport` (`package:eversync/http.dart`), `SyncClient` mit Cursor pro Gegenstelle, Neubefüllung bei neuer Server-ID, Sync-Status und Backoff. Dazu Uhrversatz, HLC-Begrenzung und Quarantäne wie in Abschnitt 7 beschrieben. Fehlerinjektion: verlorene Anfragen und Antworten, doppelte und vertauschte Zustellung, volle Platte (auch nur bei Daten-Transaktionen), Server-Neustart, Datenverlust am Server, verstellte Uhren; zusätzlich eigenschaftsbasiert.
- Meilenstein 3 ist umgesetzt: `packages/eversync_sqlite` mit `SqliteStore` auf `package:sqlite3` (entschieden 03.10.2026: reines Dart statt `sqflite`, damit dasselbe Paket in Apps auf Android, Windows und Linux und später im Server läuft; 2.x, weil 3.x Dart ≥ 3.10 verlangt). WAL, `synchronous = FULL`, eine Transaktion pro Replica-Vorgang, Kennung und Schemaversion im Dateikopf. Getestet mit Vertragstests gegen beide Speicher, Gleichwertigkeit zu `MemoryStore` (eigenschaftsbasiert, mit Neustarts), voller Platte und echten Prozessabstürzen (Abbruch in der Transaktion, SIGKILL).
- Geräte koppeln (Abschnitt 8) ist umgesetzt in `packages/eversync_device`: Identität, Server auf dem Gerät, Kopplung per QR-Code und Code, synchronisierte Geräteliste, Entfernen, Adress-Rangfolge. Es fehlen noch die Gerätesuche im WLAN (mDNS, braucht `eversync_flutter`) und die Ende-zu-Ende-Verschlüsselung.
- Sync-Planer und Änderungs-Stream (Abschnitt 8, **Sync-Anlässe**) sind umgesetzt (`SyncScheduler`, `Replica.updates`). Den Lebenszyklus bindet `eversync_flutter` an (11.10.2026); Netzwechsel und Hintergrund-Sync folgen dort.
- `packages/eversync_flutter` (11.10.2026): `EverSync.open`, Lebenszyklus, Status- und Geräteseite, „Powered by EverSync“. Damit kann die erste App eversync einbinden.
- Meilenstein 4 ist umgesetzt (`server/`, `eversync-server`):
  - `RelayStore` als Schnittstelle der Relay-Datenhaltung, `SqliteRelayStore` in `eversync_sqlite` (ein Push-Stapel pro Transaktion, WAL, `synchronous = FULL`, eigene Dateikennung).
  - Das Relay wird wie ein Gerät gekoppelt und steht mit Rolle `relay` in der Geräteliste (`DeviceRecord.role`). Je Namensraum führt es die Geräteliste als kleine `Replica` nur aus den `_devices`-Änderungen seines Protokolls; damit gelten dieselben Regeln wie auf den Geräten. Was das Relay selbst schreibt (Kopplung, Entfernen), landet als Änderung im Protokoll.
  - Einladung ohne Namensraum (entschieden 04.10.2026: das Gerät wählt); ein neuer Namensraum entsteht bei der ersten Kopplung. Sitzungen gelten je Namensraum; ein Gerät liest und schreibt nur seinen.
  - Anmeldung und Kopplung liegen gemeinsam für Gerät und Relay in `PeerGate` (`eversync_device`).
  - Weboberfläche auf eigenem Port: Admin-Passwort (beim ersten Start erzeugt, im Log, PBKDF2-gehasht, änderbar, `reset-admin-password`), Sitzungs-Cookie mit `Secure`/`HttpOnly`/`SameSite=Strict`, CSRF-Token, Prüfung des Ursprungs, höchstens 5 Fehlversuche pro Minute, kein JavaScript, strenge CSP. Einladung als QR-Code (SVG) und Code, Geräte je Namensraum, Entfernen mit Rückfrage.
  - Docker-Image `ghcr.io/nicolasasauer/eversync-server` (arm64, amd64), unprivilegierter Nutzer, Volume `/data`, sauberes Beenden bei `docker stop`. Die CI baut es bei jedem Lauf und veröffentlicht es nach einem Merge auf `main`.
  - Gefunden und behoben: Nach einem Neustart der Gegenstelle scheiterte die erste Anfrage an der gehaltenen Verbindung (der Client wiederholt jetzt einmal); der Server beendete sich bei SIGTERM nicht.
  - Laufende Sicherung mit `backup`/`restore` (11.10.2026, `server/README.md`).
  - Noch nicht: Rate-Limit pro Gerät, Verdichtung des Protokolls.
- Aus Abschnitt 6 noch nicht umgesetzt: gzip, Prüfsumme pro Stapel, `/v1/digest`, `/v1/live`, Blobs.
