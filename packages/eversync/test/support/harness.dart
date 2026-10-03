import 'dart:math';

import 'package:eversync/eversync.dart';
import 'package:test/test.dart';

/// 2026-09-28T09:00:00.000Z
const int baseMillis = 1790586000000;

/// Eine von Hand gestellte Wanduhr.
final class ManualClock {
  ManualClock([this.millis = baseMillis]);

  int millis;

  int call() => millis;

  void advance(Duration d) => millis += d.inMilliseconds;
}

final focusFlowSchema = SyncSchema(app: 'focus-flow', version: 3, collections: {
  'sessions': Collection(fields: {
    'subject': const Field.lww(),
    'durationSeconds': const Field.lww(),
    'note': const Field.lww(),
  }),
  'subjects': Collection(fields: {
    'name': const Field.lww(),
    'color': const Field.lww(),
  }),
});

final streitkarteSchema =
    SyncSchema(app: 'streitkarte', version: 1, collections: {
  'events': Collection.appendOnly(),
  'speakerNames': Collection(fields: {'name': const Field.lww()}),
});

/// Ein simuliertes Gerät: Kopie, Speicher und Uhr.
final class Device {
  Device._(this.id, this.replica, this.store, this.clock);

  static Future<Device> create(
    String id, {
    SyncSchema? schema,
    ManualClock? clock,
    MemoryStore? store,
    int seed = 0,
  }) async {
    final c = clock ?? ManualClock();
    final s = store ?? MemoryStore();
    final replica = await Replica.open(
      schema: schema ?? focusFlowSchema,
      deviceId: id,
      store: s,
      wallClock: c.call,
      random: Random(seed * 7919 + id.codeUnits.fold(0, (a, b) => a * 31 + b)),
    );
    return Device._(id, replica, s, c);
  }

  final String id;
  final Replica replica;
  final MemoryStore store;
  final ManualClock clock;

  Future<Map<String, Object?>?> values(
          String collection, String entity) async =>
      (await replica.get(collection, entity))?.values;
}

/// Überträgt alle Änderungen von [from] nach [to] (vollständiger Abgleich
/// direkt zwischen zwei Kopien, ohne Server; Sync mit Cursor über das Relay
/// siehe sync_harness.dart).
Future<ReceiveResult> push(Device from, Device to) async =>
    to.replica.receive(await from.replica.changes());

/// Gegenseitiger Abgleich zweier Geräte.
Future<void> syncPair(Device a, Device b) async {
  await push(a, b);
  await push(b, a);
}

/// Abgleich aller mit allen, bis jeder alles kennt.
Future<void> syncAll(List<Device> devices) async {
  for (var round = 0; round < 2; round++) {
    for (final a in devices) {
      for (final b in devices) {
        if (!identical(a, b)) await push(a, b);
      }
    }
  }
}

/// Prüft, dass alle Geräte denselben Zustand und dieselben Änderungen haben.
Future<void> expectConverged(List<Device> devices) async {
  final first = devices.first;
  final snapshot = await first.replica.snapshot();
  final ids = {for (final c in await first.replica.changes()) c.id};
  for (final d in devices.skip(1)) {
    expect(await d.replica.snapshot(), snapshot,
        reason: '${d.id} weicht von ${first.id} ab');
    expect({for (final c in await d.replica.changes()) c.id}, ids,
        reason: '${d.id} kennt andere Änderungen als ${first.id}');
  }
}
