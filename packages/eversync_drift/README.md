# eversync_drift

eversync in einer App mit bestehender [Drift](https://drift.simonbinder.eu)-Datenbank
(entschieden 10.12.2026, `docs/PLAN.md` 3.5): eversync hält die
synchronisierten Sammlungen in seiner eigenen Datei (`eversync.db`), und eine
`ReplicaProjection` schreibt den Stand in die Tabellen der App zurück. Die App
liest weiter mit ihren Drift-Abfragen und `watch()`-Streams; **geschrieben
wird nur noch über eversync** (`replica.set`/`delete`).

```dart
final mapping = DriftTableMapping(table: 'sessions', columns: {
  'note': 'note',                         // Feld im Schema → Spalte
  'durationSeconds': 'duration_seconds',
});

// Einmalig beim Umstieg: vorhandene Zeilen übernehmen.
final records = await recordsFromDrift(db, mapping,
    updatedAt: (row) => row['updated_at']! as int,
    deleted: (row) => row['is_deleted'] == 1);
await sync.replica.importRecords('sessions', records, importId: 'focus-flow-v1');

// Danach dauerhaft: Drift auf dem Stand von eversync halten.
final projection = ReplicaProjection(
  replica: sync.replica,
  target: DriftProjectionTarget(db, {'sessions': mapping}),
  collections: {'sessions'},
);
await projection.start();
```

## Verhalten

- Jeder Aufruf des Ziels ist **eine** Drift-Transaktion. Danach meldet Drift
  die Tabellen als geändert, `watch()`-Abfragen laden neu.
- Absturzsicher ohne gemeinsame Transaktion beider Dateien: Der Fortschritt
  steht in eversync und wird erst nach dem Schreiben in Drift gespeichert.
  Geschrieben wird immer der aktuelle Zustand, eine Wiederholung ist also
  unschädlich (siehe `ReplicaProjection` im Paket `eversync`).
- Upsert über die ID-Spalte (Primärschlüssel oder `UNIQUE`). Felder ohne Wert
  werden `NULL`; die Spalten müssen das erlauben.
- Werte: Text, Zahl, `NULL` unverändert, `bool` als 0/1, Listen und Objekte
  als JSON-Text.
- Beim ersten Start, bei neuer Schemaversion und nach `rebuild()` ersetzt die
  Abbildung den Inhalt der Tabellen vollständig. Zeilen, die es in eversync
  nicht gibt, verschwinden dabei. Deshalb **zuerst importieren**, dann die
  Abbildung starten.

## Versionen

`drift` 2.18 bis 2.31 passt zu `sqlite3` 2.x, das auch `eversync_sqlite`
nutzt. Neuere Drift-Versionen verlangen `sqlite3` 3.x; dafür muss
`eversync_sqlite` erst `sqlite3` 3.x zulassen (offen, siehe `docs/PLAN.md`).

## Tests

```sh
dart test
```

`test/drift_target_test.dart` gegen eine echte Drift-Datenbank (SQLite im
Speicher, ohne Codegenerierung): Typen, Löschen, `watch`-Benachrichtigung,
`replaceAll`, Fehler und Atomarität eines Stapels, Import mit
`recordsFromDrift`, eigenschaftsbasiert mit Fehlern des Ziels.
