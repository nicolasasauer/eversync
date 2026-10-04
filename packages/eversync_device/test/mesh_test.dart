/// Kopplung und Sync zwischen Geräten über echtes TLS (Loopback).
@TestOn('vm')
library;

import 'dart:convert';
import 'dart:io';

import 'package:eversync/eversync.dart';
import 'package:eversync_device/eversync_device.dart';
import 'package:test/test.dart';

import 'support/nodes.dart';

void main() {
  final nodes = <Node>[];
  Future<Node> node(String name,
      {List<String> Function(int port)? addresses}) async {
    final n = await Node.start(name, addresses: addresses);
    nodes.add(n);
    return n;
  }

  tearDown(() async {
    for (final n in nodes) {
      await n.mesh.close();
    }
    nodes.clear();
  });

  Future<void> pairViaQr(Node inviter, Node joiner) async {
    final invitation = await inviter.mesh.invite();
    await joiner.mesh
        .pair(PairingTarget.fromUri(Uri.parse(invitation.uri.toString())));
  }

  group('Kopplung', () {
    test('per QR-Code, danach Sync in beide Richtungen', () async {
      final a = await node('laptop');
      final b = await node('handy');
      await a.replica.set('lectures', 'l1', {'name': 'Analysis', 'ects': 9});
      await pairViaQr(a, b);

      // Die Kopplung hat sofort synchronisiert.
      expect(await b.lecture('l1'), {'name': 'Analysis', 'ects': 9});
      expect(await a.peerNames(), {'handy'});
      expect(await b.peerNames(), {'laptop'});
      expect(a.mesh.server.openInvitations, 0);

      // B ändert, A holt (A startet den Sync, nichts musste auf A eingerichtet
      // werden).
      await b.replica.set('lectures', 'l1', {'ects': 10});
      expect((await a.mesh.syncAll())[b.fingerprint]!.ok, isTrue);
      expect(await a.lecture('l1'), {'name': 'Analysis', 'ects': 10});

      // Und umgekehrt.
      await a.replica.set('lectures', 'l2', {'name': 'Lineare Algebra'});
      expect((await b.mesh.syncAll())[a.fingerprint]!.ok, isTrue);
      expect(await b.lecture('l2'), {'name': 'Lineare Algebra'});
      expect(await a.replica.snapshot(), await b.replica.snapshot());
    });

    test(
        'per abgetipptem Code; ein anderes Gerät unter den Adressen wird '
        'am Fingerabdruck erkannt und übergangen', () async {
      final a = await node('laptop');
      final other = await node('fremd');
      final b = await node('desktop');
      final invitation = await a.mesh.invite();
      final target = PairingTarget.fromCode(invitation.code, addresses: [
        '127.0.0.1:${other.port}', // gefunden, aber falsches Gerät
        '127.0.0.1:1', // nicht erreichbar
        '127.0.0.1:${a.port}',
      ]);
      final inviter = await b.mesh.pair(target);
      expect(inviter.fingerprint, a.fingerprint);
      expect(await other.peerNames(), isEmpty);
      expect(await b.peerNames(), {'laptop'});
    });

    test(
        'ein drittes Gerät, gekoppelt mit A, ist nach einem Sync mit allen '
        'gekoppelt', () async {
      final a = await node('laptop');
      final b = await node('handy');
      final c = await node('tablet');
      await pairViaQr(a, b);
      await pairViaQr(a, c);
      // B kennt C noch nicht und lehnt ab bzw. kann C nicht erreichen.
      expect((await c.mesh.syncWith(b.fingerprint)).ok, isFalse);
      await b.mesh.syncAll(); // B lernt C über A kennen
      await c.replica.set('lectures', 'l9', {'name': 'Numerik'});
      expect((await c.mesh.syncWith(b.fingerprint)).ok, isTrue);
      expect(await b.lecture('l9'), {'name': 'Numerik'});
      expect((await b.mesh.syncWith(c.fingerprint)).ok, isTrue);
      for (final n in [a, b, c]) {
        expect((await n.peerNames()).length, 2, reason: n.name);
      }
    });

    test('Einladung gilt nur einmal', () async {
      final a = await node('laptop');
      final b = await node('handy');
      final c = await node('tablet');
      final invitation = await a.mesh.invite();
      final target = PairingTarget.fromUri(invitation.uri);
      await b.mesh.pair(target);
      await expectLater(c.mesh.pair(target),
          throwsA(isA<ProtocolException>().having((e) => e.status, 's', 403)));
      expect(await a.peerNames(), {'handy'});
    });

    test('abgelaufene Einladung wird abgelehnt', () async {
      final a = await node('laptop');
      final b = await node('handy');
      final invitation =
          await a.mesh.invite(validFor: const Duration(minutes: 5));
      a.clock.advance(const Duration(minutes: 6));
      await expectLater(b.mesh.pair(PairingTarget.fromUri(invitation.uri)),
          throwsA(isA<ProtocolException>()));
      expect(await a.peerNames(), isEmpty);
    });

    test(
        'nach $maxPairingAttempts falschen Versuchen ist die Einladung '
        'verbraucht', () async {
      final a = await node('laptop');
      final b = await node('handy');
      final invitation = await a.mesh.invite();
      final good = invitation.code;
      String wrong(int i) =>
          good.substring(0, good.length - 1) +
          (good.endsWith('$i') ? 'Z' : '$i');
      for (var i = 0; i < maxPairingAttempts; i++) {
        await expectLater(
            b.mesh.pair(PairingTarget.fromCode(wrong(i),
                addresses: ['127.0.0.1:${a.port}'])),
            throwsA(isA<ProtocolException>()));
      }
      await expectLater(
          b.mesh.pair(
              PairingTarget.fromCode(good, addresses: ['127.0.0.1:${a.port}'])),
          throwsA(isA<ProtocolException>()));
      expect(await a.peerNames(), isEmpty);
    });

    test('Einladung für einen anderen Namensraum wird abgelehnt', () async {
      final a = await node('laptop');
      final master = await Node.start('master',
          withSchema: SyncSchema(
              app: 'studiplan/master',
              version: 1,
              collections: schema.collections));
      nodes.add(master);
      final invitation = await a.mesh.invite();
      expect(() => master.mesh.pair(PairingTarget.fromUri(invitation.uri)),
          throwsArgumentError);
      // Auch mit dem Code (ohne Namensraum) lehnt der Server ab.
      await expectLater(
          master.mesh.pair(PairingTarget.fromCode(invitation.code,
              addresses: ['127.0.0.1:${a.port}'])),
          throwsA(isA<ProtocolException>()));
    });
  });

  group('Schutz', () {
    test(
        'Angreifer dazwischen: falsches Zertifikat, keine Anfrage erreicht '
        'ihn', () async {
      final a = await node('laptop');
      final b = await node('handy');
      final impostor = await node('angreifer');
      final invitation = await a.mesh.invite();
      // Der QR-Code nennt A, die Adresse führt aber zum Angreifer.
      final redirected = Uri.parse(invitation.uri.toString()).replace(
        queryParameters: {
          ...invitation.uri.queryParameters,
          'a': '127.0.0.1:${impostor.port}',
        },
      );
      await expectLater(b.mesh.pair(PairingTarget.fromUri(redirected)),
          throwsA(isA<PeerUnreachable>()));
      expect(await impostor.peerNames(), isEmpty);
      expect(await b.peerNames(), isEmpty);
      // Die echte Einladung ist noch gültig.
      expect(a.mesh.server.openInvitations, 1);
    });

    test('ungekoppeltes Gerät wird abgewiesen', () async {
      final a = await node('laptop');
      final stranger = identityFor('fremd');
      final transport = DeviceTransport(
        identity: stranger,
        peerFingerprint: a.fingerprint,
        app: a.replica.schema.app,
        addresses: () async => ['127.0.0.1:${a.port}'],
      );
      addTearDown(transport.close);
      await expectLater(transport.hello(),
          throwsA(isA<ProtocolException>().having((e) => e.status, 's', 401)));

      // Ohne Anmeldung kommt man auch direkt nicht an die Daten.
      final client = HttpClient()..badCertificateCallback = (c, h, p) => true;
      addTearDown(client.close);
      final request = await client
          .getUrl(Uri.parse('https://127.0.0.1:${a.port}/v1/changes?app=x'));
      final response = await request.close();
      await response.drain<void>();
      expect(response.statusCode, 401);
    });

    test('Anmeldung nur für den Namensraum des Geräts', () async {
      final a = await node('laptop');
      final b = await node('handy');
      await pairViaQr(a, b);
      Future<int> login(String app) async {
        final (_, ch) = await _raw(a.port, 'GET', '/v1/challenge');
        final challenge = ch['challenge']! as String;
        final (status, _) = await _raw(a.port, 'POST', '/v1/session', {
          'device': b.fingerprint,
          'app': app,
          'challenge': challenge,
          'signature': b.mesh.identity.sign(
              utf8.encode('eversync-session-v1|${a.fingerprint}|$challenge')),
        });
        return status;
      }

      expect(await login('anderer/namensraum'), 401);
      expect(await login(a.replica.schema.app), 200);
    });

    test('fremde Signatur bei der Anmeldung wird abgelehnt', () async {
      final a = await node('laptop');
      final b = await node('handy');
      await pairViaQr(a, b);
      // Ein Angreifer gibt sich als B aus, hat aber nicht dessen Schlüssel.
      final (_, ch) = await _raw(a.port, 'GET', '/v1/challenge');
      final challenge = ch['challenge']! as String;
      final (status, _) = await _raw(a.port, 'POST', '/v1/session', {
        'device': b.fingerprint,
        'app': a.replica.schema.app,
        'challenge': challenge,
        'signature': identityFor('angreifer').sign(
            utf8.encode('eversync-session-v1|${a.fingerprint}|$challenge')),
      });
      expect(status, 401);
      // Eine Challenge gilt nur einmal, auch mit echter Signatur.
      final (again, _) = await _raw(a.port, 'POST', '/v1/session', {
        'device': b.fingerprint,
        'app': a.replica.schema.app,
        'challenge': challenge,
        'signature': b.mesh.identity.sign(
            utf8.encode('eversync-session-v1|${a.fingerprint}|$challenge')),
      });
      expect(again, 401);
    });

    test('entferntes Gerät verliert überall den Zugang', () async {
      final a = await node('laptop');
      final b = await node('handy');
      final c = await node('tablet');
      await pairViaQr(a, b);
      await pairViaQr(a, c);
      await b.mesh.syncAll();
      await c.mesh.syncAll();
      expect((await c.mesh.syncWith(b.fingerprint)).ok, isTrue);

      await a.mesh.remove(c.fingerprint);
      expect((await c.mesh.syncWith(a.fingerprint)).ok, isFalse);
      await a.mesh.syncAll(); // A verteilt die Entfernung an B
      expect((await c.mesh.syncWith(b.fingerprint)).ok, isFalse);
      expect(await b.peerNames(), {'laptop'});
      // C wird nicht weiter angesprochen.
      final reports = await a.mesh.syncAll();
      expect(reports.keys, [b.fingerprint]);
    });

    test('Sitzung läuft ab, Anmeldung erfolgt unbemerkt neu', () async {
      final a = await node('laptop');
      final b = await node('handy');
      await pairViaQr(a, b);
      a.clock.advance(const Duration(hours: 2));
      await b.replica.set('lectures', 'l1', {'name': 'x'});
      expect((await b.mesh.syncWith(a.fingerprint)).ok, isTrue);
      expect(await a.lecture('l1'), {'name': 'x'});
    });
  });

  group('Adressen', () {
    test(
        'tote Adresse zuerst: die erreichbare wird gemerkt und zuerst '
        'probiert', () async {
      final a = await node('laptop',
          addresses: (port) => ['127.0.0.1:1', '127.0.0.1:$port']);
      final b = await node('handy');
      await pairViaQr(a, b);
      expect(await b.replica.meta('device:${a.fingerprint}:lastAddress'),
          '127.0.0.1:${a.port}');
      expect((await b.mesh.syncWith(a.fingerprint)).ok, isTrue);
    });

    test('Gerät nicht erreichbar: Status offline, nichts geht verloren',
        () async {
      final a = await node('laptop');
      final b = await node('handy');
      await pairViaQr(a, b);
      await a.mesh.close();
      nodes.remove(a);
      await b.replica.set('lectures', 'l1', {'name': 'offline'});
      final report = await b.mesh.syncWith(a.fingerprint);
      expect(report.ok, isFalse);
      expect(b.mesh.statuses[a.fingerprint]!.state, SyncState.offline);
      expect(await b.lecture('l1'), {'name': 'offline'});
    });

    test('geänderte Adressen werden beim Start veröffentlicht', () async {
      final a = await node('laptop');
      final b = await node('handy');
      await pairViaQr(a, b);
      final before = (await readDevice(b.replica, a.fingerprint))!.addresses;
      // A startet neu (neuer Port), mit derselben Identität und Replica.
      await a.mesh.close();
      final restarted = await DeviceMesh.start(
        replica: a.replica,
        identity: a.mesh.identity,
        name: 'laptop',
        bindAddress: InternetAddress.loopbackIPv4,
        addresses: (port) async => ['127.0.0.1:$port'],
      );
      addTearDown(restarted.close);
      nodes.remove(a);
      await restarted.syncAll();
      final after = (await readDevice(b.replica, a.fingerprint))!.addresses;
      expect(after, isNot(before));
      expect(after, ['127.0.0.1:${restarted.server.port}']);
    });
  });

  group('Sync-Planer', () {
    const schedule = SyncSchedule(
      onStart: false,
      afterLocalChange: Duration(milliseconds: 20),
      foregroundInterval: null,
    );

    test('eigene Änderung erreicht das gekoppelte Gerät von selbst', () async {
      final a = await node('laptop');
      final b = await node('handy');
      await pairViaQr(a, b);
      final scheduler = SyncScheduler(
          replica: b.replica, jobs: [b.mesh.job], schedule: schedule);
      addTearDown(scheduler.close);
      scheduler.start();
      final run = scheduler.runs.first;
      await b.replica.set('lectures', 'l1', {'name': 'geplant'});
      final result = await run.timeout(const Duration(seconds: 10));
      expect(result.reason, SyncReason.localChange);
      expect(result.ok, isTrue);
      expect(await a.lecture('l1'), {'name': 'geplant'});
    });

    test('Gerät aus: Runde schlägt fehl, Änderung bleibt erhalten', () async {
      final a = await node('laptop');
      final b = await node('handy');
      await pairViaQr(a, b);
      await a.mesh.close();
      nodes.remove(a);
      final scheduler = SyncScheduler(
          replica: b.replica, jobs: [b.mesh.job], schedule: schedule);
      addTearDown(scheduler.close);
      await b.replica.set('lectures', 'l1', {'name': 'offline'});
      final run = await scheduler.syncNow();
      expect(run.ok, isFalse);
      expect(scheduler.failures, 1);
      expect(await b.lecture('l1'), {'name': 'offline'});
    });
  });
}

Future<(int, Map<String, Object?>)> _raw(int port, String method, String path,
    [Object? body]) async {
  final client = HttpClient()..badCertificateCallback = (c, h, p) => true;
  try {
    final request =
        await client.openUrl(method, Uri.parse('https://127.0.0.1:$port$path'));
    if (body != null) request.write(jsonEncode(body));
    final response = await request.close();
    final text = await response.transform(utf8.decoder).join();
    return (response.statusCode, jsonDecode(text) as Map<String, Object?>);
  } finally {
    client.close(force: true);
  }
}
