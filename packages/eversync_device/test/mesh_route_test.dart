/// „Relay zuerst, sonst p2p“ (`DeviceMesh.syncRound`).
///
/// Ein Gerät, das in der Geräteliste mit `role: relay` steht, wird hier durch
/// einen gewöhnlichen [Node] gespielt: Die Wahl des Wegs hängt an der Rolle
/// im Eintrag und am Ergebnis der Runde, nicht am Server dahinter. Gegen ein
/// echtes Relay laufen die Tests in `server/test/mesh_route_test.dart`.
@TestOn('vm')
library;

import 'dart:io';

import 'package:eversync/eversync.dart';
import 'package:eversync_device/eversync_device.dart';
import 'package:test/test.dart';

import 'support/nodes.dart';

void main() {
  final nodes = <Node>[];
  final sockets = <ServerSocket>[];

  Future<Node> node(String name,
      {Duration probeTimeout = const Duration(seconds: 3),
      Duration silentPeerProbe = const Duration(minutes: 30),
      bool Function(String fingerprint)? canReach}) async {
    final n = await Node.start(name,
        probeTimeout: probeTimeout,
        silentPeerProbe: silentPeerProbe,
        canReach: canReach);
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

  test('activeRelayOf: dasselbe Relay unabhängig von der Reihenfolge', () {
    DeviceRecord rec(String name, String role) {
      final id = identityFor(name);
      return DeviceRecord(
        fingerprint: id.fingerprint,
        certificatePem: id.certificatePem,
        deviceId: name,
        name: name,
        addresses: const [],
        role: role,
      );
    }

    final records = [
      rec('pi', relayRole),
      rec('laptop', deviceRole),
      rec('nas', relayRole),
    ];
    final expected = records
        .where((r) => r.isRelay)
        .map((r) => r.fingerprint)
        .reduce((a, b) => a.compareTo(b) < 0 ? a : b);
    expect(activeRelayOf(records)!.fingerprint, expected);
    expect(activeRelayOf(records.reversed)!.fingerprint, expected);
    expect(activeRelayOf([records[1]]), isNull);
  });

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

    test('ein Gerät aus, ein anderes erreicht: Runde gilt als erfolgreich',
        () async {
      final a = await node('laptop');
      final b = await node('handy');
      final c = await node('tablet');
      await pair(a, b);
      await pair(a, c);
      await a.mesh.syncAll();
      await c.mesh.close();
      nodes.remove(c);
      await a.replica.set('lectures', 'l1', {'name': 'Analysis'});
      final round = await a.mesh.syncRound();
      expect(round.route, MeshRoute.p2p);
      expect(round.reports[c.fingerprint]!.ok, isFalse);
      expect(round.reports[b.fingerprint]!.ok, isTrue);
      expect(round.ok, isTrue);
      expect(round.complete, isFalse);
      expect(await a.mesh.outcomeJob(), SyncOutcome.partial);
      expect(await b.lecture('l1'), {'name': 'Analysis'});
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
      final a =
          await node('laptop', probeTimeout: const Duration(milliseconds: 300));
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
      expect(round.complete, isTrue);
      expect(round.reports[r.fingerprint]!.ok, isFalse);
      expect(round.reports[b.fingerprint]!.ok, isTrue);
      expect(await b.lecture('l1'), {'name': 'Analysis'});
      for (final s in held) {
        s.destroy();
      }
    });

    test('Relay aus und kein Gerät: Weg none, Auftrag scheitert', () async {
      final a =
          await node('laptop', probeTimeout: const Duration(milliseconds: 300));
      final r = await node('pi');
      await pair(a, r);
      await markRelay(a, r);
      await r.mesh.close();
      nodes.remove(r);
      final round = await a.mesh.syncRound();
      expect(round.route, MeshRoute.none);
      expect(round.ok, isFalse);
      expect(round.complete, isFalse);
      expect(await a.mesh.outcomeJob(), SyncOutcome.failed);
    });

    test('Relay wieder erreichbar: nächste Runde läuft wieder darüber',
        () async {
      final a =
          await node('laptop', probeTimeout: const Duration(milliseconds: 300));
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
      // Die Zeit vergeht für beide; B antwortet auf den Hinweis dann nicht
      // mehr aus seiner alten Runde, sondern prüft das Relay und erreicht es.
      a.clock.advance(const Duration(minutes: 11));
      b.clock.advance(const Duration(minutes: 11));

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

  group('Latenz bei toten Gegenstellen', () {
    test('mehrere hängende Relays und Geräte: Runde dauert etwa eine Frist',
        () async {
      final a =
          await node('laptop', probeTimeout: const Duration(milliseconds: 500));
      final live = await node('handy');
      await pair(a, live);
      final hanging = <ServerSocket>[];
      final held = <Socket>[];
      Future<DeviceRecord> fake(String name, String role) async {
        final socket = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
        sockets.add(socket);
        hanging.add(socket);
        socket.listen(held.add);
        final identity = identityFor('fake-$name');
        return DeviceRecord(
          fingerprint: identity.fingerprint,
          certificatePem: identity.certificatePem,
          deviceId: 'fake-$name',
          name: name,
          addresses: ['127.0.0.1:${socket.port}'],
          role: role,
        );
      }

      for (final (name, role) in [
        ('relay1', relayRole),
        ('relay2', relayRole),
        ('relay3', relayRole),
        ('tot1', deviceRole),
        ('tot2', deviceRole),
      ]) {
        await writeDeviceIfChanged(a.replica, await fake(name, role));
      }

      await a.replica.set('lectures', 'l1', {'name': 'Analysis'});
      final watch = Stopwatch()..start();
      final round = await a.mesh.syncRound();
      // Ohne gleichzeitige Prüfung wären es 3 × 0,5 s = 1,5 s allein für die
      // Prüfungen.
      expect(watch.elapsed, lessThan(const Duration(milliseconds: 1300)));
      expect(round.route, MeshRoute.p2p);
      expect(round.ok, isTrue);
      // Nur das maßgebliche der drei Relays wird versucht (vorerst eines).
      expect(round.reports.length, 4);
      expect(round.ignoredRelays, hasLength(2));
      expect(await live.lecture('l1'), {'name': 'Analysis'});
      for (final s in held) {
        s.destroy();
      }
    });
  });

  group('Kette ohne direkte Verbindung', () {
    test(
        'A – B – C, nur C erreicht das Relay: Änderungen laufen in beide Richtungen',
        () async {
      // Wer wen erreicht: A nur B, B nur A und C, C nur B und das Relay.
      final reach = <String, Set<String>>{}; // Name → erreichbare Namen
      final names = <String, String>{}; // Fingerabdruck → Name
      bool Function(String) filter(String me) =>
          (fp) => reach[me]!.contains(names[fp]);

      final a = await node('laptop', canReach: filter('laptop'));
      final b = await node('handy', canReach: filter('handy'));
      final c = await node('tablet', canReach: filter('tablet'));
      final r = await node('pi');
      for (final n in [a, b, c, r]) {
        names[n.fingerprint] = n.name;
      }
      reach['laptop'] = {'handy'};
      reach['handy'] = {'laptop', 'tablet'};
      reach['tablet'] = {'handy', 'pi'};
      await pair(a, b);
      await pair(b, c);
      await pair(c, r);
      await markRelay(c, r);
      // Die Geräteliste (mit dem Relay-Eintrag) erreicht A über B.
      await c.mesh.syncAll();
      await b.mesh.syncAll();
      await a.mesh.syncAll();
      expect((await readDevice(a.replica, r.fingerprint))!.isRelay, isTrue);

      await a.replica.set('lectures', 'a1', {'name': 'von A'});
      await b.replica.set('lectures', 'b1', {'name': 'von B'});
      await c.replica.set('lectures', 'c1', {'name': 'von C'});
      await r.replica.set('lectures', 'r1', {'name': 'über das Relay'});

      final routes = <String, MeshRoute>{};
      for (var pass = 0; pass < 3; pass++) {
        for (final n in [a, b, c]) {
          routes[n.name] = (await n.mesh.syncRound()).route;
        }
      }
      expect(routes, {
        'laptop': MeshRoute.p2p,
        'handy': MeshRoute.p2p,
        'tablet': MeshRoute.relay
      });
      final reference = await r.replica.snapshot();
      for (final n in [a, b, c]) {
        expect(await n.replica.snapshot(), reference, reason: n.name);
      }
      expect(await a.lecture('r1'), {'name': 'über das Relay'});
      expect(await r.lecture('a1'), {'name': 'von A'});
      // A erreicht C nie, aber B: Der Auftrag gilt trotzdem als erfolgreich.
      expect(await a.mesh.job(), isTrue);
    });
  });

  group('Stern ohne Verbindung zwischen B und C', () {
    // A erreicht B und C, B und C erreichen nur A.
    late Map<String, Set<String>> reach;
    late Map<String, String> names;
    bool Function(String) filter(String me) =>
        (fp) => reach[me]!.contains(names[fp]);

    Future<(Node, Node, Node)> star() async {
      reach = {
        'laptop': {'handy', 'tablet'},
        'handy': {'laptop'},
        'tablet': {'laptop'},
      };
      names = {};
      final a = await node('laptop', canReach: filter('laptop'));
      final b = await node('handy', canReach: filter('handy'));
      final c = await node('tablet', canReach: filter('tablet'));
      for (final n in [a, b, c]) {
        names[n.fingerprint] = n.name;
      }
      await pair(a, b);
      await pair(a, c);
      await b.mesh.syncAll(); // B und C kennen einander jetzt aus der Liste
      return (a, b, c);
    }

    test('jede Änderung erreicht beide, über A als Brücke', () async {
      final (a, b, c) = await star();
      await a.replica.set('lectures', 'a1', {'name': 'von A'});
      await b.replica.set('lectures', 'b1', {'name': 'von B'});
      await c.replica.set('lectures', 'c1', {'name': 'von C'});

      for (final n in [b, c, a, b, c]) {
        await n.mesh.syncRound();
      }
      final reference = await a.replica.snapshot();
      expect(await b.replica.snapshot(), reference);
      expect(await c.replica.snapshot(), reference);
      expect(await b.lecture('c1'), {'name': 'von C'});
      expect(await c.lecture('b1'), {'name': 'von B'});
    });

    test('ein erreichtes Gerät hält die Runde nicht von den anderen ab',
        () async {
      final (a, b, c) = await star();
      // C ist gerade nicht erreichbar (z. B. ausgeschaltet).
      reach['laptop']!.remove('tablet');
      await a.replica.set('lectures', 'l1', {'name': 'Analysis'});
      final first = await a.mesh.syncRound();
      expect(first.ok, isTrue, reason: 'B wurde erreicht');
      expect(first.reports[b.fingerprint]!.ok, isTrue);
      expect(first.reports[c.fingerprint]!.ok, isFalse);
      expect(await b.lecture('l1'), {'name': 'Analysis'});
      expect(await c.lecture('l1'), isNull);

      // C ist wieder da: Die nächste Runde versucht es erneut und holt nach,
      // obwohl die vorige Runde als erfolgreich galt.
      reach['laptop']!.add('tablet');
      final second = await a.mesh.syncRound();
      expect(second.reports[c.fingerprint]!.ok, isTrue);
      expect(await c.lecture('l1'), {'name': 'Analysis'});
    });
  });

  group('Hinweis „es gibt Neues“', () {
    late Map<String, Set<String>> reach;
    late Map<String, String> names;
    bool Function(String) filter(String me) =>
        (fp) => reach[me]!.contains(names[fp]);

    /// A (laptop) erreicht das Relay (pi) und B (handy); B hat das Relay in
    /// seiner Liste. Danach gilt [reach].
    Future<(Node, Node, Node)> setup(
        Map<String, Set<String>> restricted) async {
      reach = {
        'laptop': {'handy', 'pi'},
        'handy': {'laptop', 'pi'},
        'pi': {'laptop', 'handy'},
      };
      names = {};
      final a = await node('laptop', canReach: filter('laptop'));
      final b = await node('handy', canReach: filter('handy'));
      final r = await node('pi', canReach: filter('pi'));
      for (final n in [a, b, r]) {
        names[n.fingerprint] = n.name;
      }
      await pair(a, b);
      await pair(a, r);
      await markRelay(a, r);
      await b.mesh.syncAll(); // B kennt das Relay jetzt
      reach = restricted;
      await a.mesh.syncRound(); // einmalige Probe von B ist damit durch
      return (a, b, r);
    }

    test('B erreicht das Relay nicht (und nicht A): A versorgt B sofort direkt',
        () async {
      final (a, b, _) = await setup({
        'laptop': {'handy', 'pi'},
        'handy': <String>{},
        'pi': {'laptop'},
      });
      await a.replica.set('lectures', 'l9', {'name': 'Neues'});
      final round = await a.mesh.syncRound();
      expect(round.route, MeshRoute.relay);
      // B hat „kein Relay“ geantwortet und wurde direkt versorgt.
      expect(round.reports[b.fingerprint]!.ok, isTrue);
      expect(await b.lecture('l9'), {'name': 'Neues'});
    });

    test('B erreicht das Relay: es bekommt nur den Hinweis und holt dort',
        () async {
      final (a, b, r) = await setup({
        'laptop': {'handy', 'pi'},
        'handy': {'pi'}, // B erreicht A nicht, aber das Relay
        'pi': {'laptop', 'handy'},
      });
      final pokes = <String>[];
      b.mesh.pokes.listen(pokes.add);
      final scheduler = SyncScheduler(
        replica: b.replica,
        outcomeJobs: [b.mesh.outcomeJob],
        triggers: [b.mesh.pokes],
        schedule: const SyncSchedule(
          onStart: false,
          afterLocalChange: null,
          afterArrival: null,
          afterPoke: Duration(milliseconds: 50),
          foregroundInterval: null,
        ),
      );
      scheduler.start();
      addTearDown(scheduler.close);

      await a.replica.set('lectures', 'l9', {'name': 'Neues'});
      final round = await a.mesh.syncRound();
      expect(round.route, MeshRoute.relay);
      expect(round.reports.keys, isNot(contains(b.fingerprint)),
          reason: 'B wird nicht direkt versorgt');
      expect(pokes, [a.fingerprint]);

      // B holt das Neue von selbst vom Relay.
      final end = DateTime.now().add(const Duration(seconds: 5));
      while (await b.lecture('l9') == null) {
        if (DateTime.now().isAfter(end)) fail('B hat nichts geholt');
        await Future<void>.delayed(const Duration(milliseconds: 25));
      }
      expect(await r.lecture('l9'), {'name': 'Neues'});
      expect(scheduler.lastRun!.reason, SyncReason.poke);
    });

    test('ohne Neues kein Hinweis', () async {
      final (a, b, _) = await setup({
        'laptop': {'handy', 'pi'},
        'handy': {'pi'},
        'pi': {'laptop', 'handy'},
      });
      final pokes = <String>[];
      b.mesh.pokes.listen(pokes.add);
      await a.replica.set('lectures', 'l1', {'name': 'x'});
      await a.mesh.syncRound();
      expect(pokes, hasLength(1));
      await a.mesh.syncRound(); // nichts Neues
      await a.mesh.syncRound();
      expect(pokes, hasLength(1));
    });

    /// A, B und Relay mit kurzer Frist; auf B zeigt der Relay-Eintrag auf
    /// eine Gegenstelle, die annimmt, aber nie antwortet (Pakete werden
    /// verschluckt). A erreicht das Relay normal.
    Future<(Node, Node, Node, List<Socket>)> swallowed() async {
      const t = Duration(milliseconds: 600);
      final a = await node('laptop', probeTimeout: t);
      final b = await node('handy', probeTimeout: t);
      final r = await node('pi', probeTimeout: t);
      await pair(a, b);
      await pair(a, r);
      await markRelay(a, r);
      await b.mesh.syncAll(); // B kennt das Relay jetzt
      final hanging = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      sockets.add(hanging);
      final held = <Socket>[];
      hanging.listen(held.add);
      await markRelay(b, r, address: '127.0.0.1:${hanging.port}');
      await a.mesh.syncRound(); // einmalige Probe von B ist damit durch
      return (a, b, r, held);
    }

    test(
        'B ohne frische Runde, Relay verschluckt Pakete: Antwort rechtzeitig, '
        'A versorgt B direkt', () async {
      final (a, b, _, held) = await swallowed();
      await a.replica.set('lectures', 'l9', {'name': 'Neues'});
      final round = await a.mesh.syncRound();
      expect(round.route, MeshRoute.relay);
      expect(round.reports[b.fingerprint]?.ok, isTrue);
      expect(await b.lecture('l9'), {'name': 'Neues'});
      for (final s in held) {
        s.destroy();
      }
    });

    test('B zuletzt ohne Relay: Antwort sofort aus der letzten Runde',
        () async {
      final (a, b, _, held) = await swallowed();
      expect((await b.mesh.syncRound()).route, MeshRoute.p2p);
      await a.replica.set('lectures', 'l10', {'name': 'Neues'});
      final watch = Stopwatch()..start();
      final round = await a.mesh.syncRound();
      expect(round.reports[b.fingerprint]?.ok, isTrue);
      expect(await b.lecture('l10'), {'name': 'Neues'});
      // Keine Prüfung bei B: deutlich unter der Frist von A plus Runde.
      expect(watch.elapsed, lessThan(const Duration(milliseconds: 1500)));
      for (final s in held) {
        s.destroy();
      }
    });

    test(
        'B mit veraltetem Stand „Relay“: holt selbst, fällt zurück, '
        'nichts geht verloren', () async {
      var bReachesRelay = true;
      final relayFp = identityFor('pi').fingerprint;
      final a = await node('laptop');
      final b =
          await node('handy', canReach: (fp) => fp != relayFp || bReachesRelay);
      final r = await node('pi');
      await pair(a, b);
      await pair(a, r);
      await markRelay(a, r);
      await b.mesh.syncAll();
      expect((await b.mesh.syncRound()).route, MeshRoute.relay);
      await a.mesh.syncRound();
      // Jetzt erreicht B das Relay nicht mehr, weiß es aber noch nicht.
      bReachesRelay = false;
      final pokes = <String>[];
      b.mesh.pokes.listen(pokes.add);
      await a.replica.set('lectures', 'l11', {'name': 'Neues'});
      await a.mesh.syncRound();
      expect(pokes, [a.fingerprint]);
      // Die ausgelöste Runde von B fällt auf p2p zurück und holt es bei A.
      final own = await b.mesh.syncRound();
      expect(own.route, MeshRoute.p2p);
      expect(await b.lecture('l11'), {'name': 'Neues'});
    });
  });
}
