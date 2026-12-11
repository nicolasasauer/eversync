# eversync_sqlite

Dauerhafter Speicher für eversync auf SQLite, reines Dart über
[`package:sqlite3`](https://pub.dev/packages/sqlite3). Erfüllt dieselbe
`SyncStore`-Schnittstelle wie `MemoryStore`.

- Jede Transaktion der `Replica` ist eine SQLite-Transaktion: Änderung,
  Outbox, materialisierter Zustand, Uhr und Cursor werden gemeinsam
  festgeschrieben oder gar nicht.
- WAL-Modus mit `synchronous = FULL`.
- Dateikopf mit eigener Kennung (`application_id`) und Schemaversion
  (`user_version`): fremde Dateien und Dateien neuerer Versionen werden
  abgelehnt, ältere beim Öffnen migriert.
- Eine Datei pro `Replica` (also pro App bzw. Konto, z. B.
  `studiplan/<konto>`).
- `SqliteRelayStore`: Datenhaltung des Relays (`eversync-server`), ein
  Protokoll aller Namensräume mit lückenloser `seq`, ein Push-Stapel pro
  Transaktion. Eigene Dateikennung, wird nie mit einer Kopie verwechselt.

```dart
import 'package:eversync/eversync.dart';
import 'package:eversync_sqlite/eversync_sqlite.dart';

final store = SqliteStore.open('${dir.path}/studiplan-bachelor.eversync.db');
final replica = await Replica.open(
    schema: schema, deviceId: deviceId, store: store);
// …
await store.close();
```

## Versionen von `package:sqlite3`

Erlaubt sind 2.x und 3.x. Mit Dart 3.5 bis 3.9 gibt es nur 2.x; ab Dart 3.10
löst `pub` 3.x auf, sofern die App nichts anderes verlangt. Das ist wichtig
für Apps mit aktuellem Drift (ab etwa 2.32 nur noch mit `sqlite3` 3.x). Die
CI prüft beide Hauptversionen (Dart 3.5.0 → 2.x, stable → 3.x).

Unterschiede für die App:

- **3.x** bringt SQLite über Build-Hooks selbst mit. `sqlite3_flutter_libs`
  fällt weg, ebenso `package:sqlite3/open.dart`.
- **2.x** braucht eine SQLite-Bibliothek zur Laufzeit (siehe unten).

## In Flutter-Apps (mit `sqlite3` 2.x)

`package:sqlite3` 2.x braucht eine SQLite-Bibliothek zur Laufzeit:

- **Android, iOS, macOS, Windows, Linux:** `sqlite3_flutter_libs` als
  Abhängigkeit der App hinzufügen. Es liefert eine aktuelle SQLite-Version
  mit. Unter Linux genügt sonst auch das System-SQLite (`libsqlite3`).
- Den Pfad liefert z. B. `getApplicationSupportDirectory()` aus
  `path_provider`.
- Ältere Android-Versionen (vor 7) brauchen zusätzlich
  `applyWorkaroundToOpenSqlite3OnOldAndroidVersions()` aus
  `sqlite3_flutter_libs`.

## Tests

```sh
dart test
EVERSYNC_PROPERTY_RUNS=1000 dart test test/equivalence_property_test.dart
```

- `test/store_contract_test.dart`: Vertrag der Speicher-Schnittstelle, gegen
  `MemoryStore` und `SqliteStore` (Arbeitsspeicher und Datei)
- `test/sqlite_store_test.dart`: Neustart, fremde und neuere Dateien, volle
  Platte (`max_page_count`), Fehler beim Festschreiben, Sync über das Relay
- `test/equivalence_property_test.dart`: zufällige Abläufe parallel auf
  `MemoryStore` und `SqliteStore` mit Neustarts zwischendurch, danach
  identischer Zustand, Protokoll, Outbox, Quarantäne und Uhr
- `test/relay_store_test.dart`: Vertrag der Relay-Datenhaltung gegen
  `RelayStorage` und `SqliteRelayStore`, Neustart, Fehler beim
  Festschreiben, fremde Dateien; eigenschaftsbasiert: das Relay auf SQLite
  antwortet auf zufällige Push- und Pull-Folgen (mit Neustarts) genau wie im
  Speicher
- `test/crash_test.dart`: echter Prozess, der mitten in einer Transaktion
  beendet bzw. mit SIGKILL abgeschossen wird; danach ist die Datei
  unversehrt und enthält alles Bestätigte
