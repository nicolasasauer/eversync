/// Blobs, Teil 2: Übertragung über `/v1/blobs/…` (SyncApi, InMemory und
/// HTTP), fortsetzbar, geprüft, mit Grenzen.
@TestOn('vm')
library;

import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:eversync/blobs_io.dart';
import 'package:eversync/eversync.dart';
import 'package:eversync/http.dart';
import 'package:test/test.dart';

import 'support/http_server.dart';

Uint8List bytesOf(int length, [int seed = 1]) {
  final r = Random(seed);
  return Uint8List.fromList([for (var i = 0; i < length; i++) r.nextInt(256)]);
}

/// Zählt Anfragen und kann ab einer bestimmten Anfrage scheitern.
final class FlakyRequest {
  FlakyRequest(this.inner);

  final ProtocolRequest inner;
  int calls = 0;
  int? failFrom;
  final List<String> log = [];

  Future<Map<String, Object?>> call(String method, String path,
      {Object? body}) async {
    calls++;
    log.add('$method $path');
    if (failFrom != null && calls >= failFrom!) {
      throw const SocketException('Verbindung abgebrochen (simuliert)');
    }
    return inner(method, path, body: body);
  }
}

void main() {
  late MemoryBlobStore serverStore;
  late SyncApi api;
  late InMemoryTransport transport;

  setUp(() {
    serverStore = MemoryBlobStore();
    api = SyncApi(Relay(), blobs: StoreBlobBackend(serverStore));
    transport = InMemoryTransport(api);
  });

  BlobTransfer transferWith(BlobStore local, ProtocolRequest request) =>
      BlobTransfer(local: local, remote: BlobClient(request));

  test('hello meldet blobs; ohne BlobBackend 404 und keine Fähigkeit',
      () async {
    expect((await transport.hello()).capabilities, contains(capabilityBlobs));
    final plain = InMemoryTransport(SyncApi(Relay()));
    expect(
        (await plain.hello()).capabilities, isNot(contains(capabilityBlobs)));
    final client = BlobClient(plain.request);
    await expectLater(client.offer(BlobManifest.of([1])),
        throwsA(isA<ProtocolException>().having((e) => e.status, 's', 404)));
  });

  test('hochladen und auf einem anderen Gerät herunterladen', () async {
    final a = MemoryBlobStore();
    final b = MemoryBlobStore();
    final bytes = bytesOf(blobBlockSize * 2 + 100);
    final ref = await a.put(bytes, type: 'image/jpeg');
    await transferWith(a, transport.request).upload(ref);
    expect(await serverStore.read(ref.hash), bytes);
    await transferWith(b, transport.request).download(ref);
    expect(await b.read(ref.hash), bytes);
  });

  test('leerer Blob', () async {
    final a = MemoryBlobStore();
    final ref = await a.put(const []);
    await transferWith(a, transport.request).upload(ref);
    final b = MemoryBlobStore();
    await transferWith(b, transport.request).download(ref);
    expect(await b.read(ref.hash), isEmpty);
  });

  test('Abbruch beim Hochladen: Fortsetzung schickt nur Fehlendes', () async {
    final a = MemoryBlobStore();
    final bytes = bytesOf(blobBlockSize * 4, 2);
    final ref = await a.put(bytes);
    final flaky = FlakyRequest(transport.request)..failFrom = 4; // offer + 2
    await expectLater(transferWith(a, flaky.call).upload(ref),
        throwsA(isA<SocketException>()));
    expect(await serverStore.has(ref.hash), isFalse);
    expect(await serverStore.missingBlocks(BlobManifest.of(bytes)), [2, 3]);

    final again = FlakyRequest(transport.request);
    await transferWith(a, again.call).upload(ref);
    expect(again.log, [
      'PUT /v1/blobs/${ref.hash}',
      'PUT /v1/blobs/${ref.hash}/2',
      'PUT /v1/blobs/${ref.hash}/3',
    ]);
    expect(await serverStore.read(ref.hash), bytes);
  });

  test('Abbruch beim Herunterladen: Fortsetzung holt nur Fehlendes', () async {
    final bytes = bytesOf(blobBlockSize * 3, 3);
    final ref = await serverStore.put(bytes);
    final b = MemoryBlobStore();
    final flaky = FlakyRequest(transport.request)..failFrom = 3; // manifest+1
    await expectLater(transferWith(b, flaky.call).download(ref),
        throwsA(isA<SocketException>()));
    expect(await b.has(ref.hash), isFalse);
    final again = FlakyRequest(transport.request);
    await transferWith(b, again.call).download(ref);
    expect(again.log.where((l) => l.startsWith('GET /v1/blobs/${ref.hash}/')),
        hasLength(2));
    expect(await b.read(ref.hash), bytes);
  });

  test('Server liefert verfälschten Block: nichts wird sichtbar', () async {
    final bytes = bytesOf(blobBlockSize + 9, 4);
    final ref = await serverStore.put(bytes);
    Future<Map<String, Object?>> tampered(String method, String path,
        {Object? body}) async {
      final json = await transport.request(method, path, body: body);
      if (path.endsWith('/1')) {
        final data = base64Decode(json['data']! as String)..[0] ^= 1;
        return {'data': base64Encode(data)};
      }
      return json;
    }

    final b = MemoryBlobStore();
    await expectLater(transferWith(b, tampered).download(ref),
        throwsA(isA<BlobIntegrityException>()));
    expect(await b.has(ref.hash), isFalse);
    // Mit einer ehrlichen Gegenstelle klappt es danach.
    await transferWith(b, transport.request).download(ref);
    expect(await b.read(ref.hash), bytes);
  });

  test('Manifest passt nicht zum Verweis: abgelehnt', () async {
    final other = await serverStore.put(bytesOf(50, 5));
    final ref = BlobRef(hash: other.hash, size: other.size + 1);
    await expectLater(
        transferWith(MemoryBlobStore(), transport.request).download(ref),
        throwsA(isA<BlobIntegrityException>()));
  });

  test('Gegenstelle hat den Blob nicht: 404', () async {
    final ref = BlobRef(hash: sha256Hex([42]), size: 1);
    await expectLater(
        transferWith(MemoryBlobStore(), transport.request).download(ref),
        throwsA(isA<ProtocolException>().having((e) => e.status, 's', 404)));
  });

  test('Grenzen: zu groß 413, Kontingent 507', () async {
    final small = SyncApi(Relay(),
        blobs: StoreBlobBackend(MemoryBlobStore(),
            maxBlobBytes: 1000, quotaBytes: 1500));
    final t = InMemoryTransport(small);
    final a = MemoryBlobStore();
    Future<void> up(int size, int seed) async =>
        transferWith(a, t.request).upload(await a.put(bytesOf(size, seed)));
    await expectLater(up(1001, 1),
        throwsA(isA<ProtocolException>().having((e) => e.status, 's', 413)));
    await up(900, 2);
    await expectLater(up(900, 3),
        throwsA(isA<ProtocolException>().having((e) => e.status, 's', 507)));
  });

  test('Block ohne begonnene Übertragung 409, falscher Block 422', () async {
    final bytes = bytesOf(blobBlockSize + 1, 6);
    final m = BlobManifest.of(bytes);
    final client = BlobClient(transport.request);
    await expectLater(
        client.putBlock(m.hash, 0, BlobManifest.blockOf(bytes, 0)),
        throwsA(isA<ProtocolException>().having((e) => e.status, 's', 409)));
    expect(await client.offer(m), [0, 1]);
    await expectLater(
        client.putBlock(m.hash, 0, BlobManifest.blockOf(bytes, 1)),
        throwsA(isA<ProtocolException>().having((e) => e.status, 's', 422)));
    await expectLater(client.putBlock(m.hash, 5, [1]),
        throwsA(isA<ProtocolException>().having((e) => e.status, 's', 400)));
    expect(await serverStore.missingBlocks(m), [0, 1]);
  });

  test('ungültige Pfade und Körper', () async {
    for (final (method, path, body, status) in [
      ('GET', '/v1/blobs/../../etc/passwd', null, 404),
      ('GET', '/v1/blobs/nichthex', null, 400),
      ('DELETE', '/v1/blobs/${sha256Hex([1])}', null, 405),
      ('PUT', '/v1/blobs/${sha256Hex([1])}', '{"kaputt": true}', 400),
      (
        'PUT',
        '/v1/blobs/${sha256Hex([1])}',
        jsonEncode(BlobManifest.of([2]).toJson()),
        400
      ), // Hash ≠ Pfad
      ('PUT', '/v1/blobs/${sha256Hex([1])}/0', '{"data": "!!"}', 400),
    ]) {
      final r = await api.handle(ApiRequest(method, path, body: body));
      expect(r.status, status, reason: '$method $path');
    }
  });

  test('zwei Geräte laden denselben Blob gleichzeitig hoch', () async {
    final bytes = bytesOf(blobBlockSize * 3 + 5, 7);
    final a = MemoryBlobStore();
    final b = MemoryBlobStore();
    final ref = await a.put(bytes);
    await b.put(bytes);
    await Future.wait([
      transferWith(a, transport.request).upload(ref),
      transferWith(b, transport.request).upload(ref),
    ]);
    expect(await serverStore.read(ref.hash), bytes);
    expect(await serverStore.list(), [ref.hash]);
  });

  test('Server-Neustart mitten im Upload (FileBlobStore): fortgesetzt',
      () async {
    final dir = Directory.systemTemp.createTempSync('eversync_blobs_');
    addTearDown(() => dir.deleteSync(recursive: true));
    SyncApi serverOn(FileBlobStore s) =>
        SyncApi(Relay(), blobs: StoreBlobBackend(s));
    final a = MemoryBlobStore();
    final bytes = bytesOf(blobBlockSize * 3, 8);
    final ref = await a.put(bytes);
    final first = FlakyRequest(
        InMemoryTransport(serverOn(FileBlobStore.open(dir.path))).request)
      ..failFrom = 3;
    await expectLater(transferWith(a, first.call).upload(ref),
        throwsA(isA<SocketException>()));
    // Neuer Prozess, derselbe Ordner: Das Manifest ist noch da.
    final restarted = FileBlobStore.open(dir.path);
    expect((await restarted.uploadManifest(ref.hash))?.hash, ref.hash);
    final second = FlakyRequest(InMemoryTransport(serverOn(restarted)).request);
    await transferWith(a, second.call).upload(ref);
    expect(second.log.where((l) => l.contains('/${ref.hash}/')), hasLength(2));
    expect(await restarted.read(ref.hash), bytes);
  });

  test('über HTTP (HttpTransport.request)', () async {
    final server = await TestHttpServer.start(api);
    addTearDown(server.close);
    final http = HttpTransport(server.uri);
    addTearDown(http.close);
    final a = MemoryBlobStore();
    final bytes = bytesOf(blobBlockSize + 77, 9);
    final ref = await a.put(bytes);
    await transferWith(a, http.request).upload(ref);
    final b = MemoryBlobStore();
    await transferWith(b, http.request).download(ref);
    expect(await b.read(ref.hash), bytes);
  });
}
