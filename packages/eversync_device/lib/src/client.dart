import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:eversync/eversync.dart';

import 'devices.dart';
import 'identity.dart';
import 'pairing.dart';

/// Kopfzeile, mit der ein Gerät einer Gegenstelle mitteilt, dass es gerade
/// kein Relay erreicht und deshalb direkt synchronisiert. Die Gegenstelle
/// nimmt es dann auch in ihre eigenen Runden auf, solange es sich meldet.
const String fallbackHeader = 'x-eversync-fallback';

/// Die Kopplung wurde abgelehnt, weil schon ein anderes Relay gekoppelt ist
/// (vorerst höchstens eines je Verbund, siehe [activeRelayOf]). Das
/// vorhandene muss zuerst entfernt werden.
final class RelayAlreadyPaired implements Exception {
  const RelayAlreadyPaired(this.existing);

  /// Name des bereits gekoppelten Relays.
  final String existing;

  @override
  String toString() => 'RelayAlreadyPaired: Es ist schon ein Relay '
      'gekoppelt ($existing). Erst entfernen, dann das neue koppeln.';
}

/// Die Gegenstelle ist unter keiner Adresse erreichbar (oder keine passt
/// zum erwarteten Fingerabdruck).
final class PeerUnreachable implements Exception {
  const PeerUnreachable(this.message);

  final String message;

  @override
  String toString() => 'PeerUnreachable: $message';
}

/// Ein HTTPS-Aufruf an eine Gegenstelle, deren Zertifikat am Fingerabdruck
/// erkannt wird (keine Zertifizierungsstelle). Probiert die Adressen der
/// Reihe nach.
final class _PinnedHttp {
  _PinnedHttp(
    this._accept, {
    Duration connectionTimeout = const Duration(seconds: 5),
    this.timeout = const Duration(seconds: 15),
  }) {
    _client = HttpClient(context: SecurityContext(withTrustedRoots: false))
      ..connectionTimeout = connectionTimeout
      ..badCertificateCallback = (cert, host, port) {
        final fp = DeviceIdentity.fingerprintOfDer(cert.der);
        if (_accept(fp)) {
          _lastFingerprint = fp;
          return true;
        }
        return false;
      };
  }

  final bool Function(String fingerprint) _accept;

  /// Höchstzeit je Schritt einer Anfrage (Aufbau, Antwortkopf, Inhalt).
  final Duration timeout;
  late final HttpClient _client;
  String? _lastFingerprint;

  /// Fingerabdruck der Gegenstelle bei der letzten erfolgreichen Verbindung.
  String? get lastFingerprint => _lastFingerprint;

  Future<(int, Map<String, Object?>)> send(
    String address,
    String method,
    String path, {
    Map<String, String>? query,
    Object? body,
    String? token,
    Map<String, String>? headers,
  }) async {
    try {
      return await _sendOnce(address, method, path,
          query: query, body: body, token: token, headers: headers);
    } on HttpException {
      // Meist eine gehaltene Verbindung, die die Gegenstelle inzwischen
      // geschlossen hat (z. B. nach einem Neustart). Einmal mit frischer
      // Verbindung wiederholen. Sync-Anfragen sind idempotent; eine schon
      // angekommene Kopplung würde beim zweiten Mal nur abgelehnt.
      return _sendOnce(address, method, path,
          query: query, body: body, token: token, headers: headers);
    }
  }

  Future<(int, Map<String, Object?>)> _sendOnce(
    String address,
    String method,
    String path, {
    Map<String, String>? query,
    Object? body,
    String? token,
    Map<String, String>? headers,
  }) async {
    final uri = Uri.parse('https://$address').replace(
      path: path,
      queryParameters: query,
    );
    final request = await _client.openUrl(method, uri).timeout(timeout);
    if (token != null) {
      request.headers.set(HttpHeaders.authorizationHeader, 'Bearer $token');
    }
    headers?.forEach(request.headers.set);
    if (body != null) {
      request.headers.contentType = ContentType.json;
      request.write(jsonEncode(body));
    }
    final response = await request.close().timeout(timeout);
    final text = await response.transform(utf8.decoder).join().timeout(timeout);
    Object? decoded;
    try {
      decoded = jsonDecode(text);
    } on FormatException {
      decoded = null;
    }
    return (
      response.statusCode,
      decoded is Map<String, Object?> ? decoded : <String, Object?>{},
    );
  }

  void close() => _client.close(force: true);

  static bool isNetworkError(Object e) =>
      e is SocketException ||
      e is HandshakeException ||
      e is TlsException ||
      e is TimeoutException ||
      e is HttpException;
}

/// Transport zu einem gekoppelten Gerät: TLS mit geprüftem Fingerabdruck,
/// Anmeldung per signierter Challenge, Adressen nach letztem Erfolg.
final class DeviceTransport implements SyncTransport {
  DeviceTransport({
    required this.identity,
    required this.peerFingerprint,
    required this.app,
    required Future<List<String>> Function() addresses,
    void Function(String address)? onReachable,
  })  : _addresses = addresses,
        _onReachable = onReachable {
    _http = _PinnedHttp((fp) => fp == peerFingerprint);
  }

  final DeviceIdentity identity;
  final String peerFingerprint;

  /// Namensraum, für den sich dieses Gerät anmeldet.
  final String app;
  final Future<List<String>> Function() _addresses;
  final void Function(String address)? _onReachable;
  late final _PinnedHttp _http;

  /// Ob die Anfragen mitteilen, dass dieses Gerät gerade kein Relay erreicht
  /// ([fallbackHeader]). Setzt das [DeviceMesh] je Runde.
  bool announceFallback = false;
  String? _token;
  String? _lastAddress;

  @override
  Future<Hello> hello() async =>
      Hello.fromJson(await _call('GET', '/v1/hello'));

  @override
  Future<PushResult> push(List<Change> changes) async =>
      PushResult.fromJson(await _call('POST', '/v1/changes', body: {
        'changes': [for (final c in changes) c.toJson()]
      }));

  @override
  Future<PullResult> pull({
    required String app,
    required int after,
    int limit = maxBatchSize,
  }) async =>
      PullResult.fromJson(await _call('GET', '/v1/changes', query: {
        'app': app,
        'after': '$after',
        'limit': '$limit',
      }));

  /// Eine beliebige angemeldete Anfrage (z. B. für `BlobClient`).
  Future<Map<String, Object?>> request(String method, String path,
          {Object? body}) =>
      _call(method, path, body: body);

  void close() => _http.close();

  /// Teilt der Gegenstelle mit, dass es bei dieser Neues gibt
  /// (`POST /v1/poke`, ohne Daten). Die Antwort sagt, ob die Gegenstelle ein
  /// Relay erreicht (`true`) und sich selbst dort bedient, oder nicht
  /// (`false`) und direkt versorgt werden muss. `null`, wenn sie nicht
  /// antwortet oder den Hinweis nicht versteht (ältere Version); wirft nie.
  Future<bool?> poke({Duration timeout = const Duration(seconds: 3)}) async {
    try {
      final json = await _call('POST', '/v1/poke', body: const {})
          .timeout(timeout, onTimeout: () => const <String, Object?>{});
      final relay = json['relay'];
      return relay is bool ? relay : null;
    } catch (_) {
      return null;
    }
  }

  /// Ob die Gegenstelle innerhalb von [timeout] unter mindestens einer
  /// bekannten Adresse antwortet. Fragt `GET /v1/challenge` (ohne Anmeldung)
  /// an allen Adressen gleichzeitig; das Zertifikat muss zum Fingerabdruck
  /// passen. Wirft nie. Die Prüfung ändert weder Sitzung noch Adress-Merker.
  Future<bool> isReachable(
      {Duration timeout = const Duration(seconds: 3)}) async {
    final probe = _PinnedHttp(
      (fp) => fp == peerFingerprint,
      connectionTimeout: timeout,
      timeout: timeout,
    );
    try {
      final addresses = await _addresses();
      if (addresses.isEmpty) return false;
      final result = Completer<bool>();
      var open = addresses.length;
      void finished(bool ok) {
        if (ok && !result.isCompleted) result.complete(true);
        if (--open == 0 && !result.isCompleted) result.complete(false);
      }

      for (final address in addresses) {
        unawaited(probe.send(address, 'GET', '/v1/challenge').then(
              (r) => finished(r.$1 == 200),
              onError: (Object _) => finished(false),
            ));
      }
      return await result.future.timeout(timeout, onTimeout: () => false);
    } catch (_) {
      return false;
    } finally {
      probe.close();
    }
  }

  Future<Map<String, Object?>> _call(
    String method,
    String path, {
    Map<String, String>? query,
    Object? body,
  }) async {
    for (var attempt = 0; attempt < 2; attempt++) {
      final token = _token ??= await _login();
      final (status, json) = await _send(method, path,
          query: query,
          body: body,
          token: token,
          headers: announceFallback ? const {fallbackHeader: '1'} : null);
      if (status == 401) {
        _token = null;
        continue;
      }
      if (status < 200 || status >= 300) {
        throw ProtocolException(status, json['error']?.toString() ?? 'Fehler');
      }
      return json;
    }
    throw const ProtocolException(401, 'Anmeldung abgelehnt');
  }

  Future<String> _login() async {
    final (s1, challenge) = await _send('GET', '/v1/challenge');
    final c = challenge['challenge'];
    if (s1 != 200 || c is! String) {
      throw ProtocolException(s1, 'keine Challenge');
    }
    final (s2, session) = await _send('POST', '/v1/session', body: {
      'device': identity.fingerprint,
      'app': app,
      'challenge': c,
      'signature': identity.sign(sessionMessage(peerFingerprint, c)),
    });
    final token = session['token'];
    if (s2 != 200 || token is! String) {
      throw ProtocolException(
          s2, session['error']?.toString() ?? 'Anmeldung abgelehnt');
    }
    return token;
  }

  /// Probiert die zuletzt erfolgreiche Adresse zuerst, dann die übrigen.
  Future<(int, Map<String, Object?>)> _send(
    String method,
    String path, {
    Map<String, String>? query,
    Object? body,
    String? token,
    Map<String, String>? headers,
  }) async {
    final known = await _addresses();
    final ordered = [
      if (_lastAddress != null) _lastAddress!,
      ...known.where((a) => a != _lastAddress),
    ];
    if (ordered.isEmpty) throw const PeerUnreachable('keine Adresse bekannt');
    Object? lastError;
    for (final address in ordered) {
      try {
        final result = await _http.send(address, method, path,
            query: query, body: body, token: token, headers: headers);
        if (_lastAddress != address) {
          _lastAddress = address;
          _onReachable?.call(address);
        }
        return result;
      } catch (e) {
        if (!_PinnedHttp.isNetworkError(e)) rethrow;
        lastError = e;
      }
    }
    throw PeerUnreachable('$peerFingerprint: $lastError');
  }
}

/// Ergebnis einer Kopplung aus Sicht des neuen Geräts.
final class PairingResult {
  const PairingResult(this.inviter, this.address);

  /// Das einladende Gerät (mit geprüftem Fingerabdruck).
  final DeviceRecord inviter;

  /// Die Adresse, unter der es erreicht wurde.
  final String address;
}

/// Koppelt dieses Gerät mit dem einladenden. Probiert alle Adressen des
/// Ziels; nur ein Gerät, dessen Fingerabdruck zum QR-Code bzw. Code passt,
/// bekommt die Anfrage überhaupt zu sehen.
///
/// Ist [existingRelay] gesetzt und meldet das Ziel die Rolle `relay` (bei
/// einem anderen Fingerabdruck), bricht die Kopplung vor der Anfrage mit
/// [RelayAlreadyPaired] ab.
Future<PairingResult> pairWith({
  required PairingTarget target,
  required DeviceIdentity identity,
  required DeviceRecord own,
  required String app,
  DeviceRecord? existingRelay,
}) async {
  if (target.app != null && target.app != app) {
    throw ArgumentError.value(
        target.app, 'target', 'Einladung gilt für einen anderen Namensraum');
  }
  if (target.addresses.isEmpty) {
    throw const PeerUnreachable('keine Adresse für die Kopplung');
  }
  final http = _PinnedHttp(target.matches);
  try {
    Object? lastError;
    for (final address in target.addresses) {
      try {
        // Erst verbinden, um den vollständigen Fingerabdruck zu erfahren
        // (beim Code ist nur der Anfang bekannt). Der Beweis wird daran
        // gebunden.
        final (probe, challenge) =
            await http.send(address, 'GET', '/v1/challenge');
        final inviterFp = http.lastFingerprint;
        if (probe != 200 || inviterFp == null) continue;
        // Ein zweites Relay gar nicht erst ansprechen, damit es keinen
        // Eintrag für dieses Gerät anlegt.
        if (existingRelay != null &&
            challenge['role'] == relayRole &&
            inviterFp != existingRelay.fingerprint) {
          throw RelayAlreadyPaired(existingRelay.name);
        }
        final proof = pairingProof(
          secret: target.secret,
          inviterFingerprint: inviterFp,
          joinerFingerprint: identity.fingerprint,
          app: app,
        );
        final (status, json) =
            await http.send(address, 'POST', '/v1/pair', body: {
          'app': app,
          'joiner': own.toJson(),
          'proof': base64Encode(proof),
          'signature': identity.sign(proof),
        });
        if (status != 200) {
          throw ProtocolException(
              status, json['error']?.toString() ?? 'Kopplung abgelehnt');
        }
        final inviterJson = json['inviter'];
        if (inviterJson is! Map<String, Object?>) {
          throw const ProtocolException(200, 'Antwort ohne Gerät');
        }
        final inviter = DeviceRecord.fromJson(inviterJson);
        if (inviter.fingerprint != inviterFp) {
          throw const ProtocolException(
              200, 'Gerät passt nicht zur Verbindung');
        }
        return PairingResult(inviter, address);
      } catch (e) {
        if (!_PinnedHttp.isNetworkError(e)) rethrow;
        lastError = e;
      }
    }
    throw PeerUnreachable('Gegenstelle nicht erreichbar: $lastError');
  } finally {
    http.close();
  }
}
