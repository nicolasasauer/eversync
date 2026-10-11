/// „Relay zuerst, sonst p2p“ gegen ein echtes Relay (TLS, SQLite): Ausfall
/// und Rückkehr, ein Relay, das erst nach langer p2p-Zeit dazukommt, Geräte,
/// die sich nie direkt erreichen, und ein Zufallslauf.
@TestOn('vm')
library;

import 'dart:math';

import 'package:eversync_device/eversync_device.dart';
import 'package:test/test.dart';

import 'support/harness.dart';

void main() {
  final nodes = <Node>[];
  final relays = <TestRelay>[];

  Future<Node> node(String name) async {
    final n = await Node.start(name);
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

  Future<Set<String>> relayEntities(TestRelay r) async {
    final out = <String>{};
    var after = 0;
    while (true) {
      final page = await r.server.relay.pull(app: bachelor, after: after);
      out.addAll([for (final c in page.changes) c.id]);
      after = page.lastSeq;
      if (!page.more) return out;
    }
  }

  Future<Set<String>> ids(Node n) async =>
      {for (final c in await n.replica.changes()) c.id};

  test('Relay erreichbar: Weg relay, Änderungen laufen über das Relay',
      () async {
    final r = await relay();
    final laptop = await node('laptop');
    final handy = await node('handy');
    await pairWithRelay(laptop, r);
    await pairDevices(laptop, handy);
    await pairWithRelay(handy, r);
    await laptop.mesh.syncRound(); // einmalige Probe von handy
    await handy.mesh.syncRound();

    await laptop.replica.set('lectures', 'l1', {'name': 'Analysis'});
    final round = await laptop.mesh.syncRound();
    expect(round.route, MeshRoute.relay);
    expect(round.reports.keys, {r.fingerprint});
    expect(await handy.lecture('l1'), isNull);
    final other = await handy.mesh.syncRound();
    expect(other.route, MeshRoute.relay);
    expect(await handy.lecture('l1'), {'name': 'Analysis'});
    expect(await laptop.replica.pending(), isEmpty);
  });

  test('Relay fällt aus und kommt zurück: nichts geht verloren', () async {
    final r = await relay();
    final laptop = await node('laptop');
    final handy = await node('handy');
    await pairWithRelay(laptop, r);
    await pairDevices(laptop, handy);
    await pairWithRelay(handy, r);
    await laptop.mesh.syncRound();
    await handy.mesh.syncRound();

    await r.stop();
    await laptop.replica.set('lectures', 'l1', {'name': 'ohne Relay'});
    await handy.replica.set('lectures', 'l2', {'name': 'auch ohne Relay'});
    final watch = Stopwatch()..start();
    final a = await laptop.mesh.syncRound();
    expect(watch.elapsed, lessThan(const Duration(seconds: 5)));
    expect(a.route, MeshRoute.p2p);
    expect(a.ok, isTrue);
    expect((await handy.mesh.syncRound()).route, MeshRoute.p2p);
    await laptop.mesh.syncRound();
    expect(await laptop.replica.snapshot(), await handy.replica.snapshot());
    // Nichts ist gestempelt: alles wartet in der Outbox.
    expect(await laptop.replica.pending(), isNotEmpty);

    await r.restart();
    expect((await laptop.mesh.syncRound()).route, MeshRoute.relay);
    expect((await handy.mesh.syncRound()).route, MeshRoute.relay);
    expect(await laptop.replica.pending(), isEmpty);
    expect(await handy.replica.pending(), isEmpty);
    final onRelay = await relayEntities(r);
    expect(onRelay, containsAll(await ids(laptop)));
    expect(onRelay, containsAll(await ids(handy)));
  });

  test(
      'Relay kommt erst nach langer p2p-Zeit dazu: das ganze Protokoll geht hoch',
      () async {
    final laptop = await node('laptop');
    final handy = await node('handy');
    final tablet = await node('tablet');
    await pairDevices(laptop, handy);
    await pairDevices(laptop, tablet);
    for (var i = 0; i < 20; i++) {
      await laptop.replica.set('lectures', 'a$i', {'name': 'a$i'});
      await handy.replica.set('lectures', 'b$i', {'name': 'b$i'});
      await tablet.replica.set('lectures', 'c$i', {'name': 'c$i'});
      await laptop.mesh.syncRound();
      await handy.mesh.syncRound();
      await tablet.mesh.syncRound();
    }
    expect((await laptop.mesh.syncRound()).route, MeshRoute.p2p);

    // Das Relay wird nur am Laptop eingetragen und ist leer.
    final r = await relay();
    await pairWithRelay(laptop, r);
    final first = await laptop.mesh.syncRound();
    expect(first.route, MeshRoute.relay);
    // Auch die Änderungen von handy und tablet, die laptop nur direkt
    // bekommen hat, sind jetzt beim Relay.
    final onRelay = await relayEntities(r);
    expect(onRelay, containsAll(await ids(laptop)));
    expect(onRelay.length, greaterThanOrEqualTo(60));

    // handy lernt das Relay über laptop kennen und läuft dann darüber.
    await handy.mesh.syncRound();
    expect((await handy.mesh.syncRound()).route, MeshRoute.relay);
    expect(await handy.replica.pending(), isEmpty);
    expect(await relayEntities(r), containsAll(await ids(handy)));
  });

  test('zwei Geräte, die sich nie direkt erreichen, treffen sich am Relay',
      () async {
    final r = await relay();
    final laptop = await node('laptop');
    final handy = await node('handy');
    await laptop.replica.set('lectures', 'l1', {'name': 'Analysis', 'ects': 5});
    await handy.replica.set('lectures', 'l1', {'name': 'Algebra'});
    await handy.replica.set('lectures', 'l2', {'name': 'nur auf dem Handy'});
    await pairWithRelay(laptop, r);
    await pairWithRelay(handy, r);

    for (var i = 0; i < 2; i++) {
      expect((await laptop.mesh.syncRound()).route, MeshRoute.relay);
      expect((await handy.mesh.syncRound()).route, MeshRoute.relay);
    }
    expect(await laptop.replica.snapshot(), await handy.replica.snapshot());
    // Gleichzeitiges Schreiben desselben Feldes: eine Seite gewinnt auf
    // beiden Geräten, das andere Feld bleibt erhalten.
    expect((await laptop.lecture('l1'))!['ects'], 5);
    expect(await laptop.lecture('l2'), {'name': 'nur auf dem Handy'});
    expect(await laptop.lecture('l1'), await handy.lecture('l1'));
  });

  test(
      'Pi ersetzt (leere Datei, neue Kennung): nach neuer Kopplung vollständig neu befüllt',
      () async {
    final r = await relay();
    final laptop = await node('laptop');
    await pairWithRelay(laptop, r);
    await laptop.replica.set('lectures', 'l1', {'name': 'Analysis'});
    await laptop.mesh.syncRound();

    await r.stop();
    r.dir.listSync().forEach((e) => e.deleteSync(recursive: true));
    await r.restart();
    // Das neue Relay kennt das Gerät nicht: Die Runde scheitert, nichts
    // geht verloren.
    final lost = await laptop.mesh.syncRound();
    expect(lost.ok, isFalse);
    expect(await laptop.lecture('l1'), {'name': 'Analysis'});

    // Nach der neuen Kopplung lädt das Gerät sein ganzes Protokoll hoch.
    await pairWithRelay(laptop, r);
    final round = await laptop.mesh.syncRound();
    expect(round.route, MeshRoute.relay);
    expect(await relayEntities(r), containsAll(await ids(laptop)));
  });

  test('Zufallslauf: Relay an und aus, Geräte schreiben und synchronisieren',
      () async {
    for (final seed in [1, 2, 3, 4]) {
      final random = Random(seed);
      final r = await relay();
      final devices = [
        await node('d${seed}a'),
        await node('d${seed}b'),
        await node('d${seed}c'),
      ];
      await pairDevices(devices[0], devices[1]);
      await pairDevices(devices[0], devices[2]);
      for (final d in devices) {
        await pairWithRelay(d, r);
      }
      for (final d in devices) {
        await d.mesh.syncAll();
      }

      var relayUp = true;
      for (var step = 0; step < 40; step++) {
        final d = devices[random.nextInt(devices.length)];
        switch (random.nextInt(5)) {
          case 0 || 1:
            await d.replica.set('lectures', 'l${random.nextInt(6)}', {
              if (random.nextBool()) 'name': 'n${random.nextInt(100)}',
              'ects': random.nextInt(10),
            });
          case 2 || 3:
            await d.mesh.syncRound();
          case 4:
            if (relayUp) {
              await r.stop();
            } else {
              await r.restart();
            }
            relayUp = !relayUp;
        }
      }

      // Am Ende läuft das Relay wieder und alle synchronisieren.
      if (!relayUp) await r.restart();
      for (var pass = 0; pass < 3; pass++) {
        for (final d in devices) {
          await d.mesh.syncRound();
        }
      }
      final reference = await devices.first.replica.snapshot();
      for (final d in devices) {
        expect(await d.replica.snapshot(), reference, reason: 'Seed $seed');
        expect(await d.replica.pending(), isEmpty, reason: 'Seed $seed');
      }
      final onRelay = await relayEntities(r);
      for (final d in devices) {
        expect(onRelay, containsAll(await ids(d)), reason: 'Seed $seed');
      }
    }
  });

  group('höchstens ein Relay', () {
    test('ein zweites Relay wird vor der Kopplung abgelehnt', () async {
      final r1 = await relay();
      final r2 = await TestRelay.start(name: 'nas');
      relays.add(r2);
      final laptop = await node('laptop');
      await pairWithRelay(laptop, r1);

      await expectLater(
          pairWithRelay(laptop, r2), throwsA(isA<RelayAlreadyPaired>()));
      // Nichts geändert: kein Eintrag hier, kein Eintrag beim zweiten Relay.
      expect(await laptop.peerNames(), {'Raspberry Pi'});
      expect(await relayEntities(r2), isEmpty);
      expect(r2.server.gate.openInvitations, 1);
    });

    test('zwei Verbünde mit je eigenem Relay gekoppelt: alle nutzen dasselbe',
        () async {
      final r1 = await relay();
      final r2 = await TestRelay.start(name: 'nas');
      relays.add(r2);
      final laptop = await node('laptop');
      final handy = await node('handy');
      await pairWithRelay(laptop, r1);
      await pairWithRelay(handy, r2);
      await pairDevices(laptop, handy);
      await laptop.mesh.syncAll();
      await handy.mesh.syncAll();

      final active = r1.fingerprint.compareTo(r2.fingerprint) < 0 ? r1 : r2;
      final other = identical(active, r1) ? r2 : r1;
      final before = await relayEntities(other);

      await laptop.replica.set('lectures', 'l1', {'name': 'Analysis'});
      await handy.replica.set('lectures', 'l2', {'name': 'Physik'});
      for (final n in [laptop, handy, laptop]) {
        final round = await n.mesh.syncRound();
        expect(round.route, MeshRoute.relay);
        expect(round.reports.keys, contains(active.fingerprint));
        expect(round.reports.keys, isNot(contains(other.fingerprint)));
        expect(round.ignoredRelays, {other.fingerprint});
      }
      expect(await handy.lecture('l1'), {'name': 'Analysis'});
      expect(await laptop.lecture('l2'), {'name': 'Physik'});
      expect(await relayEntities(active),
          containsAll({...await ids(laptop), ...await ids(handy)}));
      // Das übergangene Relay bekommt nichts mehr.
      expect(await relayEntities(other), before);
      expect(await laptop.replica.pending(), isEmpty);

      // Entfernt man es, ist die Lage wieder eindeutig.
      await laptop.mesh.remove(other.fingerprint);
      expect((await laptop.mesh.syncRound()).ignoredRelays, isEmpty);
    });
  });
}
