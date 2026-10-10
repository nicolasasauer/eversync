/// Neu empfangene Änderungen werden sofort weitergereicht (A – B – C), ohne
/// dass sich die Geräte endlos gegenseitig anstoßen.
@TestOn('vm')
library;

import 'dart:async';

import 'package:eversync/eversync.dart';
import 'package:eversync_device/eversync_device.dart';
import 'package:test/test.dart';

import 'support/nodes.dart';

void main() {
  final nodes = <Node>[];
  final schedulers = <SyncScheduler>[];

  tearDown(() async {
    for (final s in schedulers) {
      await s.close();
    }
    schedulers.clear();
    for (final n in nodes) {
      await n.mesh.close();
    }
    nodes.clear();
  });

  const schedule = SyncSchedule(
    onStart: false,
    afterLocalChange: Duration(milliseconds: 50),
    afterArrival: Duration(milliseconds: 50),
    foregroundInterval: null,
  );

  Future<void> eventually(Future<bool> Function() check,
      {Duration timeout = const Duration(seconds: 5)}) async {
    final end = DateTime.now().add(timeout);
    while (!await check()) {
      if (DateTime.now().isAfter(end)) fail('nicht rechtzeitig eingetroffen');
      await Future<void>.delayed(const Duration(milliseconds: 25));
    }
  }

  test('Kette A – B – C: eine Änderung von A erreicht C in Sekunden', () async {
    final reach = <String, Set<String>>{
      'laptop': {'handy'},
      'handy': {'laptop', 'tablet'},
      'tablet': {'handy'},
    };
    final names = <String, String>{};
    bool Function(String) filter(String me) =>
        (fp) => reach[me]!.contains(names[fp]);
    Future<Node> node(String name) async {
      final n = await Node.start(name, canReach: filter(name));
      nodes.add(n);
      names[n.fingerprint] = name;
      return n;
    }

    final a = await node('laptop');
    final b = await node('handy');
    final c = await node('tablet');
    Future<void> pair(Node inviter, Node joiner) async {
      final invitation = await inviter.mesh.invite();
      await joiner.mesh
          .pair(PairingTarget.fromUri(Uri.parse(invitation.uri.toString())));
    }

    await pair(a, b);
    await pair(b, c);
    await a.mesh.syncAll();

    final runs = <String, int>{};
    for (final n in [a, b, c]) {
      final s = SyncScheduler(
        replica: n.replica,
        outcomeJobs: [n.mesh.outcomeJob],
        schedule: schedule,
      );
      s.runs.listen((_) => runs[n.name] = (runs[n.name] ?? 0) + 1);
      s.start();
      schedulers.add(s);
    }

    final watch = Stopwatch()..start();
    await a.replica.set('lectures', 'l1', {'name': 'Analysis'});
    await eventually(() async => await c.lecture('l1') != null);
    expect(await c.lecture('l1'), {'name': 'Analysis'});
    expect(watch.elapsed, lessThan(const Duration(seconds: 3)));

    // Und die Gegenrichtung.
    await c.replica.set('lectures', 'l2', {'name': 'Algebra'});
    await eventually(() async => await a.lecture('l2') != null);

    // Danach kehrt Ruhe ein: keine endlose gegenseitige Anstoßerei.
    await Future<void>.delayed(const Duration(milliseconds: 600));
    final settled = Map.of(runs);
    await Future<void>.delayed(const Duration(seconds: 1));
    expect(runs, settled, reason: 'Runden nach dem Abklingen: $runs');
    expect(await a.replica.snapshot(), await c.replica.snapshot());
  });
}
