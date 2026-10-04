/// Das Relay über echtes TLS (Loopback) mit SQLite-Datei: Kopplung,
/// Geräteliste, Namensräume, Entfernen, Neustart.
@TestOn('vm')
library;

import 'package:eversync/eversync.dart';
import 'package:eversync_device/eversync_device.dart';
import 'package:test/test.dart';

import 'support/harness.dart';

void main() {
  final nodes = <Node>[];
  final relays = <TestRelay>[];

  Future<Node> node(String name, {String app = bachelor}) async {
    final n = await Node.start(name, app: app);
    nodes.add(n);
    return n;
  }

  Future<TestRelay> relay() async {
    final r = await TestRelay.start();
    relays.add(r);
    return r;
  }

  tearDown(() async {
    for (final n in nodes) {
      await n.close();
    }
    for (final r in relays) {
      await r.close();
    }
    nodes.clear();
    relays.clear();
  });

  Future<void> pairWithRelay(Node n, TestRelay r) async {
    final invitation = await r.server.invite();
    await n.mesh.pair(PairingTarget.fromUri(invitation.uri));
  }

  Future<void> pairDevices(Node inviter, Node joiner) async {
    final invitation = await inviter.mesh.invite();
    await joiner.mesh.pair(PairingTarget.fromUri(invitation.uri));
  }

  group('Kopplung', () {
    test('per QR-Code: Relay steht mit Rolle relay in der Liste, Sync läuft',
        () async {
      final r = await relay();
      final laptop = await node('laptop');
      await laptop.replica.set('lectures', 'l1', {'name': 'Analysis'});
      await pairWithRelay(laptop, r);

      final relayEntry = (await laptop.mesh.peers()).single;
      expect(relayEntry.isRelay, isTrue);
      expect(relayEntry.fingerprint, r.fingerprint);
      expect(relayEntry.addresses, ['127.0.0.1:${r.port}']);
      // Die Kopplung hat sofort synchronisiert: alles beim Relay, gestempelt.
      expect(await laptop.replica.pending(), isEmpty);
      final pulled = await r.server.relay.pull(app: bachelor);
      expect([for (final c in pulled.changes) c.entity], contains('l1'));
      expect(r.server.membership.namespaces, [bachelor]);
      expect(
          {for (final d in await r.server.membership.devices(bachelor)) d.name},
          {'laptop', 'Raspberry Pi'});
    });

    test('per Code mit IP und Port (ohne Kamera)', () async {
      final r = await relay();
      final desktop = await node('desktop');
      final invitation = await r.server.invite();
      await desktop.mesh.pair(PairingTarget.fromCode(invitation.code,
          addresses: ['127.0.0.1:${r.port}']));
      expect(await desktop.peerNames(), {'Raspberry Pi'});
      // Auch wer nur eine Adresse eingegeben hat, hat danach alle.
      expect((await desktop.mesh.peers()).single.addresses,
          ['127.0.0.1:${r.port}']);
    });

    test('direkt nach der Kopplung (vor jedem Sync) kennt das Relay beide',
        () async {
      final r = await relay();
      final laptop = await node('laptop');
      final invitation = await r.server.invite();
      final result = await pairWith(
        target: PairingTarget.fromUri(invitation.uri),
        identity: laptop.mesh.identity,
        own: await laptop.mesh.ownRecord(),
        app: bachelor,
      );
      expect(result.inviter.isRelay, isTrue);
      final devices = await r.server.membership.devices(bachelor);
      expect({for (final d in devices) d.fingerprint},
          {laptop.fingerprint, r.fingerprint});
      // Alles schon im Protokoll, also auch nach einem Neustart da.
      await r.restart();
      expect(await r.server.membership.devices(bachelor), hasLength(2));
    });

    test('Einladung gilt nur einmal', () async {
      final r = await relay();
      final a = await node('a');
      final b = await node('b');
      final invitation = await r.server.invite();
      await a.mesh.pair(PairingTarget.fromUri(invitation.uri));
      await expectLater(b.mesh.pair(PairingTarget.fromUri(invitation.uri)),
          throwsA(isA<ProtocolException>()));
      expect(r.server.gate.openInvitations, 0);
    });

    test(
        'auf einem Gerät eingetragen, gilt es für alle: das zweite Gerät '
        'synchronisiert über das Relay, ohne selbst gekoppelt zu sein',
        () async {
      final r = await relay();
      final laptop = await node('laptop');
      final handy = await node('handy');
      await pairDevices(laptop, handy);
      await pairWithRelay(laptop, r);
      // Das Handy erfährt vom Relay über die Geräteliste.
      await handy.mesh.syncAll();
      expect(await handy.peerNames(), {'laptop', 'Raspberry Pi'});

      // Laptop aus. Das Handy schreibt, das Relay vermittelt.
      await handy.replica.set('lectures', 'l9', {'name': 'über den Pi'});
      final reports = await handy.mesh.syncAll();
      expect(reports[r.fingerprint]!.ok, isTrue);
      expect(await handy.replica.pending(), isEmpty);

      final later = await node('tablet');
      await pairDevices(handy, later);
      await later.mesh.syncAll();
      expect(await later.lecture('l9'), {'name': 'über den Pi'});
      expect(await later.peerNames(), {'laptop', 'handy', 'Raspberry Pi'});
    });
  });

  group('Schutz', () {
    test('ungekoppeltes Gerät wird abgewiesen', () async {
      final r = await relay();
      final laptop = await node('laptop');
      await pairWithRelay(laptop, r);
      final (status, token) =
          await login(r.port, identityFor('fremd'), r.fingerprint, bachelor);
      expect(status, 401);
      expect(token, isNull);
      final (direct, _) =
          await raw(r.port, 'GET', '/v1/changes', query: {'app': bachelor});
      expect(direct, 401);
    });

    test('ein Gerät sieht und schreibt nur seinen Namensraum', () async {
      final r = await relay();
      final bachelorDevice = await node('laptop');
      final masterDevice = await node('ipad', app: 'studiplan/master');
      await pairWithRelay(bachelorDevice, r);
      await pairWithRelay(masterDevice, r);
      await bachelorDevice.replica
          .set('lectures', 'b1', {'name': 'nur Bachelor'});
      await bachelorDevice.mesh.syncAll();
      expect(r.server.membership.namespaces,
          ['studiplan/bachelor', 'studiplan/master']);

      // Anmeldung für den fremden Namensraum scheitert.
      final (wrong, _) = await login(
          r.port, masterDevice.mesh.identity, r.fingerprint, bachelor);
      expect(wrong, 401);

      // Mit gültigem Token für master: bachelor weder lesen noch schreiben.
      final (ok, token) = await login(r.port, masterDevice.mesh.identity,
          r.fingerprint, 'studiplan/master');
      expect(ok, 200);
      final (pull, _) = await raw(r.port, 'GET', '/v1/changes',
          token: token, query: {'app': bachelor, 'after': '0'});
      expect(pull, 403);
      final foreign = (await bachelorDevice.replica.changes()).first;
      final (push, _) =
          await raw(r.port, 'POST', '/v1/changes', token: token, body: {
        'changes': [foreign.toJson()]
      });
      expect(push, 403);
      expect(await masterDevice.lecture('b1'), isNull);
    });

    test('vom Gerät entfernt: verliert beim Relay sofort den Zugang', () async {
      final r = await relay();
      final laptop = await node('laptop');
      final handy = await node('handy');
      await pairDevices(laptop, handy);
      await pairWithRelay(laptop, r);
      await handy.mesh.syncAll();
      final (before, _) =
          await login(r.port, handy.mesh.identity, r.fingerprint, bachelor);
      expect(before, 200);

      await laptop.mesh.remove(handy.fingerprint);
      await laptop.mesh.syncAll();
      final (after, _) =
          await login(r.port, handy.mesh.identity, r.fingerprint, bachelor);
      expect(after, 401);
      final report = (await handy.mesh.syncAll())[r.fingerprint]!;
      expect(report.ok, isFalse);
    });

    test('in der Weboberfläche entfernt: wirkt auf allen Geräten', () async {
      final r = await relay();
      final laptop = await node('laptop');
      final handy = await node('handy');
      await pairWithRelay(laptop, r);
      await pairWithRelay(handy, r);
      await laptop.mesh.syncAll();
      expect(await laptop.peerNames(), {'handy', 'Raspberry Pi'});

      expect(await r.server.remove(bachelor, handy.fingerprint), isTrue);
      expect(await r.server.remove(bachelor, handy.fingerprint), isFalse);
      expect(
          () => r.server.remove(bachelor, r.fingerprint), throwsArgumentError);
      await laptop.mesh.syncAll();
      expect(await laptop.peerNames(), {'Raspberry Pi'});
      expect((await handy.mesh.syncAll())[r.fingerprint]!.ok, isFalse);
    });
  });

  test('Neustart: Daten, Server-Kennung und Gerätelisten bleiben', () async {
    final r = await relay();
    final laptop = await node('laptop');
    await pairWithRelay(laptop, r);
    final serverId = (await r.server.relay.hello()).serverId;
    await r.restart();
    expect((await r.server.relay.hello()).serverId, serverId);
    expect(r.server.membership.namespaces, [bachelor]);

    await laptop.replica.set('lectures', 'l2', {'name': 'nach Neustart'});
    final report = (await laptop.mesh.syncAll())[r.fingerprint]!;
    expect(report.ok, isTrue, reason: '${report.error}');
    expect(report.refilled, isFalse);
    expect(await laptop.replica.pending(), isEmpty);
  });
}
