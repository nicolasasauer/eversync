import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:basic_utils/basic_utils.dart';
import 'package:pointycastle/asn1.dart';
import 'package:pointycastle/export.dart' show HMac, KeyParameter, SHA256Digest;

import 'base32.dart';

/// Die Identität eines Geräts: Schlüsselpaar (ECDSA P-256) und selbst
/// signiertes Zertifikat. Der private Schlüssel verlässt das Gerät nie.
///
/// Der Fingerabdruck ist SHA-256 über das Zertifikat (DER), als
/// Crockford-Base32. Er ist die Geräteidentität: Wer ihn kennt, kann die
/// Gegenstelle beim TLS-Aufbau prüfen.
final class DeviceIdentity {
  DeviceIdentity._(this.certificatePem, this.privateKeyPem, this._privateKey)
      : fingerprint = fingerprintOfPem(certificatePem);

  /// Erzeugt eine neue Identität. [name] landet nur im Zertifikat und dient
  /// der Lesbarkeit.
  factory DeviceIdentity.generate({String name = 'eversync'}) {
    final pair = CryptoUtils.generateEcKeyPair(curve: 'prime256v1');
    final privateKey = pair.privateKey as ECPrivateKey;
    final publicKey = pair.publicKey as ECPublicKey;
    final csr = X509Utils.generateEccCsrPem(
        {'CN': _sanitize(name)}, privateKey, publicKey);
    // Gültigkeit spielt keine Rolle (es zählt der Fingerabdruck), sie soll
    // aber stimmig sein. Höchstens bis 2049: Danach kann das Zeitformat im
    // Zertifikat (UTCTime) das Jahr nicht mehr darstellen, und es läuft über.
    final days = DateTime.utc(2049, 12, 31).difference(DateTime.now()).inDays;
    final cert = X509Utils.generateSelfSignedCertificate(
        privateKey, csr, days.clamp(1, 20 * 365));
    return DeviceIdentity._(
        cert, CryptoUtils.encodeEcPrivateKeyToPem(privateKey), privateKey);
  }

  /// Liest eine mit [toJson] gespeicherte Identität.
  factory DeviceIdentity.fromJson(Map<String, Object?> json) {
    final cert = json['certificate'];
    final key = json['privateKey'];
    if (cert is! String || key is! String) {
      throw const FormatException('Identität unvollständig');
    }
    final privateKey = CryptoUtils.ecPrivateKeyFromPem(key);
    final identity = DeviceIdentity._(cert, key, privateKey);
    // Gehören Schlüssel und Zertifikat zusammen?
    final probe = utf8.encode('eversync-identity-check');
    if (!verifySignature(cert, probe, identity.sign(probe))) {
      throw const FormatException('Schlüssel passt nicht zum Zertifikat');
    }
    return identity;
  }

  /// Zertifikat (PEM), wird an andere Geräte weitergegeben.
  final String certificatePem;

  /// Privater Schlüssel (PEM). Nur im sicheren Speicher ablegen.
  final String privateKeyPem;

  /// Fingerabdruck des Zertifikats (52 Zeichen Crockford-Base32).
  final String fingerprint;

  final ECPrivateKey _privateKey;

  /// Zum Speichern (enthält den privaten Schlüssel!).
  Map<String, Object?> toJson() =>
      {'certificate': certificatePem, 'privateKey': privateKeyPem};

  /// Signiert [data] (ECDSA mit SHA-256), Ergebnis Base64 (DER).
  String sign(List<int> data) => CryptoUtils.ecSignatureToBase64(
      CryptoUtils.ecSign(_privateKey, Uint8List.fromList(data),
          algorithmName: 'SHA-256/ECDSA'));

  /// Prüft eine mit [sign] erzeugte Signatur gegen das Zertifikat.
  static bool verifySignature(
      String certificatePem, List<int> data, String signature) {
    try {
      return CryptoUtils.ecVerify(
        publicKeyOfPem(certificatePem),
        Uint8List.fromList(data),
        CryptoUtils.ecSignatureFromBase64(signature),
        algorithm: 'SHA-256/ECDSA',
      );
    } catch (_) {
      return false;
    }
  }

  /// Fingerabdruck eines Zertifikats in DER-Form (wie es TLS liefert).
  static String fingerprintOfDer(List<int> der) => base32Encode(sha256(der));

  /// Fingerabdruck eines Zertifikats in PEM-Form.
  static String fingerprintOfPem(String pem) =>
      fingerprintOfDer(CryptoUtils.getBytesFromPEMString(pem));

  /// Der öffentliche Schlüssel aus einem Zertifikat.
  static ECPublicKey publicKeyOfPem(String pem) {
    final der = CryptoUtils.getBytesFromPEMString(pem);
    final cert = ASN1Parser(der).nextObject() as ASN1Sequence;
    final tbs = cert.elements![0] as ASN1Sequence;
    // Mit expliziter Version ([0]) liegt SubjectPublicKeyInfo an Stelle 6,
    // sonst an Stelle 5.
    final first = tbs.elements![0];
    final hasVersion = first.tag == 0xa0;
    final spki = tbs.elements![hasVersion ? 6 : 5] as ASN1Sequence;
    return CryptoUtils.ecPublicKeyFromDerBytes(spki.encode());
  }

  static String _sanitize(String name) {
    final cleaned = name.replaceAll(RegExp(r'[^A-Za-z0-9 ._-]'), '').trim();
    return cleaned.isEmpty ? 'eversync' : cleaned;
  }
}

/// SHA-256.
Uint8List sha256(List<int> data) =>
    CryptoUtils.getHashPlain(Uint8List.fromList(data));

/// HMAC-SHA-256.
Uint8List hmacSha256(List<int> key, List<int> data) {
  final mac = HMac(SHA256Digest(), 64)
    ..init(KeyParameter(Uint8List.fromList(key)));
  return mac.process(Uint8List.fromList(data));
}

/// Vergleich in konstanter Zeit.
bool constantTimeEquals(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  var diff = 0;
  for (var i = 0; i < a.length; i++) {
    diff |= a[i] ^ b[i];
  }
  return diff == 0;
}

/// Kryptografisch sichere Zufallsbytes.
Uint8List randomBytes(int length, [Random? random]) {
  final r = random ?? Random.secure();
  return Uint8List.fromList([for (var i = 0; i < length; i++) r.nextInt(256)]);
}
