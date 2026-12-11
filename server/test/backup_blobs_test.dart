/// Sicherung mit Blobs (`--backup-blobs`, Standard aus).
@TestOn('vm && !windows')
library;

import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:eversync/blobs_io.dart';
import 'package:eversync/eversync.dart';
import 'package:eversync_server/eversync_server.dart';
import 'package:eversync_sqlite/eversync_sqlite.dart';
import 'package:test/test.dart';

import 'support/harness.dart';

Uint8List bytesOf(int length, [int seed = 1]) {
  final r = Random(seed);
  return Uint8List.fromList([for (var i = 0; i < length; i++) r.nextInt(256)]);
}

int links(String path) => int.parse(
    (Process.runSync('stat', ['-c', '%h', path]).stdout as String).trim());

void main() {
  late Directory dir;
  String path(String name) => '${dir.path}/$name';
  setUp(() => dir = tempDir());
  tearDown(() => dir.deleteSync(recursive: true));

  Future<SqliteRelayStore> data() async {
    Directory(path('data')).createSync();
    loadOrCreateIdentity(path('data/identity.json'), name: 'pi');
    return SqliteRelayStore.open(path('data/relay.db'));
  }

  /// Ein Blob im Speicher des Namensraums, dazu eine Teilübertragung.
  Future<(String, FileBlobStore)> blobs() async {
    final relayBlobs = RelayBlobs(root: path('data/blobs'));
    final store = FileBlobStore.open(relayBlobs.dirFor(bachelor));
    final ref = await store.put(bytesOf(1000));
    final partial = BlobManifest.of(bytesOf(blobBlockSize + 1, 2));
    await store.startUpload(partial);
    await store.putBlock(
        partial, 0, BlobManifest.blockOf(bytesOf(blobBlockSize + 1, 2), 0));
    return (ref.hash, store);
  }

  test('Standard: ohne Blobs', () async {
    final store = await data();
    addTearDown(store.close);
    await blobs();
    expect(const ServerConfig(dataDir: 'x').backup.blobDir, isNull);
    final b = await writeBackup(
        store: store, dataDir: path('data'), backupDir: path('backups'));
    expect(Directory('$b/blobs').existsSync(), isFalse);
  });

  test('mit Blobs: nur fertige, zweite Sicherung teilt den Platz', () async {
    final store = await data();
    addTearDown(store.close);
    final (hash, _) = await blobs();
    Future<String> backup(DateTime at) => writeBackup(
        store: store,
        dataDir: path('data'),
        backupDir: path('backups'),
        blobDir: path('data/blobs'),
        now: at);
    final first = await backup(DateTime.utc(2026, 12, 1));
    final files = Directory('$first/blobs')
        .listSync(recursive: true)
        .whereType<File>()
        .map((f) => f.uri.pathSegments.last)
        .toList();
    expect(files, [hash], reason: 'keine Teilübertragung, kein manifest.json');
    final second = await backup(DateTime.utc(2026, 12, 2));
    final rel = Directory('$first/blobs')
        .listSync(recursive: true)
        .whereType<File>()
        .single
        .path
        .substring(first.length);
    expect(links('$second$rel'), 2, reason: 'hart verlinkt statt kopiert');
  });

  test('verfälschter Blob im Speicher: Sicherung scheitert, nichts Halbes',
      () async {
    final store = await data();
    addTearDown(store.close);
    final (hash, blobStore) = await blobs();
    final f = Directory(blobStore.root)
        .listSync(recursive: true)
        .whereType<File>()
        .firstWhere((f) => f.uri.pathSegments.last == hash);
    f.writeAsBytesSync([1, 2, 3]);
    await expectLater(
        writeBackup(
            store: store,
            dataDir: path('data'),
            backupDir: path('backups'),
            blobDir: path('data/blobs')),
        throwsStateError);
    expect(listBackups(path('backups')), isEmpty);
    expect(
        Directory(path('backups'))
            .listSync()
            .where((e) => e.path.contains('.tmp-')),
        isEmpty);
  });

  test('restore bringt die Blobs zurück, vorhandene bleiben', () async {
    final store = await data();
    final (hash, _) = await blobs();
    final b = await writeBackup(
        store: store,
        dataDir: path('data'),
        backupDir: path('backups'),
        blobDir: path('data/blobs'));
    await store.close();
    Directory(path('data/blobs')).deleteSync(recursive: true);
    final other = FileBlobStore.open(
        RelayBlobs(root: path('data/blobs')).dirFor(bachelor));
    final kept = await other.put(bytesOf(10, 9));
    restoreBackup(from: b, dataDir: path('data'));
    final restored = FileBlobStore.open(
        RelayBlobs(root: path('data/blobs')).dirFor(bachelor));
    expect(await restored.list(), unorderedEquals([hash, kept.hash]));
    expect(await restored.read(hash), bytesOf(1000));
  });

  test('CLI: backup --backup-blobs', () async {
    final store = await data();
    final (hash, _) = await blobs();
    await store.close();
    final log = <String>[];
    expect(
        await runCli(['--data', path('data'), 'backup', '--backup-blobs'],
            log: log.add),
        0);
    final b = listBackups(path('data/backups')).single;
    expect(
        Directory('${b.path}/blobs')
            .listSync(recursive: true)
            .whereType<File>()
            .map((f) => f.uri.pathSegments.last),
        [hash]);
  });
}
