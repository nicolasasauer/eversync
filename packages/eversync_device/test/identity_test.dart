import 'dart:convert';

import 'package:basic_utils/basic_utils.dart' show X509Utils;
import 'package:eversync_device/eversync_device.dart';
import 'package:eversync_device/src/base32.dart';
import 'package:test/test.dart';

import 'support/nodes.dart';

void main() {
  group('DeviceIdentity', () {
    test('Fingerabdruck: 52 Zeichen Base32, eindeutig', () {
      final a = identityFor('a');
      final b = identityFor('b');
      expect(a.fingerprint, matches(RegExp(r'^[0-9A-HJKMNP-TV-Z]{52}$')));
      expect(a.fingerprint, isNot(b.fingerprint));
      expect(DeviceIdentity.fingerprintOfPem(a.certificatePem), a.fingerprint);
    });

    test('Zertifikat ist gültig (nicht vor Ausstellung abgelaufen)', () {
      final data =
          X509Utils.x509CertificateFromPem(identityFor('a').certificatePem);
      final validity = data.tbsCertificate!.validity;
      expect(validity.notAfter.isAfter(validity.notBefore), isTrue);
      expect(validity.notAfter.isAfter(DateTime.now()), isTrue);
    });

    test('Signieren und Prüfen', () {
      final a = identityFor('a');
      final data = utf8.encode('Hallo');
      final sig = a.sign(data);
      expect(
          DeviceIdentity.verifySignature(a.certificatePem, data, sig), isTrue);
      expect(
          DeviceIdentity.verifySignature(
              a.certificatePem, utf8.encode('Hallo!'), sig),
          isFalse);
      expect(
          DeviceIdentity.verifySignature(
              identityFor('b').certificatePem, data, sig),
          isFalse);
      expect(DeviceIdentity.verifySignature(a.certificatePem, data, 'kaputt'),
          isFalse);
    });

    test('Speichern und Laden; fremder Schlüssel wird erkannt', () {
      final a = identityFor('a');
      final back = DeviceIdentity.fromJson(a.toJson());
      expect(back.fingerprint, a.fingerprint);
      final data = utf8.encode('x');
      expect(
          DeviceIdentity.verifySignature(
              a.certificatePem, data, back.sign(data)),
          isTrue);
      final mixed = {
        'certificate': a.certificatePem,
        'privateKey': identityFor('b').privateKeyPem,
      };
      expect(() => DeviceIdentity.fromJson(mixed), throwsFormatException);
      expect(() => DeviceIdentity.fromJson({}), throwsFormatException);
    });
  });

  group('Codes', () {
    PairingInvitation invitation() => PairingInvitation(
          app: 'studiplan/bachelor',
          fingerprint: identityFor('a').fingerprint,
          secret: 'K7Q2MX',
          addresses: [
            '100.101.102.103:4711',
            '192.168.1.20:4711',
            '[fd00::1]:4711'
          ],
          name: 'Laptop',
          expiresAt: 0,
        );

    test('Code zum Abtippen: 16 Zeichen in Vierergruppen', () {
      final code = invitation().code;
      expect(code, matches(RegExp(r'^[0-9A-Z]{4}(-[0-9A-Z]{4}){3}$')));
      final target = PairingTarget.fromCode(code.toLowerCase());
      expect(target.secret, 'K7Q2MX');
      expect(target.matches(identityFor('a').fingerprint), isTrue);
      expect(target.matches(identityFor('b').fingerprint), isFalse);
      expect(target.app, isNull);
      expect(target.addresses, isEmpty);
    });

    test('Verwechsler und Trennzeichen beim Abtippen', () {
      final code = invitation().code;
      final sloppy = code
          .replaceAll('-', ' ')
          .replaceAll('1', 'l')
          .replaceAll('0', 'O')
          .toLowerCase();
      expect(PairingTarget.fromCode(sloppy).secret, 'K7Q2MX');
      expect(() => PairingTarget.fromCode('ABCD-EFGH'), throwsFormatException);
      expect(() => PairingTarget.fromCode('ABCD-EFGH-JKMN-PQR!'),
          throwsFormatException);
      expect(base32Normalize('a-b c'), 'AB C'.replaceAll(' ', ''));
    });

    test('QR-Code: alle Adressen in Reihenfolge, voller Fingerabdruck', () {
      final inv = invitation();
      final target = PairingTarget.fromUri(Uri.parse(inv.uri.toString()));
      expect(target.addresses, inv.addresses);
      expect(target.app, 'studiplan/bachelor');
      expect(target.name, 'Laptop');
      expect(target.fingerprintPrefix, inv.fingerprint);
      expect(target.secret, inv.secret);
    });

    test('fremde oder kaputte QR-Codes werden abgelehnt', () {
      for (final text in [
        'https://example.org/pair',
        'eversync://pair?v=2&app=x&fp=AAA&s=AAAAAA',
        'eversync://pair?v=1&app=x&fp=AAA&s=AAAAAA',
        'eversync://pair?v=1&app=&fp=${identityFor('a').fingerprint}&s=AAAAAA',
      ]) {
        expect(
            () => PairingTarget.fromUri(Uri.parse(text)), throwsFormatException,
            reason: text);
      }
    });

    test('Einladung des Relays: ohne Namensraum, das Gerät wählt', () {
      final relay = identityFor('relay');
      final invitation = PairingInvitation(
        fingerprint: relay.fingerprint,
        secret: 'K7Q2MX',
        addresses: ['pi-tailnet.example:8443', 'pi-heim.example:8443'],
        name: 'Pi',
        expiresAt: 0,
      );
      expect(invitation.uri.queryParameters.containsKey('app'), isFalse);
      final target = PairingTarget.fromUri(invitation.uri);
      expect(target.app, isNull);
      expect(target.addresses,
          ['pi-tailnet.example:8443', 'pi-heim.example:8443']);
      expect(target.matches(relay.fingerprint), isTrue);
    });
  });

  test('Rolle im Geräteeintrag: Gerät wird nicht gespeichert, Relay schon', () {
    final id = identityFor('pi');
    final device = DeviceRecord(
        fingerprint: id.fingerprint,
        certificatePem: id.certificatePem,
        deviceId: 'pi',
        name: 'Pi');
    expect(device.toFields().containsKey('role'), isFalse);
    expect(device.isRelay, isFalse);
    final relay =
        DeviceRecord.fromJson({...device.toJson(), 'role': relayRole});
    expect(relay.isRelay, isTrue);
    expect(relay.toFields()['role'], relayRole);
    // Unbekannte Rollen bleiben erhalten.
    expect(DeviceRecord.fromJson({...device.toJson(), 'role': 'neu'}).toJson(),
        {...device.toJson(), 'role': 'neu'});
    expect(() => DeviceRecord.fromJson({...device.toJson(), 'role': 1}),
        throwsFormatException);
  });
}
