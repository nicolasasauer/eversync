import 'dart:io';
import 'dart:math';

import 'package:eversync/eversync.dart';

/// 2026-09-28T09:00:00.000Z
const int baseMillis = 1790586000000;

/// Eine von Hand gestellte Wanduhr.
final class ManualClock {
  ManualClock([this.millis = baseMillis]);

  int millis;

  int call() => millis;

  void advance(Duration d) => millis += d.inMilliseconds;
}

final schema = SyncSchema(app: 'focus-flow', version: 3, collections: {
  'sessions': Collection(fields: {
    'subject': const Field.lww(),
    'durationSeconds': const Field.lww(),
    'note': const Field.lww(),
  }),
  'events': Collection.appendOnly(),
});

Future<Replica> openReplica(
  SyncStore store, {
  String deviceId = 'a',
  ManualClock? clock,
  int seed = 0,
}) =>
    Replica.open(
      schema: schema,
      deviceId: deviceId,
      store: store,
      wallClock: (clock ?? ManualClock()).call,
      random: Random(seed),
    );

Change sampleChange(String id,
        {String entity = 'e', int counter = 0, Map<String, Object?>? fields}) =>
    Change(
      id: id,
      app: 'focus-flow',
      collection: 'sessions',
      entity: entity,
      op: Ops.set,
      fields: fields ?? {'note': id},
      hlc: Hlc(baseMillis, counter, 'z'),
      device: 'z',
      schema: 3,
    );

/// Ein frisches temporäres Verzeichnis, das nach dem Test gelöscht wird.
Directory tempDir() => Directory.systemTemp.createTempSync('eversync_sqlite_');

/// Durchläufe eigenschaftsbasierter Tests (`EVERSYNC_PROPERTY_RUNS`); mit
/// `EVERSYNC_PROPERTY_SEED` genau einer.
int propertyRuns({int defaultRuns = 100}) =>
    Platform.environment['EVERSYNC_PROPERTY_SEED'] != null
        ? 1
        : int.tryParse(Platform.environment['EVERSYNC_PROPERTY_RUNS'] ?? '') ??
            defaultRuns;

/// Erster Seed (`EVERSYNC_PROPERTY_SEED`, sonst zufällig).
int propertySeed() =>
    int.tryParse(Platform.environment['EVERSYNC_PROPERTY_SEED'] ?? '') ??
    Random().nextInt(1 << 30);
