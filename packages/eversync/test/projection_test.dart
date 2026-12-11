/// `ReplicaProjection`: Rückschreiben in eine fremde Datenbank (z. B. Drift),
/// absturzsicher über einen Cursor in den Metadaten.
@TestOn('vm')
library;

import 'dart:io';
import 'dart:math';

import 'package:eversync/eversync.dart';
import 'package:test/test.dart';

import 'support/harness.dart';

/// Ein Ziel im Speicher mit einstellbaren Fehlern. Jeder Aufruf ist atomar:
/// Er wirft vor dem ersten Schreiben oder schreibt alles.
final class FakeTarget implements ProjectionTarget {
  final Map<(String, String), Map<String, Object?>> rows = {};
  bool Function() fail = () => false;
  int applies = 0;
  int replaces = 0;

  @override
  Future<void> apply(List<ProjectedRecord> records) async {
    if (fail()) throw StateError('Ziel nicht erreichbar (simuliert)');
    applies++;
    for (final r in records) {
      final v = r.values;
      if (v == null) {
        rows.remove((r.collection, r.entity));
      } else {
        rows[(r.collection, r.entity)] = v;
      }
    }
  }

  @override
  Future<void> replaceAll(
      Set<String> collections, List<ProjectedRecord> records) async {
    if (fail()) throw StateError('Ziel nicht erreichbar (simuliert)');
    replaces++;
    rows.removeWhere((k, _) => collections.contains(k.$1));
    for (final r in records) {
      rows[(r.collection, r.entity)] = r.values!;
    }
  }
}

Future<Map<(String, String), Map<String, Object?>>> expected(
        Replica r, Set<String> collections) async =>
    {
      for (final c in collections)
        for (final s in await r.list(c)) (c, s.entity): s.values,
    };

void main() {
  const collections = {'sessions', 'subjects'};

  test('erster Start bildet Vorhandenes ab, danach jede Änderung', () async {
    final a = await Device.create('a');
    await a.replica.set('sessions', 's1', {'note': 'x'});
    final target = FakeTarget();
    final p = ReplicaProjection(
        replica: a.replica, target: target, collections: collections);
    await p.start();
    expect(target.rows, {
      ('sessions', 's1'): {'note': 'x'}
    });
    expect(target.replaces, 1);

    await a.replica.set('subjects', 'm', {'name': 'Mathe'});
    await a.replica.delete('sessions', 's1');
    await p.catchUp();
    expect(target.rows, {
      ('subjects', 'm'): {'name': 'Mathe'}
    });
    await p.stop();
  });

  test('folgt automatisch, auch empfangenen Änderungen', () async {
    final a = await Device.create('a');
    final b = await Device.create('b');
    final target = FakeTarget();
    final p = ReplicaProjection(
        replica: a.replica, target: target, collections: collections);
    await p.start();
    await b.replica.set('sessions', 's1', {'note': 'von b'});
    await push(b, a);
    for (var i = 0; target.rows.isEmpty && i < 100; i++) {
      await Future<void>.delayed(Duration.zero);
    }
    expect(target.rows, {
      ('sessions', 's1'): {'note': 'von b'}
    });
    await p.stop();
  });

  test('Ziel schlägt fehl: nichts übersprungen, beim nächsten Mal nachgeholt',
      () async {
    final a = await Device.create('a');
    final target = FakeTarget();
    final p = ReplicaProjection(
        replica: a.replica, target: target, collections: collections);
    await p.catchUp();
    target.fail = () => true;
    await a.replica.set('sessions', 's1', {'note': 'x'});
    await expectLater(p.catchUp(), throwsStateError);
    expect(target.rows, isEmpty);
    target.fail = () => false;
    await p.catchUp();
    expect(target.rows, await expected(a.replica, collections));
  });

  test('Absturz zwischen Ziel und Cursor: Neustart schreibt erneut, gleich',
      () async {
    final store = MemoryStore();
    final a = await Device.create('a', store: store);
    final target = FakeTarget();
    await ReplicaProjection(
            replica: a.replica, target: target, collections: collections)
        .catchUp();
    await a.replica.set('sessions', 's1', {'note': 'x'});
    // Der Cursor steht noch vor s1, das Ziel hat s1 schon (Absturz nach dem
    // Schreiben ins Ziel, vor dem Speichern des Cursors).
    target.rows[('sessions', 's1')] = {'note': 'x'};
    final again = await Device.create('a', store: store);
    final p = ReplicaProjection(
        replica: again.replica, target: target, collections: collections);
    await p.catchUp();
    expect(target.rows, await expected(again.replica, collections));
  });

  test('neue Schemaversion oder rebuild: alles wird ersetzt', () async {
    final store = MemoryStore();
    final a = await Device.create('a', store: store);
    await a.replica.set('sessions', 's1', {'note': 'x'});
    final target = FakeTarget();
    await ReplicaProjection(
            replica: a.replica, target: target, collections: collections)
        .catchUp();
    target.rows[('sessions', 'fremd')] = {'note': 'veraltet'};

    final v4 = SyncSchema(
        app: focusFlowSchema.app,
        version: focusFlowSchema.version + 1,
        collections: focusFlowSchema.collections);
    final upgraded = await Device.create('a', store: store, schema: v4);
    await ReplicaProjection(
            replica: upgraded.replica, target: target, collections: collections)
        .catchUp();
    expect(target.rows, await expected(upgraded.replica, collections));
    expect(target.replaces, 2);

    final p = ReplicaProjection(
        replica: upgraded.replica, target: target, collections: collections);
    await p.start();
    target.rows[('sessions', 'fremd')] = {'note': 'veraltet'};
    await upgraded.replica.rebuild();
    for (var i = 0; target.replaces < 3 && i < 100; i++) {
      await Future<void>.delayed(Duration.zero);
    }
    expect(target.rows, await expected(upgraded.replica, collections));
    await p.stop();
  });

  test('Import wird abgebildet', () async {
    final a = await Device.create('a');
    final target = FakeTarget();
    final p = ReplicaProjection(
        replica: a.replica, target: target, collections: collections);
    await p.catchUp();
    await a.replica.importRecords(
        'sessions',
        [
          ImportedRecord(entity: 's1', fields: {'note': 'alt'}, updatedAt: 1)
        ],
        importId: 'v1');
    await p.catchUp();
    expect(target.rows, {
      ('sessions', 's1'): {'note': 'alt'}
    });
  });

  test('nur Datensatz-Sammlungen aus dem Schema', () async {
    final a = await Device.create('a');
    expect(
        () => ReplicaProjection(
            replica: a.replica, target: FakeTarget(), collections: {'gibts'}),
        throwsArgumentError);
    final s = await Device.create('s', schema: streitkarteSchema);
    expect(
        () => ReplicaProjection(
            replica: s.replica, target: FakeTarget(), collections: {'events'}),
        throwsArgumentError);
  });

  final runs =
      int.tryParse(Platform.environment['EVERSYNC_PROPERTY_RUNS'] ?? '') ?? 200;
  test(
      'eigenschaftsbasiert: zufällige Änderungen, Sync, Fehler des Ziels und '
      'Neustarts – am Ende ist das Ziel gleich dem Zustand ($runs Läufe)',
      () async {
    for (var run = 0; run < runs; run++) {
      final random = Random(run);
      final store = MemoryStore();
      final clock = ManualClock();
      var a = await Device.create('a', store: store, clock: clock, seed: run);
      final b = await Device.create('b', clock: clock, seed: run);
      final target = FakeTarget()..fail = () => random.nextInt(4) == 0;
      var p = ReplicaProjection(
          replica: a.replica,
          target: target,
          collections: collections,
          batchSize: 1 + random.nextInt(4));
      for (var step = 0; step < 30; step++) {
        clock.advance(Duration(milliseconds: random.nextInt(3)));
        final d = random.nextBool() ? a : b;
        final entity = 'e${random.nextInt(5)}';
        final collection = random.nextBool() ? 'sessions' : 'subjects';
        final field = collection == 'sessions' ? 'note' : 'name';
        switch (random.nextInt(6)) {
          case 0:
            await d.replica.delete(collection, entity);
          case 1:
            await syncPair(a, b);
          case 2:
            // Neustart: neue Replica und neue Abbildung auf demselben
            // Speicher; was im Speicher war, bleibt.
            a = await Device.create('a',
                store: store, clock: clock, seed: run * 1000 + step + 1);
            p = ReplicaProjection(
                replica: a.replica,
                target: target,
                collections: collections,
                batchSize: 1 + random.nextInt(4));
          case 3:
            try {
              await p.catchUp();
            } on StateError {
              // simulierter Fehler des Ziels
            }
          default:
            await d.replica.set(collection, entity, {field: 'v$step'});
        }
      }
      target.fail = () => false;
      await p.catchUp();
      expect(target.rows, await expected(a.replica, collections),
          reason: 'Lauf $run');
    }
  });
}
