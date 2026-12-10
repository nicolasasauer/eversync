/// Protokoll v1, Abschnitt 4 (`docs/PROTOKOLL.md`): Formate von
/// Fingerabdruck, Code, QR-Inhalt und den signierten Texten. Die erwarteten
/// Werte sind unabhängig vom Dart-Code berechnet (Python `hashlib`/`hmac`).
/// Ändert sich hier etwas, können alte und neue Geräte sich nicht mehr
/// koppeln oder anmelden.
library;

import 'dart:convert';

import 'package:eversync_device/eversync_device.dart';
import 'package:eversync_device/src/base32.dart';
import 'package:eversync_device/src/pairing.dart';
import 'package:test/test.dart';

void main() {
  test('Fingerabdruck: Crockford-Base32 von SHA-256, 52 Zeichen', () {
    // SHA-256 von "eversync".
    const hex =
        '81b63048ab4eacc592d4a9ff5d7e801c2cc78809a89ad7ed0d6ec9bfecbd6f86';
    final digest = [
      for (var i = 0; i < hex.length; i += 2)
        int.parse(hex.substring(i, i + 2), radix: 16),
    ];
    expect(base32Encode(digest),
        'G6V30J5B9TPCB4PMN7ZNTZM03GPCF209N2DDFV8DDV4VZV5XDY30');
  });

  test('Normalisieren: Kleinbuchstaben, I/L → 1, O → 0, Trenner weg', () {
    expect(base32Normalize('k7q2-9mxa ilo'), 'K7Q29MXA110');
    expect(() => base32Normalize('U'), throwsFormatException);
  });

  test('Anmeldung: signierter Text', () {
    expect(utf8.decode(sessionMessage('SERVERFP', 'CHALLENGE')),
        'eversync-session-v1|SERVERFP|CHALLENGE');
  });

  test('Kopplung: Beweis ist HMAC-SHA-256 über den festen Text', () {
    final proof = pairingProof(
      secret: 'k7q2-x9', // wird normalisiert
      inviterFingerprint: 'INVITERFP',
      joinerFingerprint: 'JOINERFP',
      app: 'focus-flow',
    );
    expect(base64Encode(proof), 'qQM+g3wPiOF7wQzVO/ExsH2JVCYFVlq72kZLnY4WVjw=');
  });

  group('Einladung', () {
    const fp = 'G6V30J5B9TPCB4PMN7ZNTZM03GPCF209N2DDFV8DDV4VZV5XDY30';
    final invitation = PairingInvitation(
      app: 'focus-flow',
      fingerprint: fp,
      secret: 'K7Q2X9',
      addresses: const ['100.64.0.1:4711', '192.168.1.5:4711'],
      name: 'Laptop',
      expiresAt: 0,
    );

    test('Code: 10 Zeichen Fingerabdruck + 6 Zeichen Geheimnis', () {
      expect(invitation.code, 'G6V3-0J5B-9TK7-Q2X9');
      final target = PairingTarget.fromCode('g6v3 0j5b 9tk7 q2x9');
      expect(target.fingerprintPrefix, 'G6V30J5B9T');
      expect(target.secret, 'K7Q2X9');
      expect(target.matches(fp), isTrue);
    });

    test('QR-Inhalt', () {
      expect(
          invitation.uri.toString(),
          'eversync://pair?v=1&app=focus-flow&fp=$fp&s=K7Q2X9&n=Laptop'
          '&a=100.64.0.1%3A4711&a=192.168.1.5%3A4711');
      final target = PairingTarget.fromUri(invitation.uri);
      expect(target.app, 'focus-flow');
      expect(target.addresses, ['100.64.0.1:4711', '192.168.1.5:4711']);
      expect(target.name, 'Laptop');
    });

    test('QR-Inhalt des Relays ohne app; andere Version abgelehnt', () {
      final relay = PairingInvitation(
        fingerprint: fp,
        secret: 'K7Q2X9',
        addresses: const ['pi:4711'],
        name: 'Pi',
        expiresAt: 0,
      );
      expect(relay.uri.queryParameters.containsKey('app'), isFalse);
      expect(PairingTarget.fromUri(relay.uri).app, isNull);
      final v2 = relay.uri.replace(
          queryParameters: {...relay.uri.queryParametersAll, 'v': '2'});
      expect(() => PairingTarget.fromUri(v2), throwsFormatException);
    });
  });

  test('Geräteeintrag: Felder und Rolle nur, wenn nicht device', () {
    final id = DeviceIdentity.generate(name: 'Handy');
    expect(id.fingerprint, matches(RegExp(r'^[0-9A-HJKMNP-TV-Z]{52}$')));
    final record = DeviceRecord(
      fingerprint: id.fingerprint,
      certificatePem: id.certificatePem,
      deviceId: 'd-1',
      name: 'Handy',
      addresses: const ['a:1'],
    );
    expect(record.toJson(), {
      'fingerprint': id.fingerprint,
      'certificate': id.certificatePem,
      'deviceId': 'd-1',
      'name': 'Handy',
      'addresses': ['a:1'],
    });
    final relay = DeviceRecord(
      fingerprint: id.fingerprint,
      certificatePem: id.certificatePem,
      deviceId: 'r',
      name: 'Pi',
      role: relayRole,
    );
    expect(relay.toJson()['role'], 'relay');
    expect(DeviceRecord.fromJson(relay.toJson()).role, relayRole);
  });
}
