/// Sync über das Relay: Push/Pull mit Cursor, Uhren und Quarantäne,
/// Fehlerinjektion. Alles ohne Netzwerk über den In-Memory-Transport.
library;

import 'package:eversync/eversync.dart';
import 'package:test/test.dart';

import 'support/harness.dart';
import 'support/sync_harness.dart';

const _minute = Duration(minutes: 1);
const _maxDrift = Duration(minutes: 5);

void main() {
  group('Push und Pull mit Cursor', () {
    test('zwei Geräte über das Relay', () async {
      final server = TestServer();
      final a = await SyncDevice.create('a', server);
      final b = await SyncDevice.create('b', server);
      await a.replica.set('sessions', 's1', {'note': 'von A'});
      final ra = await a.sync();
      expect(ra.ok, isTrue);
      expect(ra.pushed, 1);
      expect(await a.replica.pending(), isEmpty);
      expect(a.client.status.state, SyncState.synced);

      final rb = await b.sync();
      expect(rb.pulled, 1);
      expect(await b.values('sessions', 's1'), {'note': 'von A'});

      // Nichts Neues: keine Änderung wird ein zweites Mal übernommen.
      expect((await b.sync()).pulled, 0);
      expect(await b.replica.meta('peer:relay:cursor'), '1');
      await expectConverged([a.device, b.device]);
    });

    test('eigene Änderungen kommen gestempelt zurück', () async {
      final server = TestServer();
      final a = await SyncDevice.create('a', server);
      final c = await a.replica.set('sessions', 's1', {'note': 'x'});
      expect(c.server, isNull);
      await a.sync();
      final stored =
          (await a.replica.changes()).singleWhere((x) => x.id == c.id);
      expect(stored.server!.receivedAt, server.clock.millis);
      expect(stored.server!.maxDrift, _maxDrift.inMilliseconds);
    });

    test('Seiten: mehr Änderungen als ein Stapel, fremde Apps dazwischen',
        () async {
      final server = TestServer();
      final a = await SyncDevice.create('a', server, batchSize: 3);
      final other = await SyncDevice.create('o', server,
          schema: streitkarteSchema, batchSize: 3);
      final b = await SyncDevice.create('b', server, batchSize: 3);
      for (var i = 0; i < 10; i++) {
        await a.replica.set('sessions', 's$i', {'note': '$i'});
        await other.replica.append('events', {'i': i});
        if (i.isEven) await a.sync();
        await other.sync();
      }
      await a.sync();
      final report = await b.sync();
      expect(report.pulled, 10);
      expect(await b.replica.list('sessions'), hasLength(10));
      // Der Cursor steht hinter allen 20 Änderungen, auch den fremden.
      expect(await b.replica.meta('peer:relay:cursor'), '20');
      await expectConverged([a.device, b.device]);
    });

    test('abgelehnte Änderung bleibt in der Outbox, Status Fehler', () async {
      final server = TestServer();
      final a = await SyncDevice.create('a', server);
      final c = await a.replica.set('sessions', 's1', {'note': 'echt'});
      // Ein anderes Gerät hat dieselbe ID mit anderem Inhalt hochgeladen.
      await server.relay.push([
        Change.fromJson(c.toJson()..['fields'] = {'note': 'anders'}),
      ]);
      final report = await a.sync();
      expect(report.ok, isTrue);
      expect(a.client.status.state, SyncState.error);
      expect(a.client.status.rejected.single.id, c.id);
      expect([for (final p in await a.replica.pending()) p.id], [c.id]);
    });

    test('Protokollversion wird geprüft', () async {
      final transport = _FixedHello(Hello(
          serverId: 'x', protocol: 99, time: baseMillis, maxDrift: 300000));
      final d = await Device.create('a');
      final client = SyncClient(replica: d.replica, transport: transport);
      final report = await client.sync();
      expect(report.ok, isFalse);
      expect(client.status.state, SyncState.error);
    });

    test('gleichzeitige Aufrufe teilen sich eine Runde', () async {
      final server = TestServer();
      final a = await SyncDevice.create('a', server);
      await a.replica.set('sessions', 's1', {'note': 'x'});
      final r1 = a.sync();
      final r2 = a.sync();
      expect(identical(await r1, await r2), isTrue);
      expect(server.storage.lastSeq, 1);
    });
  });

  group('Uhrversatz', () {
    test('ab 1 Minute wird die HLC korrigiert und der Versatz gemeldet',
        () async {
      final server = TestServer();
      final b = await SyncDevice.create('b', server, clockSkew: _minute * 10);
      await b.sync();
      expect(b.client.status.clockOffset, -(_minute * 10).inMilliseconds);
      expect(b.client.status.clockCorrected, isTrue);
      final c = await b.replica.set('sessions', 's1', {'note': 'x'});
      expect(c.hlc.millis, server.clock.millis);
    });

    test('unter 1 Minute: gemeldet, aber nicht korrigiert', () async {
      final server = TestServer();
      final b = await SyncDevice.create('b', server,
          clockSkew: const Duration(seconds: 30));
      await b.sync();
      expect(b.client.status.clockOffset, -30000);
      expect(b.client.status.clockCorrected, isFalse);
      final c = await b.replica.set('sessions', 's1', {'note': 'x'});
      expect(c.hlc.millis, b.clock.millis);
    });

    test('nachgehende Uhr: nach der Korrektur gewinnt die spätere Änderung',
        () async {
      final server = TestServer();
      final a = await SyncDevice.create('a', server);
      final b = await SyncDevice.create('b', server,
          clockSkew: const Duration(hours: -2));
      await a.replica.set('sessions', 's1', {'note': 'A'});
      await a.sync();
      await b.sync();
      advanceAll(server, [a, b], _minute);
      await b.replica.set('sessions', 's1', {'note': 'B korrigiert'});
      await b.sync();
      await a.sync();
      expect(await a.values('sessions', 's1'), {'note': 'B korrigiert'});
      await expectConverged([a.device, b.device]);
    });
  });

  group('Quarantäne: vorgehende Uhr', () {
    late TestServer server;
    late SyncDevice a;
    late SyncDevice b;
    late SyncDevice c;

    setUp(() async {
      server = TestServer();
      a = await SyncDevice.create('a', server);
      b = await SyncDevice.create('b', server,
          clockSkew: const Duration(days: 1));
      c = await SyncDevice.create('c', server);
      await a.replica.set('sessions', 's1', {'note': 'A', 'subject': 'Mathe'});
      await a.sync();
      await c.sync();
      // B schreibt, bevor es je den Server erreicht hat, mit einer Uhr, die
      // einen Tag vorgeht. Beim ersten hello wird seine Uhr korrigiert und
      // zurückgesetzt, die Änderung trägt aber die alte HLC.
      await b.replica.set('sessions', 's1', {'note': 'B aus der Zukunft'});
      expect(await b.values('sessions', 's1'), {'note': 'B aus der Zukunft'});
      await b.sync();
      await a.sync();
      await c.sync();
    });

    test('LWW-Felder werden nicht übernommen, auch nicht auf dem Autorengerät',
        () async {
      for (final d in [a, b, c]) {
        expect(
            await d.values('sessions', 's1'), {'note': 'A', 'subject': 'Mathe'},
            reason: d.id);
        expect((await d.replica.quarantine()).single.isOpen, isTrue);
        expect(d.client.status.openQuarantine, 1);
      }
      await expectConverged([a.device, b.device, c.device]);
    });

    test('die HLC der anderen Geräte wird nicht vorgezogen', () async {
      for (final d in [a, c]) {
        expect(d.replica.clock.millis,
            lessThanOrEqualTo(d.clock.millis + _maxDrift.inMilliseconds));
      }
      // Spätere Änderungen von A tragen die richtige Zeit und gelten.
      advanceAll(server, [a, b, c], _minute);
      final next = await a.replica.set('sessions', 's1', {'note': 'A neu'});
      expect(next.hlc.millis, a.clock.millis);
      await a.sync();
      await c.sync();
      expect(await c.values('sessions', 's1'),
          {'note': 'A neu', 'subject': 'Mathe'});
    });

    test('die Uhr von B wird zurückgesetzt, neue Änderungen sind normal',
        () async {
      expect(b.client.status.clockReset, isTrue);
      expect(b.client.status.clockCorrected, isTrue);
      final next = await b.replica.set('sessions', 's1', {'note': 'B jetzt'});
      expect(next.hlc.millis, server.clock.millis);
      await b.sync();
      await a.sync();
      expect(await a.values('sessions', 's1'),
          {'note': 'B jetzt', 'subject': 'Mathe'});
      expect((await a.replica.quarantine()), hasLength(1));
    });

    test('auch ein Gerät, das viel später synchronisiert, entscheidet gleich',
        () async {
      advanceAll(server, [a, b, c], const Duration(days: 3));
      final late = await SyncDevice.create('spät', server);
      await late.sync();
      expect(await late.values('sessions', 's1'),
          {'note': 'A', 'subject': 'Mathe'});
      await expectConverged([a.device, late.device]);
    });

    test('Bestätigen erzeugt eine neue Änderung, überall gleich', () async {
      final original = (await c.replica.quarantine()).single.change;
      final replacement = await c.replica.confirm(original.id);
      expect(replacement.fields, original.fields);
      expect(replacement.hlc.millis, c.clock.millis);
      expect(await c.values('sessions', 's1'),
          {'note': 'B aus der Zukunft', 'subject': 'Mathe'});
      await c.sync();
      await a.sync();
      await b.sync();
      for (final d in [a, b, c]) {
        final entry = (await d.replica.quarantine()).single;
        expect(entry.change.id, original.id, reason: d.id);
        expect(entry.decision, QuarantineDecision.confirmed, reason: d.id);
        expect(entry.replacement, replacement.id, reason: d.id);
        expect(await d.values('sessions', 's1'),
            {'note': 'B aus der Zukunft', 'subject': 'Mathe'},
            reason: d.id);
        expect(d.client.status.openQuarantine, 0, reason: d.id);
      }
      await expectConverged([a.device, b.device, c.device]);
    });

    test('Verwerfen lässt die Änderung dauerhaft in Quarantäne', () async {
      final original = (await a.replica.quarantine()).single.change;
      await a.replica.discard(original.id);
      await a.sync();
      await b.sync();
      await c.sync();
      advanceAll(server, [a, b, c], const Duration(days: 5));
      await settle([a, b, c]);
      for (final d in [a, b, c]) {
        final entry = (await d.replica.quarantine()).single;
        expect(entry.decision, QuarantineDecision.discarded, reason: d.id);
        expect(
            await d.values('sessions', 's1'), {'note': 'A', 'subject': 'Mathe'},
            reason: d.id);
      }
      // Ein erneuter Neuaufbau ändert daran nichts.
      await a.replica.rebuild();
      expect(
          await a.values('sessions', 's1'), {'note': 'A', 'subject': 'Mathe'});
      await expectConverged([a.device, b.device, c.device]);
    });

    test('Bestätigen auf dem Autorengerät nach dem Zurücksetzen', () async {
      final original = (await b.replica.quarantine()).single.change;
      final replacement = await b.replica.confirm(original.id);
      expect(replacement.hlc.millis, server.clock.millis);
      await b.sync();
      await a.sync();
      expect(await a.values('sessions', 's1'),
          {'note': 'B aus der Zukunft', 'subject': 'Mathe'});
      // Die Ersatzänderung ist nicht zukunftsdatiert.
      final stored = (await a.replica.changes())
          .singleWhere((x) => x.id == replacement.id);
      expect(stored.isFutureDated, isFalse);
    });

    test('nur Änderungen in Quarantäne können entschieden werden', () async {
      final normal = (await a.replica.changes()).first;
      expect(() => a.replica.confirm(normal.id), throwsArgumentError);
      expect(() => a.replica.discard('unbekannt'), throwsArgumentError);
    });
  });

  group('Quarantäne: weitere Fälle', () {
    test('zukunftsdatiertes Löschen lässt den Datensatz bestehen', () async {
      final server = TestServer();
      final a = await SyncDevice.create('a', server);
      final b = await SyncDevice.create('b', server,
          clockSkew: const Duration(hours: 2));
      await a.replica.set('sessions', 's1', {'note': 'x'});
      await a.sync();
      b.faults.down = true;
      await b.replica.set('subjects', 'm', {'name': 'Mathe'});
      await b.sync();
      await b.replica.delete('sessions', 's1');
      b.faults.down = false;
      await b.sync();
      await a.sync();
      expect(await a.values('sessions', 's1'), {'note': 'x'});
      expect(await a.replica.get('subjects', 'm'), isNull);
      expect(await a.replica.quarantine(), hasLength(2));
      await expectConverged([a.device, b.device]);
    });

    test('appendOnly: angewandt und markiert', () async {
      final server = TestServer();
      final a = await SyncDevice.create('a', server, schema: streitkarteSchema);
      final b = await SyncDevice.create('b', server,
          schema: streitkarteSchema, clockSkew: const Duration(hours: 3));
      b.faults.down = true;
      final ev = await b.replica.append('events', {'text': 'Zukunft'});
      b.faults.down = false;
      await b.sync();
      await a.sync();
      for (final d in [a, b]) {
        expect([for (final e in await d.replica.entries('events')) e.entity],
            [ev.entity]);
        expect([for (final c in await d.replica.flagged()) c.id], [ev.id]);
        expect(await d.replica.quarantine(), isEmpty);
      }
      await expectConverged([a.device, b.device]);
    });

    test('Vorlauf innerhalb von maxDrift ist keine Quarantäne', () async {
      final server = TestServer();
      final a = await SyncDevice.create('a', server);
      final b = await SyncDevice.create('b', server,
          clockSkew: const Duration(seconds: 50));
      await b.replica.set('sessions', 's1', {'note': 'b'});
      await b.sync();
      await a.sync();
      expect(await a.values('sessions', 's1'), {'note': 'b'});
      expect(await a.replica.quarantine(), isEmpty);
    });
  });

  group('Fehlerinjektion', () {
    test('Antwort auf den Push geht verloren: kein Verlust, kein Duplikat',
        () async {
      final server = TestServer();
      final a = await SyncDevice.create('a', server);
      await a.replica.set('sessions', 's1', {'note': 'x'});
      a.faults.script.addAll([Fault.none, Fault.dropResponse]);
      final first = await a.sync();
      expect(first.ok, isFalse);
      expect(a.client.status.state, SyncState.offline);
      expect(server.storage.lastSeq, 1);
      expect(await a.replica.pending(), hasLength(1));
      final second = await a.sync();
      expect(second.ok, isTrue);
      expect(second.pushed, 0);
      expect(await a.replica.pending(), isEmpty);
      expect(server.storage.lastSeq, 1);
    });

    test('Anfrage geht verloren: später zugestellt', () async {
      final server = TestServer();
      final a = await SyncDevice.create('a', server);
      await a.replica.set('sessions', 's1', {'note': 'x'});
      a.faults.script.addAll([Fault.none, Fault.dropRequest]);
      expect((await a.sync()).ok, isFalse);
      expect(server.storage.lastSeq, 0);
      expect((await a.sync()).pushed, 1);
    });

    test('Antwort auf den Pull geht verloren: Cursor bleibt stehen', () async {
      final server = TestServer();
      final a = await SyncDevice.create('a', server);
      final b = await SyncDevice.create('b', server);
      await a.replica.set('sessions', 's1', {'note': 'x'});
      await a.sync();
      await b.sync(); // Server-ID bekannt machen
      await a.replica.set('sessions', 's2', {'note': 'y'});
      await a.sync();
      b.faults.script.addAll([Fault.none, Fault.dropResponse]);
      expect((await b.sync()).ok, isFalse);
      expect(await b.replica.meta('peer:relay:cursor'), '1');
      expect((await b.sync()).pulled, 1);
      await expectConverged([a.device, b.device]);
    });

    for (final allCommits in [true, false]) {
      test(
          'Speicher voll beim Pull (${allCommits ? 'alle' : 'nur Daten-'}'
          'Transaktionen): Cursor und Daten bleiben zusammen', () async {
        final server = TestServer();
        final a = await SyncDevice.create('a', server);
        final b = await SyncDevice.create('b', server);
        await b.sync();
        await a.replica.set('sessions', 's1', {'note': 'x'});
        await a.sync();
        if (allCommits) {
          b.device.store.failCommits = true;
        } else {
          b.device.store.failChangeCommits = true;
        }
        final failed = await b.sync();
        expect(failed.ok, isFalse);
        expect(b.client.status.state, SyncState.error);
        b.device.store
          ..failCommits = false
          ..failChangeCommits = false;
        expect(await b.replica.meta('peer:relay:cursor'), '0');
        expect(await b.replica.changes(), isEmpty);
        expect((await b.sync()).pulled, 1);
        await expectConverged([a.device, b.device]);
      });
    }

    test('doppelte und vertauschte Zustellung im Pull', () async {
      final server = TestServer();
      final a = await SyncDevice.create('a', server);
      final b = await SyncDevice.create('b', server);
      for (var i = 0; i < 5; i++) {
        await a.replica.set('sessions', 's$i', {'note': '$i'});
        await a.replica.set('sessions', 's0', {'note': 'über $i'});
      }
      await a.sync();
      b.faults.script.addAll([Fault.none, Fault.none, Fault.scramble]);
      expect((await b.sync()).ok, isTrue);
      await expectConverged([a.device, b.device]);
    });

    test('Server-Neustart mit erhaltenen Daten', () async {
      final server = TestServer();
      final a = await SyncDevice.create('a', server);
      final b = await SyncDevice.create('b', server);
      await a.replica.set('sessions', 's1', {'note': 'x'});
      await a.sync();
      server.restart();
      await a.replica.set('sessions', 's2', {'note': 'y'});
      final report = await a.sync();
      expect(report.refilled, isFalse);
      await b.sync();
      expect(await b.replica.list('sessions'), hasLength(2));
    });

    test('Server verliert alle Daten: Geräte befüllen ihn neu', () async {
      final server = TestServer();
      final a = await SyncDevice.create('a', server);
      final b = await SyncDevice.create('b', server,
          clockSkew: const Duration(days: 1));
      await a.replica.set('sessions', 's1', {'note': 'A'});
      await a.sync();
      b.faults.down = true;
      await b.replica.set('sessions', 's1', {'note': 'Zukunft'});
      b.faults.down = false;
      await b.sync();
      await a.sync();

      // Neuer Pi, leere Datenbank, neue Server-ID.
      final fresh = TestServer(clock: server.clock);
      final a2 = SyncClient(replica: a.replica, transport: fresh.transport());
      final report = await a2.sync();
      expect(report.refilled, isTrue);
      // A kennt auch die Änderungen von B und lädt sie mit hoch.
      expect(fresh.storage.lastSeq, 2);

      advanceAll(fresh, [], const Duration(days: 2));
      final newcomer = await SyncDevice.create('n', fresh);
      await newcomer.sync();
      // Der Stempel des alten Servers bleibt: Quarantäne wie vorher.
      expect(await newcomer.values('sessions', 's1'), {'note': 'A'});
      expect(await newcomer.replica.quarantine(), hasLength(1));
      await expectConverged([a.device, newcomer.device]);
    });

    test('offline: Status, Backoff, danach Erholung', () async {
      final server = TestServer();
      final a = await SyncDevice.create('a', server);
      await a.replica.set('sessions', 's1', {'note': 'x'});
      a.faults.down = true;
      for (var i = 0; i < 3; i++) {
        expect((await a.sync()).ok, isFalse);
      }
      expect(a.client.status.state, SyncState.offline);
      expect(a.client.status.pendingChanges, 1);
      expect(a.client.nextRetryDelay,
          greaterThanOrEqualTo(const Duration(seconds: 2)));
      a.faults.down = false;
      expect((await a.sync()).ok, isTrue);
      expect(a.client.status.state, SyncState.synced);
      expect(a.client.nextRetryDelay, Duration.zero);
    });
  });

  test('Backoff: exponentiell, mit Zufall, begrenzt', () {
    final backoff = Backoff();
    expect(backoff.delay(0), Duration.zero);
    for (var n = 1; n < 20; n++) {
      final full =
          Duration(milliseconds: (1000 * (1 << (n - 1))).clamp(0, 300000));
      final d = backoff.delay(n);
      expect(d, lessThanOrEqualTo(full));
      expect(d, greaterThanOrEqualTo(full ~/ 2));
    }
  });
}

final class _FixedHello implements SyncTransport {
  _FixedHello(this._hello);

  final Hello _hello;

  @override
  Future<Hello> hello() async => _hello;

  @override
  Future<PushResult> push(List<Change> changes) => throw UnimplementedError();

  @override
  Future<PullResult> pull(
          {required String app, required int after, int limit = 500}) =>
      throw UnimplementedError();
}
