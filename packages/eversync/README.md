# eversync (Dart-Paket)

Kern der Sync-Engine, reines Dart ohne Flutter und ohne Netzwerk.

- `Hlc`, `HlcClock`: Hybrid Logical Clock, monoton auch bei falsch gehenden Uhren
- `Change`: unveränderliche Änderung, unbekannte Schlüssel bleiben erhalten
- `SyncSchema`, `Collection`, `Field.lww()`, `Collection.appendOnly()`
- `mergeChange`: Feld-LWW, Grabsteine, Anhänge (kommutativ, assoziativ, idempotent)
- `Replica`: lokale Kopie einer App mit Protokoll, Outbox und materialisiertem Zustand
- `SyncStore`, `MemoryStore`: Speicher-Schnittstelle mit Transaktionen, In-Memory-Implementierung

```dart
// Vollständig in example/main.dart
final schema = SyncSchema(app: 'focus-flow', version: 3, collections: {
  'sessions': Collection(fields: {
    'subject': const Field.lww(),
    'note': const Field.lww(),
  }),
});

final phone = await Replica.open(
    schema: schema, deviceId: 'phone', store: MemoryStore());
final laptop = await Replica.open(
    schema: schema, deviceId: 'laptop', store: MemoryStore());

await phone.set('sessions', 's1', {'subject': 'Mathe'});
await laptop.set('sessions', 's1', {'note': 'Kapitel 3'});

// Ohne Netzwerk: Änderungen austauschen (Transport folgt in Meilenstein 2).
await laptop.receive(await phone.changes());
await phone.receive(await laptop.changes());

(await phone.get('sessions', 's1'))!.values; // {subject: Mathe, note: Kapitel 3}
```

## Tests

```sh
dart test
EVERSYNC_PROPERTY_RUNS=5000 dart test test/convergence_property_test.dart
EVERSYNC_PROPERTY_SEED=123 dart test test/convergence_property_test.dart
```

- `test/conformance_test.dart`: Szenarien nach focus-flow (zwei/drei Geräte, offline, Löschen, Reihenfolge, identische Zeitstempel) plus Uhren, Unbekanntes und `appendOnly`
- `test/convergence_property_test.dart`: zufällige Änderungen auf n Geräten, unordentliche Zustellung mit Duplikaten, Vergleich mit einem unabhängigen Referenzmodell
