import 'package:eversync/eversync.dart';
import 'package:test/test.dart';

import 'support/harness.dart';

void main() {
  group('lokale Schreibvorgänge', () {
    test('set, get, list', () async {
      final a = await Device.create('a');
      await a.replica.set('sessions', 's2', {'note': 'zwei'});
      final c = await a.replica.set('sessions', 's1', {'note': 'eins'});
      expect(c.app, 'focus-flow');
      expect(c.schema, 3);
      expect(c.device, 'a');
      expect(c.op, Ops.set);
      expect(await a.values('sessions', 's1'), {'note': 'eins'});
      expect([for (final s in await a.replica.list('sessions')) s.entity],
          ['s1', 's2']);
      expect(await a.replica.get('sessions', 'fehlt'), isNull);
    });

    test('nur geänderte Felder werden übertragen und zusammengeführt',
        () async {
      final a = await Device.create('a');
      await a.replica.set('sessions', 's1', {'note': 'n', 'subject': 'Mathe'});
      final c = await a.replica.set('sessions', 's1', {'note': 'neu'});
      expect(c.fields, {'note': 'neu'});
      expect(await a.values('sessions', 's1'),
          {'note': 'neu', 'subject': 'Mathe'});
    });

    test('Schema wird bei lokalen Schreibvorgängen geprüft', () async {
      final a = await Device.create('a');
      expect(
          () => a.replica.set('unbekannt', 'x', {'a': 1}), throwsArgumentError);
      expect(() => a.replica.set('sessions', 'x', {'tippfehler': 1}),
          throwsArgumentError);
      expect(() => a.replica.set('sessions', 'x', {}), throwsArgumentError);
      expect(() => a.replica.append('sessions', {'a': 1}), throwsArgumentError);
      final s = await Device.create('s', schema: streitkarteSchema);
      expect(() => s.replica.set('events', 'x', {'a': 1}), throwsArgumentError);
      expect(() => s.replica.delete('events', 'x'), throwsArgumentError);
      expect(await a.replica.changes(), isEmpty);
    });

    test('Zeitstempel eigener Änderungen sind streng monoton', () async {
      final a = await Device.create('a');
      final stamps = <Hlc>[];
      for (var i = 0; i < 20; i++) {
        if (i % 3 == 0) a.clock.advance(const Duration(minutes: -5));
        stamps.add((await a.replica.set('sessions', 's', {'note': '$i'})).hlc);
      }
      for (var i = 1; i < stamps.length; i++) {
        expect(stamps[i] > stamps[i - 1], isTrue);
      }
      // Die letzte Änderung gewinnt trotz rückwärts laufender Uhr.
      expect(await a.values('sessions', 's'), {'note': '19'});
    });
  });

  group('Outbox', () {
    test('alles ohne Serverstempel bleibt bis zur Bestätigung', () async {
      final a = await Device.create('a');
      final b = await Device.create('b');
      final c1 = await a.replica.set('sessions', 's1', {'note': '1'});
      final c2 = await a.replica.delete('sessions', 's1');
      final fromB = await b.replica.set('sessions', 's2', {'note': 'b'});
      await syncPair(a, b);
      // Direkt von B empfangen und ohne Serverstempel: A reicht es später
      // an den Server weiter.
      expect([for (final c in await a.replica.pending()) c.id],
          [c1.id, c2.id, fromB.id]);
      await a.replica.acknowledge([c1.id, 'unbekannt']);
      expect(
          [for (final c in await a.replica.pending()) c.id], [c2.id, fromB.id]);
      await a.replica.acknowledge([c2.id]);
      // Eine gestempelte Kopie erledigt den Eintrag ebenfalls.
      await a.replica.receive([
        fromB.withServerStamp(ServerStamp(receivedAt: baseMillis, maxDrift: 0)),
      ]);
      expect(await a.replica.pending(), isEmpty);
      // Bestätigt heißt nicht vergessen.
      expect(await a.replica.changes(), hasLength(3));
    });

    test('gestempelt empfangene Änderungen kommen nicht in die Outbox',
        () async {
      final a = await Device.create('a');
      final b = await Device.create('b');
      final c = await b.replica.set('sessions', 's1', {'note': 'x'});
      await a.replica.receive([
        c.withServerStamp(ServerStamp(receivedAt: baseMillis, maxDrift: 0)),
      ]);
      expect(await a.replica.pending(), isEmpty);
    });
  });

  group('Transaktionen', () {
    test('fehlgeschlagenes Festschreiben hinterlässt nichts', () async {
      final a = await Device.create('a');
      await a.replica.set('sessions', 's1', {'note': 'vorher'});
      final before = await a.replica.snapshot();
      a.store.failCommits = true;
      await expectLater(a.replica.set('sessions', 's1', {'note': 'nachher'}),
          throwsStateError);
      await expectLater(a.replica.delete('sessions', 's1'), throwsStateError);
      final b = await Device.create('b');
      await b.replica.set('sessions', 's9', {'note': 'b'});
      await expectLater(push(b, a), throwsStateError);
      a.store.failCommits = false;
      expect(await a.replica.snapshot(), before);
      expect(await a.replica.changes(), hasLength(1));
      expect(await a.replica.pending(), hasLength(1));
      // Danach funktioniert alles normal weiter.
      await push(b, a);
      expect(await a.values('sessions', 's9'), {'note': 'b'});
    });

    test(
        'Uhr bleibt nach Neustart monoton, auch wenn die Wanduhr zurückspringt',
        () async {
      final store = MemoryStore();
      final clock = ManualClock();
      final a = await Device.create('a', store: store, clock: clock);
      final last = await a.replica.set('sessions', 's', {'note': 'alt'});
      clock.advance(const Duration(hours: -2));
      final reopened =
          await Device.create('a', store: store, clock: clock, seed: 1);
      final next = await reopened.replica.set('sessions', 's', {'note': 'neu'});
      expect(next.hlc > last.hlc, isTrue);
      expect(await reopened.values('sessions', 's'), {'note': 'neu'});
    });
  });

  group('Neuaufbau', () {
    test('rebuild ergibt denselben Zustand', () async {
      final a = await Device.create('a');
      await a.replica.set('sessions', 's1', {'note': '1', 'subject': 'x'});
      await a.replica.delete('sessions', 's1');
      await a.replica.set('sessions', 's1', {'note': '2'});
      await a.replica.set('subjects', 'm', {'name': 'Mathe'});
      final before = await a.replica.snapshot();
      await a.replica.rebuild();
      expect(await a.replica.snapshot(), before);
    });
  });

  group('interne Sammlungen', () {
    test('Geräteliste: setzen, lesen, löschen, synchronisieren', () async {
      final a = await Device.create('a');
      final b = await Device.create('b');
      await a.replica.setInternal(devicesCollection, 'fp1', {'name': 'Handy'});
      await a.replica.setInternal(devicesCollection, 'fp2', {'name': 'Laptop'});
      await syncPair(a, b);
      expect([
        for (final d in await b.replica.listInternal(devicesCollection))
          d.entity
      ], [
        'fp1',
        'fp2'
      ]);
      b.clock.advance(const Duration(minutes: 1));
      await b.replica.deleteInternal(devicesCollection, 'fp2');
      await syncPair(a, b);
      expect(await a.replica.getInternal(devicesCollection, 'fp2'), isNull);
      expect((await a.replica.getInternal(devicesCollection, 'fp1'))!.values,
          {'name': 'Handy'});
      expect(await a.replica.snapshot(), await b.replica.snapshot());
    });

    test('nur reservierte Sammlungen', () async {
      final a = await Device.create('a');
      expect(() => a.replica.setInternal('sessions', 'x', {'a': 1}),
          throwsArgumentError);
      expect(() => a.replica.listInternal('_anders'), throwsArgumentError);
    });
  });
}
