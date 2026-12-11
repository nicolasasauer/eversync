# Änderungen

## 0.1.0-dev (unveröffentlicht)

- Blobs: `putBlob`, `blob(ref)`, `EverSyncBlobImage`, `BlobPolicy`; nach
  jeder Runde hochladen, vorab laden, aufräumen.
- **Mindestversion Flutter 3.38 (Dart 3.10).** `sqlite3` 3.x bringt SQLite
  über Build-Hooks selbst mit; `sqlite3_flutter_libs` und
  `useSystemSqliteOnLinux` entfallen. Apps mit `sqlite3` 3.x (etwa über
  `sqflite_common_ffi` oder aktuelles Drift) lassen sich jetzt einbinden.
- `EverSync.open(networkChanges:)`: Netzwechsel als Auslöser.
- `EverSync.open`, Lebenszyklus, Status- und Geräteseite, „Powered by
  EverSync“.
