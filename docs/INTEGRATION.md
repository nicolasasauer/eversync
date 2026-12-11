# eversync in eine bestehende Flutter-App einbinden

Am Beispiel **focus-flow** (Lern-Tracking, sqflite, eigener Mesh-Sync). Stand: 11.12.2026. Die Einbindung selbst geschieht im Repo der App; diese Anleitung beschreibt die Schritte und die Stolperstellen. Für Apps mit Drift gilt dasselbe, nur mit `eversync_drift` statt des eigenen Ziels in Schritt 5.

## 0. Voraussetzungen (Stand heute)

| Punkt | Stand |
|---|---|
| `eversync_flutter` mit `sqlite3` 3.x | **entschieden (11.12.2026), PR #30.** Mindestversion Flutter 3.38 (Dart 3.10). focus-flow zieht über `sqflite_common_ffi` bereits `sqlite3` 3.x; mit dem alten `eversync_flutter` (2.x) löste das nicht auf. |
| Bezug der Pakete | **öffentlich (11.12.2026).** Git-URL ohne Token, auch in der CI der App (Abschnitt 2). |
| Relay | `eversync-server` als Container auf dem Pi im Tailnet (`server/README.md`). Ohne Relay synchronisieren die Geräte direkt miteinander. |

## 1. Zielbild

```
App-Code ──schreibt──▶ Replica (eversync.db) ──Sync──▶ Relay / andere Geräte
    ▲                        │
    └──liest── focus_flow.db ◀┘ ReplicaProjection (Rückschreiben, absturzsicher)
```

- **Lesen** bleibt, wie es ist: Provider und Bildschirme lesen weiter aus `focus_flow.db` über `DatabaseService`.
- **Schreiben** geht nur noch über eversync (`replica.set`). Eine `ReplicaProjection` schreibt den zusammengeführten Stand in die Tabellen zurück, nach eigenen und nach empfangenen Änderungen.
- **Ohne Sync voll funktionsfähig:** Die Replica ist lokal; geschrieben und gelesen wird nie über das Netz.
- Der bisherige Mesh-Sync (`sync_service`, `sync_server`, `sync_client`, `sync_api`, `peer_qr`) entfällt. Kopplung, Geräteliste und Status kommen aus `eversync_flutter`.

## 2. Abhängigkeiten

eversync ist öffentlich: Die Pakete kommen als Git-Abhängigkeit **ohne Token**, lokal wie in der CI. Die Bezugsart steht nur in diesem Block der `pubspec.yaml` der App und lässt sich dort austauschen.

```yaml
# ── eversync: Bezug (nur hier ändern) ───────────────────────────────
dependencies:
  eversync_flutter:
    git:
      url: &eversync_url https://github.com/nicolasasauer/eversync  # ← Quelle
      ref: &eversync_ref <Commit oder Tag>                           # ← Version
      path: packages/eversync_flutter
  eversync_flutter_scanner:        # QR-Code scannen (Android, iOS, macOS)
    git:
      url: *eversync_url
      ref: *eversync_ref
      path: packages/eversync_flutter_scanner
# ────────────────────────────────────────────────────────────────────
```

- `eversync_flutter` exportiert `eversync` und `eversync_device` mit; weitere Einträge sind nicht nötig. Beide Pakete kommen so automatisch aus derselben Quelle und Version (YAML-Anker `&eversync_url`, `&eversync_ref`; Merge-Schlüssel `<<:` versteht `pub` nicht).
- **Standard:** wie oben, öffentliche Git-URL, fester `ref` (Commit oder Tag). Nichts weiter nötig, auch nicht in der CI.
- Alternativen:
  - **Pfad** (beide Repos nebeneinander entwickeln): `path: ../eversync/packages/eversync_flutter` statt `git:`, am besten in einer `pubspec_overrides.yaml`, die nicht eingecheckt wird. So bleibt die `pubspec.yaml` beim Standard.
  - **Fork oder Spiegel:** nur `url:` im Block oben ändern.
  - **Privat** (falls eversync wieder privat würde): wie oben; die CI der App braucht dann einen Token als Secret und `git config --global url."https://x-access-token:${TOKEN}@github.com/".insteadOf "https://github.com/"` vor `flutter pub get`.
- Mindestversion: **Flutter 3.38 (Dart 3.10)**.

Plattformen: Android braucht die Berechtigung `INTERNET`, macOS die Entitlements `com.apple.security.network.server`, `…network.client` und `keychain-access-groups` (Geräteschlüssel), iOS und macOS `NSCameraUsageDescription` für den Scanner (`packages/eversync_flutter/README.md`, `packages/eversync_flutter_scanner/README.md`).

## 3. Schema

Ein Feld je Spalte, die zwischen Geräten gleich sein soll. Namen im Schema sind frei; hier camelCase, die Zuordnung zu den Spalten folgt in Schritt 5.

```dart
final focusFlowSchema = SyncSchema(app: 'focus-flow', version: 1, collections: {
  'sessions': Collection(fields: {
    'subject': const Field.lww(),
    'durationSeconds': const Field.lww(),
    'startedAt': const Field.lww(),
    'createdAt': const Field.lww(),
    'updatedAt': const Field.lww(),
    'deviceId': const Field.lww(),
    'note': const Field.lww(),
    'isDeleted': const Field.lww(),   // Papierkorb, siehe unten
    'startedOnId': const Field.lww(),
    'startedOnName': const Field.lww(),
    'endedOnId': const Field.lww(),
    'endedOnName': const Field.lww(),
  }),
  'subjects': Collection(fields: {
    'colorValue': const Field.lww(),
    'iconKey': const Field.lww(),
    'sortOrder': const Field.lww(),
    'updatedAt': const Field.lww(),
    'deviceId': const Field.lww(),
    'isDeleted': const Field.lww(),
    'examDate': const Field.lww(),
  }),
  'timer': Collection(fields: {'state': const Field.lww()}),
});
```

- **Feld-LWW statt Datensatz-LWW:** Ändert ein Gerät die Notiz und ein anderes gleichzeitig die Dauer, bleiben beide Änderungen erhalten. focus-flow verlor bisher eine.
- **Papierkorb:** focus-flow kann gelöschte Sitzungen wiederherstellen. Darum ist „gelöscht“ ein **Feld** (`isDeleted`), kein eversync-`delete`. Wiederherstellen setzt das Feld zurück und gewinnt wie jede neuere Änderung. `replica.delete` nur für endgültiges Entfernen (Papierkorb leeren) verwenden.
- **`subjects`:** Die ID ist der Name (Primärschlüssel `name`). Ein umbenanntes Fach ist damit ein neuer Datensatz; das entspricht dem bisherigen Verhalten.
- **`updatedAt`, `deviceId`:** Die Tabellen verlangen sie (`NOT NULL`), und die App zeigt sie teilweise an. Die App setzt sie bei jedem Schreiben weiter selbst. Für die Zusammenführung zählt die HLC von eversync, nicht `updatedAt`.
- Spätere Änderungen am Schema: `version` erhöhen und die Regeln in `packages/eversync/README.md` („Schema ändern“) beachten.

## 4. eversync öffnen

In `app.dart`, wo bisher `SyncService` und `SyncServer` entstehen:

```dart
final sync = await EverSync.open(
  schema: focusFlowSchema,
  deviceName: deviceName,                         // z. B. aus device_info_plus
  networkChanges: Connectivity().onConnectivityChanged, // optional
);
```

`EverSync.open` legt `eversync.db` im App-Verzeichnis an, den Geräteschlüssel im sicheren Speicher (unter Linux als Datei), startet den Server auf dem Gerät und den Planer und hängt sich an den Lebenszyklus. Beim Beenden: `await sync.close()`.

## 5. Rückschreiben nach `focus_flow.db`

Für Drift gibt es `DriftProjectionTarget` (`packages/eversync_drift`). Für sqflite genügt ein kleines Ziel im App-Code:

```dart
/// Schreibt den Stand von eversync in die Tabellen von focus_flow.db.
final class SqfliteProjectionTarget implements ProjectionTarget {
  SqfliteProjectionTarget(this.db, {this.onChanged});

  final Database db;                     // sqflite
  final void Function()? onChanged;      // z. B. StudyProvider neu laden

  static const _tables = {'sessions': 'sessions', 'subjects': 'subjects'};
  static const _ids = {'sessions': 'id', 'subjects': 'name'};
  static const _columns = {
    'subject': 'subject', 'durationSeconds': 'duration_seconds',
    'startedAt': 'started_at', 'createdAt': 'created_at',
    'updatedAt': 'updated_at', 'deviceId': 'device_id', 'note': 'note',
    'isDeleted': 'is_deleted', 'startedOnId': 'started_on_id',
    'startedOnName': 'started_on_name', 'endedOnId': 'ended_on_id',
    'endedOnName': 'ended_on_name', 'colorValue': 'color_value',
    'iconKey': 'icon_key', 'sortOrder': 'sort_order', 'examDate': 'exam_date',
  };

  Map<String, Object?> _row(ProjectedRecord r) => {
        _ids[r.collection]!: r.entity,
        for (final MapEntry(:key, :value) in r.values!.entries)
          if (_columns.containsKey(key))
            _columns[key]!: value is bool ? (value ? 1 : 0) : value,
      };

  Future<void> _write(Transaction txn, ProjectedRecord r) async {
    final table = _tables[r.collection];
    if (table == null) return;           // z. B. 'timer': eigene Logik
    if (r.values == null) {
      await txn.delete(table, where: '${_ids[r.collection]} = ?',
          whereArgs: [r.entity]);
    } else {
      await txn.insert(table, _row(r),
          conflictAlgorithm: ConflictAlgorithm.replace);
    }
  }

  @override
  Future<void> apply(List<ProjectedRecord> records) async {
    await db.transaction((txn) async {
      for (final r in records) {
        await _write(txn, r);
      }
    });
    onChanged?.call();
  }

  @override
  Future<void> replaceAll(
      Set<String> collections, List<ProjectedRecord> records) async {
    await db.transaction((txn) async {
      for (final c in collections) {
        final table = _tables[c];
        if (table != null) await txn.delete(table);
      }
      for (final r in records) {
        await _write(txn, r);
      }
    });
    onChanged?.call();
  }
}
```

```dart
final projection = ReplicaProjection(
  replica: sync.replica,
  target: SqfliteProjectionTarget(await database.database,
      onChanged: studyProvider.reload),
  collections: {'sessions', 'subjects'},
);
await projection.start();   // nach dem Import (Schritt 7)!
```

Eigenschaften (`ReplicaProjection` im Paket `eversync`): Jeder Aufruf ist eine Transaktion; der Fortschritt wird erst danach gespeichert. Nach einem Absturz kommt derselbe Abschnitt noch einmal, und weil immer der aktuelle Stand geschrieben wird, ist das unschädlich. Neue Schemaversion oder Neuaufbau ersetzen die Tabellen vollständig.

## 6. Schreiben über eversync

`SessionStore` ist schon eine Schnittstelle. Eine Umsetzung, die liest wie bisher und über eversync schreibt:

```dart
final class EverSyncSessionStore implements SessionStore {
  EverSyncSessionStore(this.sync, this.local);

  final EverSync sync;
  final DatabaseService local;          // liest aus focus_flow.db

  Replica get _r => sync.replica;

  @override
  Future<void> saveSession(StudySession s) =>
      _r.set('sessions', s.id, _sessionFields(s));   // aus s.toMap(), camelCase

  @override
  Future<StudySession?> deleteSession(String id,
      {required String deviceId, DateTime? now}) async {
    final at = (now ?? DateTime.now()).toUtc().millisecondsSinceEpoch;
    await _r.set('sessions', id,
        {'isDeleted': true, 'updatedAt': at, 'deviceId': deviceId});
    return local.getSession(id);   // Projektion kann kurz hinterher sein
  }

  @override
  Future<void> saveSubject(Subject s) =>
      _r.set('subjects', s.name, _subjectFields(s));

  // Lesen: unverändert aus focus_flow.db.
  @override
  Future<StudySession?> getSession(String id) => local.getSession(id);
  // … getSessions, getSubjects ebenso.

  // Archiv-Import (bisher mergeSessions/mergeSubjects mit LWW nach
  // updatedAt): als Import mit eigener ID, siehe Schritt 7.
}
```

Wichtig:
- **Nach dem Schreiben kurz warten**, bevor man die Tabelle liest: Die Projektion läuft nach jeder Transaktion, aber asynchron. Wo der Code direkt nach dem Speichern neu liest, `await projection.catchUp()` dazwischen setzen oder auf `onChanged` warten.
- `mergeSessions`/`mergeSubjects` braucht kein Sync mehr. Für den **Archiv-Import** (`data_archive.dart`) `replica.importRecords(..., importId: <Hash der Archivdatei>)` verwenden. Das ist LWW nach `updatedAt` wie bisher und idempotent.
- Die alte Tabelle nicht mehr direkt beschreiben (außer durch die Projektion). Sonst überschreibt der nächste Neuaufbau die Änderung.

## 7. Vorhandene Daten einmalig übernehmen

Beim ersten Start der neuen Version, **vor** `projection.start()`:

```dart
final db = await database.database;
List<ImportedRecord> recordsOf(List<Map<String, Object?>> rows, String id,
        Map<String, Object?> Function(Map<String, Object?>) fields) =>
    [
      for (final row in rows)
        ImportedRecord(
          entity: row[id]! as String,
          fields: fields(row),
          updatedAt: (row['updated_at'] as num?)?.toInt() ?? 0,
        ),
    ];

await sync.replica.importRecords(
    'sessions',
    recordsOf(await db.query('sessions'), 'id', sessionFieldsFromRow),
    importId: 'focus-flow-legacy-v1:sessions');
await sync.replica.importRecords(
    'subjects',
    recordsOf(await db.query('subjects'), 'name', subjectFieldsFromRow),
    importId: 'focus-flow-legacy-v1:subjects');
```

- **Je Sammlung eine eigene `importId`.** eversync merkt sich die ID für die ganze Replica, nicht je Sammlung. Mit derselben ID für `sessions` und `subjects` würde der zweite Import still übergangen (in focus-flow durch einen Test aufgefallen).
- **Gelöschte Zeilen** (`is_deleted = 1`) mit `isDeleted: true` als Feld übernehmen, nicht mit `deleted: true`. So bleiben sie im Papierkorb wiederherstellbar.
- **`updated_at`** wird zur HLC: Bei Konflikten gewinnt, was zuletzt geändert wurde, auch wenn mehrere Geräte dieselben alten Daten importieren (der bisherige Sync hat sie oft schon geteilt). Die Standardfächer haben `updated_at = 0`; jede echte Änderung gewinnt gegen sie.
- Ein Zeitpunkt in der Zukunft (falsche Uhr) wird auf jetzt begrenzt, damit er am Relay nicht in Quarantäne landet.
- Der Import läuft in **einer** Transaktion und merkt sich die `importId`; ein zweiter Aufruf tut nichts. Nach einem Absturz mittendrin wird er beim nächsten Start vollständig wiederholt.
- Danach schreibt die Projektion die Tabellen beim ersten Start einmal komplett neu (`replaceAll`). Es geht nichts verloren, weil alle Zeilen vorher importiert wurden.

## 8. Der geteilte Timer

`TimerSync` hält die Stoppuhr auf allen Geräten gleich und hat eine eigene Zusammenführung: Liefen auf zwei Geräten getrennte Messungen, wird die ältere als Sitzung gespeichert. Das ist App-Logik und bleibt in focus-flow:

- Der Zustand liegt als JSON im Feld `state` des Datensatzes `timer/current`.
- Lokale Änderungen setzen ihn mit `replica.set('timer', 'current', {'state': …})`; eversync verteilt ihn rasch (Planer: etwa 2 s nach einer eigenen Änderung; Empfangenes reicht jedes Gerät nach etwa 1 s weiter, `SyncSchedule`).
- Auf `sync.replica.updates.where((u) => u.remote && u.affects('timer'))` hören, den neuen Stand mit dem vorigen vergleichen und wie bisher die verdrängte Messung als Sitzung speichern (`replica.set('sessions', …)`). Weil das auf jedem Gerät deterministisch aus beiden Ständen folgt, entsteht dieselbe Sitzung (gleiche ID ableiten, z. B. aus Start und Gerät).

## 9. Kopplung, Relay, Oberfläche

- `sync_screen.dart`/`peer_qr.dart` ersetzen durch:

  ```dart
  EverSyncStatusTile(sync: sync, onTap: () => Navigator.push(context,
      MaterialPageRoute(builder: (_) => EverSyncDevicesPage(
        sync: sync,
        scanQrCode: scanEverSyncQrCode,       // eversync_flutter_scanner
        onOpenLink: (uri) => launchUrl(uri),
      ))));
  ```

  Unter Windows und Linux `scanQrCode` weglassen; dort wird der Code getippt.
- **Relay einrichten:** Container auf dem Pi starten (`server/README.md`), dann auf dem Pi `docker exec -it eversync-server eversync-server invite` und den QR-Code in der App scannen (oder die Weboberfläche nutzen). Alle Geräte, die mit diesem Gerät gekoppelt sind, nutzen das Relay nach ihrem nächsten Sync ebenfalls.
- Auch im Tailnet melden sich Geräte mit ihrem Schlüssel an (signierte Challenge, TLS mit Fingerabdruck). Ohne Kopplung bekommt niemand Daten; das erledigt focus-flow Issue #1.
- **„Powered by EverSync“** auf der Info-Seite und in den Sync-Einstellungen: `PoweredByEverSync(onOpenLink: …)` (die Geräteseite zeigt es schon).

## 10. Umstellung auf allen Geräten

- Alte und neue App-Version synchronisieren **nicht** miteinander (anderes Protokoll). Alle Geräte möglichst zeitnah aktualisieren. Was ein Gerät in der Zwischenzeit erfasst, geht nicht verloren: Es wird beim ersten Start der neuen Version importiert.
- Jedes Gerät importiert seine eigene `focus_flow.db`. Überschneidungen führt eversync zusammen (zuletzt geändert gewinnt, Felder einzeln).
- Danach einmal koppeln: entweder alle mit dem Relay oder ein Gerät mit dem Relay und die übrigen mit diesem Gerät.

## 10a. Übergang: parallel zum alten Sync, hinter einem Schalter

So läuft focus-flow zuerst (Entscheidung 11.12.2026): Der alte Sync bleibt unverändert, eversync kommt hinter einem Schalter dazu, der standardmäßig **aus** ist.

- **Aus heißt aus:** Kein `EverSync.open`, also keine Datei, kein Server, kein Schlüssel. Auch die Einstellungen der App bleiben unberührt; der Schalter wird erst gespeichert, wenn jemand ihn betätigt. Tests prüfen genau das, mit Gegenprobe.
- **Keine Projektion wie in Schritt 5**, solange der alte Sync noch in dieselben Tabellen schreibt. `replaceAll` beim ersten Start und Schreiben ohne Vergleich könnten sonst eine Zeile überschreiben, die der alte Sync gerade gebracht hat.
- Stattdessen eine **Brücke**, die in beide Richtungen abgleicht. Sie nutzt dieselbe Regel wie der alte Sync (in focus-flow: neueres `updatedAt` gewinnt, bei Gleichstand die größere Geräte-ID) und schreibt nur über dessen Merge-Funktion in die Tabellen. So überschreibt sie nie etwas Neueres, auch wenn der alte Sync mitten im Abgleich schreibt, und löscht nichts. Gelöscht wird weiter über das `isDeleted`-Feld. Ein zweiter Abgleich ändert nichts.
- Anstoß: nach jeder lokalen Änderung (gebündelt), nach empfangenen eversync-Änderungen (`replica.updates` mit `remote`) und beim Start. Der Import (Schritt 7) läuft beim ersten Einschalten.
- In dieser Phase gewinnen ganze Zeilen, wie im alten Sync. Feld-LWW (Schritt 3) greift erst nach der Umstellung, wenn der alte Sync entfällt und die Projektion aus Schritt 5 übernimmt.
- Ausschalten schließt eversync und behält dessen Daten; Wiedereinschalten setzt dort fort, ohne doppelten Import.

## 11. Tests in der App

- Unit-Tests ohne Dateien: `Replica.open(store: MemoryStore(), …)` und das eigene Projektionsziel gegen eine sqflite-In-Memory-Datenbank (`sqflite_common_ffi`).
- Zwei Geräte ohne Netzwerk: zwei Replicas und `syncPair`-artig `b.receive(await a.changes())`, oder `Relay` + `InMemoryTransport` (siehe `packages/eversync/README.md`).
- Die bestehenden Widget-Tests mit synchronem `SessionStore` bleiben unverändert.
- Konflikttests aus focus-flow (`test/services/sync_conflict_test.dart`) lassen sich gegen eversync weiterführen; die Szenarien sind in `packages/eversync/test/conformance_test.dart` bereits abgedeckt.

## 12. Prüfliste

- [ ] `eversync_flutter` ab PR #30 (Flutter ≥ 3.38)
- [ ] Abhängigkeiten mit öffentlicher Git-URL und festem `ref` (Abschnitt 2)
- [ ] Schema (Abschnitt 3), `EverSync.open` (4), Projektion (5), `EverSyncSessionStore` (6)
- [ ] Import vor `projection.start()` (7), Papierkorb als Feld
- [ ] Timer-Logik auf `replica.updates` (8)
- [ ] alter Mesh-Sync entfernt, Geräteseite und „Powered by EverSync“ (9)
- [ ] auf zwei echten Geräten und mit dem Relay geprüft: offline ändern, wieder online, Papierkorb, Timer
