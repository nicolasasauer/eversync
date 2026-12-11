import 'dart:io';
import 'dart:math';

import 'package:eversync/eversync.dart';
import 'package:eversync_device/eversync_device.dart';

final schema = SyncSchema(app: 'studiplan/bachelor', version: 1, collections: {
  'lectures': Collection(fields: {
    'name': const Field.lww(),
    'ects': const Field.lww(),
  }),
});

/// Identitäten sind teuer (Schlüsselerzeugung); für Tests einmal pro Name.
final Map<String, DeviceIdentity> _identities = {};
DeviceIdentity identityFor(String name) =>
    _identities.putIfAbsent(name, () => DeviceIdentity.generate(name: name));

/// Ein Gerät mit Replica und laufendem Mesh auf Loopback.
final class Node {
  Node._(this.name, this.replica, this.mesh, this.clock);

  static Future<Node> start(
    String name, {
    SyncSchema? withSchema,
    DeviceIdentity? identity,
    List<String> Function(int port)? addresses,
    Duration probeTimeout = const Duration(seconds: 3),
    Duration peerFallbackTtl = const Duration(minutes: 10),
    Duration silentPeerProbe = const Duration(minutes: 30),
    bool Function(String fingerprint)? canReach,
    BlobStore? blobs,
  }) async {
    final clock = TestClock();
    final replica = await Replica.open(
      schema: withSchema ?? schema,
      deviceId: name,
      store: MemoryStore(),
      random: Random(name.hashCode),
    );
    final mesh = await DeviceMesh.start(
      replica: replica,
      identity: identity ?? identityFor(name),
      name: name,
      bindAddress: InternetAddress.loopbackIPv4,
      addresses: (port) async => addresses?.call(port) ?? ['127.0.0.1:$port'],
      clock: clock.call,
      probeTimeout: probeTimeout,
      peerFallbackTtl: peerFallbackTtl,
      silentPeerProbe: silentPeerProbe,
      canReach: canReach,
      blobs: blobs,
    );
    return Node._(name, replica, mesh, clock);
  }

  final String name;
  final Replica replica;
  final DeviceMesh mesh;
  final TestClock clock;

  String get fingerprint => mesh.identity.fingerprint;
  int get port => mesh.server.port;

  Future<Map<String, Object?>?> lecture(String id) async =>
      (await replica.get('lectures', id))?.values;

  Future<Set<String>> peerNames() async =>
      {for (final p in await mesh.peers()) p.name};
}

/// Uhr des Servers (Einladungen, Sitzungen), vorstellbar.
final class TestClock {
  int offset = 0;
  int call() => DateTime.now().millisecondsSinceEpoch + offset;
  void advance(Duration d) => offset += d.inMilliseconds;
}
