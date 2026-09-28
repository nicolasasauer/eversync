import 'dart:convert';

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

/// Routing des Sync-Protokolls auf ein [Relay], ohne Socket und damit ohne
/// Netzwerk testbar (wie `SyncApi` in focus-flow). Ein HTTP-Server muss nur
/// Anfragen in [ApiRequest] übersetzen und [ApiResponse] zurückschreiben.
///
/// ```
/// GET  /v1/hello
/// POST /v1/changes              {changes: [...]}
/// GET  /v1/changes?app=…&after=<seq>&limit=500
/// ```
final class SyncApi {
  SyncApi(this.relay, {this.maxBodyBytes = 16 * 1024 * 1024});

  final Relay relay;

  /// Größter erlaubter Anfragekörper.
  final int maxBodyBytes;

  ApiResponse handle(ApiRequest request) {
    try {
      return switch ((request.method, request.path)) {
        ('GET', '/v1/hello') => ApiResponse(200, relay.hello().toJson()),
        ('POST', '/v1/changes') => _push(request),
        ('GET', '/v1/changes') => _pull(request),
        (_, '/v1/hello' || '/v1/changes') =>
          _error(405, 'Methode nicht erlaubt'),
        _ => _error(404, 'unbekannter Pfad'),
      };
    } on ProtocolException catch (e) {
      return _error(e.status, e.message);
    } on FormatException catch (e) {
      return _error(400, e.message);
    }
  }

  ApiResponse _push(ApiRequest request) {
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
    final result = relay.push(valid);
    return ApiResponse(
      200,
      PushResult(
        accepted: result.accepted,
        duplicate: result.duplicate,
        rejected: [...rejected, ...result.rejected],
      ).toJson(),
    );
  }

  ApiResponse _pull(ApiRequest request) {
    final app = request.query['app'];
    if (app == null || app.isEmpty) return _error(400, 'app fehlt');
    final after = int.tryParse(request.query['after'] ?? '0');
    final limit = int.tryParse(request.query['limit'] ?? '$maxBatchSize');
    if (after == null || limit == null) {
      return _error(400, 'after/limit ungültig');
    }
    final seqs = <int>[];
    final result =
        relay.pull(app: app, after: after, limit: limit, seqsOut: seqs);
    return ApiResponse(200, result.toJson(seqs: seqs));
  }

  static ApiResponse _error(int status, String message) =>
      ApiResponse(status, {'error': message});
}
