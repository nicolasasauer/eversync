/// Eigenschaftsbasierte Konvergenztests.
///
/// Zufällige Änderungsfolgen auf n simulierten Geräten mit verstellten,
/// stehenden und rückwärts laufenden Uhren, zufälliger Zustellreihenfolge,
/// Teilmengen und Duplikaten. Am Ende müssen alle Geräte denselben Zustand
/// haben, und dieser muss dem Ergebnis eines unabhängigen Referenzmodells
/// entsprechen.
///
/// Anzahl der Durchläufe: Umgebungsvariable `EVERSYNC_PROPERTY_RUNS`
/// (Standard 200). Ein fehlgeschlagener Durchlauf nennt seinen Seed, mit
/// `EVERSYNC_PROPERTY_SEED` lässt er sich gezielt wiederholen.
library;

import 'dart:io';
import 'dart:math';

import 'package:eversync/eversync.dart';
import 'package:test/test.dart';

import 'support/harness.dart';

final int _runs =
    int.tryParse(Platform.environment['EVERSYNC_PROPERTY_RUNS'] ?? '') ?? 200;
final int? _onlySeed =
    int.tryParse(Platform.environment['EVERSYNC_PROPERTY_SEED'] ?? '');

Iterable<int> get _seeds => _onlySeed != null
    ? [_onlySeed!]
    : [
        for (var i = 0; i < _runs; i++) i,
      ];

final _schema = SyncSchema(app: 'prop', version: 1, collections: {
  'records': Collection(fields: {
    'a': const Field.lww(),
    'b': const Field.lww(),
    'c': const Field.lww(),
  }),
  'log': Collection.appendOnly(),
});

const _entities = ['e0', 'e1', 'e2', 'e3'];
const _fieldNames = ['a', 'b', 'c'];

Object? _randomValue(Random r, [int depth = 0]) {
  switch (r.nextInt(depth > 1 ? 4 : 6)) {
    case 0:
      return null;
    case 1:
      return r.nextInt(1000) - 500;
    case 2:
      return 'v${r.nextInt(50)}';
    case 3:
      return r.nextBool();
    case 4:
      return [
        for (var i = 0; i < r.nextInt(3); i++) _randomValue(r, depth + 1)
      ];
    default:
      return {
        for (var i = 0; i < r.nextInt(3); i++)
          'k$i': _randomValue(r, depth + 1),
      };
  }
}

/// Verschiebt eine Uhr zufällig: meist ein wenig vor, manchmal gar nicht
/// (identische Zeitstempel), manchmal zurück.
void _tick(Random r, ManualClock clock) {
  switch (r.nextInt(10)) {
    case 0:
    case 1:
      break;
    case 2:
      clock.advance(Duration(milliseconds: -r.nextInt(5000)));
    default:
      clock.advance(Duration(milliseconds: r.nextInt(3000)));
  }
}

/// Liefert eine zufällige Teilmenge in zufälliger Reihenfolge, mit Duplikaten.
List<Change> _messyDelivery(Random r, List<Change> changes,
    {bool all = false}) {
  final out = <Change>[
    for (final c in changes)
      if (all || r.nextInt(3) != 0) c,
  ];
  for (var i = 0; i < r.nextInt(4) && changes.isNotEmpty; i++) {
    out.add(changes[r.nextInt(changes.length)]);
  }
  out.shuffle(r);
  return out;
}

Future<List<Device>> _simulate(int seed) async {
  final r = Random(seed);
  final n = 2 + r.nextInt(4);
  final devices = <Device>[];
  for (var i = 0; i < n; i++) {
    // Uhren bis zu ±1 h verstellt; manche Geräte teilen sich exakt die Zeit.
    final skew = r.nextInt(3) == 0 ? 0 : r.nextInt(7200000) - 3600000;
    devices.add(await Device.create('d$i',
        schema: _schema, clock: ManualClock(baseMillis + skew), seed: seed));
  }
  final steps = 10 + r.nextInt(50);
  for (var step = 0; step < steps; step++) {
    final d = devices[r.nextInt(n)];
    _tick(r, d.clock);
    final roll = r.nextInt(100);
    final entity = _entities[r.nextInt(_entities.length)];
    if (roll < 45) {
      final fields = {
        for (final f in _fieldNames)
          if (r.nextBool()) f: _randomValue(r),
      };
      if (fields.isEmpty) fields['a'] = _randomValue(r);
      await d.replica.set('records', entity, fields);
    } else if (roll < 60) {
      await d.replica.delete('records', entity);
    } else if (roll < 72) {
      // Gelegentlich dieselbe Ereignis-ID auf mehreren Geräten.
      await d.replica.append('log', {'v': _randomValue(r)},
          entity: r.nextInt(4) == 0 ? 'dup${r.nextInt(2)}' : null);
    } else if (roll < 76) {
      // Änderung einer neueren App-Version: unbekanntes Feld, unbekannte
      // Operation oder unbekannte Sammlung.
      final clock = HlcClock('future', wallClock: d.clock.call)
        ..observe(d.replica.clock);
      await d.replica.receive([
        Change(
          id: 'future-$seed-$step',
          app: 'prop',
          collection: r.nextBool() ? 'records' : 'unknown',
          entity: entity,
          op: r.nextBool() ? Ops.set : 'inc',
          fields: {'z': _randomValue(r)},
          hlc: clock.now(),
          device: 'future',
          schema: 2,
        ),
      ]);
    } else {
      // Teilweiser, unordentlicher Abgleich zwischen zwei Geräten.
      final other = devices[r.nextInt(n)];
      if (!identical(other, d)) {
        await other.replica
            .receive(_messyDelivery(r, await d.replica.changes()));
      }
    }
  }
  // Abschluss: Jeder bekommt alles, in eigener zufälliger Reihenfolge.
  final union = <String, Change>{};
  for (final d in devices) {
    for (final c in await d.replica.changes()) {
      union[c.id] = c;
    }
  }
  for (final d in devices) {
    await d.replica
        .receive(_messyDelivery(r, union.values.toList(), all: true));
  }
  return devices;
}

/// Unabhängiges Referenzmodell: berechnet den sichtbaren Zustand direkt aus
/// der Definition, ohne inkrementelles Zusammenführen.
Map<String, Map<String, Object?>> _referenceRecords(List<Change> changes) {
  final result = <String, Map<String, Object?>>{};
  final byEntity = <String, List<Change>>{};
  for (final c in changes) {
    if (c.app == 'prop' &&
        c.collection == 'records' &&
        (c.op == Ops.set || c.op == Ops.delete)) {
      (byEntity[c.entity] ??= []).add(c);
    }
  }
  for (final MapEntry(key: entity, value: list) in byEntity.entries) {
    Stamp? maxOf(Iterable<Change> cs) => cs.isEmpty
        ? null
        : cs.map((c) => c.stamp).reduce((x, y) => x > y ? x : y);
    final lastSet = maxOf(list.where((c) => c.op == Ops.set));
    final lastDelete = maxOf(list.where((c) => c.op == Ops.delete));
    if (lastSet == null || (lastDelete != null && !(lastSet > lastDelete))) {
      continue;
    }
    final values = <String, Object?>{};
    final fieldNames = {
      for (final c in list)
        if (c.op == Ops.set) ...c.fields.keys,
    };
    for (final f in fieldNames) {
      final writes =
          list.where((c) => c.op == Ops.set && c.fields.containsKey(f));
      final winner = writes.reduce((x, y) => x.stamp > y.stamp ? x : y);
      if (lastDelete == null || winner.stamp > lastDelete) {
        values[f] = winner.fields[f];
      }
    }
    result[entity] = values;
  }
  return result;
}

Map<String, Map<String, Object?>> _referenceLog(List<Change> changes) {
  final winners = <String, Change>{};
  for (final c in changes) {
    if (c.app == 'prop' && c.collection == 'log' && c.op == Ops.append) {
      final existing = winners[c.entity];
      if (existing == null || c.stamp < existing.stamp) winners[c.entity] = c;
    }
  }
  return {for (final e in winners.entries) e.key: e.value.fields};
}

void main() {
  test(
      'n Geräte, zufällige Änderungen und Zustellung → identischer Zustand '
      'wie das Referenzmodell', () async {
    for (final seed in _seeds) {
      final devices = await _simulate(seed);
      final reason = 'Seed $seed (EVERSYNC_PROPERTY_SEED=$seed)';
      await expectConverged(devices);

      final changes = await devices.first.replica.changes();
      final visible = {
        for (final s in await devices.first.replica.list('records'))
          s.entity: s.values,
      };
      expect(canonicalJson(visible), canonicalJson(_referenceRecords(changes)),
          reason: reason);
      final log = {
        for (final s in await devices.first.replica.entries('log'))
          s.entity: s.values,
      };
      expect(canonicalJson(log), canonicalJson(_referenceLog(changes)),
          reason: reason);

      // Keine Änderung geht verloren: Jede eigene Änderung jedes Geräts ist
      // überall bekannt und bis zur Bestätigung in der eigenen Outbox.
      final ids = {for (final c in changes) c.id};
      for (final d in devices) {
        for (final p in await d.replica.pending()) {
          expect(p.device, d.id, reason: reason);
          expect(ids, contains(p.id), reason: reason);
        }
        final own = changes.where((c) => c.device == d.id).map((c) => c.id);
        expect({for (final p in await d.replica.pending()) p.id}, own.toSet(),
            reason: reason);
      }

      // Neuaufbau aus dem Protokoll ergibt denselben Zustand.
      final before = await devices.last.replica.snapshot();
      await devices.last.replica.rebuild();
      expect(await devices.last.replica.snapshot(), before, reason: reason);
    }
  });

  test(
      'frisches Gerät, das das Protokoll in beliebiger Reihenfolge und mit '
      'Duplikaten erhält, erreicht denselben Zustand', () async {
    for (final seed in _seeds.take(max(1, _runs ~/ 4))) {
      final devices = await _simulate(seed);
      final r = Random(seed ^ 0x5eed);
      final changes = await devices.first.replica.changes();
      final fresh = await Device.create('fresh', schema: _schema, seed: seed);
      // In mehreren Stapeln, jeder für sich unordentlich.
      final delivery = _messyDelivery(r, changes, all: true);
      for (var i = 0; i < delivery.length; i += 7) {
        await fresh.replica
            .receive(delivery.sublist(i, min(i + 7, delivery.length)));
      }
      expect(await fresh.replica.snapshot(),
          await devices.first.replica.snapshot(),
          reason: 'Seed $seed');
    }
  });

  group('Algebra von mergeChange', () {
    // Direkt auf der Merge-Funktion. Ist das Ergebnis einer Faltung
    // unabhängig von Reihenfolge (kommutativ, assoziativ) und Duplikaten
    // (idempotent), hängt der Zustand nur von der Menge der Änderungen ab.
    List<Change> randomChanges(Random r, CollectionKind kind) {
      final devices = ['x', 'y', 'z'];
      final clocks = {
        for (final d in devices)
          d: HlcClock(d, wallClock: () => baseMillis + r.nextInt(5)),
      };
      return [
        for (var i = 0; i < 1 + r.nextInt(12); i++)
          () {
            final d = devices[r.nextInt(devices.length)];
            final op = kind == CollectionKind.appendOnly
                ? (r.nextInt(5) == 0 ? Ops.delete : Ops.append)
                : [Ops.set, Ops.set, Ops.delete, 'inc'][r.nextInt(4)];
            return Change(
              id: 'c$i',
              app: 'prop',
              collection: 'x',
              entity: 'e',
              op: op,
              fields: {
                for (final f in _fieldNames)
                  if (r.nextBool()) f: _randomValue(r),
              },
              hlc: clocks[d]!.now(),
              device: d,
              schema: 1,
            );
          }(),
      ];
    }

    String fold(Iterable<Change> cs, CollectionKind kind) {
      EntityState? s;
      for (final c in cs) {
        s = mergeChange(s, kind, c);
      }
      return canonicalJson(s?.toJson());
    }

    for (final kind in CollectionKind.values) {
      test('${kind.name}: Reihenfolge und Duplikate egal', () {
        for (final seed in _seeds) {
          final r = Random(seed);
          final changes = randomChanges(r, kind);
          final expected = fold(changes, kind);
          for (var k = 0; k < 5; k++) {
            final messy = [...changes, ...changes.take(r.nextInt(3))]
              ..shuffle(r);
            expect(fold(messy, kind), expected, reason: 'Seed $seed');
          }
        }
      });
    }
  });
}
