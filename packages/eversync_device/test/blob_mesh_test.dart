/// Blobs, Teil 3 auf dem Gerät: bei Bedarf holen, vorab laden, aufräumen.
@TestOn('vm')
library;

import 'dart:math';
import 'dart:typed_data';

import 'package:eversync/eversync.dart';
import 'package:eversync_device/eversync_device.dart';
import 'package:test/test.dart';

import 'support/nodes.dart';

Uint8List bytesOf(int length, [int seed = 1]) {
  final r = Random(seed);
  return Uint8List.fromList([for (var i = 0; i < length; i++) r.nextInt(256)]);
}

void main() {
  final nodes = <Node>[];
  Future<Node> node(String name) async {
    final n = await Node.start(name, blobs: MemoryBlobStore());
    nodes.add(n);
    return n;
  }

  tearDown(() async {
    for (final n in nodes) {
      await n.mesh.close();
    }
    nodes.clear();
  });

  Future<void> pair(Node inviter, Node joiner) async {
    final invitation = await inviter.mesh.invite();
    await joiner.mesh.pair(PairingTarget.fromUri(invitation.uri));
  }

  Future<BlobRef> attach(Node n, String lecture, Uint8List bytes) async {
    final ref = await n.mesh.blobs!.put(bytes);
    await n.replica.set('lectures', lecture, {'name': ref.toJson()});
    return ref;
  }

  test('bei Bedarf direkt vom anderen Gerät, danach lokal', () async {
    final a = await node('laptop');
    final b = await node('handy');
    await pair(a, b);
    final bytes = bytesOf(blobBlockSize + 10);
    final ref = await attach(a, 'l1', bytes);
    await b.mesh.syncRound();
    expect(await b.mesh.fetchBlob(ref), bytes);
    expect(await b.mesh.blobs!.has(ref.hash), isTrue);
    await a.mesh.close();
    nodes.remove(a);
    // Offline: kommt aus dem lokalen Speicher.
    expect(await b.mesh.fetchBlob(ref), bytes);
  });

  test('niemand hat ihn: BlobUnavailable, nichts Halbes', () async {
    final a = await node('laptop');
    final b = await node('handy');
    await pair(a, b);
    final ref = BlobRef(hash: sha256Hex([1, 2, 3]), size: 3);
    await expectLater(b.mesh.fetchBlob(ref), throwsA(isA<BlobUnavailable>()));
    expect(await b.mesh.blobs!.list(), isEmpty);
  });

  test('vorab laden: Größengrenze, Auswahl, Abbruch über allowed', () async {
    final a = await node('laptop');
    final b = await node('handy');
    await pair(a, b);
    final small = await attach(a, 'l1', bytesOf(100, 2));
    final big = await attach(a, 'l2', bytesOf(5000, 3));
    final other = await attach(a, 'l3', bytesOf(200, 4));
    await b.mesh.syncRound();

    expect(await b.mesh.prefetchBlobs(allowed: () => false), 0);
    expect(
        await b.mesh.prefetchBlobs(
            maxBlobBytes: 1000, include: (r) => r.hash != other.hash),
        1);
    expect(await b.mesh.blobs!.has(small.hash), isTrue);
    expect(await b.mesh.blobs!.has(big.hash), isFalse);
    expect(await b.mesh.blobs!.has(other.hash), isFalse);
    expect(await b.mesh.prefetchBlobs(), 2);
  });

  test('aufräumen: erst nach der Wartefrist, Verweise schützen', () async {
    final a = await node('laptop');
    final old = await attach(a, 'l1', bytesOf(100, 5));
    final kept = await attach(a, 'l2', bytesOf(100, 6));
    // l1 bekommt ein neues Foto: das alte hat keinen Verweis mehr.
    final replacement = await attach(a, 'l1', bytesOf(100, 7));
    // Abgelegt, Verweis noch nicht geschrieben.
    final fresh = await a.mesh.blobs!.put(bytesOf(100, 8));

    expect(await a.mesh.collectBlobGarbage(), isEmpty); // nur vorgemerkt
    a.clock.advance(const Duration(days: 6));
    expect(await a.mesh.collectBlobGarbage(), isEmpty);
    // Der frische bekommt jetzt seinen Verweis: Vormerkung fällt weg.
    await a.replica.set('lectures', 'l3', {'name': fresh.toJson()});
    a.clock.advance(const Duration(days: 2));
    expect(await a.mesh.collectBlobGarbage(), [old.hash]);
    expect(await a.mesh.blobs!.list(),
        unorderedEquals([kept.hash, replacement.hash, fresh.hash]));
    // Später wieder ohne Verweis: Die Frist beginnt neu.
    await a.replica.delete('lectures', 'l3');
    a.clock.advance(const Duration(days: 30));
    expect(await a.mesh.collectBlobGarbage(), isEmpty);
    a.clock.advance(const Duration(days: 7));
    expect(await a.mesh.collectBlobGarbage(), [fresh.hash]);
  });
}
