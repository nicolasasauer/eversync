/// Aufräumen der Blobs am Relay: nur ohne Verweis im Protokoll und erst
/// nach der Wartefrist.
@TestOn('vm')
library;

import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:eversync/blobs_io.dart';
import 'package:eversync/eversync.dart';
import 'package:eversync_server/eversync_server.dart';
import 'package:test/test.dart';

import 'support/harness.dart';

Uint8List bytesOf(int length, [int seed = 1]) {
  final r = Random(seed);
  return Uint8List.fromList([for (var i = 0; i < length; i++) r.nextInt(256)]);
}

void main() {
  late Directory dir;
  setUp(() => dir = tempDir());
  tearDown(() => dir.deleteSync(recursive: true));

  test('ohne Verweis und alt: weg; mit Verweis oder jung: bleibt', () async {
    final relay = Relay();
    final blobs = RelayBlobs(root: dir.path);
    final api = SyncApi(relay, blobs: blobs.backendFor(bachelor));
    final client = BlobClient(InMemoryTransport(api).request);
    final local = MemoryBlobStore();
    final up = BlobTransfer(local: local, remote: client);

    final referenced = await local.put(bytesOf(100, 1));
    final orphan = await local.put(bytesOf(100, 2));
    await up.upload(referenced);
    await up.upload(orphan);
    // Nur referenced steht in einer Änderung (auch eine überholte zählt).
    await relay.push([
      Change(
        id: 'c1',
        app: bachelor,
        collection: 'lectures',
        entity: 'l1',
        op: Ops.set,
        fields: {'name': referenced.toJson()},
        hlc: Hlc(1, 0, 'handy'),
        device: 'handy',
        schema: 1,
      ),
    ]);
    // Eine angefangene Übertragung.
    final partial = BlobManifest.of(bytesOf(blobBlockSize + 1, 3));
    await client.offer(partial);
    await client.putBlock(partial.hash, 0,
        BlobManifest.blockOf(bytesOf(blobBlockSize + 1, 3), 0));

    final store = FileBlobStore.open(blobs.dirFor(bachelor));
    final now = DateTime.now();
    // Noch jung: nichts.
    expect(await blobs.collectGarbage(relay, [bachelor], now: now), 0);
    // Nach acht Tagen: Waise und Teilübertragung weg.
    expect(
        await blobs.collectGarbage(relay, [bachelor],
            now: now.add(const Duration(days: 8))),
        2);
    expect(await store.list(), [referenced.hash]);
    expect(store.partialUploads(), isEmpty);
    // Unbekannter Namensraum ohne Verzeichnis: kein Fehler.
    expect(
        await blobs.collectGarbage(relay, ['studiplan/master'],
            now: now.add(const Duration(days: 8))),
        0);
  });

  test('Uhr des Relays geht nach: nichts wird zu früh gelöscht', () async {
    final relay = Relay();
    final blobs = RelayBlobs(root: dir.path);
    final client = BlobClient(
        InMemoryTransport(SyncApi(relay, blobs: blobs.backendFor(bachelor)))
            .request);
    final local = MemoryBlobStore();
    final orphan = await local.put(bytesOf(100, 4));
    await BlobTransfer(local: local, remote: client).upload(orphan);
    expect(
        await blobs.collectGarbage(relay, [bachelor],
            now: DateTime.now().subtract(const Duration(days: 30))),
        0);
  });
}
