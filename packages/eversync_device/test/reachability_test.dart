/// Erreichbarkeitsprüfung einer Gegenstelle (`DeviceTransport.isReachable`).
@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';

import 'package:eversync_device/eversync_device.dart';
import 'package:test/test.dart';

import 'support/nodes.dart';

void main() {
  final nodes = <Node>[];
  final sockets = <ServerSocket>[];

  tearDown(() async {
    for (final n in nodes) {
      await n.mesh.close();
    }
    nodes.clear();
    for (final s in sockets) {
      await s.close();
    }
    sockets.clear();
  });

  DeviceTransport probe(String fingerprint, List<String> addresses) =>
      DeviceTransport(
        identity: identityFor('prüfer'),
        peerFingerprint: fingerprint,
        app: schema.app,
        addresses: () async => addresses,
      );

  Future<Node> node(String name) async {
    final n = await Node.start(name);
    nodes.add(n);
    return n;
  }

  test('Gerät läuft: erreichbar', () async {
    final a = await node('laptop');
    final t = probe(a.fingerprint, ['127.0.0.1:${a.port}']);
    expect(await t.isReachable(), isTrue);
    t.close();
  });

  test('ein anderes Gerät unter der Adresse (falscher Fingerabdruck): nein',
      () async {
    final a = await node('laptop');
    final other = await node('fremd');
    final t = probe(a.fingerprint, ['127.0.0.1:${other.port}']);
    expect(await t.isReachable(), isFalse);
    t.close();
  });

  test('nichts hört zu oder keine Adresse bekannt: nein, ohne zu werfen',
      () async {
    final a = await node('laptop');
    final dead = probe(a.fingerprint, ['127.0.0.1:1']);
    final none = probe(a.fingerprint, []);
    expect(await dead.isReachable(), isFalse);
    expect(await none.isReachable(), isFalse);
    dead.close();
    none.close();
  });

  test('eine tote und eine lebende Adresse: erreichbar', () async {
    final a = await node('laptop');
    final t = probe(a.fingerprint, ['127.0.0.1:1', '127.0.0.1:${a.port}']);
    expect(await t.isReachable(), isTrue);
    t.close();
  });

  test('Gegenstelle nimmt an, antwortet aber nie: nach der Frist nein',
      () async {
    final a = await node('laptop');
    final hanging = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    sockets.add(hanging);
    final held = <Socket>[];
    hanging.listen(held.add);
    final t = probe(a.fingerprint, ['127.0.0.1:${hanging.port}']);
    final watch = Stopwatch()..start();
    expect(await t.isReachable(timeout: const Duration(milliseconds: 300)),
        isFalse);
    expect(watch.elapsed, lessThan(const Duration(seconds: 2)));
    t.close();
    for (final s in held) {
      s.destroy();
    }
  });
}
