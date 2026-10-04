import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:eversync/eversync.dart';

import 'base32.dart';
import 'devices.dart';
import 'identity.dart';
import 'pairing.dart';

/// Server auf dem Gerät: dieselbe Sync-API wie das Relay, aber nur für
/// gekoppelte Geräte und immer über TLS.
///
/// - `GET  /v1/challenge` und `POST /v1/session`: Anmeldung. Das Gerät
///   signiert eine frische Challenge mit seinem Schlüssel und bekommt ein
///   kurzlebiges Sitzungs-Token. Kommt ohne Uhrzeit aus, verstellte Uhren
///   stören also nicht.
/// - `POST /v1/pair`: Kopplung mit einer gültigen Einladung.
/// - alles andere unter `/v1/`: Sync-API ([SyncApi] auf [ReplicaPeer]),
///   nur mit gültigem Token eines Geräts, das noch in der Liste steht.
final class DeviceServer {
  DeviceServer._(
    this._server,
    this.replica,
    this.identity,
    this._ownRecord,
    this._clock,
    this._random,
    this.sessionTtl,
  ) : _api = SyncApi(ReplicaPeer(replica));

  static Future<DeviceServer> start({
    required Replica replica,
    required DeviceIdentity identity,
    required Future<DeviceRecord> Function() ownRecord,
    Object? address,
    int port = 0,
    int Function()? clock,
    Random? random,
    Duration sessionTtl = const Duration(hours: 1),
  }) async {
    final context = SecurityContext(withTrustedRoots: false)
      ..useCertificateChainBytes(utf8.encode(identity.certificatePem))
      ..usePrivateKeyBytes(utf8.encode(identity.privateKeyPem));
    final server = await HttpServer.bindSecure(
      address ?? InternetAddress.anyIPv4,
      port,
      context,
    );
    final s = DeviceServer._(
      server,
      replica,
      identity,
      ownRecord,
      clock ?? () => DateTime.now().millisecondsSinceEpoch,
      random ?? Random.secure(),
      sessionTtl,
    );
    server.listen(s._handle, onError: (Object _) {});
    return s;
  }

  final HttpServer _server;
  final Replica replica;
  final DeviceIdentity identity;
  final Future<DeviceRecord> Function() _ownRecord;
  final int Function() _clock;
  final Random _random;
  final Duration sessionTtl;
  final SyncApi _api;

  /// Größter erlaubter Anfragekörper.
  static const int maxBodyBytes = 16 * 1024 * 1024;

  final Map<String, int> _challenges = {};
  final Map<String, ({String device, int expires})> _sessions = {};
  final List<_Invitation> _invitations = [];

  int get port => _server.port;

  /// Lädt ein neues Gerät ein. Gilt für genau ein Gerät und [validFor].
  /// [addresses] sind die Adressen, unter denen dieses Gerät erreichbar ist
  /// (`host:port`), wichtigste zuerst.
  PairingInvitation invite({
    required List<String> addresses,
    required String name,
    Duration validFor = const Duration(minutes: 5),
  }) {
    _pruneInvitations();
    final secret =
        base32Encode(randomBytes(4, _random)).substring(0, secretChars);
    final invitation = PairingInvitation(
      app: replica.schema.app,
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

  Future<void> close() => _server.close(force: true);

  // -------------------------------------------------------------------

  Future<void> _handle(HttpRequest request) async {
    final response = request.response;
    try {
      final (status, body) = await _route(request);
      response.statusCode = status;
      response.headers.contentType = ContentType.json;
      response.write(jsonEncode(body));
    } on ProtocolException catch (e) {
      response.statusCode = e.status;
      response.headers.contentType = ContentType.json;
      response.write(jsonEncode({'error': e.message}));
    } catch (e) {
      response.statusCode = HttpStatus.internalServerError;
      response.headers.contentType = ContentType.json;
      response.write(jsonEncode({'error': 'interner Fehler'}));
    } finally {
      await response.close().catchError((Object _) {});
    }
  }

  Future<(int, Map<String, Object?>)> _route(HttpRequest request) async {
    final path = request.uri.path;
    final method = request.method;
    if (path == '/v1/challenge' && method == 'GET') return _challenge();
    if (path == '/v1/session' && method == 'POST') {
      return _session(await _readJson(request));
    }
    if (path == '/v1/pair' && method == 'POST') {
      return _pair(await _readJson(request));
    }

    final device = await _authenticate(request);
    if (device == null) return (401, {'error': 'nicht angemeldet'});
    final body = method == 'POST' ? await _readBody(request) : null;
    final response = await _api.handle(ApiRequest(
      method,
      path,
      query: request.uri.queryParameters,
      body: body,
    ));
    return (response.status, response.body);
  }

  (int, Map<String, Object?>) _challenge() {
    final now = _clock();
    _challenges.removeWhere((_, expires) => expires < now);
    if (_challenges.length > 1000) _challenges.clear();
    final challenge = base32Encode(randomBytes(20, _random));
    _challenges[challenge] = now + 60000;
    return (200, {'challenge': challenge});
  }

  Future<(int, Map<String, Object?>)> _session(
      Map<String, Object?> json) async {
    final fp = json['device'];
    final challenge = json['challenge'];
    final signature = json['signature'];
    if (fp is! String || challenge is! String || signature is! String) {
      return (400, {'error': 'device, challenge, signature erwartet'});
    }
    final expires = _challenges.remove(challenge);
    if (expires == null || expires < _clock()) {
      return (401, {'error': 'Challenge unbekannt oder abgelaufen'});
    }
    final record = await readDevice(replica, fp);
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
    _sessions[token] = (device: fp, expires: now + sessionTtl.inMilliseconds);
    return (200, {'token': token, 'expiresIn': sessionTtl.inMilliseconds});
  }

  Future<String?> _authenticate(HttpRequest request) async {
    final header = request.headers.value(HttpHeaders.authorizationHeader);
    if (header == null || !header.startsWith('Bearer ')) return null;
    final session = _sessions[header.substring(7)];
    if (session == null || session.expires < _clock()) return null;
    // Ein entferntes Gerät verliert seine Sitzung sofort.
    if (await readDevice(replica, session.device) == null) {
      _sessions.removeWhere((_, s) => s.device == session.device);
      return null;
    }
    return session.device;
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
        app == replica.schema.app &&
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
    await replica.setInternal(
        devicesCollection, joiner.fingerprint, joiner.toFields());
    final own = await _ownRecord();
    await replica.setInternal(
        devicesCollection, own.fingerprint, own.toFields());
    return (200, {'inviter': own.toJson()});
  }

  void _pruneInvitations() {
    final now = _clock();
    _invitations.removeWhere((i) =>
        i.invitation.expiresAt < now || i.failures >= maxPairingAttempts);
  }

  static Future<String> _readBody(HttpRequest request) async {
    final bytes = <int>[];
    await for (final chunk in request) {
      bytes.addAll(chunk);
      if (bytes.length > maxBodyBytes) {
        throw const ProtocolException(413, 'Körper zu groß');
      }
    }
    return utf8.decode(bytes);
  }

  static Future<Map<String, Object?>> _readJson(HttpRequest request) async {
    try {
      final decoded = jsonDecode(await _readBody(request));
      if (decoded is Map<String, Object?>) return decoded;
    } on FormatException {
      // fällt durch
    }
    return const {};
  }
}

final class _Invitation {
  _Invitation(this.invitation);

  final PairingInvitation invitation;
  int failures = 0;
}
