/// Blobs Ende zu Ende: echter Relay-Server (FileBlobStore je Namensraum)
/// und Geräte über TLS.
@TestOn('vm')
library;

import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:eversync/eversync.dart';
import 'package:eversync_device/eversync_device.dart';
import 'package:eversync_server/eversync_server.dart';
import 'package:test/test.dart';

import 'support/harness.dart';

Uint8List bytesOf(int length, [int seed = 1]) {
  final r = Random(seed);
  return Uint8List.fromList([for (var i = 0; i < length; i++) r.nextInt(256)]);
}

void main() {
  late Directory dir;
  RunningServer? server;
  final nodes = <Node>[];

  setUp(() => dir = tempDir());
  tearDown(() async {
    for (final n in nodes) {
      await n.close();
    }
    nodes.clear();
    await server?.close();
    server = null;
    dir.deleteSync(recursive: true);
  });

  Future<RunningServer> start({int? quotaBytes}) async {
    final socket = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final port = socket.port;
    await socket.close();
    return server = await startServer(
      ServerConfig(
        dataDir: '${dir.path}/data',
        port: port,
        adminPort: 0,
        bindAddress: '127.0.0.1',
        name: 'Test-Pi',
        addresses: ['127.0.0.1:$port'],
        backupInterval: null,
        blobQuotaBytes: quotaBytes,
      ),
      log: (_) {},
    );
  }

  Future<Node> node(String name, {String app = bachelor}) async {
    final n = await Node.start(name, app: app, blobs: MemoryBlobStore());
    nodes.add(n);
    return n;
  }

  Future<void> pairWithRelay(Node n) async {
    final invitation = await server!.relay.invite();
    await n.mesh.pair(PairingTarget.fromUri(invitation.uri));
  }

  String relayFp() => server!.relay.identity.fingerprint;

  test('Foto über das Relay: hochladen, auf dem anderen Gerät laden', () async {
    await start();
    final handy = await node('handy');
    final laptop = await node('laptop');
    await pairWithRelay(handy);
    await pairWithRelay(laptop);

    final photo = bytesOf(blobBlockSize * 2 + 123);
    final ref = await handy.mesh.blobs!.put(photo, type: 'image/jpeg');
    await handy.replica.set('lectures', 'l1', {'name': ref.toJson()});
    await handy.mesh.syncRound();
    expect(await handy.mesh.uploadBlobsToRelay(), 1);
    // Schon bestätigt: kein zweiter Upload.
    expect(await handy.mesh.uploadBlobsToRelay(), 0);

    await laptop.mesh.syncRound();
    final refs = await laptop.mesh.referencedBlobs();
    expect(refs, [ref]);
    await laptop.mesh.blobTransfer(relayFp())!.download(refs.single);
    expect(await laptop.mesh.blobs!.read(ref.hash), photo);
    // Auf dem Pi liegt er im Verzeichnis des Namensraums.
    final blobsDir =
        RelayBlobs(root: '${dir.path}/data/blobs').dirFor(bachelor);
    expect(Directory(blobsDir).existsSync(), isTrue);
  });

  test('anderer Namensraum sieht den Blob nicht', () async {
    await start();
    final handy = await node('handy');
    final fremd = await node('fremd', app: 'studiplan/master');
    await pairWithRelay(handy);
    await pairWithRelay(fremd);
    final ref = await handy.mesh.blobs!.put(bytesOf(500, 2));
    await handy.replica.set('lectures', 'l1', {'name': ref.toJson()});
    await handy.mesh.syncRound();
    await handy.mesh.uploadBlobsToRelay();
    await expectLater(fremd.mesh.blobTransfer(relayFp())!.download(ref),
        throwsA(isA<ProtocolException>().having((e) => e.status, 's', 404)));
  });

  test('direkt zwischen Geräten: ausliefern ja, annehmen nein', () async {
    final a = await node('laptop');
    final b = await node('handy');
    final invitation = await a.mesh.invite();
    await b.mesh.pair(PairingTarget.fromUri(invitation.uri));
    final ref = await a.mesh.blobs!.put(bytesOf(blobBlockSize + 1, 3));
    await b.mesh.blobTransfer(a.fingerprint)!.download(ref);
    expect(await b.mesh.blobs!.has(ref.hash), isTrue);

    final own = await b.mesh.blobs!.put(bytesOf(100, 4));
    await expectLater(b.mesh.blobTransfer(a.fingerprint)!.upload(own),
        throwsA(isA<ProtocolException>().having((e) => e.status, 's', 403)));
    expect(await a.mesh.blobs!.has(own.hash), isFalse);
  });

  test('Kontingent erschöpft: 507, nichts als hochgeladen gemerkt', () async {
    await start(quotaBytes: 1000);
    final handy = await node('handy');
    await pairWithRelay(handy);
    final ref = await handy.mesh.blobs!.put(bytesOf(2000, 5));
    await handy.replica.set('lectures', 'l1', {'name': ref.toJson()});
    await handy.mesh.syncRound();
    await expectLater(handy.mesh.uploadBlobsToRelay(),
        throwsA(isA<ProtocolException>().having((e) => e.status, 's', 507)));
    expect(await handy.replica.meta('blob:uploaded:${relayFp()}:${ref.hash}'),
        isNull);
  });

  test('Optionen --blob-max-mb und --blob-quota-mb werden geprüft', () async {
    final log = <String>[];
    expect(
        await runCli(['--data', '${dir.path}/x', '--blob-quota-mb', '-1'],
            log: log.add),
        64);
    expect(await runCli(['--blob-max-mb', 'viel'], log: log.add), 64);
  });
}
