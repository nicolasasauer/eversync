import 'dart:convert';
import 'dart:io';

import 'package:eversync/eversync.dart';

/// Minimaler HTTP-Server um eine [SyncApi], nur für Tests. Der echte Server
/// (`shelf`, Docker) folgt mit Meilenstein 4.
final class TestHttpServer {
  TestHttpServer._(this._server);

  static Future<TestHttpServer> start(SyncApi api) async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) async {
      final body =
          request.method == 'POST' ? await utf8.decodeStream(request) : null;
      final response = await api.handle(ApiRequest(
        request.method,
        request.uri.path,
        query: request.uri.queryParameters,
        body: body,
      ));
      request.response
        ..statusCode = response.status
        ..headers.contentType = ContentType.json
        ..write(response.bodyText);
      await request.response.close();
    });
    return TestHttpServer._(server);
  }

  final HttpServer _server;

  Uri get uri =>
      Uri(scheme: 'http', host: _server.address.address, port: _server.port);

  Future<void> close() => _server.close(force: true);
}
