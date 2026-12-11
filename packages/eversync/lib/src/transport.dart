import 'dart:convert';

import 'api.dart';
import 'change.dart';
import 'protocol.dart';
import 'peer.dart';
import 'relay.dart';

/// Verbindung eines Geräts zu einer Gegenstelle (Relay oder später ein
/// anderes Gerät). Fehler werden als Exception gemeldet; der Aufrufer
/// wiederholt später.
abstract interface class SyncTransport {
  Future<Hello> hello();

  Future<PushResult> push(List<Change> changes);

  Future<PullResult> pull({
    required String app,
    required int after,
    int limit = maxBatchSize,
  });
}

/// Transport ohne Netzwerk direkt auf eine [SyncApi]. Jede Nachricht wird
/// wie über HTTP als JSON-Text kodiert und wieder gelesen, damit auch die
/// Serialisierung mitgetestet wird.
final class InMemoryTransport implements SyncTransport {
  InMemoryTransport(this.api);

  /// Bequemer Aufbau direkt auf einem [Relay].
  InMemoryTransport.relay(Relay relay) : api = SyncApi(relay);

  /// Bequemer Aufbau auf einer beliebigen Gegenstelle, z. B. einem Gerät
  /// als [ReplicaPeer].
  InMemoryTransport.backend(SyncBackend backend) : api = SyncApi(backend);

  final SyncApi api;

  @override
  Future<Hello> hello() async =>
      Hello.fromJson(await _call(const ApiRequest('GET', '/v1/hello')));

  @override
  Future<PushResult> push(List<Change> changes) async =>
      PushResult.fromJson(await _call(ApiRequest('POST', '/v1/changes',
          body: jsonEncode({
            'changes': [for (final c in changes) c.toJson()],
          }))));

  @override
  Future<PullResult> pull({
    required String app,
    required int after,
    int limit = maxBatchSize,
  }) async =>
      PullResult.fromJson(await _call(ApiRequest('GET', '/v1/changes', query: {
        'app': app,
        'after': '$after',
        'limit': '$limit',
      })));

  /// Eine beliebige Anfrage (z. B. für `BlobClient`).
  Future<Map<String, Object?>> request(String method, String path,
          {Object? body}) =>
      _call(ApiRequest(method, path,
          body: body == null ? null : jsonEncode(body)));

  Future<Map<String, Object?>> _call(ApiRequest request) async {
    final response = await api.handle(request);
    // Über die Leitung geht nur Text.
    final decoded = jsonDecode(response.bodyText) as Map<String, Object?>;
    if (response.status < 200 || response.status >= 300) {
      throw ProtocolException(
          response.status, decoded['error']?.toString() ?? 'Fehler');
    }
    return decoded;
  }
}
