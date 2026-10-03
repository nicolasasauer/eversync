/// Eigenschaftsbasiert: Dieselben zufälligen Abläufe auf einer Replica mit
/// MemoryStore und einer mit SqliteStore (Datei, zwischendurch geschlossen
/// und neu geöffnet) ergeben exakt dasselbe: Zustand, Protokoll samt
/// Positionen, Outbox, Quarantäne, Metadaten und Uhr.
///
/// Anzahl der Durchläufe: `EVERSYNC_PROPERTY_RUNS` (Standard 100), einzelner
/// Seed: `EVERSYNC_PROPERTY_SEED`.
library;

import 'dart:io';
import 'dart:math';

import 'package:eversync/eversync.dart';
import 'package:eversync_sqlite/eversync_sqlite.dart';
import 'package:test/test.dart';

import 'support/helpers.dart';

final int _runs =
    int.tryParse(Platform.environment['EVERSYNC_PROPERTY_RUNS'] ?? '') ?? 100;
final int? _onlySeed =
    int.tryParse(Platform.environment['EVERSYNC_PROPERTY_SEED'] ?? '');

/// Beide Seiten: gleiche Uhr, gleicher Zufall, also gleiche IDs.
final class _Pair {
  _Pair(this.path, this.clock, this.seed);

  final String path;
  final ManualClock clock;
  final int seed;
  late Replica memory;
  late Replica sqlite;
  late SqliteStore sqliteStore;
  final MemoryStore memoryStore = MemoryStore();
  int _opens = 0;

  Future<void> open() async {
    memory = await openReplica(memoryStore, clock: clock, seed: seed + _opens);
    sqliteStore = SqliteStore.open(path);
    sqlite = await openReplica(sqliteStore, clock: clock, seed: seed + _opens);
    _opens++;
  }

  /// App-Neustart auf beiden Seiten.
  Future<void> reopen() async {
    await sqliteStore.close();
    await open();
  }

  Future<void> both(Future<void> Function(Replica r) f) async {
    Object? errorMemory;
    Object? errorSqlite;
    try {
      await f(memory);
    } catch (e) {
      errorMemory = e;
    }
    try {
      await f(sqlite);
    } catch (e) {
      errorSqlite = e;
    }
    expect(errorSqlite?.runtimeType, errorMemory?.runtimeType);
  }
}

String _quarantineKey(List<QuarantineEntry> q) => canonicalJson([
      for (final e in q) [e.change.id, e.decision?.name, e.replacement],
    ]);

Future<void> _expectSame(_Pair p, String reason) async {
  final m = p.memory;
  final s = p.sqlite;
  expect(await s.snapshot(), await m.snapshot(), reason: reason);
  expect(canonicalJson([for (final c in await s.changes()) c.toJson()]),
      canonicalJson([for (final c in await m.changes()) c.toJson()]),
      reason: reason);
  final count = await m.changeCount();
  expect(await s.changeCount(), count, reason: reason);
  expect(
      canonicalJson(
          [for (final c in await s.changesAfter(0, count)) c.toJson()]),
      canonicalJson(
          [for (final c in await m.changesAfter(0, count)) c.toJson()]),
      reason: reason);
  expect([
    for (final c in await s.pending()) c.id
  ], [
    for (final c in await m.pending()) c.id
  ], reason: reason);
  expect(_quarantineKey(await s.quarantine()),
      _quarantineKey(await m.quarantine()),
      reason: reason);
  expect(await s.meta('peer:x:cursor'), await m.meta('peer:x:cursor'),
      reason: reason);
  expect(s.clock, m.clock, reason: reason);
}

void main() {
  test('MemoryStore und SqliteStore verhalten sich identisch', () async {
    final seeds =
        _onlySeed != null ? [_onlySeed!] : [for (var i = 0; i < _runs; i++) i];
    for (final seed in seeds) {
      final reason = 'Seed $seed (EVERSYNC_PROPERTY_SEED=$seed)';
      final dir = tempDir();
      final r = Random(seed);
      final clock = ManualClock();
      final pair = _Pair('${dir.path}/eq.db', clock, seed * 1000);
      await pair.open();
      // Ein entferntes Gerät, dessen Änderungen beide Seiten empfangen.
      final remoteClock = ManualClock(baseMillis +
          (r.nextBool() ? 0 : const Duration(days: 1).inMilliseconds));
      final remote = await openReplica(MemoryStore(),
          deviceId: 'r', clock: remoteClock, seed: seed);
      try {
        final steps = 20 + r.nextInt(60);
        for (var step = 0; step < steps; step++) {
          final entity = 'e${r.nextInt(3)}';
          clock.advance(Duration(milliseconds: r.nextInt(5000) - 1000));
          switch (r.nextInt(12)) {
            case 0 || 1 || 2:
              final fields = {
                if (r.nextBool()) 'note': 'n${r.nextInt(50)}',
                if (r.nextBool()) 'durationSeconds': r.nextInt(100) * 1.5,
                if (r.nextBool()) 'subject': null,
              };
              if (fields.isEmpty) fields['note'] = 'x';
              await pair.both((x) => x.set('sessions', entity, fields));
            case 3:
              await pair.both((x) => x.delete('sessions', entity));
            case 4:
              final payload = {
                'v': [r.nextInt(9), 'ü'],
              };
              await pair.both((x) => x.append('events', payload));
            case 5 || 6:
              // Empfang: neue, doppelte und (vom Server) gestempelte
              // Änderungen, teils zukunftsdatiert.
              remoteClock.advance(Duration(seconds: r.nextInt(60)));
              await remote.set('sessions', entity, {'note': 'r$step'});
              final all = await remote.changes();
              final batch = [
                for (final c in all)
                  if (r.nextInt(3) == 0)
                    c.withServerStamp(ServerStamp(
                        receivedAt: clock.millis,
                        maxDrift: const Duration(minutes: 5).inMilliseconds))
                  else
                    c,
              ]..shuffle(r);
              await pair.both(
                  (x) => x.receive(batch, meta: {'peer:x:cursor': '$step'}));
            case 7:
              // Eigene Änderungen gestempelt zurück (wie nach einem Push).
              final own = await pair.memory.pending();
              if (own.isNotEmpty) {
                final c = own[r.nextInt(own.length)];
                await pair.both((x) => x.receive([
                      c.withServerStamp(
                          ServerStamp(receivedAt: clock.millis, maxDrift: 0)),
                    ]));
              }
            case 8:
              final ids = [for (final c in await pair.memory.pending()) c.id];
              ids.shuffle(r);
              final ack = ids.take(r.nextInt(ids.length + 1)).toList();
              await pair.both((x) => x.acknowledge(ack));
            case 9:
              final q = await pair.memory.quarantine();
              if (q.isNotEmpty) {
                final id = q[r.nextInt(q.length)].change.id;
                if (r.nextBool()) {
                  await pair.both((x) => x.confirm(id));
                } else {
                  await pair.both((x) => x.discard(id));
                }
              }
            case 10:
              await pair.both((x) => x.rebuild());
            default:
              await pair.reopen();
          }
        }
        await _expectSame(pair, reason);
        await pair.reopen();
        await _expectSame(pair, '$reason (nach Neustart)');
        expect(
            pair.sqliteStore.database
                .select('PRAGMA integrity_check')
                .single
                .columnAt(0),
            'ok',
            reason: reason);
      } finally {
        await pair.sqliteStore.close();
        dir.deleteSync(recursive: true);
      }
    }
  });
}
