/// `DriftProjectionTarget` und `recordsFromDrift` gegen eine echte
/// Drift-Datenbank (SQLite im Speicher). Die Tabelle legt der Test von Hand
/// an, wie es eine App mit Drift-Codegenerierung täte.
@TestOn('vm')
library;

import 'dart:async';
import 'dart:ffi';
import 'dart:io';
import 'dart:math';

import 'package:drift/drift.dart' hide isNull;
import 'package:drift/native.dart';
import 'package:eversync/eversync.dart';
import 'package:eversync_drift/eversync_drift.dart';
import 'package:sqlite3/open.dart';
import 'package:test/test.dart';

final class TestDb extends GeneratedDatabase {
  TestDb() : super(NativeDatabase.memory());

  @override
  Iterable<TableInfo<Table, dynamic>> get allTables => const [];

  @override
  int get schemaVersion => 1;
}

final schema = SyncSchema(app: 'focus-flow', version: 1, collections: {
  'sessions': Collection(fields: {
    'note': const Field.lww(),
    'durationSeconds': const Field.lww(),
    'done': const Field.lww(),
    'tags': const Field.lww(),
  }),
});

final mapping = DriftTableMapping(table: 'sessions', columns: {
  'note': 'note',
  'durationSeconds': 'duration_seconds',
  'done': 'done',
  'tags': 'tags',
});

void main() {
  // Unter Linux gibt es oft nur libsqlite3.so.0.
  if (Platform.isLinux) {
    open.overrideFor(OperatingSystem.linux, () {
      try {
        return DynamicLibrary.open('libsqlite3.so');
      } on ArgumentError {
        return DynamicLibrary.open('libsqlite3.so.0');
      }
    });
  }

  late TestDb db;
  late Replica replica;

  setUp(() async {
    db = TestDb();
    await db.customStatement('CREATE TABLE sessions ('
        'id TEXT NOT NULL PRIMARY KEY, note TEXT, duration_seconds INTEGER, '
        'done INTEGER, tags TEXT, updated_at INTEGER, is_deleted INTEGER)');
    replica =
        await Replica.open(schema: schema, deviceId: 'a', store: MemoryStore());
  });
  tearDown(() => db.close());

  Future<Map<String, Map<String, Object?>>> rows() async => {
        for (final r in await db
            .customSelect('SELECT id, note, duration_seconds, done, tags '
                'FROM sessions ORDER BY id')
            .get())
          r.data['id'] as String: {...r.data}..remove('id'),
      };

  ReplicaProjection projection() => ReplicaProjection(
        replica: replica,
        target: DriftProjectionTarget(db, {'sessions': mapping}),
        collections: {'sessions'},
      );

  test('Werte landen typgerecht in der Tabelle, Löschen entfernt die Zeile',
      () async {
    final p = projection();
    await p.catchUp();
    await replica.set('sessions', 's1', {
      'note': 'Analysis',
      'durationSeconds': 1500,
      'done': true,
      'tags': ['mathe', 'klausur'],
    });
    await replica.set('sessions', 's2', {'note': 'nur Notiz'});
    await p.catchUp();
    expect(await rows(), {
      's1': {
        'note': 'Analysis',
        'duration_seconds': 1500,
        'done': 1,
        'tags': '["mathe","klausur"]',
      },
      's2': {
        'note': 'nur Notiz',
        'duration_seconds': null,
        'done': null,
        'tags': null
      },
    });
    await replica.set('sessions', 's1', {'note': 'geändert'});
    await replica.delete('sessions', 's2');
    await p.catchUp();
    expect((await rows()).keys, ['s1']);
    expect((await rows())['s1']!['note'], 'geändert');
  });

  test('Drift meldet die Tabelle als geändert (watch lädt neu)', () async {
    final p = projection();
    await p.catchUp();
    final updates = <Set<TableUpdate>>[];
    final sub = db
        .tableUpdates(TableUpdateQuery.onTableName('sessions'))
        .listen(updates.add);
    await replica.set('sessions', 's1', {'note': 'x'});
    await p.catchUp();
    await pumpEventQueue();
    expect(updates, isNotEmpty);
    await sub.cancel();
  });

  test('replaceAll entfernt Zeilen, die es in eversync nicht gibt', () async {
    await db.customStatement(
        "INSERT INTO sessions (id, note) VALUES ('alt', 'veraltet')");
    await replica.set('sessions', 's1', {'note': 'x'});
    await projection().catchUp(); // erster Start: alles ersetzen
    expect((await rows()).keys, ['s1']);
  });

  test('Ziel-Transaktion scheitert: nichts halb, später nachgeholt', () async {
    final p = projection();
    await p.catchUp();
    await replica.set('sessions', 's1', {'note': 'x'});
    await replica.set('sessions', 's2', {'note': 'y'});
    // Tabelle vorübergehend weg: Die Transaktion scheitert beim Schreiben.
    await db.customStatement('ALTER TABLE sessions RENAME TO weg');
    await expectLater(p.catchUp(), throwsA(anything));
    await db.customStatement('ALTER TABLE weg RENAME TO sessions');
    expect(await rows(), isEmpty);
    await p.catchUp();
    expect((await rows()).keys, ['s1', 's2']);
  });

  test('ein Stapel ist eine Transaktion: scheitert einer, fehlt keiner halb',
      () async {
    await db.customStatement('DROP TABLE sessions');
    await db.customStatement('CREATE TABLE sessions ('
        'id TEXT NOT NULL PRIMARY KEY, note TEXT CHECK (note <> \'BOOM\'), '
        'duration_seconds INTEGER, done INTEGER, tags TEXT)');
    final p = projection();
    await p.catchUp();
    await replica.set('sessions', 's1', {'note': 'ok'});
    await replica.set('sessions', 's2', {'note': 'BOOM'});
    await expectLater(p.catchUp(), throwsA(anything));
    expect(await rows(), isEmpty);
    await replica.set('sessions', 's2', {'note': 'repariert'});
    await p.catchUp();
    expect((await rows()).keys, ['s1', 's2']);
  });

  test('vorhandene Daten übernehmen: recordsFromDrift + importRecords',
      () async {
    // Stand der alten App mit Grabstein.
    await db.customStatement('INSERT INTO sessions '
        '(id, note, duration_seconds, done, updated_at, is_deleted) VALUES '
        "('s1', 'alt', 60, 0, 1790000000000, 0), "
        "('s2', 'gelöscht', 30, 0, 1790000001000, 1)");
    final records = await recordsFromDrift(db, mapping,
        updatedAt: (row) => row['updated_at']! as int,
        deleted: (row) => row['is_deleted'] == 1);
    expect(await replica.importRecords('sessions', records, importId: 'v1'), 2);
    expect((await replica.get('sessions', 's1'))?.values,
        {'note': 'alt', 'durationSeconds': 60, 'done': 0});
    expect(await replica.get('sessions', 's2'), isNull);
    // Danach schreibt die Abbildung die Tabelle aus eversync neu: Der
    // Grabstein ist weg, s1 bleibt.
    await projection().catchUp();
    expect((await rows()).keys, ['s1']);
  });

  test(
      'eigenschaftsbasiert: zufällige Änderungen und Fehler, Tabelle = Zustand',
      () async {
    for (var run = 0; run < 30; run++) {
      final random = Random(run);
      await db.customStatement('DELETE FROM sessions');
      replica = await Replica.open(
          schema: schema, deviceId: 'a', store: MemoryStore(), random: random);
      final p = projection();
      for (var step = 0; step < 25; step++) {
        final id = 's${random.nextInt(4)}';
        switch (random.nextInt(5)) {
          case 0:
            await replica.delete('sessions', id);
          case 1:
            await db.customStatement('ALTER TABLE sessions RENAME TO weg');
            try {
              await p.catchUp();
            } catch (_) {
              // simulierter Fehler
            }
            await db.customStatement('ALTER TABLE weg RENAME TO sessions');
          case 2:
            await p.catchUp();
          default:
            await replica.set('sessions', id, {'note': 'v$step'});
        }
      }
      await p.catchUp();
      expect(
          await rows(),
          {
            for (final s in await replica.list('sessions'))
              s.entity: {
                'note': s.values['note'],
                'duration_seconds': null,
                'done': null,
                'tags': null,
              },
          },
          reason: 'Lauf $run');
    }
  });

  test('ungültige Zuordnung', () {
    expect(
        () => DriftTableMapping(table: '', columns: {}), throwsArgumentError);
    expect(() => DriftTableMapping(table: 't', columns: {'a': 'id'}),
        throwsArgumentError);
  });
}
