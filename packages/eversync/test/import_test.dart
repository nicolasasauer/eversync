/// `Replica.importRecords`: einmalige Übernahme vorhandener Daten.
library;

import 'package:eversync/eversync.dart';
import 'package:test/test.dart';

import 'support/harness.dart';

void main() {
  const hour = Duration(hours: 1);
  int ago(Duration d) => baseMillis - d.inMilliseconds;

  test('Werte sichtbar, gelöschte als Grabstein, im Outbox', () async {
    final a = await Device.create('a');
    final n = await a.replica.importRecords(
        'sessions',
        [
          ImportedRecord(
              entity: 's1',
              fields: {'note': 'alt', 'durationSeconds': 60},
              updatedAt: ago(hour)),
          ImportedRecord(entity: 's2', updatedAt: ago(hour), deleted: true),
        ],
        importId: 'focus-flow-v1');
    expect(n, 2);
    expect(await a.values('sessions', 's1'),
        {'note': 'alt', 'durationSeconds': 60});
    expect(await a.replica.get('sessions', 's2'), isNull);
    final changes = await a.replica.changes();
    expect(changes.map((c) => c.op), [Ops.set, Ops.delete]);
    expect(changes.first.hlc.millis, ago(hour));
    expect((await a.replica.pending()).length, 2);
  });

  test('zweiter Aufruf mit derselben importId tut nichts', () async {
    final a = await Device.create('a');
    final records = [
      ImportedRecord(entity: 's1', fields: {'note': 'x'}, updatedAt: ago(hour)),
    ];
    expect(
        await a.replica.importRecords('sessions', records, importId: 'v1'), 1);
    expect(
        await a.replica.importRecords('sessions', records, importId: 'v1'), 0);
    expect(await a.replica.changeCount(), 1);
  });

  test(
      'die importId gilt für die ganze Replica, nicht je Sammlung: '
      'mehrere Sammlungen brauchen je eine eigene', () async {
    final a = await Device.create('a');
    final session = [
      ImportedRecord(entity: 's1', fields: {'note': 'x'}, updatedAt: ago(hour)),
    ];
    final subject = [
      ImportedRecord(entity: 'Mathe', fields: {'color': 1}, updatedAt: 1),
    ];
    // Dieselbe ID: die zweite Sammlung wird still übergangen.
    expect(
        await a.replica.importRecords('sessions', session, importId: 'v1'), 1);
    expect(
        await a.replica.importRecords('subjects', subject, importId: 'v1'), 0);
    expect(await a.replica.get('subjects', 'Mathe'), isNull);
    // Eigene ID je Sammlung: beide kommen an.
    expect(
        await a.replica
            .importRecords('subjects', subject, importId: 'v1:subjects'),
        1);
    expect(await a.values('subjects', 'Mathe'), {'color': 1});
  });

  test('ungültige Eingaben: Fehler vor jedem Schreiben', () async {
    final a = await Device.create('a');
    Future<int> run(List<ImportedRecord> r) =>
        a.replica.importRecords('sessions', r, importId: 'x');
    final good =
        ImportedRecord(entity: 's1', fields: {'note': 'x'}, updatedAt: 1);
    await expectLater(
        run([
          good,
          const ImportedRecord(
              entity: 's2', fields: {'gibtsnicht': 1}, updatedAt: 1),
        ]),
        throwsArgumentError);
    await expectLater(run([good, good]), throwsArgumentError);
    await expectLater(run([const ImportedRecord(entity: 's3', updatedAt: 1)]),
        throwsArgumentError);
    await expectLater(
        run([
          const ImportedRecord(
              entity: 's4', fields: {'note': 1}, updatedAt: -1),
        ]),
        throwsArgumentError);
    await expectLater(a.replica.importRecords('events', [good], importId: 'x'),
        throwsArgumentError);
    expect(await a.replica.changeCount(), 0);
    expect(await a.replica.meta('import:x'), isNull);
  });

  test('Zukunftsdatum (falsche Uhr) wird auf jetzt begrenzt', () async {
    final a = await Device.create('a');
    await a.replica.importRecords(
        'sessions',
        [
          ImportedRecord(
              entity: 's1',
              fields: {'note': 'x'},
              updatedAt: baseMillis + const Duration(days: 30).inMilliseconds),
        ],
        importId: 'v1');
    final c = (await a.replica.changes()).single;
    expect(c.hlc.millis, baseMillis);
    // Am Relay nicht in Quarantäne.
    expect(
        c
            .withServerStamp(ServerStamp(receivedAt: baseMillis, maxDrift: 0))
            .isFutureDated,
        isFalse);
  });

  test('eigene Änderungen danach gewinnen, auch bei gleicher Wanduhr',
      () async {
    final a = await Device.create('a');
    await a.replica.importRecords(
        'sessions',
        [
          ImportedRecord(
              entity: 's1', fields: {'note': 'alt'}, updatedAt: baseMillis)
        ],
        importId: 'v1');
    await a.replica.set('sessions', 's1', {'note': 'neu'});
    expect(await a.values('sessions', 's1'), {'note': 'neu'});
  });

  test(
      'zwei Geräte importieren dieselben alten Daten: konvergiert, '
      'zuletzt Geändertes gewinnt', () async {
    // Beide hatten über den alten focus-flow-Sync fast dieselben Daten; bei
    // s2 hatte b eine neuere Fassung.
    final a = await Device.create('a');
    final b = await Device.create('b');
    await a.replica.importRecords(
        'sessions',
        [
          ImportedRecord(
              entity: 's1', fields: {'note': 'x'}, updatedAt: ago(hour)),
          ImportedRecord(
              entity: 's2', fields: {'note': 'alt'}, updatedAt: ago(hour * 2)),
          ImportedRecord(entity: 's3', updatedAt: ago(hour), deleted: true),
        ],
        importId: 'v1');
    await b.replica.importRecords(
        'sessions',
        [
          ImportedRecord(
              entity: 's1', fields: {'note': 'x'}, updatedAt: ago(hour)),
          ImportedRecord(
              entity: 's2', fields: {'note': 'neu'}, updatedAt: ago(hour)),
          // b hatte die Löschung noch nicht: die ältere Fassung verliert.
          ImportedRecord(
              entity: 's3',
              fields: {'note': 'zombie'},
              updatedAt: ago(hour * 3)),
        ],
        importId: 'v1');
    await syncPair(a, b);
    await expectConverged([a, b]);
    expect(await a.values('sessions', 's1'), {'note': 'x'});
    expect(await a.values('sessions', 's2'), {'note': 'neu'});
    expect(await a.replica.get('sessions', 's3'), isNull);
  });

  test('neuere Änderung eines anderen Geräts verliert nicht gegen Import',
      () async {
    final a = await Device.create('a');
    final b = await Device.create('b');
    await b.replica.set('sessions', 's1', {'note': 'neu von b'});
    await a.replica.importRecords(
        'sessions',
        [
          ImportedRecord(
              entity: 's1', fields: {'note': 'alt'}, updatedAt: ago(hour))
        ],
        importId: 'v1');
    await syncPair(a, b);
    await expectConverged([a, b]);
    expect(await a.values('sessions', 's1'), {'note': 'neu von b'});
  });
}
