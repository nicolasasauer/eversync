/// Geräte als Gegenstelle (Mesh), allein und gemischt mit dem Relay.
library;

import 'package:eversync/eversync.dart';
import 'package:test/test.dart';

import 'support/harness.dart';
import 'support/sync_harness.dart';

const _minute = Duration(minutes: 1);

void main() {
  late TestServer server;

  setUp(() => server = TestServer());

  test('zwei Geräte ohne Relay, mit Cursor in beide Richtungen', () async {
    final a = await SyncDevice.create('a', server);
    final b = await SyncDevice.create('b', server);
    await a.replica.set('sessions', 's1', {'note': 'A'});
    await b.replica.set('subjects', 'm', {'name': 'Mathe'});

    final first = await a.syncWith(b);
    expect(first.ok, isTrue);
    expect(first.pushed, 1);
    expect(first.pulled, 1);
    expect(await b.values('sessions', 's1'), {'note': 'A'});
    expect((await a.replica.get('subjects', 'm'))!.values, {'name': 'Mathe'});

    // Nichts Neues: weder hin noch zurück wird etwas erneut übertragen.
    final second = await a.syncWith(b);
    expect(second.pushed, 0);
    expect(second.pulled, 0);
    expect(await a.replica.meta('peer:device:b:pushed'), '2');

    await b.replica.set('sessions', 's1', {'durationSeconds': 60});
    expect((await a.syncWith(b)).pulled, 1);
    expect(
        await a.values('sessions', 's1'), {'note': 'A', 'durationSeconds': 60});
    await expectConverged([a.device, b.device]);
    // Ohne Relay bleibt alles in der Outbox, der Status ist trotzdem synchron.
    final (client, _) = a.peerLink(b);
    expect(client.status.state, SyncState.synced);
    expect(client.status.pendingChanges, 3);
  });

  test('Weiterreichen über mehrere Geräte (A – B – C)', () async {
    final a = await SyncDevice.create('a', server);
    final b = await SyncDevice.create('b', server);
    final c = await SyncDevice.create('c', server);
    await a.replica.set('sessions', 's1', {'note': 'von A'});
    await c.replica.set('sessions', 's2', {'note': 'von C'});
    await a.syncWith(b);
    await c.syncWith(b);
    await a.syncWith(b);
    expect(await c.values('sessions', 's1'), {'note': 'von A'});
    expect(await a.values('sessions', 's2'), {'note': 'von C'});
    await expectConverged([a.device, b.device, c.device]);
  });

  test(
      'gemischt: Änderungen aus dem Mesh erreichen das Relay, Stempel '
      'kommen über das Mesh zurück', () async {
    final a = await SyncDevice.create('a', server);
    final b = await SyncDevice.create('b', server);
    final c = await SyncDevice.create('c', server); // nie am Relay
    final fromC = await c.replica.set('sessions', 's1', {'note': 'von C'});
    await c.syncWith(b);
    // B reicht die Änderung von C an das Relay weiter.
    expect([for (final p in await b.replica.pending()) p.id], [fromC.id]);
    await b.sync();
    expect(await b.replica.pending(), isEmpty);
    await a.sync();
    expect(await a.values('sessions', 's1'), {'note': 'von C'});
    // C bekommt über B die gestempelte Kopie; seine Outbox leert sich,
    // obwohl C nie mit dem Relay gesprochen hat.
    expect(await c.replica.pending(), hasLength(1));
    await c.syncWith(b);
    expect(await c.replica.pending(), isEmpty);
    final stored =
        (await c.replica.changes()).singleWhere((x) => x.id == fromC.id);
    expect(stored.server, isNotNull);
    await expectConverged([a.device, b.device, c.device]);
  });

  test('Sync mit sich selbst wird abgelehnt', () async {
    final a = await SyncDevice.create('a', server);
    final self = SyncClient(
        replica: a.replica,
        transport: InMemoryTransport.backend(ReplicaPeer(a.replica)),
        peer: 'self');
    final report = await self.sync();
    expect(report.ok, isFalse);
    expect(self.status.state, SyncState.error);
    expect(report.error.toString(), contains('sich selbst'));
  });

  test('gelöschte App-Daten: das Gerät ist eine neue Gegenstelle', () async {
    final a = await SyncDevice.create('a', server);
    final b = await SyncDevice.create('b', server);
    await a.replica.set('sessions', 's1', {'note': 'x'});
    await a.syncWith(b);
    expect(await b.replica.list('sessions'), hasLength(1));

    // B neu installiert: neuer Speicher, gleiche Gerätekennung.
    final b2 = await SyncDevice.create('b', server, seed: 1);
    final client = SyncClient(
        replica: a.replica,
        transport: InMemoryTransport.backend(ReplicaPeer(b2.replica)),
        peer: 'device:b');
    final report = await client.sync();
    expect(report.refilled, isTrue);
    expect(report.pushed, 1);
    expect(await b2.values('sessions', 's1'), {'note': 'x'});
  });

  test('die Uhr eines Geräts ist keine Zeitquelle', () async {
    final a = await SyncDevice.create('a', server);
    final b = await SyncDevice.create('b', server,
        clockSkew: const Duration(hours: 1));
    await a.sync(); // Relay: kein Versatz
    await b.replica.set('sessions', 's1', {'note': 'B, Uhr +1 h'});
    final (client, _) = a.peerLink(b);
    await client.sync();
    expect(client.status.clockOffset, const Duration(hours: 1).inMilliseconds);
    expect(client.status.clockCorrected, isFalse);
    expect(a.replica.clockOffset, 0);
    // Die HLC von A wird nur bis jetzt + maxDrift gezogen.
    expect(a.replica.clock.millis,
        a.clock.millis + const Duration(minutes: 5).inMilliseconds);
    // Über das Relay kommt die Änderung von B in Quarantäne, sobald B sie dort
    // abliefert – bei allen gleich.
    await b.sync();
    await a.sync();
    expect(await a.values('sessions', 's1'), isNull);
    expect(await a.replica.quarantine(), hasLength(1));
    await expectConverged([a.device, b.device]);
  });

  test('Relay und Mesh abwechselnd: überall derselbe Stand', () async {
    final a = await SyncDevice.create('a', server);
    final b = await SyncDevice.create('b', server);
    final c = await SyncDevice.create('c', server);
    for (var i = 0; i < 4; i++) {
      advanceAll(server, [a, b, c], _minute);
      await a.replica.set('sessions', 's1', {'note': 'A$i'});
      await b.replica.set('sessions', 's1', {'durationSeconds': i});
      await c.replica.delete('sessions', 's${i % 2}');
      if (i.isEven) {
        await a.syncWith(c);
        await b.sync();
      } else {
        await c.sync();
        await b.syncWith(a);
      }
    }
    await settle([a, b, c]);
    await expectConverged([a.device, b.device, c.device]);
    for (final d in [a, b, c]) {
      expect(await d.replica.pending(), isEmpty, reason: d.id);
    }
  });

  group('Fehlerinjektion im Mesh', () {
    test('Antwort auf den Push geht verloren: kein Verlust, kein Duplikat',
        () async {
      final a = await SyncDevice.create('a', server);
      final b = await SyncDevice.create('b', server);
      await a.replica.set('sessions', 's1', {'note': 'x'});
      final (client, faults) = a.peerLink(b);
      faults.script.addAll([Fault.none, Fault.dropResponse]);
      expect((await client.sync()).ok, isFalse);
      expect(await b.replica.changes(), hasLength(1));
      expect(await a.replica.meta('peer:device:b:pushed'), isNull);
      final again = await client.sync();
      expect(again.ok, isTrue);
      expect(again.pushed, 0);
      expect(await b.replica.changes(), hasLength(1));
    });

    test('Speicher voll auf der Gegenseite: Push wird wiederholt', () async {
      final a = await SyncDevice.create('a', server);
      final b = await SyncDevice.create('b', server);
      await a.syncWith(b);
      await a.replica.set('sessions', 's1', {'note': 'x'});
      b.device.store.failChangeCommits = true;
      expect((await a.syncWith(b)).ok, isFalse);
      b.device.store.failChangeCommits = false;
      expect((await a.syncWith(b)).pushed, 1);
      await expectConverged([a.device, b.device]);
    });

    test('doppelte und vertauschte Zustellung beim Pull vom Gerät', () async {
      final a = await SyncDevice.create('a', server);
      final b = await SyncDevice.create('b', server);
      for (var i = 0; i < 6; i++) {
        await b.replica.set('sessions', 's${i % 3}', {'note': '$i'});
      }
      final (client, faults) = a.peerLink(b, batchSize: 2);
      faults.script
          .addAll([Fault.none, Fault.scramble, Fault.scramble, Fault.scramble]);
      expect((await client.sync()).ok, isTrue);
      await expectConverged([a.device, b.device]);
    });
  });

  test('ReplicaPeer: fremde Apps werden übersprungen, Cursor rückt vor',
      () async {
    final a = await Device.create('a');
    await a.replica.receive([
      Change(
        id: 'fremd',
        app: 'studiplan',
        collection: 'plans',
        entity: 'p',
        op: Ops.set,
        fields: {'x': 1},
        hlc: Hlc(baseMillis, 0, 'z'),
        device: 'z',
        schema: 1,
      ),
    ]);
    await a.replica.set('sessions', 's1', {'note': 'x'});
    final peer = ReplicaPeer(a.replica);
    final page = await peer.pull(app: 'focus-flow', after: 0, limit: 1);
    expect(page.changes, isEmpty);
    expect(page.lastSeq, 1);
    expect(page.more, isTrue);
    final next = await peer.pull(app: 'focus-flow', after: 1);
    expect(next.changes.single.entity, 's1');
    expect(next.seqs, [2]);
    expect(next.more, isFalse);
    final hello = await peer.hello();
    expect(hello.role, PeerRole.device);
    expect(hello.device, 'a');
    expect(hello.serverId, await a.replica.storeId());
  });
}
