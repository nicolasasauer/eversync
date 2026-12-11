/// Blobs in `EverSync`: ablegen, bei Bedarf laden, vorab laden nach
/// Richtlinie, Bild-Widget.
@TestOn('vm')
library;

import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:eversync_flutter/eversync_flutter.dart';
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

final schema = SyncSchema(
  app: 'studiplan/test',
  version: 1,
  collections: {
    'lectures': Collection(fields: {'name': const Field.lww()}),
  },
);

/// 1×1 PNG.
final png = base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg==',
);

Uint8List bytesOf(int length, [int seed = 1]) {
  final r = Random(seed);
  return Uint8List.fromList([for (var i = 0; i < length; i++) r.nextInt(256)]);
}

void main() {
  late Directory dir;
  final open = <EverSync>[];

  setUp(() => dir = Directory.systemTemp.createTempSync('eversync_blobs_'));
  tearDown(() async {
    for (final s in open) {
      await s.close();
    }
    open.clear();
    dir.deleteSync(recursive: true);
  });

  Future<EverSync> start(
    String name, {
    bool blobs = true,
    BlobPolicy policy = const BlobPolicy(),
    bool scheduler = false,
  }) async {
    final s = await EverSync.open(
      schema: schema,
      deviceName: name,
      directory: '${dir.path}/$name',
      observeLifecycle: false,
      startScheduler: scheduler,
      blobs: blobs,
      blobPolicy: policy,
      schedule: const SyncSchedule(onStart: false, foregroundInterval: null),
      bindAddress: InternetAddress.loopbackIPv4,
      addresses: (port) async => ['127.0.0.1:$port'],
    );
    open.add(s);
    return s;
  }

  Future<void> pair(EverSync a, EverSync b) async {
    final invitation = await a.invite();
    await b.pair(PairingTarget.fromUri(invitation.uri));
  }

  test('ablegen und auf dem anderen Gerät bei Bedarf laden', () async {
    final a = await start('laptop');
    final b = await start('handy');
    await pair(a, b);
    final photo = bytesOf(blobBlockSize + 500);
    final ref = await a.putBlob(photo, type: 'image/jpeg');
    await a.replica.set('lectures', 'l1', {'name': ref.toJson()});
    await b.syncRound();
    final seen = BlobRef.tryParse(
      (await b.replica.get('lectures', 'l1'))!.values['name'],
    );
    expect(seen, ref);
    expect(await b.blob(seen!), photo);
    expect(
      File(
        '${dir.path}/handy/blobs/blobs/${ref.hash.substring(0, 2)}/'
        '${ref.hash}',
      ).existsSync(),
      isTrue,
      reason: 'liegt danach im Blob-Ordner des Geräts',
    );
  });

  test('Richtlinie: vorab laden nach der Runde, Standard: nicht', () async {
    final a = await start('laptop');
    final lazy = await start('handy', scheduler: true);
    final eager = await start(
      'tablet',
      scheduler: true,
      policy: BlobPolicy(prefetchMaxBytes: 1 << 20, prefetch: (r) => true),
    );
    await pair(a, lazy);
    await pair(a, eager);
    final ref = await a.putBlob(bytesOf(2000, 2));
    await a.replica.set('lectures', 'l1', {'name': ref.toJson()});
    await lazy.scheduler.syncNow();
    await eager.scheduler.syncNow();
    expect(await lazy.mesh.blobs!.has(ref.hash), isFalse);
    expect(await eager.mesh.blobs!.has(ref.hash), isTrue);
  });

  test(
    'ohne Blobs geöffnet: putBlob wirft, Gerät meldet keine Blobs',
    () async {
      final a = await start('laptop', blobs: false);
      expect(() => a.putBlob([1, 2, 3]), throwsStateError);
      expect((await a.mesh.server.port) > 0, isTrue);
    },
  );

  testWidgets('EverSyncBlobImage: Bild, sonst Fehlerzeichen', (tester) async {
    late EverSync a;
    late BlobRef ref;
    await tester.runAsync(() async {
      a = await start('laptop');
      ref = await a.putBlob(png, type: 'image/png');
    });
    final missing = BlobRef(hash: sha256Hex([9, 9, 9]), size: 3);
    await tester.pumpWidget(
      MaterialApp(
        home: Column(
          children: [
            EverSyncBlobImage(sync: a, ref: ref, width: 10, height: 10),
            EverSyncBlobImage(sync: a, ref: missing, width: 10, height: 10),
          ],
        ),
      ),
    );
    expect(find.byType(CircularProgressIndicator), findsNWidgets(2));
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 300)),
    );
    await tester.pump();
    expect(find.byType(Image), findsOneWidget);
    expect(find.bySemanticsLabel('Bild nicht verfügbar'), findsOneWidget);
  });
}
