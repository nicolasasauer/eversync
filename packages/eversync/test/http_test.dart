@TestOn('vm')
library;

import 'dart:convert';

import 'package:eversync/eversync.dart';
import 'package:eversync/http.dart';
import 'package:http/http.dart' as http;
import 'package:test/test.dart';

import 'support/harness.dart';
import 'support/http_server.dart';

void main() {
  late ManualClock serverClock;
  late TestHttpServer server;

  setUp(() async {
    serverClock = ManualClock();
    server =
        await TestHttpServer.start(SyncApi(Relay(clock: serverClock.call)));
  });

  tearDown(() => server.close());

  test('zwei Geräte synchronisieren über HTTP', () async {
    final a = await Device.create('a');
    final b = await Device.create('b');
    final ta = HttpTransport(server.uri);
    final tb = HttpTransport(server.uri);
    addTearDown(ta.close);
    addTearDown(tb.close);
    final ca = SyncClient(replica: a.replica, transport: ta, batchSize: 2);
    final cb = SyncClient(replica: b.replica, transport: tb, batchSize: 2);

    for (var i = 0; i < 5; i++) {
      await a.replica.set('sessions', 's$i', {'note': 'Ä$i ✓'});
    }
    await b.replica.set('subjects', 'm', {'name': 'Mathe'});
    expect((await ca.sync()).ok, isTrue);
    expect((await cb.sync()).pulled, 5);
    expect((await ca.sync()).pulled, 1);
    expect(await b.values('sessions', 's3'), {'note': 'Ä3 ✓'});
    await expectConverged([a, b]);
  });

  test('Fehlerstatus werden zu ProtocolException', () async {
    final t = HttpTransport(server.uri.replace(path: '/falsch'));
    addTearDown(t.close);
    await expectLater(
        t.hello(),
        throwsA(
            isA<ProtocolException>().having((e) => e.status, 'status', 404)));

    final raw = http.Client();
    addTearDown(raw.close);
    Future<int> post(String body) async =>
        (await raw.post(server.uri.replace(path: '/v1/changes'), body: body))
            .statusCode;
    expect(await post('kein json'), 400);
    expect(await post('{"changes": 1}'), 400);
    expect(
        await post('{"changes": [${List.filled(501, '{}').join(',')}]}'), 413);
    final get = await raw.get(server.uri.replace(path: '/v1/changes'));
    expect(get.statusCode, 400);
    final put = await raw.put(server.uri.replace(path: '/v1/hello'));
    expect(put.statusCode, 405);
  });

  test('kaputte Einzeländerung wird abgelehnt, der Rest angenommen', () async {
    final raw = http.Client();
    addTearDown(raw.close);
    final good = (await (await Device.create('a'))
            .replica
            .set('sessions', 's1', {'note': 'x'}))
        .toJson();
    final response = await raw.post(server.uri.replace(path: '/v1/changes'),
        body: '{"changes": [${jsonEncode(good)}, {"id": "kaputt"}]}');
    expect(response.statusCode, 200);
    final result =
        PushResult.fromJson(jsonDecode(response.body) as Map<String, Object?>);
    expect(result.accepted, [good['id']]);
    expect(result.rejected.single.id, 'kaputt');
  });

  test('Server nicht erreichbar: Status offline', () async {
    final uri = server.uri;
    await server.close();
    final d = await Device.create('a');
    final t = HttpTransport(uri, timeout: const Duration(seconds: 2));
    addTearDown(t.close);
    final client = SyncClient(replica: d.replica, transport: t);
    await d.replica.set('sessions', 's1', {'note': 'x'});
    final report = await client.sync();
    expect(report.ok, isFalse);
    expect(client.status.state, SyncState.offline);
    expect(client.status.pendingChanges, 1);
    // Für den tearDown einen neuen Server bereitstellen.
    server = await TestHttpServer.start(SyncApi(Relay()));
  });
}
