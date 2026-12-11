/// Migrationen der App-Schemata: Was eine ältere App-Version nur im
/// Protokoll aufbewahrt, wird nach dem Update ohne weiteres Zutun sichtbar.
library;

import 'package:eversync/eversync.dart';
import 'package:test/test.dart';

import 'support/harness.dart';

SyncSchema v(int version, {bool goals = false, bool mood = false}) =>
    SyncSchema(app: 'focus-flow', version: version, collections: {
      'sessions': Collection(fields: {
        'note': const Field.lww(),
        if (mood) 'mood': const Field.lww(),
      }),
      if (goals) 'goals': Collection(fields: {'title': const Field.lww()}),
    });

void main() {
  test('neue Sammlung: nach dem Update sofort sichtbar, ohne rebuild()',
      () async {
    final store = MemoryStore();
    final old = await Device.create('alt', schema: v(1), store: store);
    final newer = await Device.create('neu', schema: v(2, goals: true));
    await newer.replica.set('goals', 'g1', {'title': 'Klausur'});
    await push(newer, old);
    expect(await old.replica.snapshot(), isNot(contains('Klausur')));

    // App-Update auf demselben Speicher.
    final upgraded =
        await Device.create('alt', schema: v(2, goals: true), store: store);
    expect(await upgraded.values('goals', 'g1'), {'title': 'Klausur'});
    await expectConverged([upgraded, newer]);
  });

  test('zurück auf die alte Version und wieder hoch: nichts fehlt', () async {
    final store = MemoryStore();
    final newer = await Device.create('neu', schema: v(2, goals: true));
    await Device.create('a', schema: v(2, goals: true), store: store);
    // Downgrade (z. B. alte App-Version wieder installiert). In dieser Zeit
    // kommen Daten der neuen Sammlung an.
    final downgraded = await Device.create('a', schema: v(1), store: store);
    await newer.replica.set('goals', 'g1', {'title': 'Klausur'});
    await push(newer, downgraded);
    await downgraded.replica.set('sessions', 's1', {'note': 'alt'});
    // Wieder hoch: auch das während des Downgrades Empfangene ist da.
    final again =
        await Device.create('a', schema: v(2, goals: true), store: store);
    expect(await again.values('goals', 'g1'), {'title': 'Klausur'});
    expect(await again.values('sessions', 's1'), {'note': 'alt'});
  });

  test('neues Feld: ältere Geräte reichen es weiter, alle konvergieren',
      () async {
    final old = await Device.create('alt', schema: v(1));
    final newer = await Device.create('neu', schema: v(2, mood: true));
    final third = await Device.create('dritt', schema: v(2, mood: true));
    await newer.replica.set('sessions', 's1', {'note': 'x', 'mood': 'gut'});
    // Nur über das ältere Gerät zum dritten.
    await push(newer, old);
    await old.replica.set('sessions', 's1', {'note': 'vom alten'});
    await push(old, third);
    expect(await third.values('sessions', 's1'),
        {'note': 'vom alten', 'mood': 'gut'});
    await syncAll([old, newer, third]);
    await expectConverged([old, newer, third]);
  });

  test('gleiche Version: kein Neuaufbau beim Öffnen, neue Version: doch',
      () async {
    final store = MemoryStore();
    final a = await Device.create('a', schema: v(1), store: store);
    await a.replica.set('sessions', 's1', {'note': 'x'});
    expect(await a.replica.meta('self:schemaVersion'), '1');
    // Den materialisierten Datensatz von Hand entfernen: Nur ein Neuaufbau
    // aus dem Protokoll brächte ihn zurück.
    await store.transaction((tx) => tx.removeEntity('sessions', 's1'));
    final same = await Device.create('a', schema: v(1), store: store);
    expect(await same.values('sessions', 's1'), isNull);
    final next = await Device.create('a', schema: v(2), store: store);
    expect(await next.values('sessions', 's1'), {'note': 'x'});
    expect(await next.replica.meta('self:schemaVersion'), '2');
  });
}
