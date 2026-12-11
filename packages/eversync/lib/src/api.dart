import 'dart:convert';

import 'blob.dart';
import 'blob_transfer.dart';
import 'change.dart';
import 'protocol.dart';

import 'relay.dart';

/// Eine HTTP-Anfrage ohne Socket.
final class ApiRequest {
  const ApiRequest(this.method, this.path, {this.query = const {}, this.body});

  final String method;
  final String path;
  final Map<String, String> query;
  final String? body;
}

/// Eine HTTP-Antwort ohne Socket. [body] ist JSON.
final class ApiResponse {
  const ApiResponse(this.status, this.body);

  final int status;
  final Map<String, Object?> body;

  String get bodyText => jsonEncode(body);
}

/// Routing des Sync-Protokolls auf ein [SyncBackend] (ein [Relay] oder ein
/// Gerät als [ReplicaPeer]), ohne Socket und damit ohne Netzwerk testbar
/// (wie `SyncApi` in focus-flow). Ein HTTP-Server muss nur Anfragen in
/// [ApiRequest] übersetzen und [ApiResponse] zurückschreiben.
///
/// ```
/// GET  /v1/hello
/// POST /v1/changes              {changes: [...]}
/// GET  /v1/changes?app=…&after=<seq>&limit=500
/// GET  /v1/blobs/<hash>              Manifest (mit [blobs])
/// PUT  /v1/blobs/<hash>              Übertragung beginnen → {missing}
/// GET  /v1/blobs/<hash>/<block>      {data: base64}
/// PUT  /v1/blobs/<hash>/<block>      {data: base64} → {missing, complete}
/// ```
final class SyncApi {
  SyncApi(this.backend, {this.blobs, this.maxBodyBytes = 16 * 1024 * 1024});

  final SyncBackend backend;

  /// Blobs; ohne sie antwortet `/v1/blobs/…` mit 404 und `hello` meldet
  /// die Fähigkeit [capabilityBlobs] nicht.
  final BlobBackend? blobs;

  static final RegExp _blobPath =
      RegExp(r'^/v1/blobs/([^/]+)(?:/([0-9]{1,9}))?$');

  /// Größter erlaubter Anfragekörper.
  final int maxBodyBytes;

  Future<ApiResponse> handle(ApiRequest request) async {
    try {
      return switch ((request.method, request.path)) {
        ('GET', '/v1/hello') => ApiResponse(200, (await _hello()).toJson()),
        ('POST', '/v1/changes') => await _push(request),
        ('GET', '/v1/changes') => await _pull(request),
        (_, '/v1/hello' || '/v1/changes') =>
          _error(405, 'Methode nicht erlaubt'),
        (_, final String path) when _blobPath.hasMatch(path) =>
          await _blob(request, _blobPath.firstMatch(path)!),
        _ => _error(404, 'unbekannter Pfad'),
      };
    } on ProtocolException catch (e) {
      return _error(e.status, e.message);
    } on FormatException catch (e) {
      return _error(400, e.message);
    }
  }

  Future<ApiResponse> _push(ApiRequest request) async {
    final body = request.body;
    if (body == null) return _error(400, 'Körper fehlt');
    if (utf8.encode(body).length > maxBodyBytes) {
      return _error(413, 'Körper zu groß');
    }
    final json = jsonDecode(body);
    if (json is! Map<String, Object?> || json['changes'] is! List<Object?>) {
      return _error(400, '{changes: [...]} erwartet');
    }
    final raw = json['changes']! as List<Object?>;
    if (raw.length > maxBatchSize) {
      return _error(413, 'mehr als $maxBatchSize Änderungen');
    }
    // Einzelne kaputte Änderungen werden abgelehnt, der Rest angenommen.
    final valid = <Change>[];
    final rejected = <Rejection>[];
    for (final item in raw) {
      try {
        if (item is! Map<String, Object?>) {
          throw const FormatException('kein Objekt');
        }
        valid.add(Change.fromJson(item));
      } on FormatException catch (e) {
        final id =
            item is Map && item['id'] is String ? item['id'] as String : null;
        rejected.add(Rejection(id, 'ungültig: ${e.message}'));
      }
    }
    final result = await backend.push(valid);
    return ApiResponse(
      200,
      PushResult(
        accepted: result.accepted,
        duplicate: result.duplicate,
        rejected: [...rejected, ...result.rejected],
      ).toJson(),
    );
  }

  Future<Hello> _hello() async {
    final h = await backend.hello();
    if (blobs == null) return h;
    return Hello(
      serverId: h.serverId,
      protocol: h.protocol,
      time: h.time,
      maxDrift: h.maxDrift,
      role: h.role,
      device: h.device,
      capabilities: {...h.capabilities, capabilityBlobs},
    );
  }

  Future<ApiResponse> _blob(ApiRequest request, RegExpMatch match) async {
    final b = blobs;
    if (b == null) return _error(404, 'Blobs werden nicht unterstützt');
    final hash = match[1]!;
    if (!isValidBlobHash(hash)) return _error(400, 'ungültiger Hash');
    final index = match[2] == null ? null : int.parse(match[2]!);
    Map<String, Object?> body() {
      final text = request.body;
      if (text == null) throw const FormatException('Körper fehlt');
      if (utf8.encode(text).length > maxBodyBytes) {
        throw const ProtocolException(413, 'Körper zu groß');
      }
      final json = jsonDecode(text);
      if (json is! Map<String, Object?>) {
        throw const FormatException('Objekt erwartet');
      }
      return json;
    }

    switch ((request.method, index)) {
      case ('GET', null):
        final m = await b.manifest(hash);
        return m == null
            ? _error(404, 'Blob unbekannt')
            : ApiResponse(200, m.toJson());
      case ('PUT', null):
        final m = BlobManifest.fromJson(body());
        if (m.hash != hash) return _error(400, 'Hash passt nicht zum Pfad');
        return ApiResponse(200, {'missing': await b.offer(m)});
      case ('GET', final int i):
        return ApiResponse(200, {'data': base64Encode(await b.block(hash, i))});
      case ('PUT', final int i):
        final data = body()['data'];
        if (data is! String) return _error(400, '{data: base64} erwartet');
        final state = await b.putBlock(hash, i, base64Decode(data));
        return ApiResponse(
            200, {'missing': state.missing, 'complete': state.complete});
      default:
        return _error(405, 'Methode nicht erlaubt');
    }
  }

  Future<ApiResponse> _pull(ApiRequest request) async {
    final app = request.query['app'];
    if (app == null || app.isEmpty) return _error(400, 'app fehlt');
    final after = int.tryParse(request.query['after'] ?? '0');
    final limit = int.tryParse(request.query['limit'] ?? '$maxBatchSize');
    if (after == null || limit == null) {
      return _error(400, 'after/limit ungültig');
    }
    if (after < 0) return _error(400, 'after < 0');
    final result = await backend.pull(app: app, after: after, limit: limit);
    return ApiResponse(200, result.toJson());
  }

  static ApiResponse _error(int status, String message) =>
      ApiResponse(status, {'error': message});
}
