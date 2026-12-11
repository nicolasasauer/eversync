/// Kopplung aus Sicht eines Angreifers: falscher Fingerabdruck, Wettlauf um
/// dieselbe Einladung, gefälschte Beweise und Signaturen. Ergänzt
/// `mesh_test.dart` (Ablauf, einmalige Nutzung, Fehlversuche, Namensraum).
@TestOn('vm')
library;

import 'dart:convert';
import 'dart:io';

import 'package:eversync/eversync.dart';
import 'package:eversync_device/eversync_device.dart';
import 'package:eversync_device/src/pairing.dart';
import 'package:test/test.dart';

import 'support/nodes.dart';

void main() {
  final nodes = <Node>[];
  Future<Node> node(String name) async {
    final n = await Node.start(name);
    nodes.add(n);
    return n;
  }

  tearDown(() async {
    for (final n in nodes) {
      await n.mesh.close();
    }
    nodes.clear();
  });

  /// `POST /v1/pair` von Hand, ohne die Prüfungen des Clients.
  Future<int> rawPair(Node inviter, Map<String, Object?> body) async {
    final client = HttpClient(context: SecurityContext(withTrustedRoots: false))
      ..badCertificateCallback = (_, __, ___) => true;
    try {
      final request = await client
          .postUrl(Uri.parse('https://127.0.0.1:${inviter.port}/v1/pair'));
      request.headers.contentType = ContentType.json;
      request.write(jsonEncode(body));
      final response = await request.close();
      await response.drain<void>();
      return response.statusCode;
    } finally {
      client.close(force: true);
    }
  }

  DeviceRecord recordOf(DeviceIdentity id, String name) => DeviceRecord(
        fingerprint: id.fingerprint,
        certificatePem: id.certificatePem,
        deviceId: name,
        name: name,
      );

  test(
      'falscher Fingerabdruck: das Gerät schickt nichts, die Einladung '
      'bleibt gültig', () async {
    final a = await node('laptop');
    final b = await node('handy');
    final c = await node('tablet');
    final invitation = await a.mesh.invite();
    // Code mit dem Fingerabdruck eines anderen Geräts (b), aber der Adresse
    // und dem Geheimnis von a: Wer sich dazwischenschaltet, hat nicht den
    // passenden Schlüssel.
    final forged =
        b.fingerprint.substring(0, codeFingerprintChars) + invitation.secret;
    for (var i = 0; i < maxPairingAttempts; i++) {
      await expectLater(
          c.mesh.pair(PairingTarget.fromCode(forged,
              addresses: ['127.0.0.1:${a.port}'])),
          throwsA(isA<PeerUnreachable>()));
    }
    // Keine Anfrage, also auch kein Fehlversuch: Die Einladung gilt noch.
    await c.mesh.pair(PairingTarget.fromCode(invitation.code,
        addresses: ['127.0.0.1:${a.port}']));
    expect(await a.peerNames(), {'tablet'});
  });

  test('zwei Geräte gleichzeitig mit derselben Einladung: genau eines',
      () async {
    final a = await node('laptop');
    final b = await node('handy');
    final c = await node('tablet');
    final target = PairingTarget.fromUri((await a.mesh.invite()).uri);
    Future<bool> attempt(Node n) =>
        n.mesh.pair(target).then((_) => true, onError: (Object e) {
          expect(e, isA<ProtocolException>());
          return false;
        });
    final results = await Future.wait([attempt(b), attempt(c)]);
    expect(results.where((ok) => ok), hasLength(1));
    expect(await a.peerNames(), hasLength(1));
  });

  group('gefälschte Anfragen an /v1/pair', () {
    late Node a;
    late PairingInvitation invitation;
    final mallory = identityFor('mallory');
    final eve = identityFor('eve');

    setUp(() async {
      a = await node('laptop');
      invitation = await a.mesh.invite();
    });

    List<int> proofFor(DeviceIdentity joiner, {String? secret}) => pairingProof(
          secret: secret ?? invitation.secret,
          inviterFingerprint: a.fingerprint,
          joinerFingerprint: joiner.fingerprint,
          app: schema.app,
        );

    Map<String, Object?> body(DeviceIdentity joiner, List<int> proof,
            {DeviceIdentity? signer}) =>
        {
          'app': schema.app,
          'joiner':
              recordOf(joiner, joiner == eve ? 'eve' : 'mallory').toJson(),
          'proof': base64Encode(proof),
          'signature': (signer ?? joiner).sign(proof),
        };

    test('richtiges Geheimnis, aber Signatur passt nicht zum Zertifikat',
        () async {
      // Eve kennt das Geheimnis und will Mallorys Zertifikat eintragen,
      // ohne Mallorys Schlüssel zu haben.
      expect(
          await rawPair(a, body(mallory, proofFor(mallory), signer: eve)), 403);
      expect(await a.peerNames(), isEmpty);
    });

    test('Beweis für ein anderes Gerät wird nicht angenommen', () async {
      // Ein mitgeschnittener Beweis für Mallory taugt nicht für Eve.
      final stolen = proofFor(mallory);
      expect(await rawPair(a, body(eve, stolen)), 403);
      expect(await a.peerNames(), isEmpty);
    });

    test('falsches Geheimnis', () async {
      expect(await rawPair(a, body(eve, proofFor(eve, secret: 'ZZZZZZ'))), 403);
      expect(await a.peerNames(), isEmpty);
    });

    test('sich selbst als Gerät eintragen geht nicht', () async {
      final self = a.mesh.identity;
      expect(await rawPair(a, body(self, proofFor(self))), 403);
    });

    test('kaputte Anfragen: 400, die Einladung bleibt', () async {
      expect(await rawPair(a, {'app': schema.app}), 400);
      expect(
          await rawPair(a, {
            ...body(eve, proofFor(eve)),
            'proof': 'kein base64!',
          }),
          400);
      // Danach koppelt Eve regulär mit derselben Einladung.
      expect(await rawPair(a, body(eve, proofFor(eve))), 200);
      expect(await a.peerNames(), {'eve'});
    });

    test('nach Erfolg ist derselbe Beweis wertlos (keine Wiederholung)',
        () async {
      final request = body(eve, proofFor(eve));
      expect(await rawPair(a, request), 200);
      expect(await rawPair(a, request), 403);
    });
  });
}
