import 'package:eversync/eversync.dart';
import 'package:test/test.dart';

import 'support/harness.dart';

/// Sammelt die Meldungen des Änderungs-Streams.
Future<List<ReplicaUpdate>> collect(
    Replica replica, Future<void> Function() action) async {
  final updates = <ReplicaUpdate>[];
  final sub = replica.updates.listen(updates.add);
  await action();
  // Broadcast-Streams liefern asynchron aus.
  await Future<void>.delayed(Duration.zero);
  await sub.cancel();
  return updates;
}

void main() {
  group('Änderungs-Stream', () {
    test('eigene Schreibvorgänge melden Sammlung und Datensatz', () async {
      final a = await Device.create('a');
      final updates = await collect(a.replica, () async {
        await a.replica.set('sessions', 's1', {'note': 'eins'});
        await a.replica.set('subjects', 'm', {'name': 'Mathe'});
        await a.replica.delete('sessions', 's1');
      });
      expect(updates, hasLength(3));
      expect(updates.every((u) => !u.remote && !u.rebuilt), isTrue);
      expect(updates[0].entities, {
        'sessions': {'s1'}
      });
      expect(updates[1].affects('subjects'), isTrue);
      expect(updates[1].affects('sessions'), isFalse);
      expect(updates[2].entitiesIn('sessions'), {'s1'});
      expect(updates[2].entitiesIn('subjects'), isEmpty);
    });

    test('empfangene Änderungen: eine Meldung pro Transaktion, remote',
        () async {
      final a = await Device.create('a');
      final b = await Device.create('b');
      await b.replica.set('sessions', 's1', {'note': '1'});
      await b.replica.set('sessions', 's2', {'note': '2'});
      await b.replica.set('subjects', 'm', {'name': 'Mathe'});
      final updates = await collect(a.replica, () => push(b, a));
      expect(updates, hasLength(1));
      expect(updates.single.remote, isTrue);
      expect(updates.single.entities, {
        'sessions': {'s1', 's2'},
        'subjects': {'m'},
      });
    });

    test('Duplikate und verlorene LWW-Änderungen melden nichts', () async {
      final a = await Device.create('a');
      final b = await Device.create('b');
      await b.replica.set('sessions', 's1', {'note': 'alt'});
      await push(b, a);
      a.clock.advance(const Duration(seconds: 1));
      await a.replica.set('sessions', 's1', {'note': 'neu'});
      // Nochmal dasselbe: nur Duplikate.
      expect(await collect(a.replica, () => push(b, a)), isEmpty);
      // Eine ältere Änderung von B verliert gegen A: Zustand unverändert.
      final older = Change(
        id: 'b-alt',
        app: 'focus-flow',
        schema: 3,
        device: 'b',
        hlc: Hlc(baseMillis - 60000, 0, 'b'),
        collection: 'sessions',
        entity: 's1',
        op: Ops.set,
        fields: {'note': 'noch älter'},
      );
      expect(
          await collect(a.replica, () => a.replica.receive([older])), isEmpty);
      expect(await a.values('sessions', 's1'), {'note': 'neu'});
    });

    test('zurückgerollte Transaktion meldet nichts', () async {
      final a = await Device.create('a');
      a.store.failCommits = true;
      final updates = await collect(a.replica, () async {
        await expectLater(
            a.replica.set('sessions', 's1', {'note': 'x'}), throwsStateError);
      });
      expect(updates, isEmpty);
      a.store.failCommits = false;
      expect(await a.replica.get('sessions', 's1'), isNull);
    });

    test('ungültige Schreibvorgänge melden nichts', () async {
      final a = await Device.create('a');
      final updates = await collect(a.replica, () async {
        expect(() => a.replica.set('sessions', 's1', {'tippfehler': 1}),
            throwsArgumentError);
      });
      expect(updates, isEmpty);
    });

    test('Neuaufbau meldet rebuilt, betrifft alle Sammlungen', () async {
      final a = await Device.create('a');
      await a.replica.set('sessions', 's1', {'note': 'x'});
      final updates = await collect(a.replica, a.replica.rebuild);
      expect(updates, hasLength(1));
      expect(updates.single.rebuilt, isTrue);
      expect(updates.single.affects('subjects'), isTrue);
    });

    test('Quarantäne: kein Update beim Empfang, aber beim Bestätigen',
        () async {
      final a = await Device.create('a');
      await a.replica.set('sessions', 's1', {'note': 'A'});
      final future = Change(
        id: 'zukunft',
        app: 'focus-flow',
        schema: 3,
        device: 'z',
        hlc: Hlc(baseMillis + const Duration(days: 1).inMilliseconds, 0, 'z'),
        collection: 'sessions',
        entity: 's1',
        op: Ops.set,
        fields: {'note': 'Zukunft'},
      ).withServerStamp(ServerStamp(
          receivedAt: baseMillis,
          maxDrift: const Duration(minutes: 5).inMilliseconds));
      expect(
          await collect(a.replica, () => a.replica.receive([future])), isEmpty);
      expect(await a.values('sessions', 's1'), {'note': 'A'});

      final updates =
          await collect(a.replica, () => a.replica.confirm('zukunft'));
      expect(updates.single.remote, isFalse);
      expect(updates.single.entitiesIn('sessions'), {'s1'});
      expect(await a.values('sessions', 's1'), {'note': 'Zukunft'});
    });

    test('interne Geräteliste wird gemeldet', () async {
      final a = await Device.create('a');
      final updates = await collect(a.replica,
          () => a.replica.setInternal(devicesCollection, 'fp', {'name': 'x'}));
      expect(updates.single.entitiesIn(devicesCollection), {'fp'});
    });

    test('nach close keine Meldungen und kein Fehler', () async {
      final a = await Device.create('a');
      var done = false;
      a.replica.updates.listen((_) {}, onDone: () => done = true);
      await a.replica.close();
      expect(done, isTrue);
      await a.replica.set('sessions', 's1', {'note': 'x'});
      expect(await a.values('sessions', 's1'), {'note': 'x'});
    });
  });
}
