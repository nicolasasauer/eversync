/// Blobs, Teil 1: Verweis, Manifest und Speicher. Dieselben Vertragstests
/// laufen gegen `MemoryBlobStore` und `FileBlobStore`.
@TestOn('vm')
library;

import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:eversync/blobs_io.dart';
import 'package:eversync/eversync.dart';
import 'package:test/test.dart';

Uint8List bytesOf(int length, [int seed = 1]) {
  final r = Random(seed);
  return Uint8List.fromList([for (var i = 0; i < length; i++) r.nextInt(256)]);
}

void main() {
  group('BlobRef', () {
    final hash = sha256Hex([1, 2, 3]);

    test('JSON hin und zurück, auch verschachtelt gefunden', () {
      final ref = BlobRef(hash: hash, size: 3, type: 'image/jpeg');
      expect(ref.toJson(),
          {r'$blob': 'sha256:$hash', 'size': 3, 'type': 'image/jpeg'});
      expect(BlobRef.tryParse(ref.toJson()), ref);
      expect(
          blobRefsIn({
            'foto': ref.toJson(),
            'anhänge': [
              {'datei': ref.toJson()},
              'text',
            ],
          }),
          [ref, ref]);
    });

    test('kein Verweis: normale Werte, kaputte Verweise', () {
      expect(BlobRef.tryParse('sha256:$hash'), isNull);
      expect(BlobRef.tryParse({r'$blob': 'sha256:XYZ', 'size': 1}), isNull);
      expect(BlobRef.tryParse({r'$blob': 'sha256:$hash'}), isNull);
      expect(BlobRef.tryParse({r'$blob': hash, 'size': 1}), isNull);
      expect(blobRefsIn({'a': 1, 'b': 'x'}), isEmpty);
    });

    test('unbekanntes Verfahren wird gelesen, ist aber nicht ladbar', () {
      final ref = BlobRef.tryParse({r'$blob': 'sha256-enc:$hash', 'size': 9})!;
      expect(ref.alg, 'sha256-enc');
      expect(ref.isLoadable, isFalse);
      expect(ref.toJson()[r'$blob'], 'sha256-enc:$hash');
    });

    test('Pfad-Tricks sind keine gültigen Hashes', () {
      for (final bad in ['../etc/passwd', '${hash}x', hash.toUpperCase(), '']) {
        expect(isValidBlobHash(bad), isFalse, reason: bad);
      }
    });
  });

  group('BlobManifest', () {
    test('Blöcke zu 256 KiB, letzter kürzer, leerer Blob ohne Blöcke', () {
      final bytes = bytesOf(blobBlockSize * 2 + 10);
      final m = BlobManifest.of(bytes);
      expect(m.blocks, hasLength(3));
      expect(m.blockLength(2), 10);
      expect(BlobManifest.of(const []).blocks, isEmpty);
      expect(BlobManifest.fromJson(m.toJson()).toJson(), m.toJson());
    });

    test('falscher Block wird erkannt', () {
      final bytes = bytesOf(blobBlockSize + 5);
      final m = BlobManifest.of(bytes);
      final block = BlobManifest.blockOf(bytes, 1);
      m.checkBlock(1, block);
      expect(
          () => m.checkBlock(0, block), throwsA(isA<BlobIntegrityException>()));
      final flipped = Uint8List.fromList(block)..[0] ^= 1;
      expect(() => m.checkBlock(1, flipped),
          throwsA(isA<BlobIntegrityException>()));
    });

    test('unstimmiges Manifest wird abgelehnt', () {
      final m = BlobManifest.of(bytesOf(10)).toJson();
      expect(() => BlobManifest.fromJson({...m, 'size': blobBlockSize + 1}),
          throwsFormatException);
      expect(() => BlobManifest.fromJson({...m, 'blockSize': 1024}),
          throwsFormatException);
      expect(() => BlobManifest.fromJson({...m, 'hash': '../x'}),
          throwsFormatException);
    });
  });

  late Directory dir;
  setUp(() => dir = Directory.systemTemp.createTempSync('eversync_blob_'));
  tearDown(() => dir.deleteSync(recursive: true));

  final stores = <String, BlobStore Function()>{
    'MemoryBlobStore': MemoryBlobStore.new,
    'FileBlobStore': () => FileBlobStore.open('${dir.path}/blobs'),
  };

  for (final MapEntry(key: name, value: create) in stores.entries) {
    group(name, () {
      test('put, read, Duplikate nur einmal, list, delete', () async {
        final s = create();
        final bytes = bytesOf(1000);
        final a = await s.put(bytes, type: 'image/png');
        final b = await s.put(bytes);
        expect(a.hash, b.hash);
        expect(await s.read(a.hash), bytes);
        expect(await s.list(), [a.hash]);
        expect((await s.manifest(a.hash))!.toJson(),
            BlobManifest.of(bytes).toJson());
        await s.delete(a.hash);
        expect(await s.has(a.hash), isFalse);
        expect(await s.read(a.hash), isNull);
      });

      test('in Blöcken, mit Abbruch und Fortsetzung', () async {
        final bytes = bytesOf(blobBlockSize * 3 + 7, 2);
        final m = BlobManifest.of(bytes);
        var s = create();
        expect(await s.missingBlocks(m), [0, 1, 2, 3]);
        await s.putBlock(m, 2, BlobManifest.blockOf(bytes, 2));
        await s.putBlock(m, 0, BlobManifest.blockOf(bytes, 0));
        expect(await s.complete(m), isFalse);
        // Halb übertragen: nicht sichtbar.
        expect(await s.has(m.hash), isFalse);
        expect(await s.list(), isEmpty);
        if (s is FileBlobStore) s = FileBlobStore.open(s.root); // Neustart
        expect(await s.missingBlocks(m), [1, 3]);
        for (final i in await s.missingBlocks(m)) {
          await s.putBlock(m, i, BlobManifest.blockOf(bytes, i));
        }
        expect(await s.complete(m), isTrue);
        expect(await s.read(m.hash), bytes);
        expect(await s.missingBlocks(m), isEmpty);
      });

      test('falscher Block wird nicht abgelegt', () async {
        final s = create();
        final bytes = bytesOf(blobBlockSize + 1, 3);
        final m = BlobManifest.of(bytes);
        await expectLater(s.putBlock(m, 1, BlobManifest.blockOf(bytes, 0)),
            throwsA(isA<BlobIntegrityException>()));
        expect(await s.missingBlocks(m), [0, 1]);
      });

      test('Manifest lügt (Blöcke passen, Ganzes nicht): verworfen', () async {
        final s = create();
        final bytes = bytesOf(blobBlockSize + 1, 4);
        final real = BlobManifest.of(bytes);
        final lie = BlobManifest(
            hash: sha256Hex([9]), size: real.size, blocks: real.blocks);
        for (var i = 0; i < lie.blocks.length; i++) {
          await s.putBlock(lie, i, BlobManifest.blockOf(bytes, i));
        }
        await expectLater(
            s.complete(lie), throwsA(isA<BlobIntegrityException>()));
        expect(await s.has(lie.hash), isFalse);
        expect(await s.missingBlocks(lie), [0, 1]);
      });

      test('volle Platte: Fehler, nichts Halbes, danach geht es weiter',
          () async {
        final s = create();
        void full(int _) => throw const FileSystemException(
            'No space left on device', '', OSError('No space left', 28));
        final bytes = bytesOf(blobBlockSize + 3, 5);
        final m = BlobManifest.of(bytes);
        switch (s) {
          case MemoryBlobStore():
            s.debugBeforeWrite = full;
          case FileBlobStore():
            s.debugBeforeWrite = full;
        }
        await expectLater(s.put(bytes), throwsA(isA<FileSystemException>()));
        await expectLater(s.putBlock(m, 0, BlobManifest.blockOf(bytes, 0)),
            throwsA(isA<FileSystemException>()));
        expect(await s.has(m.hash), isFalse);
        expect(await s.missingBlocks(m), [0, 1]);
        switch (s) {
          case MemoryBlobStore():
            s.debugBeforeWrite = null;
          case FileBlobStore():
            s.debugBeforeWrite = null;
        }
        expect((await s.put(bytes)).hash, m.hash);
      });

      test('gleichzeitige Übertragung desselben Blobs', () async {
        final s = create();
        final bytes = bytesOf(blobBlockSize * 2 + 1, 6);
        final m = BlobManifest.of(bytes);
        Future<bool> upload(List<int> order) async {
          for (final i in order) {
            await s.putBlock(m, i, BlobManifest.blockOf(bytes, i));
          }
          return s.complete(m);
        }

        final results = await Future.wait([
          upload([0, 1, 2]),
          upload([2, 1, 0]),
          s.put(bytes).then((_) => true),
        ]);
        expect(results, everyElement(isTrue));
        expect(await s.read(m.hash), bytes);
        expect(await s.list(), [m.hash]);
      });

      test('ungültige Hashes erreichen das Dateisystem nicht', () async {
        final s = create();
        if (s is FileBlobStore) {
          expect(() => s.has('../../etc/passwd'), throwsArgumentError);
          expect(() => s.delete('../x'), throwsArgumentError);
        } else {
          expect(await s.has('../../etc/passwd'), isFalse);
        }
      });
    });
  }

  test('FileBlobStore: liegen gebliebene Zwischendateien werden entfernt',
      () async {
    final s = FileBlobStore.open('${dir.path}/blobs');
    File('${s.root}/tmp/abgebrochen').writeAsStringSync('halb');
    FileBlobStore.open(s.root);
    expect(Directory('${s.root}/tmp').listSync(), isEmpty);
  });
}
