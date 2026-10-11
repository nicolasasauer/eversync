import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:eversync/eversync.dart';

import 'base32.dart';
import 'devices.dart';
import 'identity.dart';
import 'pairing.dart';

/// Wer zu einem Namensraum gehört. Das Gerät kennt genau einen (seine
/// Kopie), das Relay beliebig viele.
abstract interface class Membership {
  /// Ob in [app] gekoppelt werden darf.
  bool acceptsApp(String app);

  /// Der Eintrag des Geräts, wenn es im Namensraum [app] gekoppelt ist.
  Future<DeviceRecord?> member(String app, String fingerprint);

  /// Trägt [joiner] nach erfolgreicher Kopplung in die Geräteliste von [app]
  /// ein (samt eigenem Eintrag) und gibt den eigenen Eintrag zurück.
  Future<DeviceRecord> admit(String app, DeviceRecord joiner);
}

/// Ein angemeldetes Gerät.
final class GateSession {
  const GateSession({required this.device, required this.app});

  /// Fingerabdruck des Geräts.
  final String device;

  /// Namensraum, für den die Anmeldung gilt.
  final String app;
}

/// Anmeldung und Kopplung, gemeinsam für den Server auf dem Gerät und das
/// Relay:
///
/// - `GET  /v1/challenge` und `POST /v1/session`: Das Gerät signiert eine
///   frische Challenge mit seinem Schlüssel und bekommt ein kurzlebiges
///   Sitzungs-Token für einen Namensraum. Kommt ohne Uhrzeit aus.
/// - `POST /v1/pair`: Kopplung mit einer gültigen Einladung.
///
/// Jede weitere Anfrage prüft [authenticate]: gültiges Token und Gerät noch
/// in der Geräteliste.
final class PeerGate {
  PeerGate({
    required this.identity,
    required this.membership,
    int Function()? clock,
    Random? random,
    this.sessionTtl = const Duration(hours: 1),
    this.role = deviceRole,
  })  : _clock = clock ?? (() => DateTime.now().millisecondsSinceEpoch),
        _random = random ?? Random.secure();

  final DeviceIdentity identity;
  final Membership membership;
  final Duration sessionTtl;

  /// Rolle dieser Gegenstelle ([deviceRole] oder [relayRole]). Steht in der
  /// Antwort auf `GET /v1/challenge`, damit ein Gerät vor der Kopplung
  /// erkennt, ob es ein Relay vor sich hat.
  final String role;
  final int Function() _clock;
  final Random _random;

  final Map<String, int> _challenges = {};
  final Map<String, ({GateSession session, int expires})> _sessions = {};
  final List<_Invitation> _invitations = [];

  /// Lädt ein neues Gerät ein. Gilt für genau ein Gerät und [validFor].
  /// Ohne [app] wählt das Gerät den Namensraum (Relay).
  PairingInvitation invite({
    String? app,
    required List<String> addresses,
    required String name,
    Duration validFor = const Duration(minutes: 5),
  }) {
    _pruneInvitations();
    final secret =
        base32Encode(randomBytes(4, _random)).substring(0, secretChars);
    final invitation = PairingInvitation(
      app: app,
      fingerprint: identity.fingerprint,
      secret: secret,
      addresses: addresses,
      name: name,
      expiresAt: _clock() + validFor.inMilliseconds,
    );
    _invitations.add(_Invitation(invitation));
    return invitation;
  }

  /// Zieht alle offenen Einladungen zurück.
  void cancelInvitations() => _invitations.clear();

  /// Anzahl noch gültiger Einladungen.
  int get openInvitations {
    _pruneInvitations();
    return _invitations.length;
  }

  /// Beantwortet Anmeldung und Kopplung. `null`, wenn [request] keine
  /// solche Anfrage ist.
  Future<(int, Map<String, Object?>)?> handle(HttpRequest request) async {
    final path = request.uri.path;
    final method = request.method;
    if (path == '/v1/challenge' && method == 'GET') return _challenge();
    if (path == '/v1/session' && method == 'POST') {
      return _session(await readJson(request));
    }
    if (path == '/v1/pair' && method == 'POST') {
      return _pair(await readJson(request));
    }
    return null;
  }

  /// Die Sitzung zum Token der Anfrage, wenn es gültig ist und das Gerät
  /// noch gekoppelt ist.
  Future<GateSession?> authenticate(HttpRequest request) async {
    final header = request.headers.value(HttpHeaders.authorizationHeader);
    if (header == null || !header.startsWith('Bearer ')) return null;
    final entry = _sessions[header.substring(7)];
    if (entry == null || entry.expires < _clock()) return null;
    final session = entry.session;
    // Ein entferntes Gerät verliert seine Sitzung sofort.
    if (await membership.member(session.app, session.device) == null) {
      _sessions.removeWhere((_, s) =>
          s.session.device == session.device && s.session.app == session.app);
      return null;
    }
    return session;
  }

  (int, Map<String, Object?>) _challenge() {
    final now = _clock();
    _challenges.removeWhere((_, expires) => expires < now);
    if (_challenges.length > 1000) _challenges.clear();
    final challenge = base32Encode(randomBytes(20, _random));
    _challenges[challenge] = now + 60000;
    return (200, {'challenge': challenge, 'role': role});
  }

  Future<(int, Map<String, Object?>)> _session(
      Map<String, Object?> json) async {
    final fp = json['device'];
    final app = json['app'];
    final challenge = json['challenge'];
    final signature = json['signature'];
    if (fp is! String ||
        app is! String ||
        challenge is! String ||
        signature is! String) {
      return (400, {'error': 'device, app, challenge, signature erwartet'});
    }
    final expires = _challenges.remove(challenge);
    if (expires == null || expires < _clock()) {
      return (401, {'error': 'Challenge unbekannt oder abgelaufen'});
    }
    final record = await membership.member(app, fp);
    if (record == null || fp == identity.fingerprint) {
      return (401, {'error': 'Gerät nicht gekoppelt'});
    }
    if (!DeviceIdentity.verifySignature(record.certificatePem,
        sessionMessage(identity.fingerprint, challenge), signature)) {
      return (401, {'error': 'Signatur ungültig'});
    }
    final now = _clock();
    _sessions.removeWhere((_, s) => s.expires < now);
    final token = base32Encode(randomBytes(32, _random));
    _sessions[token] = (
      session: GateSession(device: fp, app: app),
      expires: now + sessionTtl.inMilliseconds,
    );
    return (200, {'token': token, 'expiresIn': sessionTtl.inMilliseconds});
  }

  Future<(int, Map<String, Object?>)> _pair(Map<String, Object?> json) async {
    _pruneInvitations();
    final app = json['app'];
    final joinerJson = json['joiner'];
    final proof = json['proof'];
    final signature = json['signature'];
    if (app is! String ||
        joinerJson is! Map<String, Object?> ||
        proof is! String ||
        signature is! String) {
      return (400, {'error': 'app, joiner, proof, signature erwartet'});
    }
    final DeviceRecord joiner;
    try {
      joiner = DeviceRecord.fromJson(joinerJson);
    } on FormatException {
      return (400, {'error': 'Geräteeintrag ungültig'});
    }
    final List<int> proofBytes;
    try {
      proofBytes = base64Decode(proof);
    } on FormatException {
      return (400, {'error': 'proof ungültig'});
    }
    // Welche Einladung passt? Das Geheimnis wird nie übertragen, nur der
    // daraus berechnete Beweis.
    _Invitation? match;
    for (final inv in _invitations) {
      final expected = pairingProof(
        secret: inv.invitation.secret,
        inviterFingerprint: identity.fingerprint,
        joinerFingerprint: joiner.fingerprint,
        app: app,
      );
      if (constantTimeEquals(expected, proofBytes)) match = inv;
    }
    final valid = match != null &&
        (match.invitation.app == null || match.invitation.app == app) &&
        membership.acceptsApp(app) &&
        joiner.fingerprint != identity.fingerprint &&
        DeviceIdentity.verifySignature(
            joiner.certificatePem, proofBytes, signature);
    if (!valid) {
      // Fehlversuche zählen für alle offenen Einladungen, weil unklar ist,
      // welche gemeint war.
      for (final inv in _invitations) {
        inv.failures++;
      }
      _pruneInvitations();
      return (403, {'error': 'Kopplung abgelehnt'});
    }
    _invitations.remove(match);
    final own = await membership.admit(app, joiner);
    return (200, {'inviter': own.toJson()});
  }

  void _pruneInvitations() {
    final now = _clock();
    _invitations.removeWhere((i) =>
        i.invitation.expiresAt < now || i.failures >= maxPairingAttempts);
  }
}

final class _Invitation {
  _Invitation(this.invitation);

  final PairingInvitation invitation;
  int failures = 0;
}

/// Größter erlaubter Anfragekörper.
const int maxBodyBytes = 16 * 1024 * 1024;

/// Liest den Körper einer Anfrage (höchstens [maxBodyBytes]).
Future<String> readBody(HttpRequest request) async {
  final bytes = <int>[];
  await for (final chunk in request) {
    bytes.addAll(chunk);
    if (bytes.length > maxBodyBytes) {
      throw const ProtocolException(413, 'Körper zu groß');
    }
  }
  return utf8.decode(bytes);
}

/// Liest einen JSON-Körper; ungültiges JSON ergibt eine leere Map.
Future<Map<String, Object?>> readJson(HttpRequest request) async {
  try {
    final decoded = jsonDecode(await readBody(request));
    if (decoded is Map<String, Object?>) return decoded;
  } on FormatException {
    // fällt durch
  }
  return const {};
}

/// Schreibt eine JSON-Antwort und schließt sie.
Future<void> respondJson(
    HttpRequest request, Future<(int, Map<String, Object?>)> Function() body,
    {void Function(Object error, StackTrace stack)? onError}) async {
  final response = request.response;
  try {
    final (status, json) = await body();
    response.statusCode = status;
    response.headers.contentType = ContentType.json;
    response.write(jsonEncode(json));
  } on ProtocolException catch (e) {
    response.statusCode = e.status;
    response.headers.contentType = ContentType.json;
    response.write(jsonEncode({'error': e.message}));
  } catch (e, st) {
    onError?.call(e, st);
    response.statusCode = HttpStatus.internalServerError;
    response.headers.contentType = ContentType.json;
    response.write(jsonEncode({'error': 'interner Fehler'}));
  } finally {
    await response.close().catchError((Object _) {});
  }
}
