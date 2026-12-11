import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:eversync/eversync.dart';

import 'client.dart' show fallbackHeader;
import 'devices.dart';
import 'identity.dart';
import 'gate.dart';
import 'pairing.dart';

/// Server auf dem Gerät: dieselbe Sync-API wie das Relay, aber nur für
/// gekoppelte Geräte und immer über TLS.
///
/// Anmeldung und Kopplung übernimmt [PeerGate] (`/v1/challenge`,
/// `/v1/session`, `/v1/pair`). Alles andere unter `/v1/` ist die Sync-API
/// ([SyncApi] auf [ReplicaPeer]), nur mit gültigem Token eines Geräts, das
/// noch in der Liste steht.
final class DeviceServer {
  DeviceServer._(this._server, this.replica, this.gate, this._onFallbackPeer,
      this._onPoke, BlobStore? blobs)
      : _api = SyncApi(ReplicaPeer(replica),
            // Ausliefern ja, annehmen nein: Andere Geräte sollen nicht den
            // Speicher dieses Geräts füllen. Hochgeladen wird zum Relay.
            blobs: blobs == null
                ? null
                : StoreBlobBackend(blobs, acceptUploads: false));

  static Future<DeviceServer> start({
    required Replica replica,
    required DeviceIdentity identity,
    required Future<DeviceRecord> Function() ownRecord,
    Object? address,
    int port = 0,
    int Function()? clock,
    Random? random,
    Duration sessionTtl = const Duration(hours: 1),
    void Function(String fingerprint)? onFallbackPeer,
    Future<bool> Function(String fingerprint)? onPoke,
    BlobStore? blobs,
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
      PeerGate(
        identity: identity,
        membership: _ReplicaMembership(replica, ownRecord),
        clock: clock,
        random: random,
        sessionTtl: sessionTtl,
      ),
      onFallbackPeer,
      onPoke,
      blobs,
    );
    server.listen(s._handle, onError: (Object _) {});
    return s;
  }

  final HttpServer _server;
  final Replica replica;

  /// Anmeldung und Kopplung.
  final PeerGate gate;
  final SyncApi _api;
  final void Function(String fingerprint)? _onFallbackPeer;
  final Future<bool> Function(String fingerprint)? _onPoke;

  DeviceIdentity get identity => gate.identity;

  int get port => _server.port;

  /// Lädt ein neues Gerät ein. Gilt für genau ein Gerät und [validFor].
  /// [addresses] sind die Adressen, unter denen dieses Gerät erreichbar ist
  /// (`host:port`), wichtigste zuerst.
  PairingInvitation invite({
    required List<String> addresses,
    required String name,
    Duration validFor = const Duration(minutes: 5),
  }) =>
      gate.invite(
        app: replica.schema.app,
        addresses: addresses,
        name: name,
        validFor: validFor,
      );

  /// Zieht alle offenen Einladungen zurück.
  void cancelInvitations() => gate.cancelInvitations();

  /// Anzahl noch gültiger Einladungen.
  int get openInvitations => gate.openInvitations;

  Future<void> close() => _server.close(force: true);

  Future<void> _handle(HttpRequest request) => respondJson(request, () async {
        final handled = await gate.handle(request);
        if (handled != null) return handled;
        final session = await gate.authenticate(request);
        if (session == null) return (401, {'error': 'nicht angemeldet'});
        // Das Gerät meldet, dass es gerade kein Relay erreicht ([fallbackHeader]).
        if (request.headers.value(fallbackHeader) == '1') {
          _onFallbackPeer?.call(session.device);
        }
        // Hinweis „es gibt Neues“: Die Antwort sagt, ob dieses Gerät ein Relay
        // erreicht. Ohne Rückruf (ältere Version) gilt es als nein.
        if (request.method == 'POST' && request.uri.path == '/v1/poke') {
          return (200, {'relay': await _onPoke?.call(session.device) ?? false});
        }
        final body = request.method == 'GET' ? null : await readBody(request);
        final response = await _api.handle(ApiRequest(
          request.method,
          request.uri.path,
          query: request.uri.queryParameters,
          body: body,
        ));
        return (response.status, response.body);
      });
}

/// Die Geräteliste der eigenen Kopie: genau ein Namensraum.
final class _ReplicaMembership implements Membership {
  _ReplicaMembership(this.replica, this.ownRecord);

  final Replica replica;
  final Future<DeviceRecord> Function() ownRecord;

  @override
  bool acceptsApp(String app) => app == replica.schema.app;

  @override
  Future<DeviceRecord?> member(String app, String fingerprint) async =>
      acceptsApp(app) ? readDevice(replica, fingerprint) : null;

  @override
  Future<DeviceRecord> admit(String app, DeviceRecord joiner) async {
    await writeDeviceIfChanged(replica, joiner);
    final own = await ownRecord();
    await writeDeviceIfChanged(replica, own);
    return own;
  }
}
