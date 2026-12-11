import 'dart:io';

import 'package:eversync/eversync.dart';
import 'package:eversync_sqlite/eversync_sqlite.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:eversync_sqlite/src/compat.dart';
import 'package:test/test.dart';

import 'support/helpers.dart';

void main() {
  late Directory dir;
  late String path;

  setUp(() {
    dir = tempDir();
    path = '${dir.path}/app.db';
  });
  tearDown(() => dir.deleteSync(recursive: true));

  test('WAL, synchronous = FULL, Kennung und Schemaversion', () async {
    final store = SqliteStore.open(path);
    addTearDown(store.close);
    final db = store.database;
    expect(db.select('PRAGMA journal_mode').single.columnAt(0), 'wal');
    expect(db.select('PRAGMA synchronous').single.columnAt(0), 2);
    expect(db.select('PRAGMA application_id').single.columnAt(0),
        SqliteStore.applicationId);
    expect(db.select('PRAGMA user_version').single.columnAt(0),
        SqliteStore.schemaVersion);
  });

  test('alles übersteht das Schließen und erneute Öffnen', () async {
    final clock = ManualClock();
    var store = SqliteStore.open(path);
    var replica = await openReplica(store, clock: clock);
    final c1 = await replica.set('sessions', 's1', {'note': 'eins'});
    await replica.set('sessions', 's2', {'note': 'zwei'});
    await replica.delete('sessions', 's2');
    await replica.append('events', {'text': 'Start'});
    await replica.setMeta('peer:relay:cursor', '42');
    final storeId = await replica.storeId();
    final snapshot = await replica.snapshot();
    final lastHlc = replica.clock;
    await store.close();

    // Neustart mit zurückgesprungener Wanduhr.
    clock.advance(const Duration(hours: -3));
    store = SqliteStore.open(path);
    addTearDown(store.close);
    replica = await openReplica(store, clock: clock, seed: 1);
    expect(await replica.snapshot(), snapshot);
    expect(await replica.values('sessions', 's1'), {'note': 'eins'});
    expect(await replica.get('sessions', 's2'), isNull);
    expect([for (final c in await replica.pending()) c.id].first, c1.id);
    expect(await replica.pending(), hasLength(4));
    expect(await replica.meta('peer:relay:cursor'), '42');
    expect(await replica.storeId(), storeId);
    final next = await replica.set('sessions', 's1', {'note': 'neu'});
    expect(next.hlc > lastHlc, isTrue);
    expect(await replica.values('sessions', 's1'), {'note': 'neu'});
  });

  test('fremde Datei wird abgelehnt und nicht verändert', () async {
    final db = sqlite3.open(path)
      ..execute('CREATE TABLE notes (x TEXT)')
      ..execute("INSERT INTO notes VALUES ('wichtig')");
    closeDatabase(db);
    expect(() => SqliteStore.open(path), throwsStateError);
    final again = sqlite3.open(path);
    addTearDown(() => closeDatabase(again));
    expect(again.select('SELECT x FROM notes').single['x'], 'wichtig');
    expect(
        again.select("SELECT name FROM sqlite_master WHERE name = 'changes'"),
        isEmpty);
  });

  test('Datei einer neueren Version wird abgelehnt', () async {
    await SqliteStore.open(path).close();
    final db = sqlite3.open(path)..execute('PRAGMA user_version = 99');
    closeDatabase(db);
    expect(
        () => SqliteStore.open(path),
        throwsA(isA<StateError>()
            .having((e) => e.message, 'message', contains('neueren'))));
  });

  test(
      'volle Platte: Schreiben schlägt fehl, nichts geht verloren, '
      'danach geht es weiter', () async {
    final store = SqliteStore.open(path);
    addTearDown(store.close);
    final replica = await openReplica(store);
    await replica.set('sessions', 's1', {'note': 'vorher'});
    final before = await replica.snapshot();
    final count = await replica.changeCount();

    final db = store.database;
    final pages = db.select('PRAGMA page_count').single.columnAt(0) as int;
    db.execute('PRAGMA max_page_count = $pages');
    final big = 'x' * 200000;
    await expectLater(replica.set('sessions', 's2', {'note': big}),
        throwsA(isA<SqliteException>()));
    expect(await replica.snapshot(), before);
    expect(await replica.changeCount(), count);
    expect(await replica.pending(), hasLength(1));

    db.execute('PRAGMA max_page_count = 1073741823');
    await replica.set('sessions', 's2', {'note': big});
    expect((await replica.values('sessions', 's2'))!['note'], big);
    expect(db.select('PRAGMA integrity_check').single.columnAt(0), 'ok');
  });

  test('Fehler beim Festschreiben: zurückgerollt', () async {
    final store = SqliteStore.open(path);
    addTearDown(store.close);
    final replica = await openReplica(store);
    await replica.set('sessions', 's1', {'note': 'vorher'});
    store.debugBeforeCommit = () => throw StateError('Absturz beim Commit');
    await expectLater(
        replica.set('sessions', 's1', {'note': 'nachher'}), throwsStateError);
    store.debugBeforeCommit = null;
    expect(await replica.values('sessions', 's1'), {'note': 'vorher'});
    expect(await replica.changeCount(), 1);
  });

  test('geschlossener Speicher lehnt ab', () async {
    final store = SqliteStore.open(path);
    await store.close();
    await store.close();
    await expectLater(
        store.transaction((t) => t.changeCount()), throwsStateError);
  });

  test('zwei Speicher auf derselben Datei warten aufeinander', () async {
    final a = SqliteStore.open(path);
    final b = SqliteStore.open(path);
    addTearDown(a.close);
    addTearDown(b.close);
    final ra = await openReplica(a, deviceId: 'a');
    await ra.set('sessions', 's1', {'note': 'von a'});
    final rb = await openReplica(b, deviceId: 'a', seed: 1);
    expect(await rb.values('sessions', 's1'), {'note': 'von a'});
  });

  test('Sync über das Relay mit dauerhaften Speichern', () async {
    final relay = Relay(clock: () => baseMillis);
    final storeA = SqliteStore.open('${dir.path}/a.db');
    final storeB = SqliteStore.open('${dir.path}/b.db');
    addTearDown(storeA.close);
    addTearDown(storeB.close);
    final a = await openReplica(storeA, deviceId: 'a');
    final b = await openReplica(storeB, deviceId: 'b', seed: 1);
    final ca =
        SyncClient(replica: a, transport: InMemoryTransport.relay(relay));
    final cb =
        SyncClient(replica: b, transport: InMemoryTransport.relay(relay));
    await a.set('sessions', 's1', {'note': 'A'});
    await b.set('sessions', 's1', {'durationSeconds': 60});
    await ca.sync();
    await cb.sync();
    await ca.sync();
    expect(await a.snapshot(), await b.snapshot());
    expect(
        await a.values('sessions', 's1'), {'note': 'A', 'durationSeconds': 60});
    expect(await a.pending(), isEmpty);
    expect(await b.pending(), isEmpty);
  });
}

extension on Replica {
  Future<Map<String, Object?>?> values(
          String collection, String entity) async =>
      (await get(collection, entity))?.values;
}
