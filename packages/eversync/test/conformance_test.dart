/// Konformitätstests. Die Szenarien sind an
/// `focus-flow/test/services/sync_conflict_test.dart` angelehnt (zwei und drei
/// Geräte, offline und zurück, Löschen ohne Wiederauferstehung, Konvergenz
/// unabhängig von der Reihenfolge, identische Zeitstempel) und um die Fälle
/// ergänzt, die eversync gegenüber focus-flow verbessert (Feld-LWW, HLC statt
/// Wanduhr, Unbekanntes aufbewahren).
library;

import 'package:eversync/eversync.dart';
import 'package:test/test.dart';

import 'support/harness.dart';

const _minute = Duration(minutes: 1);

void main() {
  group('zwei Geräte', () {
    late Device a;
    late Device b;

    setUp(() async {
      a = await Device.create('a');
      b = await Device.create('b');
    });

    test('Änderung auf A erscheint nach dem Sync auf B', () async {
      await a.replica.set('sessions', 's1', {'subject': 'Mathe'});
      await syncPair(a, b);
      expect(await b.values('sessions', 's1'), {'subject': 'Mathe'});
      await expectConverged([a, b]);
    });

    test('offline auf beiden Geräten angelegt, danach überall vorhanden',
        () async {
      await a.replica.set('sessions', 'sa', {'note': 'von A'});
      b.clock.advance(_minute);
      await b.replica.set('sessions', 'sb', {'note': 'von B'});
      await syncPair(a, b);
      for (final d in [a, b]) {
        expect([for (final s in await d.replica.list('sessions')) s.entity],
            ['sa', 'sb']);
      }
      await expectConverged([a, b]);
    });

    test(
        'gleichzeitige Änderungen an verschiedenen Feldern bleiben beide '
        '(focus-flow verlor hier eine)', () async {
      await a.replica
          .set('sessions', 's1', {'note': 'alt', 'durationSeconds': 60});
      await syncPair(a, b);
      a.clock.advance(_minute);
      b.clock.advance(_minute * 2);
      await a.replica.set('sessions', 's1', {'note': 'neue Notiz'});
      await b.replica.set('sessions', 's1', {'durationSeconds': 1500});
      await syncPair(a, b);
      expect(await a.values('sessions', 's1'),
          {'note': 'neue Notiz', 'durationSeconds': 1500});
      await expectConverged([a, b]);
    });

    test('dasselbe Feld: die spätere Änderung gewinnt überall', () async {
      await a.replica.set('sessions', 's1', {'note': 'A früh'});
      b.clock.advance(_minute);
      await b.replica.set('sessions', 's1', {'note': 'B später'});
      await syncPair(a, b);
      expect(await a.values('sessions', 's1'), {'note': 'B später'});
      await expectConverged([a, b]);
    });

    test(
        'identischer Zeitstempel: größere Gerätekennung gewinnt, '
        'in beiden Sync-Reihenfolgen', () async {
      for (final order in [true, false]) {
        final x = await Device.create('a');
        final y = await Device.create('b');
        await x.replica.set('sessions', 's1', {'note': 'von a'});
        await y.replica.set('sessions', 's1', {'note': 'von b'});
        expect(x.clock.millis, y.clock.millis);
        if (order) {
          await syncPair(x, y);
        } else {
          await syncPair(y, x);
        }
        expect(await x.values('sessions', 's1'), {'note': 'von b'});
        await expectConverged([x, y]);
      }
    });

    test('Löschen verbreitet sich, alter Stand bringt nichts zurück', () async {
      await a.replica.set('sessions', 's1', {'note': 'x'});
      await syncPair(a, b);
      a.clock.advance(_minute);
      await a.replica.delete('sessions', 's1');
      // B schickt seinen alten Stand, bevor es von der Löschung weiß.
      await push(b, a);
      expect(await a.replica.get('sessions', 's1'), isNull);
      await syncPair(a, b);
      await syncPair(b, a);
      expect(await b.replica.get('sessions', 's1'), isNull);
      expect(await b.replica.list('sessions'), isEmpty);
      await expectConverged([a, b]);
    });

    test('Löschen gewinnt gegen ältere gleichzeitige Änderung', () async {
      await a.replica.set('sessions', 's1', {'note': 'x'});
      await syncPair(a, b);
      a.clock.advance(_minute);
      await a.replica.set('sessions', 's1', {'note': 'A ändert'});
      b.clock.advance(_minute * 2);
      await b.replica.delete('sessions', 's1');
      await syncPair(a, b);
      expect(await a.replica.get('sessions', 's1'), isNull);
      await expectConverged([a, b]);
    });

    test('spätere Änderung belebt wieder, aber nur mit neuen Feldern',
        () async {
      await a.replica.set('sessions', 's1', {'note': 'x', 'subject': 'Mathe'});
      await syncPair(a, b);
      a.clock.advance(_minute);
      await a.replica.delete('sessions', 's1');
      b.clock.advance(_minute * 2);
      await b.replica.set('sessions', 's1', {'durationSeconds': 90});
      await syncPair(a, b);
      expect(await a.values('sessions', 's1'), {'durationSeconds': 90});
      await expectConverged([a, b]);
    });

    test(
        'Löschen eines nie gesehenen Datensatzes hält spätere alte '
        'Änderungen fern', () async {
      await a.replica.set('sessions', 's1', {'note': 'x'});
      b.clock.advance(_minute);
      // B kennt s1 nicht, löscht aber (z. B. über eine bekannte ID).
      await b.replica.delete('sessions', 's1');
      await syncPair(a, b);
      expect(await a.replica.get('sessions', 's1'), isNull);
      await expectConverged([a, b]);
    });

    test('wiederholter Sync ist idempotent', () async {
      await a.replica.set('sessions', 's1', {'note': 'x'});
      await b.replica.set('subjects', 'm', {'name': 'Mathe'});
      await syncPair(a, b);
      final snapshot = await a.replica.snapshot();
      final again = await push(b, a);
      expect(again.accepted, isEmpty);
      expect(again.duplicate, hasLength(2));
      await syncPair(a, b);
      expect(await a.replica.snapshot(), snapshot);
      expect(await a.replica.changes(), hasLength(2));
    });

    test('gleiche ID mit anderem Inhalt wird gemeldet, nicht übernommen',
        () async {
      final original = await a.replica.set('sessions', 's1', {'note': 'echt'});
      await syncPair(a, b);
      final forged = Change.fromJson(
          original.toJson()..['fields'] = {'note': 'gefälscht'});
      final result = await b.replica.receive([forged]);
      expect(result.conflicting, [original.id]);
      expect(await b.values('sessions', 's1'), {'note': 'echt'});
    });
  });

  group('drei Geräte', () {
    late Device a;
    late Device b;
    late Device c;

    setUp(() async {
      a = await Device.create('a');
      b = await Device.create('b');
      c = await Device.create('c');
    });

    test('Änderungen werden weitergereicht (A → B → C)', () async {
      await a.replica.set('sessions', 's1', {'note': 'von A'});
      await syncPair(a, b);
      await syncPair(b, c);
      expect(await c.values('sessions', 's1'), {'note': 'von A'});
      await syncPair(a, b);
      await expectConverged([a, b, c]);
    });

    test('Konvergenz unabhängig von der Sync-Reihenfolge', () async {
      Future<List<Device>> scenario() async {
        final ds = [
          await Device.create('a'),
          await Device.create('b'),
          await Device.create('c'),
        ];
        await ds[0]
            .replica
            .set('sessions', 's1', {'note': 'a', 'subject': 'M'});
        ds[1].clock.advance(_minute);
        await ds[1].replica.set('sessions', 's1', {'note': 'b'});
        ds[2].clock.advance(_minute * 2);
        await ds[2].replica.delete('sessions', 's1');
        ds[0].clock.advance(_minute * 3);
        await ds[0].replica.set('sessions', 's1', {'durationSeconds': 5});
        await ds[1].replica.set('subjects', 'x', {'name': 'Physik'});
        return ds;
      }

      final pairs = [
        [0, 1],
        [1, 2],
        [0, 2],
      ];
      final permutations = [
        [0, 1, 2],
        [0, 2, 1],
        [1, 0, 2],
        [1, 2, 0],
        [2, 0, 1],
        [2, 1, 0],
      ];
      String? expected;
      for (final perm in permutations) {
        final ds = await scenario();
        for (var round = 0; round < 2; round++) {
          for (final i in perm) {
            await syncPair(ds[pairs[i][0]], ds[pairs[i][1]]);
          }
        }
        await expectConverged(ds);
        final snapshot = await ds[0].replica.snapshot();
        expected ??= snapshot;
        expect(snapshot, expected, reason: 'Reihenfolge $perm');
        expect(await ds[0].values('sessions', 's1'), {'durationSeconds': 5});
      }
    });

    test(
        'Gerät lange offline bringt Gelöschtes nicht zurück '
        '(focus-flow löschte Grabsteine nach 90 Tagen)', () async {
      await a.replica.set('sessions', 's1', {'note': 'x'});
      await syncAll([a, b, c]);
      a.clock.advance(_minute);
      await a.replica.delete('sessions', 's1');
      await syncPair(a, b);
      for (final d in [a, b, c]) {
        d.clock.advance(const Duration(days: 200));
      }
      await syncPair(c, b);
      await syncPair(c, a);
      for (final d in [a, b, c]) {
        expect(await d.replica.get('sessions', 's1'), isNull, reason: d.id);
      }
      await expectConverged([a, b, c]);
    });
  });

  group('Uhren', () {
    test('vorgehende Uhr gewinnt nicht dauerhaft (HLC statt Wanduhr)',
        () async {
      final a = await Device.create('a');
      final b = await Device.create('b',
          clock: ManualClock(
              baseMillis + const Duration(hours: 1).inMilliseconds));
      await b.replica.set('sessions', 's1', {'note': 'B mit Uhr +1h'});
      await syncPair(a, b);
      // A korrigiert danach, obwohl seine Wanduhr "vor" B liegt.
      a.clock.advance(_minute);
      await a.replica.set('sessions', 's1', {'note': 'A korrigiert'});
      await syncPair(a, b);
      expect(await b.values('sessions', 's1'), {'note': 'A korrigiert'});
      await expectConverged([a, b]);
    });

    test('HLC weit in der Zukunft wird markiert, die eigene Uhr springt nicht',
        () async {
      final a = await Device.create('a');
      final b = await Device.create('b',
          clock:
              ManualClock(baseMillis + const Duration(days: 3).inMilliseconds));
      final future = await b.replica.set('sessions', 's1', {'note': 'Zukunft'});
      final result = await push(b, a);
      expect(result.futureDated, [future.id]);
      expect(result.accepted, [future.id]);
      expect(await a.replica.flagged(), [future.id]);
      // Angenommen und zusammengeführt, damit alle Geräte konvergieren.
      expect(await a.values('sessions', 's1'), {'note': 'Zukunft'});
      expect(a.replica.clock.millis, lessThan(future.hlc.millis));
      await syncPair(a, b);
      await expectConverged([a, b]);
    });

    test('knapp in der Zukunft (< 1 Tag) wird normal übernommen', () async {
      final a = await Device.create('a');
      final b = await Device.create('b',
          clock: ManualClock(
              baseMillis + const Duration(hours: 5).inMilliseconds));
      final change = await b.replica.set('sessions', 's1', {'note': 'x'});
      final result = await push(b, a);
      expect(result.futureDated, isEmpty);
      final next = await a.replica.set('sessions', 's1', {'note': 'y'});
      expect(next.hlc > change.hlc, isTrue);
      expect(await a.values('sessions', 's1'), {'note': 'y'});
    });
  });

  group('Unbekanntes wird aufbewahrt und weitergereicht', () {
    late Device newer;
    late Device a;
    late Device c;
    late HlcClock newerClock;

    Change fromNewerApp({
      String app = 'focus-flow',
      String collection = 'sessions',
      String entity = 's1',
      String op = Ops.set,
      Map<String, Object?> fields = const {},
      Map<String, Object?> extra = const {},
    }) =>
        Change(
          id: 'N${newerClock.last.counter}${collection.hashCode}$op$entity',
          app: app,
          collection: collection,
          entity: entity,
          op: op,
          fields: fields,
          hlc: newerClock.now(),
          device: 'n',
          schema: 4,
          extra: extra,
        );

    setUp(() async {
      newer = await Device.create('n');
      a = await Device.create('a');
      c = await Device.create('c');
      newerClock = HlcClock('n', wallClock: newer.clock.call);
    });

    test('unbekanntes Feld einer bekannten Sammlung', () async {
      await a.replica.set('sessions', 's1', {'note': 'x'});
      await newer.replica.receive(await a.replica.changes());
      await newer.replica.receive([
        fromNewerApp(fields: {'mood': 'gut', 'note': 'y'})
      ]);
      await syncPair(newer, a);
      await syncPair(a, c);
      expect(await c.values('sessions', 's1'), {'note': 'y', 'mood': 'gut'});
      await expectConverged([newer, a, c]);
    });

    test('unbekannte Sammlung: im Protokoll, nach Schema-Update sichtbar',
        () async {
      final change = fromNewerApp(
          collection: 'goals', entity: 'g1', fields: {'title': 'Klausur'});
      await a.replica.receive([change]);
      await syncPair(a, c);
      expect([for (final x in await c.replica.changes()) x.id], [change.id]);
      expect(await c.replica.snapshot(), isNot(contains('goals')));

      // Neue App-Version auf demselben Speicher kennt die Sammlung.
      final upgraded = await Replica.open(
        schema: SyncSchema(app: 'focus-flow', version: 4, collections: {
          ...focusFlowSchema.collections,
          'goals': Collection(fields: {'title': const Field.lww()}),
        }),
        deviceId: 'c',
        store: c.store,
        wallClock: c.clock.call,
      );
      expect(await upgraded.get('goals', 'g1'), isNull);
      await upgraded.rebuild();
      expect((await upgraded.get('goals', 'g1'))!.values, {'title': 'Klausur'});
    });

    test('unbekannte Operation lässt den Zustand unverändert', () async {
      await a.replica.set('sessions', 's1', {'durationSeconds': 60});
      final before = await a.replica.snapshot();
      final inc = fromNewerApp(op: 'inc', fields: {'durationSeconds': 30});
      final result = await a.replica.receive([inc]);
      expect(result.accepted, [inc.id]);
      expect(await a.replica.snapshot(), before);
      await syncPair(a, c);
      expect((await c.replica.changes()).map((x) => x.op), contains('inc'));
    });

    test('unbekannte Schlüssel der Änderung gehen nicht verloren', () async {
      final change = fromNewerApp(
          fields: {'note': 'x'}, extra: {'signature': 'abc', 'seq': 17});
      await a.replica.receive([change]);
      await syncPair(a, c);
      final forwarded =
          (await c.replica.changes()).singleWhere((x) => x.id == change.id);
      expect(forwarded.extra, {'signature': 'abc', 'seq': 17});
      expect(forwarded.sameContentAs(change), isTrue);
    });

    test('Änderungen anderer Apps werden gespeichert, nicht angewandt',
        () async {
      final other = fromNewerApp(app: 'studiplan', fields: {'note': 'fremd'});
      await a.replica.receive([other]);
      expect(await a.replica.get('sessions', 's1'), isNull);
      await syncPair(a, c);
      expect((await c.replica.changes()).single.app, 'studiplan');
    });
  });

  group('appendOnly (streitkarte)', () {
    late Device a;
    late Device b;

    setUp(() async {
      a = await Device.create('a', schema: streitkarteSchema);
      b = await Device.create('b', schema: streitkarteSchema);
    });

    test('Vereinigungsmenge in HLC-Reihenfolge', () async {
      await a.replica.append('events', {'text': 'a1'});
      b.clock.advance(_minute);
      await b.replica.append('events', {'text': 'b1'});
      a.clock.advance(_minute * 2);
      await a.replica.append('events', {'text': 'a2'});
      await syncPair(a, b);
      for (final d in [a, b]) {
        expect([
          for (final e in await d.replica.entries('events')) e.values['text']
        ], [
          'a1',
          'b1',
          'a2'
        ]);
      }
      await expectConverged([a, b]);
    });

    test('doppelte Zustellung ergibt einen Eintrag', () async {
      await a.replica.append('events', {'text': 'x'}, entity: 'ev1');
      await syncPair(a, b);
      await syncPair(b, a);
      await push(a, b);
      expect(await b.replica.entries('events'), hasLength(1));
    });

    test(
        'gleiche Ereignis-ID auf zwei Geräten: der ältere Eintrag gilt '
        'überall, beide bleiben im Protokoll', () async {
      b.clock.advance(_minute);
      await b.replica.append('events', {'text': 'später'}, entity: 'ev1');
      await a.replica.append('events', {'text': 'früher'}, entity: 'ev1');
      await syncPair(b, a);
      for (final d in [a, b]) {
        final entries = await d.replica.entries('events');
        expect(entries.single.values, {'text': 'früher'});
        expect(await d.replica.changes(), hasLength(2));
      }
      await expectConverged([a, b]);
    });

    test('empfangenes delete/set ändert keinen Eintrag', () async {
      final ev = await a.replica.append('events', {'text': 'x'});
      await syncPair(a, b);
      final hostile = HlcClock('n', wallClock: () => baseMillis + 999999);
      await b.replica.receive([
        for (final op in [Ops.delete, Ops.set])
          Change(
            id: 'hostile-$op',
            app: 'streitkarte',
            collection: 'events',
            entity: ev.entity,
            op: op,
            fields: op == Ops.set ? {'text': 'überschrieben'} : const {},
            hlc: hostile.now(),
            device: 'n',
            schema: 2,
          ),
      ]);
      expect((await b.replica.entries('events')).single.values, {'text': 'x'});
      await syncPair(a, b);
      await expectConverged([a, b]);
    });

    test('änderbare Sammlung daneben funktioniert normal', () async {
      await a.replica.set('speakerNames', 'sp1', {'name': 'Anna'});
      b.clock.advance(_minute);
      await b.replica.set('speakerNames', 'sp1', {'name': 'Anna M.'});
      await syncPair(a, b);
      expect(await a.values('speakerNames', 'sp1'), {'name': 'Anna M.'});
    });
  });
}
