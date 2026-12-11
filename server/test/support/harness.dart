import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:eversync/eversync.dart';
import 'package:eversync_device/eversync_device.dart';
import 'package:eversync_server/eversync_server.dart';
import 'package:eversync_sqlite/eversync_sqlite.dart';

SyncSchema schemaFor(String app) =>
    SyncSchema(app: app, version: 1, collections: {
      'lectures': Collection(fields: {
        'name': const Field.lww(),
        'ects': const Field.lww(),
      }),
    });

const String bachelor = 'studiplan/bachelor';

/// Identitäten sind teuer (Schlüsselerzeugung); für Tests einmal pro Name.
final Map<String, DeviceIdentity> _identities = {};
DeviceIdentity identityFor(String name) =>
    _identities.putIfAbsent(name, () => DeviceIdentity.generate(name: name));

Directory tempDir() => Directory.systemTemp.createTempSync('eversync_server_');

/// Ein Gerät mit eigener Kopie und laufendem Mesh auf Loopback.
final class Node {
  Node._(this.name, this.replica, this.mesh);

  static Future<Node> start(
    String name, {
    String app = bachelor,
    Duration probeTimeout = const Duration(milliseconds: 500),
    Duration silentPeerProbe = const Duration(days: 1),
    BlobStore? blobs,
  }) async {
    final replica = await Replica.open(
      schema: schemaFor(app),
      deviceId: name,
      store: MemoryStore(),
      random: Random(name.hashCode),
    );
    final mesh = await DeviceMesh.start(
      replica: replica,
      identity: identityFor(name),
      name: name,
      bindAddress: InternetAddress.loopbackIPv4,
      addresses: (port) async => ['127.0.0.1:$port'],
      probeTimeout: probeTimeout,
      silentPeerProbe: silentPeerProbe,
      blobs: blobs,
    );
    return Node._(name, replica, mesh);
  }

  final String name;
  final Replica replica;
  final DeviceMesh mesh;

  String get fingerprint => mesh.identity.fingerprint;

  Future<Map<String, Object?>?> lecture(String id) async =>
      (await replica.get('lectures', id))?.values;

  Future<Set<String>> peerNames() async =>
      {for (final p in await mesh.peers()) p.name};

  Future<void> close() => mesh.close();
}

/// Ein Relay mit SQLite-Datei in einem eigenen Verzeichnis, neu startbar.
final class TestRelay {
  TestRelay._(this.dir, this.identity);

  static Future<TestRelay> start({String name = 'pi'}) async {
    final r = TestRelay._(tempDir(), identityFor('relay-$name'));
    await r.restart();
    return r;
  }

  final Directory dir;
  final DeviceIdentity identity;
  SqliteRelayStore? _store;
  RelayServer? _server;
  int _port = 0;

  RelayServer get server => _server!;
  String get fingerprint => identity.fingerprint;
  int get port => server.port;

  /// (Neu-)Start auf derselben Datei.
  Future<void> restart() async {
    await _stop();
    _store = SqliteRelayStore.open('${dir.path}/relay.db');
    _server = await RelayServer.start(
      storage: _store!,
      identity: identity,
      name: 'Raspberry Pi',
      bindAddress: InternetAddress.loopbackIPv4,
      // Nach einem Neustart derselbe Port, wie im Betrieb.
      port: _port,
      addresses: (port) async => ['127.0.0.1:$port'],
    );
    _port = _server!.port;
  }

  /// Hält das Relay an (Daten bleiben); [restart] startet es wieder.
  Future<void> stop() => _stop();

  Future<void> _stop() async {
    await _server?.close();
    await _store?.close();
    _server = null;
    _store = null;
  }

  Future<void> close() async {
    await _stop();
    dir.deleteSync(recursive: true);
  }
}

/// Eine HTTPS-Anfrage ohne Zertifikatsprüfung (für Angriffe in Tests).
Future<(int, Map<String, Object?>)> raw(int port, String method, String path,
    {Object? body, String? token, Map<String, String>? query}) async {
  final client = HttpClient()..badCertificateCallback = (c, h, p) => true;
  try {
    final request = await client.openUrl(
        method,
        Uri.parse('https://127.0.0.1:$port$path')
            .replace(queryParameters: query));
    if (token != null) {
      request.headers.set(HttpHeaders.authorizationHeader, 'Bearer $token');
    }
    if (body != null) request.write(jsonEncode(body));
    final response = await request.close();
    final text = await response.transform(utf8.decoder).join();
    final decoded = text.isEmpty ? null : jsonDecode(text);
    return (
      response.statusCode,
      decoded is Map<String, Object?> ? decoded : <String, Object?>{},
    );
  } finally {
    client.close(force: true);
  }
}

/// Meldet [identity] am Relay für [app] an und gibt Status und Token zurück.
Future<(int, String?)> login(
    int port, DeviceIdentity identity, String serverFp, String app) async {
  final (_, ch) = await raw(port, 'GET', '/v1/challenge');
  final challenge = ch['challenge']! as String;
  final (status, json) = await raw(port, 'POST', '/v1/session', body: {
    'device': identity.fingerprint,
    'app': app,
    'challenge': challenge,
    'signature':
        identity.sign(utf8.encode('eversync-session-v1|$serverFp|$challenge')),
  });
  return (status, json['token'] as String?);
}
