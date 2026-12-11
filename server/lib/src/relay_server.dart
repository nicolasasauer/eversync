import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:eversync/eversync.dart';
import 'package:eversync_device/eversync_device.dart';

import 'membership.dart';
import 'rate_limit.dart';

/// Das Relay im Netz: dieselbe Sync-API wie ein Gerät, über TLS mit eigenem
/// Schlüssel. Gekoppelt wird es wie ein Gerät und steht danach mit Rolle
/// `relay` in der Geräteliste.
///
/// - Anmeldung und Kopplung über [PeerGate]. Eine Einladung des Relays gilt
///   für den Namensraum, den das neue Gerät mitbringt; ein neuer
///   Namensraum entsteht bei der ersten Kopplung.
/// - Ein angemeldetes Gerät sieht und schreibt nur seinen Namensraum.
/// - Wer aus der Geräteliste entfernt wird, verliert sofort den Zugang.
final class RelayServer {
  RelayServer._(
    this._server,
    this.relay,
    this.membership,
    this.gate,
    this.name,
    this._addresses,
    this._log,
    this._blobsFor,
  );

  /// Startet das Relay auf [port] (0 = frei wählen).
  ///
  /// [addresses] liefert die Adressen, unter denen das Relay erreichbar ist
  /// (`host:port`, Tailscale zuerst). Ohne Angabe: alle eigenen
  /// IP-Adressen ([localAddresses]).
  static Future<RelayServer> start({
    required RelayStore storage,
    required DeviceIdentity identity,
    required String name,
    Object? bindAddress,
    int port = 0,
    Future<List<String>> Function(int port)? addresses,
    Duration maxDrift = const Duration(minutes: 5),
    int Function()? clock,
    Random? random,
    void Function(String message)? log,
    RateLimiter? deviceLimit,
    RateLimiter? anonymousLimit,
    BlobBackend Function(String app)? blobsFor,
  }) async {
    final context = SecurityContext(withTrustedRoots: false)
      ..useCertificateChainBytes(utf8.encode(identity.certificatePem))
      ..usePrivateKeyBytes(utf8.encode(identity.privateKeyPem));
    final server = await HttpServer.bindSecure(
      bindAddress ?? InternetAddress.anyIPv4,
      port,
      context,
    );
    final addressesOf = addresses ?? localAddresses;
    final deviceId = relayDeviceId(identity);
    late final RelayMembership membership;
    final relay = Relay(
      storage: storage,
      clock: clock,
      maxDrift: maxDrift,
      onAccepted: (stamped) => membership.observe(stamped),
    );
    Future<DeviceRecord> ownRecord() async => DeviceRecord(
          fingerprint: identity.fingerprint,
          certificatePem: identity.certificatePem,
          deviceId: deviceId,
          name: name,
          addresses: await addressesOf(server.port),
          role: relayRole,
        );
    try {
      membership = await RelayMembership.load(
        relay: relay,
        ownRecord: ownRecord,
        deviceId: deviceId,
      );
      // Geänderte Adressen (z. B. neue IP im Heimnetz) gleich verteilen.
      await membership.publishSelf();
    } catch (_) {
      await server.close(force: true);
      rethrow;
    }
    final s = RelayServer._(
      server,
      relay,
      membership,
      PeerGate(
        identity: identity,
        membership: membership,
        clock: clock,
        random: random,
        role: relayRole,
      ),
      name,
      addressesOf,
      log ?? (_) {},
      blobsFor,
    )
      .._deviceLimit = deviceLimit ?? RateLimiter(perMinute: 600, burst: 300)
      .._anonymousLimit =
          anonymousLimit ?? RateLimiter(perMinute: 30, burst: 20);
    server.listen(s._handle, onError: (Object _) {});
    return s;
  }

  /// HLC-Kennung des Relays für eigene Änderungen (Geräteliste).
  static String relayDeviceId(DeviceIdentity identity) =>
      'relay-${identity.fingerprint.substring(0, 10).toLowerCase()}';

  final HttpServer _server;
  final Relay relay;
  final RelayMembership membership;
  final PeerGate gate;
  final String name;
  final Future<List<String>> Function(int port) _addresses;
  final void Function(String message) _log;

  DeviceIdentity get identity => gate.identity;

  int get port => _server.port;

  /// Adressen, unter denen das Relay erreichbar ist.
  Future<List<String>> addresses() => _addresses(port);

  /// Einladung für ein Gerät (QR-Code oder Code), gültig für genau eine
  /// Kopplung und [validFor]. Den Namensraum bringt das Gerät mit.
  Future<PairingInvitation> invite(
      {Duration validFor = const Duration(minutes: 5)}) async {
    await membership.publishSelf();
    final invitation = gate.invite(
      addresses: await addresses(),
      name: name,
      validFor: validFor,
    );
    _log('Einladung erstellt (gültig ${validFor.inMinutes} min)');
    return invitation;
  }

  /// Entfernt ein Gerät aus dem Namensraum [app].
  Future<bool> remove(String app, String fingerprint) async {
    if (fingerprint == identity.fingerprint) {
      throw ArgumentError.value(fingerprint, 'fingerprint', 'das Relay selbst');
    }
    final removed = await membership.remove(app, fingerprint);
    if (removed) _log('Gerät ${_short(fingerprint)} aus "$app" entfernt');
    return removed;
  }

  Future<void> close() => _server.close(force: true);

  late final RateLimiter _deviceLimit;
  late final RateLimiter _anonymousLimit;
  final Map<String, int> _limitLogged = {};

  /// 429 mit `Retry-After`, wenn [limiter] für [key] nichts mehr erlaubt.
  (int, Map<String, Object?>)? _limited(
      HttpRequest request, RateLimiter limiter, String key) {
    final wait = limiter.check(key);
    if (wait == null) return null;
    final seconds = (wait.inMilliseconds / 1000).ceil();
    request.response.headers.set('retry-after', '$seconds');
    // Höchstens eine Meldung je Schlüssel und Minute im Log.
    final now = DateTime.now().millisecondsSinceEpoch;
    if (now - (_limitLogged[key] ?? 0) > 60000) {
      _limitLogged[key] = now;
      if (_limitLogged.length > 1000) _limitLogged.clear();
      _log('Zu viele Anfragen von $key, gebremst');
    }
    return (429, {'error': 'zu viele Anfragen, bitte in $seconds s erneut'});
  }

  String _ipOf(HttpRequest request) =>
      'ip:${request.connectionInfo?.remoteAddress.address ?? '?'}';

  static const Set<String> _gatePaths = {
    '/v1/challenge',
    '/v1/session',
    '/v1/pair',
  };

  Future<void> _handle(HttpRequest request) => respondJson(
        request,
        () async {
          // Anmeldung und Kopplung: je IP-Adresse begrenzt.
          if (_gatePaths.contains(request.uri.path)) {
            final limited = _limited(request, _anonymousLimit, _ipOf(request));
            if (limited != null) return limited;
          }
          final handled = await gate.handle(request);
          if (handled != null) {
            if (request.uri.path == '/v1/pair' && handled.$1 == 200) {
              _log('Gerät gekoppelt');
            }
            return handled;
          }
          final session = await gate.authenticate(request);
          if (session == null) {
            // Falsche Tokens zählen wie Anmeldeversuche.
            return _limited(request, _anonymousLimit, _ipOf(request)) ??
                (401, {'error': 'nicht angemeldet'});
          }
          final limited = _limited(
              request, _deviceLimit, 'Gerät ${_short(session.device)}');
          if (limited != null) return limited;
          // Körper auch bei PUT (Blobs), nie bei GET.
          final body = request.method == 'GET' ? null : await readBody(request);
          final response = await SyncApi(_ScopedBackend(relay, session.app),
                  blobs: _blobsFor?.call(session.app))
              .handle(
            ApiRequest(
              request.method,
              request.uri.path,
              query: request.uri.queryParameters,
              body: body,
            ),
          );
          return (response.status, response.body);
        },
        onError: (e, st) => _log('Fehler: $e'),
      );

  static String _short(String fp) => fp.substring(0, 10);

  /// Blob-Speicher je Namensraum (`null`: keine Blobs).
  final BlobBackend Function(String app)? _blobsFor;
}

/// Das Relay aus Sicht eines angemeldeten Geräts: nur sein Namensraum.
final class _ScopedBackend implements SyncBackend {
  _ScopedBackend(this.relay, this.app);

  final Relay relay;
  final String app;

  @override
  Future<Hello> hello() => relay.hello();

  @override
  Future<PushResult> push(List<Change> changes) {
    if (changes.any((c) => c.app != app)) {
      throw const ProtocolException(403, 'fremder Namensraum');
    }
    return relay.push(changes);
  }

  @override
  Future<PullResult> pull({
    required String app,
    int after = 0,
    int limit = maxBatchSize,
  }) {
    if (app != this.app) {
      throw const ProtocolException(403, 'fremder Namensraum');
    }
    return relay.pull(app: app, after: after, limit: limit);
  }
}
