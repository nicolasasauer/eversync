/// Sicherung und Wiederherstellung der Relay-Datenbank
/// (`SqliteRelayStore.backupTo`, `restore`, `verifyBackup`).
library;

import 'dart:io';

import 'package:eversync/eversync.dart';
import 'package:eversync_sqlite/eversync_sqlite.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:eversync_sqlite/src/compat.dart';
import 'package:test/test.dart';

import 'support/helpers.dart';

void main() {
  late Directory dir;
  String path(String name) => '${dir.path}/$name';

  setUp(() => dir = tempDir());
  tearDown(() => dir.deleteSync(recursive: true));

  Change change(String id) => Change(
        id: id,
        app: 'focus-flow',
        schema: 3,
        device: 'd',
        hlc: Hlc(baseMillis, 0, 'd'),
        collection: 'sessions',
        entity: id,
        op: Ops.set,
        fields: {'note': id},
      );

  Future<List<String>> logIds(SqliteRelayStore store) async {
    final page = await Relay(storage: store)
        .pull(app: 'focus-flow', after: 0, limit: maxBatchSize);
    return [for (final c in page.changes) c.id];
  }

  group('backupTo', () {
    test('Kopie im laufenden Betrieb ist ein lückenloser Anfang des Protokolls',
        () async {
      final store = SqliteRelayStore.open(path('relay.db'));
      addTearDown(store.close);
      final relay = Relay(storage: store, clock: () => baseMillis);
      await relay.push([change('c0')]);

      // Pushes und Sicherung gleichzeitig: Die Sicherung liegt zwischen
      // zwei Transaktionen, nie mitten in einer.
      final pushes = [
        for (var i = 1; i <= 20; i++) relay.push([change('c$i')]),
      ];
      final backup = store.backupTo(path('kopie.db'));
      await Future.wait([...pushes, backup]);

      final n = SqliteRelayStore.verifyBackup(path('kopie.db'));
      expect(n, inInclusiveRange(1, 21));
      final copy = SqliteRelayStore.open(path('kopie.db'));
      addTearDown(copy.close);
      expect(copy.serverId, store.serverId);
      expect(await logIds(copy), (await logIds(store)).sublist(0, n));
    });

    test('Ziel existiert schon: Fehler, nichts überschrieben', () async {
      final store = SqliteRelayStore.open(path('relay.db'));
      addTearDown(store.close);
      File(path('kopie.db')).writeAsStringSync('anderes');
      await expectLater(store.backupTo(path('kopie.db')), throwsA(anything));
      expect(File(path('kopie.db')).readAsStringSync(), 'anderes');
    });
  });

  group('restore', () {
    test('neue Server-Kennung, gleiches Protokoll, alte Datei beiseite',
        () async {
      final store = SqliteRelayStore.open(path('relay.db'));
      await Relay(storage: store).push([change('a'), change('b')]);
      await store.backupTo(path('kopie.db'));
      await Relay(storage: store).push([change('c')]);
      final oldId = store.serverId;
      await store.close();

      final newId = SqliteRelayStore.restore(
          from: path('kopie.db'), to: path('relay.db'));
      expect(newId, isNot(oldId));
      final restored = SqliteRelayStore.open(path('relay.db'));
      addTearDown(restored.close);
      expect(restored.serverId, newId);
      expect(await logIds(restored), ['a', 'b']);
      // Die Sicherung selbst bleibt unverändert, die alte Datei liegt daneben.
      expect(SqliteRelayStore.verifyBackup(path('kopie.db')), 2);
      final aside = dir
          .listSync()
          .map((e) => e.uri.pathSegments.last)
          .where((n) => n.startsWith('relay.db.vor-wiederherstellung-'))
          .toList();
      expect(aside, isNotEmpty);
      final old = SqliteRelayStore.open(path(
          aside.firstWhere((n) => !n.endsWith('-wal') && !n.endsWith('-shm'))));
      addTearDown(old.close);
      expect(await logIds(old), ['a', 'b', 'c']);
    });

    test('Quelle mit -wal (z. B. von Hand kopiert): nichts fehlt', () async {
      final store = SqliteRelayStore.open(path('live.db'));
      addTearDown(store.close);
      final relay = Relay(storage: store, clock: () => baseMillis);
      for (var i = 0; i < 5; i++) {
        await relay.push([change('c$i')]);
      }
      // Kleine Schreibvorgänge stehen noch in live.db-wal.
      expect(File(path('live.db-wal')).lengthSync(), greaterThan(0));
      SqliteRelayStore.restore(from: path('live.db'), to: path('relay.db'));
      expect(SqliteRelayStore.verifyBackup(path('relay.db')), 5);
      expect(
          File(path('relay.db.wiederherstellung-wal')).existsSync(), isFalse);
    });

    test('keine Relay-Datenbank oder beschädigt: Fehler, Ziel unverändert',
        () async {
      final store = SqliteRelayStore.open(path('relay.db'));
      await Relay(storage: store).push([change('a')]);
      await store.close();

      final foreign = sqlite3.open(path('fremd.db'))
        ..execute('CREATE TABLE t (x)');
      closeDatabase(foreign);
      File(path('kaputt.db')).writeAsStringSync('kein SQLite');
      for (final bad in ['fremd.db', 'kaputt.db', 'fehlt.db']) {
        expect(
            () =>
                SqliteRelayStore.restore(from: path(bad), to: path('relay.db')),
            throwsA(anything),
            reason: bad);
      }
      final again = SqliteRelayStore.open(path('relay.db'));
      addTearDown(again.close);
      expect(await logIds(again), ['a']);
      expect(File(path('relay.db.wiederherstellung')).existsSync(), isFalse);
    });
  });

  group('Geräte nach der Wiederherstellung', () {
    late SqliteRelayStore store;
    late Relay relay;
    late SyncClient ca;
    late SyncClient cb;
    late Replica a;
    late Replica b;

    Future<void> openRelay() async {
      store = SqliteRelayStore.open(path('relay.db'));
      relay = Relay(storage: store, clock: () => baseMillis);
    }

    SyncClient clientFor(Replica r) => SyncClient(
          replica: r,
          // Immer das aktuelle Relay, auch nach dem Wiederherstellen.
          transport: _Forward(() => relay),
        );

    setUp(() async {
      await openRelay();
      a = await openReplica(MemoryStore(), deviceId: 'a');
      b = await openReplica(MemoryStore(), deviceId: 'b', seed: 1);
      ca = clientFor(a);
      cb = clientFor(b);
      for (var i = 0; i < 3; i++) {
        await a.set('sessions', 'vorher$i', {'note': 'x'});
      }
      await ca.sync();
      await store.backupTo(path('kopie.db'));
      // Nach der Sicherung: bestätigt, also nicht mehr in A's Outbox.
      for (var i = 0; i < 3; i++) {
        await a.set('sessions', 'nachher$i', {'note': 'y'});
      }
      await ca.sync();
      await cb.sync();
      expect(await a.pending(), isEmpty);
      await store.close();
    });

    tearDown(() => store.close());

    test('restore: nichts geht verloren, neue Änderungen erreichen alle',
        () async {
      SqliteRelayStore.restore(from: path('kopie.db'), to: path('relay.db'));
      await openRelay();

      await b.set('sessions', 'neu', {'note': 'von b'});
      await cb.sync();
      await ca.sync();
      await cb.sync();
      expect(await a.snapshot(), await b.snapshot());
      expect((await a.get('sessions', 'neu'))?.values, {'note': 'von b'});

      // Ein neues Gerät bekommt alles vom Relay.
      final c = await openReplica(MemoryStore(), deviceId: 'c', seed: 2);
      await clientFor(c).sync();
      expect(await c.snapshot(), await a.snapshot());
    });

    test('zum Vergleich: Kopie mit alter Kennung verliert Änderungen',
        () async {
      // So, wie `sqlite3 relay.db ".backup kopie.db"` zurückgespielt würde.
      for (final suffix in const ['', '-wal', '-shm']) {
        final f = File(path('relay.db$suffix'));
        if (f.existsSync()) f.deleteSync();
      }
      File(path('kopie.db')).copySync(path('relay.db'));
      await openRelay();

      await b.set('sessions', 'neu', {'note': 'von b'});
      await cb.sync();
      await ca.sync();
      // A's Cursor steht hinter dem Ende der Sicherung: Die neue Änderung
      // bekommt eine schon vergebene seq und kommt bei A nie an.
      expect(await a.get('sessions', 'neu'), isNull);
      final c = await openReplica(MemoryStore(), deviceId: 'c', seed: 2);
      await clientFor(c).sync();
      expect(await c.get('sessions', 'nachher0'), isNull);
    });
  });
}

/// Transport, der jede Anfrage an das jeweils aktuelle Relay gibt.
final class _Forward implements SyncTransport {
  _Forward(this._relay);

  final Relay Function() _relay;

  @override
  Future<Hello> hello() => InMemoryTransport.relay(_relay()).hello();

  @override
  Future<PushResult> push(List<Change> changes) =>
      InMemoryTransport.relay(_relay()).push(changes);

  @override
  Future<PullResult> pull({
    required String app,
    required int after,
    int limit = maxBatchSize,
  }) =>
      InMemoryTransport.relay(_relay())
          .pull(app: app, after: after, limit: limit);
}
