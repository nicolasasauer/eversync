# eversync (Dart-Paket)

Kern der Sync-Engine, reines Dart ohne Flutter. Der Kern braucht kein
Netzwerk; der HTTP-Transport liegt getrennt in `package:eversync/http.dart`.

**Datenmodell und Zusammenführung**
- `Hlc`, `HlcClock`: Hybrid Logical Clock, monoton auch bei falsch gehenden Uhren, begrenzt auf `jetzt + maxDrift` beim Empfang, Versatzkorrektur
- `Change`: unveränderliche Änderung, unbekannte Schlüssel bleiben erhalten, Serverstempel (`receivedAt`, `maxDrift`)
- `SyncSchema`, `Collection`, `Field.lww()`, `Collection.appendOnly()`
- `mergeChange`: Feld-LWW, Grabsteine, Anhänge (kommutativ, assoziativ, idempotent)
- `Replica`: lokale Kopie einer App mit Protokoll, Outbox, materialisiertem Zustand und Quarantäne (`quarantine()`, `confirm()`, `discard()`, `flagged()`)
- Interne Sammlungen (`_devices` für die Geräteliste, `setInternal()`/`listInternal()`): werden wie Daten synchronisiert, sind aber für Bibliotheken auf eversync gedacht, nicht für Apps
- `SyncStore`, `MemoryStore`: Speicher-Schnittstelle mit Transaktionen, In-Memory-Implementierung

**Blobs** (Teil 1: Verweis und Speicher)
- `BlobRef`: Verweis in einem Feld (`{"$blob": "sha256:…", "size", "type"}`), `blobRefsIn(fields)` findet alle, auch verschachtelt
- `BlobManifest`: Blöcke zu 256 KiB mit Hash je Block, für fortsetzbare und einzeln geprüfte Übertragung
- `BlobStore`: `MemoryBlobStore` und `FileBlobStore` (`package:eversync/blobs_io.dart`). Sichtbar wird ein Blob erst vollständig und geprüft; jeder Block und jeder Blob entsteht als Zwischendatei und wird nach der Prüfung umbenannt. Gleicher Inhalt liegt nur einmal da.

**Blobs** (Teil 2: Übertragung)
- `SyncApi(backend, blobs: StoreBlobBackend(store, maxBlobBytes:, quotaBytes:))`: `/v1/blobs/…` und Fähigkeit `blobs` in `hello`
- `BlobClient` über `InMemoryTransport.request`/`HttpTransport.request`, `BlobTransfer.upload`/`download`: fortsetzbar, jeder Block geprüft, nichts Halbes sichtbar

**Protokoll**
- `Relay`: Server-Logik ohne Socket (speichert, vergibt `seq`, stempelt, ein Push-Stapel pro Transaktion), kennt keine App-Logik. Datenhaltung über `RelayStore`: `RelayStorage` im Speicher, `SqliteRelayStore` in `eversync_sqlite`
- `ReplicaPeer`: ein Gerät als Gegenstelle (Mesh), dieselbe API wie das Relay
- `SyncApi`: Routing `GET /v1/hello`, `POST /v1/changes`, `GET /v1/changes` ohne Socket, auf einem `SyncBackend` (Relay oder Gerät)
- `SyncTransport`: `InMemoryTransport` (ohne Netzwerk) und `HttpTransport` (`package:eversync/http.dart`)
- `SyncClient`: Runde aus hello (Rolle, Uhrversatz, Kennung der Gegenstelle), Push, Pull ab Cursor; ein Client pro Gegenstelle; `SyncStatus` für die Oberfläche; `Backoff`

**In der App**
- `Replica.updates`: Änderungs-Stream. Eine `ReplicaUpdate` pro festgeschriebener Transaktion, die den sichtbaren Zustand verändert hat (`affects('sessions')`, `entitiesIn(...)`, `remote`, `rebuilt`). Die Oberfläche hört darauf und lädt neu.
- `Replica.importRecords`: einmalige Übernahme vorhandener Daten (z. B. aus der Drift-Datenbank der App). Ein Datensatz wird eine Änderung mit der HLC aus seinem `updatedAt` (Zukunft auf jetzt begrenzt), gelöschte werden Grabsteine. Alles in einer Transaktion mit einer Marke (`importId`), ein zweiter Aufruf tut nichts.
- `ReplicaProjection` mit `ProjectionTarget`: hält eine fremde Datenbank auf dem Stand der Replica (die App liest weiter aus ihren Tabellen, siehe `eversync_drift`). Absturzsicher über einen Cursor auf der Protokollposition, der erst nach dem Schreiben ins Ziel gespeichert wird; geschrieben wird immer der aktuelle Zustand. Neue Schemaversion oder `rebuild()` ersetzt alles.
- `SyncScheduler`: entscheidet, wann synchronisiert wird. Beim Start, 2 s nach eigenen Änderungen (entprellt), alle 5 min im Vordergrund, nach Fehlern mit wachsender Pause; nie zwei Runden gleichzeitig. `pause()`/`resume()` für den Lebenszyklus, `syncNow()` für „Jetzt synchronisieren“, `runOnce()` für den Hintergrund-Sync. Alle Zeiten über `SyncSchedule` anpassbar.

```dart
// Vollständig in example/main.dart
final relay = Relay();
final phone = await Replica.open(
    schema: schema, deviceId: 'phone', store: MemoryStore());
final sync = SyncClient(
    replica: phone, transport: InMemoryTransport.relay(relay));

await phone.set('sessions', 's1', {'subject': 'Mathe'});
await sync.sync();
print(sync.status); // SyncStatus(synced, pending: 0, ...)

// In der App: automatisch synchronisieren und die Anzeige aktualisieren
final scheduler = SyncScheduler(replica: phone, jobs: [SyncScheduler.client(sync)])
  ..start();
phone.updates.where((u) => u.affects('sessions')).listen((_) => reload());
```

## Schema ändern (neue App-Version)

Geräte mit alter und neuer App-Version synchronisieren miteinander. Was eine
ältere Version nicht kennt, bewahrt sie auf und reicht es weiter. Regeln:

- **`version` bei jeder Änderung am Schema erhöhen.** `Replica.open` merkt
  sich die Version und baut bei jedem Wechsel (Update **und** Downgrade) den
  Zustand aus dem Protokoll neu auf. So wird sichtbar, was die vorige Version
  nur aufbewahrt hat; ein `rebuild()` von Hand ist nicht nötig.
  `ReplicaProjection` ersetzt dann auch das Ziel (z. B. die Drift-Tabellen).
- **Feld hinzufügen:** jederzeit. Ältere Geräte übernehmen und
  synchronisieren den Wert, auch wenn sie ihn nicht anzeigen.
- **Sammlung hinzufügen:** jederzeit. Ältere Geräte halten sie nur im
  Protokoll; nach dem Update ist sie da.
- **Feld nicht entfernen, nur nicht mehr schreiben.** Aus dem Schema
  gestrichene Felder können lokal nicht mehr geschrieben werden;
  empfangene Werte bleiben im Protokoll.
- **Nicht umbenennen, nicht den Typ ändern:** stattdessen ein neues Feld.
  Die App liest `neu ?? alt` und schreibt nur noch `neu`. Wer den Bestand
  umziehen will, setzt `neu` für alle Datensätze einmal; laufen dabei
  mehrere Geräte, ergibt das denselben Wert und konvergiert.
- **Sammlung umbenennen:** wie ein Feld, mit neuer Sammlung und einmaliger
  Übernahme (`importRecords` mit dem bisherigen Zeitpunkt der letzten
  Änderung).
- `schema` in jeder Änderung hält fest, mit welcher Version sie entstand.

## In der App erwähnen

Jede App mit eversync zeigt `poweredByEverSync` („Powered by EverSync“) auf der Info-Seite und bei den Sync-Einstellungen, möglichst als Link auf `everSyncUrl`.

## Tests

```sh
dart test
EVERSYNC_PROPERTY_RUNS=5000 dart test test/convergence_property_test.dart test/sync_property_test.dart
EVERSYNC_PROPERTY_SEED=123 dart test test/sync_property_test.dart
```

- `test/conformance_test.dart`: Szenarien nach focus-flow (zwei/drei Geräte, offline, Löschen, Reihenfolge, identische Zeitstempel) plus Uhren, Unbekanntes und `appendOnly`
- `test/convergence_property_test.dart`: zufällige Änderungen auf n Geräten, unordentliche Zustellung mit Duplikaten, Vergleich mit einem unabhängigen Referenzmodell
- `test/sync_test.dart`: Push/Pull mit Cursor, Uhrversatz, Quarantäne, Fehlerinjektion (verlorene Anfragen und Antworten, volle Platte, Server-Neustart, Datenverlust am Server)
- `test/sync_property_test.dart`: zufällige Sync-Runden mit Relay und Mesh, mit Fehlern, verstellten Uhren und Quarantäne-Entscheidungen gegen ein Referenzmodell
- `test/blob_test.dart`: Verweis und Manifest, Vertragstests für beide Blob-Speicher (Abbruch und Fortsetzung, falscher Block, lügendes Manifest, volle Platte, gleichzeitige Übertragung desselben Blobs, Pfad-Tricks)
- `test/blob_transfer_test.dart`: Hoch- und Herunterladen, Abbruch und Fortsetzung in beide Richtungen, Server-Neustart mitten im Upload, verfälschter Block, Grenzen (413, 507), Fehlerstatus, gleichzeitige Uploads, leerer Blob, über HTTP
- `test/import_test.dart`: Import vorhandener Daten (idempotent, Zukunft begrenzt, Fehler vor jedem Schreiben, zwei Geräte mit denselben alten Daten)
- `test/projection_test.dart`: Abbildung in eine fremde Datenbank, Fehler des Ziels, Absturz zwischen Ziel und Cursor, Schemawechsel und `rebuild`, eigenschaftsbasiert mit Fehlern und Neustarts
- `test/migration_test.dart`: neue Sammlung nach dem Update sichtbar, Downgrade und wieder hoch, neues Feld über ein älteres Gerät, kein Neuaufbau bei gleicher Version
- `test/peer_test.dart`: Geräte als Gegenstelle, Weiterreichen, gemischt mit dem Relay, Fehlerinjektion im Mesh
- `test/http_test.dart`: dasselbe Protokoll über echtes HTTP (Loopback)
- `test/relay_test.dart`: Relay-Stapel ganz oder gar nicht, Duplikate im Stapel, `onAccepted`, Pull über fremde Namensräume
- `test/updates_test.dart`: Änderungs-Stream (eigene und empfangene Änderungen, Duplikate, verlierende Änderungen, Rollback, Neuaufbau, Quarantäne)
- `test/scheduler_test.dart`: Sync-Planer mit simulierter Zeit (`fake_async`): Entprellen, Intervall, wachsende Pause nach Fehlern, keine parallelen Runden, Pause/Fortsetzen, Hintergrund-Runde
