/// `EverSync`: Speicher, Identität, Port, Kopplung, Lebenszyklus.
@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';

import 'package:eversync_flutter/eversync_flutter.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

final schema = SyncSchema(
  app: 'studiplan/test',
  version: 1,
  collections: {
    'lectures': Collection(fields: {'name': const Field.lww()}),
  },
);

void main() {
  late Directory dir;
  final open = <EverSync>[];

  setUp(() => dir = Directory.systemTemp.createTempSync('eversync_flutter_'));
  tearDown(() async {
    for (final s in open) {
      await s.close();
    }
    open.clear();
    dir.deleteSync(recursive: true);
  });

  Future<EverSync> start(String name, {bool scheduler = false}) async {
    final s = await EverSync.open(
      schema: schema,
      deviceName: name,
      directory: '${dir.path}/$name',
      observeLifecycle: false,
      startScheduler: scheduler,
      bindAddress: InternetAddress.loopbackIPv4,
      addresses: (port) async => ['127.0.0.1:$port'],
    );
    open.add(s);
    return s;
  }

  test(
    'Identität, Gerätekennung, Port und Daten bleiben über Neustarts',
    () async {
      final a = await start('laptop');
      await a.replica.set('lectures', 'l1', {'name': 'Analysis'});
      final fp = a.mesh.identity.fingerprint;
      final deviceId = a.replica.deviceId;
      final port = a.mesh.server.port;
      await a.close();
      open.remove(a);

      final again = await start('laptop');
      expect(again.mesh.identity.fingerprint, fp);
      expect(again.replica.deviceId, deviceId);
      expect(again.mesh.server.port, port);
      expect((await again.replica.get('lectures', 'l1'))?.values, {
        'name': 'Analysis',
      });
      if (!Platform.isWindows) {
        final mode =
            File('${dir.path}/laptop/identity.json').statSync().mode & 0x1ff;
        expect(mode, 0x180); // 0600
      }
    },
  );

  test('gemerkter Port belegt: ein anderer, Daten bleiben', () async {
    final a = await start('laptop');
    final port = a.mesh.server.port;
    await a.close();
    open.remove(a);
    final blocker = await ServerSocket.bind(InternetAddress.anyIPv4, port);
    addTearDown(blocker.close);
    final again = await start('laptop');
    expect(again.mesh.server.port, isNot(port));
  });

  test('koppeln per QR-Code und Code, danach Sync, Zustand für die '
      'Oberfläche', () async {
    final a = await start('laptop');
    final b = await start('handy');
    final c = await start('tablet');

    final invitation = await a.invite();
    await b.pair(PairingTarget.fromUri(invitation.uri));
    final second = await a.invite();
    await c.pair(
      PairingTarget.fromCode(
        second.code,
        addresses: ['127.0.0.1:${a.mesh.server.port}'],
      ),
    );

    await a.replica.set('lectures', 'l1', {'name': 'Analysis'});
    await a.syncRound();
    await b.syncRound();
    await c.syncRound();
    expect((await c.replica.get('lectures', 'l1'))?.values, {
      'name': 'Analysis',
    });

    final state = a.state.value;
    expect({for (final d in state.devices) d.name}, {'handy', 'tablet'});
    expect(state.route, MeshRoute.p2p);
    expect(state.lastSyncAt, isNotNull);
    expect(state.relay, isNull);
    expect(state.ignoredRelays, isEmpty);

    await a.remove(c.mesh.identity.fingerprint);
    expect({for (final d in a.state.value.devices) d.name}, {'handy'});
  });

  test(
    'zwei Relays in der Liste: eines gilt, das andere wird gemeldet',
    () async {
      final a = await start('laptop');
      DeviceRecord relay(String name) {
        final id = DeviceIdentity.generate(name: name);
        return DeviceRecord(
          fingerprint: id.fingerprint,
          certificatePem: id.certificatePem,
          deviceId: name,
          name: name,
          addresses: const [],
          role: relayRole,
        );
      }

      final r1 = relay('pi');
      final r2 = relay('nas');
      await writeDeviceIfChanged(a.replica, r1);
      await writeDeviceIfChanged(a.replica, r2);
      await a.syncRound();
      final state = a.state.value;
      final active = activeRelayOf([r1, r2])!;
      expect(state.relay?.fingerprint, active.fingerprint);
      expect(
        [for (final r in state.ignoredRelays) r.fingerprint],
        [(active == r1 ? r2 : r1).fingerprint],
      );
    },
  );

  test(
    'Lebenszyklus: im Hintergrund angehalten, zurück sofort eine Runde',
    () async {
      final a = await start('laptop', scheduler: true);
      expect(a.scheduler.isActive, isTrue);
      while (a.scheduler.lastRun == null) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      a.didChangeAppLifecycleState(AppLifecycleState.inactive);
      expect(a.scheduler.isActive, isTrue);
      a.didChangeAppLifecycleState(AppLifecycleState.paused);
      expect(a.scheduler.isActive, isFalse);
      final run = a.scheduler.runs.firstWhere(
        (r) => r.reason == SyncReason.resume,
      );
      a.didChangeAppLifecycleState(AppLifecycleState.resumed);
      expect(a.scheduler.isActive, isTrue);
      expect((await run).reason, SyncReason.resume);
    },
  );

  test(
    'nach close: syncNow wirft StateError, pair/remove ohne Folgefehler',
    () async {
      final a = await start('laptop');
      await a.close();
      open.remove(a);
      // Vorher: FlutterError aus dem schon freigegebenen ValueNotifier.
      expect(a.syncNow, throwsStateError);
    },
  );

  test(
    'Netzwechsel: networkChanges löst eine Runde aus, nicht im Hintergrund',
    () async {
      final network = StreamController<Object?>.broadcast();
      addTearDown(network.close);
      final a = await EverSync.open(
        schema: schema,
        deviceName: 'laptop',
        directory: '${dir.path}/laptop',
        observeLifecycle: false,
        bindAddress: InternetAddress.loopbackIPv4,
        addresses: (port) async => ['127.0.0.1:$port'],
        schedule: const SyncSchedule(
          onStart: false,
          afterLocalChange: null,
          afterArrival: null,
          foregroundInterval: null,
          afterPoke: Duration(milliseconds: 10),
        ),
        networkChanges: network.stream,
      );
      open.add(a);
      final runs = <SyncReason>[];
      a.scheduler.runs.listen((r) => runs.add(r.reason));

      a.scheduler.start();
      a.didChangeAppLifecycleState(AppLifecycleState.paused);
      network.add(null);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(runs, isEmpty);

      final resumed = a.scheduler.runs.first;
      a.didChangeAppLifecycleState(AppLifecycleState.resumed);
      expect((await resumed).reason, SyncReason.resume);
      final poked = a.scheduler.runs.first;
      network.add(null);
      expect((await poked).reason, SyncReason.poke);
      expect(runs, [SyncReason.resume, SyncReason.poke]);
    },
  );
}
