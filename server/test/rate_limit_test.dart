/// Begrenzung der Anfragen am Relay: je Gerät und für die Anmeldung je
/// IP-Adresse.
@TestOn('vm')
library;

import 'dart:io';

import 'package:eversync_device/eversync_device.dart';
import 'package:eversync_server/eversync_server.dart';
import 'package:test/test.dart';

import 'support/harness.dart';

void main() {
  group('RateLimiter', () {
    test('Spitze sofort, danach gleichmäßig nachgefüllt', () {
      var now = 0;
      final l = RateLimiter(perMinute: 60, burst: 3, clock: () => now);
      expect([for (var i = 0; i < 3; i++) l.check('a')], everyElement(isNull));
      expect(l.check('a'), const Duration(seconds: 1));
      expect(l.check('b'), isNull, reason: 'andere Schlüssel unabhängig');
      now += 1000;
      expect(l.check('a'), isNull);
      expect(l.check('a'), isNotNull);
      now += 60000;
      // Nie mehr als die Spitze angespart.
      expect([for (var i = 0; i < 3; i++) l.check('a')], everyElement(isNull));
      expect(l.check('a'), isNotNull);
    });

    test('ungültige Werte', () {
      expect(() => RateLimiter(perMinute: 0, burst: 1), throwsArgumentError);
      expect(() => RateLimiter(perMinute: 1, burst: 0), throwsArgumentError);
    });
  });

  group('am Relay', () {
    late Directory dir;
    RunningServer? server;
    final nodes = <Node>[];
    setUp(() => dir = tempDir());
    tearDown(() async {
      for (final n in nodes) {
        await n.close();
      }
      nodes.clear();
      await server?.close();
      server = null;
      dir.deleteSync(recursive: true);
    });

    Future<RunningServer> start({int ratePerMinute = 600}) async {
      final socket = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final port = socket.port;
      await socket.close();
      return server = await startServer(
        ServerConfig(
          dataDir: '${dir.path}/data',
          port: port,
          adminPort: 0,
          bindAddress: '127.0.0.1',
          name: 'Test-Pi',
          addresses: ['127.0.0.1:$port'],
          backupInterval: null,
          ratePerMinute: ratePerMinute,
        ),
        log: (_) {},
      );
    }

    Future<(int, String?)> get(String path, {String? token}) async {
      final client =
          HttpClient(context: SecurityContext(withTrustedRoots: false))
            ..badCertificateCallback = (_, __, ___) => true;
      try {
        final request = await client
            .getUrl(Uri.parse('https://127.0.0.1:${server!.relay.port}$path'));
        if (token != null) {
          request.headers.set('authorization', 'Bearer $token');
        }
        final response = await request.close();
        await response.drain<void>();
        return (response.statusCode, response.headers.value('retry-after'));
      } finally {
        client.close(force: true);
      }
    }

    test('Anmeldung je IP: nach 20 schnellen Anfragen 429 mit Retry-After',
        () async {
      await start();
      for (var i = 0; i < 20; i++) {
        expect((await get('/v1/challenge')).$1, 200, reason: 'Anfrage $i');
      }
      final (status, retryAfter) = await get('/v1/challenge');
      expect(status, 429);
      expect(int.parse(retryAfter!), greaterThan(0));
    });

    test('falsche Tokens zählen wie Anmeldeversuche', () async {
      await start();
      for (var i = 0; i < 20; i++) {
        expect((await get('/v1/hello', token: 'falsch$i')).$1, 401);
      }
      expect((await get('/v1/hello', token: 'falsch')).$1, 429);
    });

    test('je Gerät: Sync wird gebremst, nichts geht verloren', () async {
      await start(ratePerMinute: 4); // Spitze 2
      final handy = await Node.start('handy');
      nodes.add(handy);
      final invitation = await server!.relay.invite();
      await handy.mesh.pair(PairingTarget.fromUri(invitation.uri));
      await handy.replica.set('lectures', 'l1', {'name': 'Analysis'});
      // Eine Runde braucht mehr als zwei Anfragen: Sie scheitert mit 429,
      // die Änderung bleibt in der Outbox.
      final round = await handy.mesh.syncRound();
      expect(round.complete, isFalse);
      expect(await handy.replica.pending(), hasLength(1));
    });

    test('Option --rate-per-minute wird geprüft', () async {
      final log = <String>[];
      expect(
          await runCli(['--data', '${dir.path}/x', '--rate-per-minute', '0'],
              log: log.add),
          64);
    });
  });
}
