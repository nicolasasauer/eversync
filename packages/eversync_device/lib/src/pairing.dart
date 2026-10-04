import 'dart:convert';

import 'base32.dart';
import 'identity.dart';

/// Länge des Fingerabdruck-Anteils im Code zum Abtippen (50 Bit).
const int codeFingerprintChars = 10;

/// Länge des Einmal-Geheimnisses (30 Bit). Genügt, weil die Gegenstelle nach
/// wenigen Fehlversuchen die Einladung verwirft.
const int secretChars = 6;

/// Höchstzahl falscher Versuche, danach ist eine Einladung verbraucht.
const int maxPairingAttempts = 5;

/// Eine Einladung zur Kopplung, erzeugt vom bereits gekoppelten Gerät.
/// Gilt für genau ein Gerät und kurze Zeit.
final class PairingInvitation {
  PairingInvitation({
    this.app,
    required this.fingerprint,
    required this.secret,
    required this.addresses,
    required this.name,
    required this.expiresAt,
  });

  /// Namensraum (z. B. `studiplan/bachelor`). `null` beim Relay: Das neue
  /// Gerät bringt seinen Namensraum mit.
  final String? app;

  /// Fingerabdruck des einladenden Geräts.
  final String fingerprint;

  /// Einmal-Geheimnis (Crockford-Base32).
  final String secret;

  /// Adressen des einladenden Geräts (`host:port`), wichtigste zuerst.
  final List<String> addresses;

  /// Anzeigename des einladenden Geräts.
  final String name;

  /// Ablaufzeitpunkt (ms seit Epoche, Uhr des einladenden Geräts).
  final int expiresAt;

  /// Code zum Abtippen: 16 Zeichen in Vierergruppen. Enthält den Anfang
  /// des Fingerabdrucks und das Geheimnis, aber keine Adresse.
  String get code {
    final raw = fingerprint.substring(0, codeFingerprintChars) + secret;
    return [
      for (var i = 0; i < raw.length; i += 4) raw.substring(i, i + 4),
    ].join('-');
  }

  /// Inhalt des QR-Codes.
  Uri get uri => Uri(
        scheme: 'eversync',
        host: 'pair',
        queryParameters: {
          'v': '1',
          if (app != null) 'app': app!,
          'fp': fingerprint,
          's': secret,
          'n': name,
          'a': addresses,
        },
      );
}

/// Was das neue Gerät aus QR-Code oder Code weiß.
final class PairingTarget {
  PairingTarget._({
    required this.fingerprintPrefix,
    required this.secret,
    required this.addresses,
    this.app,
    this.name,
  });

  /// Aus dem gescannten QR-Code.
  factory PairingTarget.fromUri(Uri uri) {
    if (uri.scheme != 'eversync' || uri.host != 'pair') {
      throw FormatException('Kein eversync-Kopplungscode', uri.toString());
    }
    final q = uri.queryParametersAll;
    String one(String key) {
      final values = q[key];
      if (values == null || values.length != 1 || values.single.isEmpty) {
        throw FormatException('"$key" fehlt', uri.toString());
      }
      return values.single;
    }

    if (one('v') != '1') {
      throw FormatException('Unbekannte Version', uri.toString());
    }
    final fp = base32Normalize(one('fp'));
    final secret = base32Normalize(one('s'));
    if (fp.length != 52 || secret.length != secretChars) {
      throw FormatException('Ungültiger Kopplungscode', uri.toString());
    }
    return PairingTarget._(
      fingerprintPrefix: fp,
      secret: secret,
      addresses: List.unmodifiable(q['a'] ?? const <String>[]),
      app: q.containsKey('app') ? one('app') : null,
      name: q['n']?.first,
    );
  }

  /// Aus dem abgetippten Code. Die Adressen kommen aus der Suche im Netz
  /// oder von Hand; die richtige Gegenstelle wird am Fingerabdruck erkannt.
  factory PairingTarget.fromCode(String code,
      {List<String> addresses = const []}) {
    final raw = base32Normalize(code);
    if (raw.length != codeFingerprintChars + secretChars) {
      throw FormatException(
          'Der Code hat ${codeFingerprintChars + secretChars} Zeichen', code);
    }
    return PairingTarget._(
      fingerprintPrefix: raw.substring(0, codeFingerprintChars),
      secret: raw.substring(codeFingerprintChars),
      addresses: List.unmodifiable(addresses),
    );
  }

  /// Vollständiger Fingerabdruck (QR-Code) oder sein Anfang (Code).
  final String fingerprintPrefix;

  final String secret;

  final List<String> addresses;

  /// Namensraum, nur beim QR-Code eines Geräts bekannt (beim Relay nie).
  final String? app;

  final String? name;

  /// Ob ein Zertifikat mit diesem Fingerabdruck die gesuchte Gegenstelle
  /// ist.
  bool matches(String fingerprint) => fingerprint.startsWith(fingerprintPrefix);

  PairingTarget withAddresses(List<String> more) => PairingTarget._(
        fingerprintPrefix: fingerprintPrefix,
        secret: secret,
        addresses: List.unmodifiable({...addresses, ...more}.toList()),
        app: app,
        name: name,
      );
}

/// Beweis, dass das neue Gerät das Geheimnis kennt. Gebunden an beide
/// Geräte und den Namensraum, damit er nirgends sonst taugt.
List<int> pairingProof({
  required String secret,
  required String inviterFingerprint,
  required String joinerFingerprint,
  required String app,
}) =>
    hmacSha256(
      utf8.encode(base32Normalize(secret)),
      utf8.encode(
          'eversync-pair-v1|$inviterFingerprint|$joinerFingerprint|$app'),
    );

/// Text, den ein Gerät zur Anmeldung signiert.
List<int> sessionMessage(String serverFingerprint, String challenge) =>
    utf8.encode('eversync-session-v1|$serverFingerprint|$challenge');
