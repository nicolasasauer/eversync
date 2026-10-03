/// Vertrag der Speicher-Schnittstelle. Läuft gegen jede Implementierung,
/// damit sich MemoryStore (Tests) und SqliteStore (Apps) gleich verhalten.
library;

import 'package:eversync/eversync.dart';
import 'package:eversync_sqlite/eversync_sqlite.dart';
import 'package:test/test.dart';

import 'support/helpers.dart';

typedef StoreFactory = (SyncStore, Future<void> Function()) Function();

void main() {
  final factories = <String, StoreFactory>{
    'MemoryStore': () => (MemoryStore(), () async {}),
    'SqliteStore (Arbeitsspeicher)': () {
      final s = SqliteStore.inMemory();
      return (s, s.close);
    },
    'SqliteStore (Datei)': () {
      final dir = tempDir();
      final s = SqliteStore.open('${dir.path}/test.db');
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
      late SyncStore store;
      late Future<void> Function() dispose;

      setUp(() => (store, dispose) = factory());
      tearDown(() => dispose());

      Future<T> tx<T>(Future<T> Function(StoreTransaction t) f) =>
          store.transaction(f);

      test('Änderungen speichern, lesen, Duplikat abweisen', () async {
        final c = sampleChange('c1', fields: {
          'note': 'Ä ✓',
          'n': 1.5,
          'list': [1, null, true],
        });
        await tx((t) => t.insertChange(c));
        final back = await tx((t) => t.change('c1'));
        expect(back!.identicalTo(c), isTrue);
        expect(await tx((t) => t.change('fehlt')), isNull);
        await expectLater(tx((t) => t.insertChange(c)), throwsStateError);
      });

      test('Positionen: lückenlos, Stempel belegen eine neue Position',
          () async {
        await tx((t) async {
          await t.insertChange(sampleChange('a', entity: 'x'));
          await t.insertChange(sampleChange('b', entity: 'y', counter: 1));
          await t.insertChange(sampleChange('c', entity: 'x', counter: 2));
        });
        final stamped = sampleChange('a', entity: 'x')
            .withServerStamp(ServerStamp(receivedAt: baseMillis, maxDrift: 1));
        await tx((t) => t.replaceChange(stamped));
        expect(await tx((t) => t.changeCount()), 4);
        expect([for (final c in await tx((t) => t.changes())) c.id],
            ['a', 'b', 'c']);
        // changes() liefert die aktuelle Fassung.
        expect((await tx((t) => t.changes())).first.server, isNotNull);
        final window = await tx((t) => t.changesAfter(1, 10));
        expect([for (final c in window) c.id], ['b', 'c', 'a']);
        expect(window.last.server, isNotNull);
        expect([for (final c in await tx((t) => t.changesAfter(0, 2))) c.id],
            ['a', 'b']);
        expect(await tx((t) => t.changesAfter(4, 10)), isEmpty);
        expect([
          for (final c in await tx((t) => t.changesFor('sessions', 'x'))) c.id
        ], [
          'a',
          'c'
        ]);
        await expectLater(tx((t) => t.replaceChange(sampleChange('fehlt'))),
            throwsStateError);
        await expectLater(
            tx((t) => t.replaceChange(sampleChange('a', entity: 'anders'))),
            throwsStateError);
      });

      test('Datensätze', () async {
        EntityState state(String entity, String note) => mergeChange(
            null,
            CollectionKind.records,
            sampleChange('id-$entity-$note',
                entity: entity, fields: {'note': note}));
        await tx((t) async {
          await t.putEntity(state('b', '1'));
          await t.putEntity(state('a', '1'));
          await t.putEntity(state('a', '2'));
        });
        expect((await tx((t) => t.entity('sessions', 'a')))!.values,
            {'note': '2'});
        expect(
            [for (final s in await tx((t) => t.entities('sessions'))) s.entity]
              ..sort(),
            ['a', 'b']);
        await tx((t) => t.removeEntity('sessions', 'a'));
        expect(await tx((t) => t.entity('sessions', 'a')), isNull);
        await tx((t) => t.clearEntities());
        expect(await tx((t) => t.entities('sessions')), isEmpty);
      });

      test('Outbox: Reihenfolge, doppeltes Hinzufügen, Entfernen', () async {
        await tx((t) async {
          await t.addToOutbox('x');
          await t.addToOutbox('y');
          await t.addToOutbox('x');
          await t.addToOutbox('z');
        });
        expect(await tx((t) => t.outbox()), ['x', 'y', 'z']);
        await tx((t) async {
          await t.removeFromOutbox('y');
          await t.removeFromOutbox('unbekannt');
        });
        expect(await tx((t) => t.outbox()), ['x', 'z']);
      });

      test('Metadaten und Uhr', () async {
        await tx((t) async {
          await t.setMeta('peer:relay:cursor', '17');
          await t.setMeta('peer:relay:cursor', '18');
          await t.setMeta('weg', 'x');
          await t.setMeta('weg', null);
          await t.saveClock(Hlc(baseMillis, 3, 'a'));
        });
        expect(await tx((t) => t.meta('peer:relay:cursor')), '18');
        expect(await tx((t) => t.meta('weg')), isNull);
        expect(await tx((t) => t.clock()), Hlc(baseMillis, 3, 'a'));
      });

      test('Fehler in der Aktion: nichts bleibt zurück', () async {
        await tx((t) => t.setMeta('k', 'vorher'));
        await expectLater(
          tx((t) async {
            await t.insertChange(sampleChange('c1'));
            await t.addToOutbox('c1');
            await t.setMeta('k', 'nachher');
            await t.saveClock(Hlc(baseMillis, 9, 'a'));
            throw const FormatException('Absicht');
          }),
          throwsFormatException,
        );
        expect(await tx((t) => t.change('c1')), isNull);
        expect(await tx((t) => t.changeCount()), 0);
        expect(await tx((t) => t.outbox()), isEmpty);
        expect(await tx((t) => t.meta('k')), 'vorher');
        expect(await tx((t) => t.clock()), isNull);
        // Danach geht es normal weiter.
        await tx((t) => t.insertChange(sampleChange('c1')));
        expect(await tx((t) => t.changeCount()), 1);
      });

      test('Transaktion ist nach dem Ende nicht mehr benutzbar', () async {
        late StoreTransaction leaked;
        await tx((t) async => leaked = t);
        expect(() => leaked.meta('k'), throwsStateError);
      });

      test('Transaktionen laufen nacheinander', () async {
        final order = <String>[];
        final first = tx((t) async {
          order.add('1 start');
          await Future<void>.delayed(const Duration(milliseconds: 20));
          await t.setMeta('n', '1');
          order.add('1 ende');
        });
        final second = tx((t) async {
          order.add('2 start');
          expect(await t.meta('n'), '1');
          order.add('2 ende');
        });
        await Future.wait([first, second]);
        expect(order, ['1 start', '1 ende', '2 start', '2 ende']);
      });
    });
  }
}
