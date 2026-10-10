/// „Relay zuerst, sonst p2p“ (`DeviceMesh.syncRound`).
///
/// Ein Gerät, das in der Geräteliste mit `role: relay` steht, wird hier durch
/// einen gewöhnlichen [Node] gespielt: Die Wahl des Wegs hängt an der Rolle
/// im Eintrag und am Ergebnis der Runde, nicht am Server dahinter. Gegen ein
/// echtes Relay laufen die Tests in `server/test/mesh_route_test.dart`.
@TestOn('vm')
library;

import 'dart:io';

import 'package:eversync_device/eversync_device.dart';
import 'package:test/test.dart';

import 'support/nodes.dart';

void main() {
  final nodes = <Node>[];
  final sockets = <ServerSocket>[];

  Future<Node> node(String name,
      {Duration relayProbeTimeout = const Duration(seconds: 3),
      Duration silentPeerProbe = const Duration(minutes: 30)}) async {
    final n = await Node.start(name,
        relayProbeTimeout: relayProbeTimeout, silentPeerProbe: silentPeerProbe);
    nodes.add(n);
    return n;
  }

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

  Future<void> pair(Node inviter, Node joiner) async {
    final invitation = await inviter.mesh.invite();
    await joiner.mesh
        .pair(PairingTarget.fromUri(Uri.parse(invitation.uri.toString())));
  }

  /// Trägt [relay] in der Geräteliste von [on] mit der Rolle `relay` ein.
  Future<void> markRelay(Node on, Node relay, {String? address}) async {
    final record = (await readDevice(on.replica, relay.fingerprint))!;
    await writeDeviceIfChanged(
        on.replica,
        DeviceRecord.fromJson({
          ...record.toJson(),
          'role': relayRole,
          if (address != null) 'addresses': [address],
        }));
  }

  group('ohne Relay', () {
    test('allein: Weg none, Auftrag erfolgreich', () async {
      final a = await node('laptop');
      final round = await a.mesh.syncRound();
      expect(round.route, MeshRoute.none);
      expect(round.ok, isTrue);
      expect(a.mesh.lastRoute, MeshRoute.none);
    });

    test('nur Geräte: Weg p2p, Stand wie bei syncAll', () async {
      final a = await node('laptop');
      final b = await node('handy');
      await pair(a, b);
      await a.replica.set('lectures', 'l1', {'name': 'Analysis'});
      await b.replica.set('lectures', 'l2', {'name': 'Algebra'});

      final routes = <MeshRoute>[];
      a.mesh.routes.listen(routes.add);
      final round = await a.mesh.syncRound();
      expect(round.route, MeshRoute.p2p);
      expect(round.ok, isTrue);
      expect(round.reports.keys, {b.fingerprint});
      await b.mesh.syncRound();
      expect(await a.replica.snapshot(), await b.replica.snapshot());
      await Future<void>.delayed(Duration.zero);
      expect(routes, [MeshRoute.p2p]);
    });

    test('Gerät aus: Weg p2p, Auftrag meldet den Fehler', () async {
      final a = await node('laptop');
      final b = await node('handy');
      await pair(a, b);
      await b.mesh.close();
      nodes.remove(b);
      final round = await a.mesh.syncRound();
      expect(round.route, MeshRoute.p2p);
      expect(round.ok, isFalse);
      expect(await a.mesh.job(), isFalse);
    });
  });

  group('Relay zuerst', () {
    test('Relay erreichbar: Weg relay, Geräte laufen nur einmal mit', () async {
      final a = await node('laptop');
      final b = await node('handy');
      final r = await node('pi');
      await pair(a, b);
      await pair(a, r);
      await markRelay(a, r);

      // Erste Runde nach dem Start: das Gerät ohne Lebenszeichen wird
      // einmal direkt versucht.
      final first = await a.mesh.syncRound();
      expect(first.route, MeshRoute.relay);
      expect(first.reports.keys, {r.fingerprint, b.fingerprint});

      // Danach ausschließlich das Relay.
      await a.replica.set('lectures', 'l1', {'name': 'Analysis'});
      final second = await a.mesh.syncRound();
      expect(second.route, MeshRoute.relay);
      expect(second.ok, isTrue);
      expect(second.reports.keys, {r.fingerprint});
      expect(await b.lecture('l1'), isNull);
      expect(await r.lecture('l1'), {'name': 'Analysis'});
    });

    test('Relay antwortet nicht (hängt): nach der Frist Rückfall auf p2p',
        () async {
      final a = await node('laptop',
          relayProbeTimeout: const Duration(milliseconds: 300));
      final b = await node('handy');
      final r = await node('pi');
      await pair(a, b);
      await pair(a, r);
      final hanging = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      sockets.add(hanging);
      final held = <Socket>[];
      hanging.listen(held.add);
      await markRelay(a, r, address: '127.0.0.1:${hanging.port}');

      await a.replica.set('lectures', 'l1', {'name': 'Analysis'});
      final watch = Stopwatch()..start();
      final round = await a.mesh.syncRound();
      expect(watch.elapsed, lessThan(const Duration(seconds: 5)));
      expect(round.route, MeshRoute.p2p);
      expect(round.ok, isTrue, reason: 'Relay-Ausfall bei laufendem p2p');
      expect(round.reports[r.fingerprint]!.ok, isFalse);
      expect(round.reports[b.fingerprint]!.ok, isTrue);
      expect(await b.lecture('l1'), {'name': 'Analysis'});
      for (final s in held) {
        s.destroy();
      }
    });

    test('Relay aus und kein Gerät: Weg none, Auftrag scheitert', () async {
      final a = await node('laptop',
          relayProbeTimeout: const Duration(milliseconds: 300));
      final r = await node('pi');
      await pair(a, r);
      await markRelay(a, r);
      await r.mesh.close();
      nodes.remove(r);
      final round = await a.mesh.syncRound();
      expect(round.route, MeshRoute.none);
      expect(round.ok, isFalse);
    });

    test('Relay wieder erreichbar: nächste Runde läuft wieder darüber',
        () async {
      final a = await node('laptop',
          relayProbeTimeout: const Duration(milliseconds: 300));
      final b = await node('handy');
      final r = await node('pi');
      await pair(a, b);
      await pair(a, r);
      final real = '127.0.0.1:${r.port}';
      await markRelay(a, r, address: '127.0.0.1:1');
      expect((await a.mesh.syncRound()).route, MeshRoute.p2p);
      await markRelay(a, r, address: real);
      expect((await a.mesh.syncRound()).route, MeshRoute.relay);
    });
  });

  group('gemischte Lage', () {
    /// A erreicht das Relay (R), B kennt es noch nicht und synchronisiert
    /// deshalb direkt.
    Future<(Node, Node, Node)> mixed({Duration? silent}) async {
      final a = await node('laptop',
          silentPeerProbe: silent ?? const Duration(days: 1));
      final b = await node('handy');
      final r = await node('pi');
      await pair(a, b);
      await pair(a, r);
      await markRelay(a, r);
      return (a, b, r);
    }

    test('Gerät ohne Relay meldet sich: A nimmt es in seine Runden auf',
        () async {
      final (a, b, r) = await mixed();
      // B kennt das Relay nicht: Weg p2p, mit dem Hinweis „ohne Relay“.
      expect((await b.mesh.syncRound()).route, MeshRoute.p2p);
      await a.mesh.syncRound(); // einmalige Probe von B ist hier schon durch

      await a.replica.set('lectures', 'l5', {'name': 'Numerik'});
      final round = await a.mesh.syncRound();
      expect(round.route, MeshRoute.relay);
      expect(round.reports.keys, {r.fingerprint, b.fingerprint});
      // B hat die Änderung, ohne selbst synchronisiert zu haben.
      expect(await b.lecture('l5'), {'name': 'Numerik'});
      expect(await r.lecture('l5'), {'name': 'Numerik'});
    });

    test('nach Ablauf der Frist bleibt B draußen', () async {
      final (a, b, _) = await mixed();
      await b.mesh.syncRound();
      await a.mesh.syncRound();
      a.clock.advance(const Duration(minutes: 11));

      await a.replica.set('lectures', 'l6', {'name': 'Statistik'});
      final round = await a.mesh.syncRound();
      expect(round.reports.keys, isNot(contains(b.fingerprint)));
      expect(await b.lecture('l6'), isNull);
    });

    test('zwei Geräte mit Relay stoßen sich nicht gegenseitig an', () async {
      final a = await node('laptop', silentPeerProbe: const Duration(days: 1));
      final b = await node('handy', silentPeerProbe: const Duration(days: 1));
      final r = await node('pi');
      await pair(a, b);
      await pair(a, r);
      await markRelay(a, r);
      await b.mesh.syncAll(); // B lernt das Relay über A kennen
      expect((await b.mesh.syncRound()).route, MeshRoute.relay);
      expect((await a.mesh.syncRound()).route, MeshRoute.relay);

      // Beide haben einander einmal probiert. Weitere Änderungen laufen nur
      // über das Relay, nicht im Kreis zwischen A und B.
      for (var i = 0; i < 3; i++) {
        await a.replica.set('lectures', 'a$i', {'name': 'x'});
        final ra = await a.mesh.syncRound();
        expect(ra.reports.keys, {r.fingerprint});
        await b.replica.set('lectures', 'b$i', {'name': 'y'});
        final rb = await b.mesh.syncRound();
        expect(rb.reports.keys, {r.fingerprint});
      }
    });

    test('stilles Gerät wird nach silentPeerProbe einmal direkt versucht',
        () async {
      final (a, b, _) = await mixed(silent: const Duration(minutes: 30));
      await a.mesh.syncRound(); // Probe nach dem Start
      await a.replica.set('lectures', 'l7', {'name': 'x'});
      expect((await a.mesh.syncRound()).reports.keys,
          isNot(contains(b.fingerprint)));
      a.clock.advance(const Duration(minutes: 31));
      final round = await a.mesh.syncRound();
      expect(round.reports.keys, contains(b.fingerprint));
      expect(await b.lecture('l7'), {'name': 'x'});
    });
  });
}
