/// Eigenschaftsbasierte Tests für Sync über das Relay.
///
/// Zufällige Änderungen auf n Geräten mit verstellten Uhren (auch einen Tag
/// vor oder Stunden nach), zufällige Sync-Runden mit dem Relay und direkt
/// zwischen Geräten (Mesh), jeweils mit eingeschleusten Fehlern
/// (verlorene Anfragen und Antworten, doppelte und vertauschte Zustellung,
/// volle Platte, Server-Neustart), Neustarts vor dem ersten hello,
/// Bestätigen und Verwerfen in der Quarantäne. Danach zwei fehlerfreie Runden.
///
/// Erwartet: alle Geräte gleich, der Server kennt jede Änderung, keine
/// Outbox bleibt übrig, die Quarantäne ist überall gleich, und der Zustand
/// entspricht einem unabhängigen Referenzmodell (zukunftsdatierte
/// LWW-Änderungen zählen nicht).
///
/// Umgebungsvariablen wie in convergence_property_test.dart.
library;

import 'dart:io';
import 'dart:math';

import 'package:eversync/eversync.dart';
import 'package:test/test.dart';

import 'support/harness.dart';
import 'support/sync_harness.dart';

final int _runs =
    int.tryParse(Platform.environment['EVERSYNC_PROPERTY_RUNS'] ?? '') ?? 200;
final int? _onlySeed =
    int.tryParse(Platform.environment['EVERSYNC_PROPERTY_SEED'] ?? '');

final _schema = SyncSchema(app: 'prop', version: 1, collections: {
  'records': Collection(fields: {
    'a': const Field.lww(),
    'b': const Field.lww(),
  }),
  'log': Collection.appendOnly(),
});

const _maxDriftMs = 5 * 60 * 1000;

const _skews = [
  Duration.zero,
  Duration(seconds: 30),
  Duration(seconds: -40),
  Duration(minutes: 3),
  Duration(minutes: 10),
  Duration(hours: -2),
  Duration(days: 1),
];

Future<List<SyncDevice>> _simulate(int seed, TestServer server) async {
  final r = Random(seed);
  final n = 2 + r.nextInt(3);
  final devices = [
    for (var i = 0; i < n; i++)
      await SyncDevice.create('d$i', server,
          schema: _schema,
          clockSkew: _skews[r.nextInt(_skews.length)],
          batchSize: 1 + r.nextInt(6),
          faultRandom: Random(seed * 31 + i),
          faultRate: r.nextDouble() * 0.4,
          seed: seed),
  ];
  final steps = 15 + r.nextInt(50);
  for (var step = 0; step < steps; step++) {
    final d = devices[r.nextInt(n)];
    final entity = 'e${r.nextInt(3)}';
    final roll = r.nextInt(100);
    if (roll < 30) {
      await d.replica.set('records', entity, {
        if (r.nextBool()) 'a': r.nextInt(100) else 'b': 'v${r.nextInt(100)}',
      });
    } else if (roll < 38) {
      await d.replica.delete('records', entity);
    } else if (roll < 45) {
      await d.replica.append('log', {'v': r.nextInt(100)});
    } else if (roll < 60) {
      await d.sync();
    } else if (roll < 70) {
      // Direkt mit einem anderen Gerät (Mesh), ebenfalls mit Fehlern.
      final other = devices[r.nextInt(n)];
      if (!identical(other, d)) {
        final (client, _) = d.peerLink(other,
            faultRandom: Random(seed * 97 + step),
            faultRate: r.nextDouble() * 0.4,
            batchSize: 1 + r.nextInt(6));
        await client.sync();
      }
    } else if (roll < 78) {
      // Zeit vergeht für alle, manchmal springt eine Geräteuhr zusätzlich.
      advanceAll(
          server,
          devices,
          Duration(
              milliseconds:
                  r.nextInt(const Duration(hours: 3).inMilliseconds)));
      if (r.nextInt(4) == 0) {
        d.clock.advance(Duration(minutes: r.nextInt(120) - 60));
      }
    } else if (roll < 83) {
      // App-Neustart: Die Korrektur ist weg, bis zum nächsten hello gilt
      // wieder die eigene (evtl. falsche) Uhr.
      await d.replica
          .adjustClock(offsetMillis: 0, maxDrift: const Duration(days: 3650));
    } else if (roll < 90) {
      final open = [
        for (final e in await d.replica.quarantine())
          if (e.isOpen || r.nextInt(3) == 0) e,
      ];
      if (open.isNotEmpty) {
        final e = open[r.nextInt(open.length)];
        if (r.nextBool()) {
          await d.replica.confirm(e.change.id);
        } else {
          await d.replica.discard(e.change.id);
        }
      }
    } else if (roll < 93) {
      final all = r.nextBool();
      d.device.store
        ..failCommits = all
        ..failChangeCommits = !all;
      await d.sync();
      d.device.store
        ..failCommits = false
        ..failChangeCommits = false;
    } else if (roll < 96) {
      d.faults.down = !d.faults.down;
    } else {
      server.restart();
    }
  }
  await settle(devices);
  return devices;
}

Map<String, Map<String, Object?>> _referenceRecords(List<Change> changes) {
  final byEntity = <String, List<Change>>{};
  for (final c in changes) {
    if (c.app == 'prop' &&
        c.collection == 'records' &&
        (c.op == Ops.set || c.op == Ops.delete) &&
        !c.isFutureDated) {
      (byEntity[c.entity] ??= []).add(c);
    }
  }
  final result = <String, Map<String, Object?>>{};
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
    for (final f in {
      for (final c in list)
        if (c.op == Ops.set) ...c.fields.keys,
    }) {
      final winner = list
          .where((c) => c.op == Ops.set && c.fields.containsKey(f))
          .reduce((x, y) => x.stamp > y.stamp ? x : y);
      if (lastDelete == null || winner.stamp > lastDelete) {
        values[f] = winner.fields[f];
      }
    }
    result[entity] = values;
  }
  return result;
}

String _quarantineKey(List<QuarantineEntry> entries) => canonicalJson([
      for (final e in entries) [e.change.id, e.decision?.name, e.replacement],
    ]);

void main() {
  test('Sync mit Fehlern und verstellten Uhren konvergiert', () async {
    final seeds =
        _onlySeed != null ? [_onlySeed!] : [for (var i = 0; i < _runs; i++) i];
    var sawQuarantine = 0;
    for (final seed in seeds) {
      final reason = 'Seed $seed (EVERSYNC_PROPERTY_SEED=$seed)';
      final server = TestServer(storage: RelayStorage(random: Random(seed)));
      final devices = await _simulate(seed, server);
      await expectConverged([for (final d in devices) d.device]);

      final changes = await devices.first.replica.changes();
      // Jede Änderung ist auf dem Server und gestempelt.
      final onServer = {
        for (final c in await pullAll(server.transport(), 'prop')) c.id,
      };
      expect(onServer, {for (final c in changes) c.id}, reason: reason);
      expect(changes.every((c) => c.server != null), isTrue, reason: reason);
      for (final d in devices) {
        expect(await d.replica.pending(), isEmpty, reason: '$reason ${d.id}');
        expect(d.client.status.state, SyncState.synced, reason: reason);
      }

      // Quarantäne überall gleich.
      final q = _quarantineKey(await devices.first.replica.quarantine());
      for (final d in devices.skip(1)) {
        expect(_quarantineKey(await d.replica.quarantine()), q, reason: reason);
      }
      if ((await devices.first.replica.quarantine()).isNotEmpty) {
        sawQuarantine++;
      }

      // Zustand wie im Referenzmodell.
      final visible = {
        for (final s in await devices.first.replica.list('records'))
          s.entity: s.values,
      };
      expect(canonicalJson(visible), canonicalJson(_referenceRecords(changes)),
          reason: reason);

      // Keine Uhr liegt weiter als maxDrift vor der eigenen Zeit des Geräts.
      // Die eigene Zeit weicht nach dem letzten hello höchstens um die
      // Korrekturschwelle (1 Minute) von der Serverzeit ab; größere
      // Abweichungen sind korrigiert, eine vorgelaufene Uhr zurückgesetzt.
      for (final d in devices) {
        expect(d.replica.clock.millis,
            lessThanOrEqualTo(d.replica.nowMillis() + _maxDriftMs),
            reason: '$reason ${d.id}');
        expect(
            d.replica.nowMillis(),
            lessThan(server.clock.millis +
                const Duration(minutes: 1).inMilliseconds),
            reason: '$reason ${d.id}');
      }
    }
    if (_onlySeed == null && _runs >= 50) {
      // Die Simulation muss die Quarantäne auch wirklich erreichen.
      expect(sawQuarantine, greaterThan(_runs ~/ 10));
    }
  });
}
