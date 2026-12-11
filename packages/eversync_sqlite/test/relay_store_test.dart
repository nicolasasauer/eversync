/// Relay-Datenhaltung: Vertrag gegen beide Implementierungen und
/// Gleichwertigkeit des Relays auf SQLite und im Speicher.
library;

import 'dart:io';
import 'dart:math';

import 'package:eversync/eversync.dart';
import 'package:eversync_sqlite/eversync_sqlite.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:eversync_sqlite/src/compat.dart';
import 'package:test/test.dart';

import 'support/helpers.dart';

typedef RelayStoreFactory = (RelayStore, Future<void> Function()) Function();

Change change(String id,
        {String app = 'a', String collection = 'c', String note = 'x'}) =>
    Change(
      id: id,
      app: app,
      schema: 1,
      device: 'd',
      hlc: Hlc(baseMillis, 0, 'd'),
      collection: collection,
      entity: 'e',
      op: Ops.set,
      fields: {'note': note},
    );

List<String> ids(Iterable<Change> changes) => [for (final c in changes) c.id];

void main() {
  final factories = <String, RelayStoreFactory>{
    'RelayStorage': () => (RelayStorage(), () async {}),
    'SqliteRelayStore (Arbeitsspeicher)': () {
      final s = SqliteRelayStore.inMemory();
      return (s, s.close);
    },
    'SqliteRelayStore (Datei)': () {
      final dir = tempDir();
      final s = SqliteRelayStore.open('${dir.path}/relay.db');
      return (
        s,
        () async {
          await s.close();
          dir.deleteSync(recursive: true);
        }
      );
    },
  };

  for (final MapEntry(key: name, value: factory) in factories.entries) {
    group(name, () {
      late RelayStore store;
      late Future<void> Function() dispose;

      setUp(() => (store, dispose) = factory());
      tearDown(() => dispose());

      test('anhängen, lesen, Reihenfolge, Duplikat abweisen', () async {
        expect(store.serverId, isNotEmpty);
        expect(await store.transaction((tx) => tx.lastSeq()), 0);
        final seqs = await store.transaction((tx) async => [
              await tx.append(change('1')),
              await tx.append(change('2', app: 'b', collection: '_devices')),
              await tx.append(change('3', note: 'Ä ✓')),
            ]);
        expect(seqs, [1, 2, 3]);
        await store.transaction((tx) async {
          expect(await tx.lastSeq(), 3);
          expect((await tx.change('3'))!.fields, {'note': 'Ä ✓'});
          expect(await tx.change('fehlt'), isNull);
          expect(() => tx.append(change('1')), throwsStateError);
          final ofA = await tx.changesOf('a', 0, 10);
          expect([for (final (s, c) in ofA) '$s:${c.id}'], ['1:1', '3:3']);
          expect(ids([for (final (_, c) in await tx.changesOf('a', 1, 10)) c]),
              ['3']);
          expect(await tx.changesOf('a', 0, 1), hasLength(1));
          expect(ids(await tx.changesIn('_devices')), ['2']);
        });
      });

      test('Fehler in der Transaktion: nichts bleibt zurück', () async {
        await expectLater(store.transaction((tx) async {
          await tx.append(change('1'));
          throw StateError('Abbruch');
        }), throwsStateError);
        expect(await store.transaction((tx) => tx.lastSeq()), 0);
        expect(await store.transaction((tx) => tx.change('1')), isNull);
        // Danach geht es normal weiter.
        expect(await store.transaction((tx) => tx.append(change('1'))), 1);
      });

      test('Transaktion nach dem Ende nicht mehr benutzbar', () async {
        late RelayTransaction leaked;
        await store.transaction((tx) async => leaked = tx);
        expect(() => leaked.lastSeq(), throwsStateError);
      });
    });
  }

  group('SqliteRelayStore', () {
    late Directory dir;
    setUp(() => dir = tempDir());
    tearDown(() => dir.deleteSync(recursive: true));

    test('Daten und Server-Kennung überstehen das Schließen', () async {
      final path = '${dir.path}/relay.db';
      final first = SqliteRelayStore.open(path);
      final id = first.serverId;
      await Relay(storage: first).push([change('1'), change('2')]);
      await first.close();
      final again = SqliteRelayStore.open(path);
      expect(again.serverId, id);
      final pulled = await Relay(storage: again).pull(app: 'a');
      expect(ids(pulled.changes), ['1', '2']);
      expect(pulled.changes.first.server, isNotNull);
      await again.close();
      // Eine neue Datei ist ein neuer Server.
      final other = SqliteRelayStore.open('${dir.path}/neu.db');
      expect(other.serverId, isNot(id));
      await other.close();
    });

    test('fehlschlagendes Festschreiben: Stapel fehlt ganz', () async {
      final store = SqliteRelayStore.inMemory();
      final relay = Relay(storage: store);
      store.debugBeforeCommit = () => throw StateError('Platte voll');
      await expectLater(
          relay.push([change('1'), change('2')]), throwsStateError);
      store.debugBeforeCommit = null;
      expect((await relay.pull(app: 'a')).changes, isEmpty);
      expect((await relay.push([change('1')])).accepted, ['1']);
      await store.close();
    });

    test('fremde und neuere Dateien werden abgelehnt', () async {
      final replicaDb = '${dir.path}/replica.db';
      await SqliteStore.open(replicaDb).close();
      expect(() => SqliteRelayStore.open(replicaDb), throwsStateError);

      final newer = '${dir.path}/neuer.db';
      await SqliteRelayStore.open(newer).close();
      final db = sqlite3.open(newer);
      db.execute('PRAGMA user_version = 99');
      closeDatabase(db);
      expect(() => SqliteRelayStore.open(newer), throwsStateError);

      // Und umgekehrt: Die Relay-Datei ist kein Speicher für eine Kopie.
      final relayDb = '${dir.path}/relay.db';
      await SqliteRelayStore.open(relayDb).close();
      expect(() => SqliteStore.open(relayDb), throwsStateError);
    });
  });

  test('Relay auf SQLite verhält sich wie im Speicher (eigenschaftsbasiert)',
      () async {
    final runs = propertyRuns(defaultRuns: 50);
    final seed = propertySeed();
    for (var run = 0; run < runs; run++) {
      final random = Random(seed + run);
      final dir = tempDir();
      final path = '${dir.path}/relay.db';
      var sqlite = SqliteRelayStore.open(path);
      final memory = Relay(storage: RelayStorage(), clock: () => baseMillis);
      Relay onSqlite() => Relay(storage: sqlite, clock: () => baseMillis);
      final reason = 'Seed ${seed + run}';
      try {
        for (var step = 0; step < 40; step++) {
          final op = random.nextInt(10);
          if (op < 5) {
            final batch = [
              for (var i = random.nextInt(6); i > 0; i--)
                change('${random.nextInt(30)}',
                    app: ['a', 'b', 'c'][random.nextInt(3)],
                    collection: random.nextBool() ? 'c' : '_devices',
                    note: '${random.nextInt(2)}'),
            ];
            Object? errorA;
            Object? errorB;
            PushResult? a;
            PushResult? b;
            try {
              a = await memory.push(batch);
            } catch (e) {
              errorA = e;
            }
            try {
              b = await onSqlite().push(batch);
            } catch (e) {
              errorB = e;
            }
            expect(errorB?.runtimeType, errorA?.runtimeType, reason: reason);
            expect(b?.toJson(), a?.toJson(), reason: reason);
          } else if (op < 9) {
            final app = ['a', 'b', 'c', 'd'][random.nextInt(4)];
            final after = random.nextInt(40);
            final limit = 1 + random.nextInt(8);
            final a = await memory.pull(app: app, after: after, limit: limit);
            final b =
                await onSqlite().pull(app: app, after: after, limit: limit);
            expect(ids(b.changes), ids(a.changes), reason: reason);
            expect([
              for (final c in b.changes) c.toJson()
            ], [
              for (final c in a.changes) c.toJson()
            ], reason: reason);
            expect([b.lastSeq, b.more, b.seqs], [a.lastSeq, a.more, a.seqs],
                reason: reason);
          } else {
            // Neustart des Relays mit derselben Datei.
            await sqlite.close();
            sqlite = SqliteRelayStore.open(path);
          }
        }
        expect(ids(await onSqlite().changesIn('_devices')),
            ids(await memory.changesIn('_devices')),
            reason: reason);
      } finally {
        await sqlite.close();
        dir.deleteSync(recursive: true);
      }
    }
  });
}
