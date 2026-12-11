import 'dart:convert';

import 'package:http/http.dart' as http;

import 'change.dart';
import 'protocol.dart';
import 'transport.dart';

/// Transport über HTTP (z. B. zum Relay hinter `tailscale serve`).
final class HttpTransport implements SyncTransport {
  HttpTransport(
    this.baseUri, {
    http.Client? client,
    this.timeout = const Duration(seconds: 30),
  }) : _client = client ?? http.Client();

  /// Basisadresse ohne `/v1`, z. B. `https://pi.example.ts.net`.
  final Uri baseUri;

  /// Zeitlimit pro Anfrage. Danach gilt die Gegenstelle als nicht
  /// erreichbar.
  final Duration timeout;

  final http.Client _client;

  @override
  Future<Hello> hello() async =>
      Hello.fromJson(await _send(http.Request('GET', _uri('/v1/hello'))));

  @override
  Future<PushResult> push(List<Change> changes) async {
    final request = http.Request('POST', _uri('/v1/changes'))
      ..headers['content-type'] = 'application/json; charset=utf-8'
      ..body = jsonEncode({
        'changes': [for (final c in changes) c.toJson()],
      });
    return PushResult.fromJson(await _send(request));
  }

  @override
  Future<PullResult> pull({
    required String app,
    required int after,
    int limit = maxBatchSize,
  }) async =>
      PullResult.fromJson(await _send(http.Request(
          'GET',
          _uri('/v1/changes',
              {'app': app, 'after': '$after', 'limit': '$limit'}))));

  /// Eine beliebige Anfrage (z. B. für `BlobClient`).
  Future<Map<String, Object?>> request(String method, String path,
      {Object? body}) {
    final request = http.Request(method, _uri(path));
    if (body != null) {
      request
        ..headers['content-type'] = 'application/json; charset=utf-8'
        ..body = jsonEncode(body);
    }
    return _send(request);
  }

  void close() => _client.close();

  Uri _uri(String path, [Map<String, String>? query]) {
    final base = baseUri.path.endsWith('/')
        ? baseUri.path.substring(0, baseUri.path.length - 1)
        : baseUri.path;
    return baseUri.replace(path: '$base$path', queryParameters: query);
  }

  Future<Map<String, Object?>> _send(http.Request request) async {
    final streamed = await _client.send(request).timeout(timeout);
    final response = await http.Response.fromStream(streamed).timeout(timeout);
    final Object? decoded;
    try {
      decoded = jsonDecode(utf8.decode(response.bodyBytes));
    } on FormatException {
      throw ProtocolException(response.statusCode, 'Antwort ist kein JSON');
    }
    if (response.statusCode < 200 || response.statusCode >= 300) {
      final message = decoded is Map ? decoded['error']?.toString() : null;
      throw ProtocolException(response.statusCode, message ?? 'Fehler');
    }
    if (decoded is! Map<String, Object?>) {
      throw ProtocolException(response.statusCode, 'Objekt erwartet');
    }
    return decoded;
  }
}
