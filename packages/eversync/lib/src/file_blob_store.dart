import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

import 'blob.dart';

/// [BlobStore] in einem Verzeichnis:
///
/// ```
/// <root>/blobs/<ab>/<hash>        fertige Blobs, unveränderlich
/// <root>/partial/<hash>/<index>   geprüfte Blöcke einer laufenden Übertragung
/// <root>/tmp/                     Zwischendateien, beim Öffnen geleert
/// ```
///
/// Jede Datei entsteht zuerst unter `tmp/` und wird nach der Prüfung
/// umbenannt (atomar im selben Dateisystem). Ein Absturz hinterlässt
/// höchstens Zwischendateien, nie halbe Blöcke oder halbe Blobs.
final class FileBlobStore implements BlobStore {
  FileBlobStore._(this.root);

  /// Öffnet (oder legt an) den Speicher unter [root] und räumt liegen
  /// gebliebene Zwischendateien weg.
  static FileBlobStore open(String root) {
    final store = FileBlobStore._(root);
    for (final d in ['blobs', 'partial']) {
      Directory('$root/$d').createSync(recursive: true);
    }
    final tmp = Directory('$root/tmp');
    if (tmp.existsSync()) tmp.deleteSync(recursive: true);
    tmp.createSync(recursive: true);
    return store;
  }

  final String root;
  final Random _random = Random.secure();

  /// Nur für Tests: wird vor jedem Schreiben einer Datei aufgerufen und kann
  /// werfen (z. B. volle Platte).
  void Function(int bytes)? debugBeforeWrite;

  File _blobFile(String hash) {
    _checkHash(hash);
    return File('$root/blobs/${hash.substring(0, 2)}/$hash');
  }

  Directory _partialDir(String hash) {
    _checkHash(hash);
    return Directory('$root/partial/$hash');
  }

  static void _checkHash(String hash) {
    if (!isValidBlobHash(hash)) throw ArgumentError.value(hash, 'hash');
  }

  /// Schreibt [bytes] über eine Zwischendatei nach [target].
  Future<void> _writeAtomic(File target, List<int> bytes) async {
    debugBeforeWrite?.call(bytes.length);
    final tmp = File('$root/tmp/${_random.nextInt(1 << 32)}-'
        '${DateTime.now().microsecondsSinceEpoch}');
    try {
      await tmp.writeAsBytes(bytes, flush: true);
      target.parent.createSync(recursive: true);
      await _publish(tmp, target);
    } finally {
      if (tmp.existsSync()) tmp.deleteSync();
    }
  }

  /// Benennt [tmp] in [target] um. Gibt es [target] schon (gleichzeitiger
  /// Schreiber mit demselben, geprüften Inhalt), bleibt es.
  static Future<void> _publish(File tmp, File target) async {
    if (target.existsSync()) return;
    try {
      await tmp.rename(target.path);
    } on FileSystemException {
      // Windows: Ziel ist inzwischen von einem anderen Schreiber angelegt.
      if (!target.existsSync()) rethrow;
    }
  }

  @override
  Future<bool> has(String hash) async => _blobFile(hash).existsSync();

  @override
  Future<List<int>> startUpload(BlobManifest manifest) async {
    if (!await has(manifest.hash)) {
      final f = File('${_partialDir(manifest.hash).path}/manifest.json');
      if (!f.existsSync()) {
        await _writeAtomic(f, utf8.encode(jsonEncode(manifest.toJson())));
      }
    }
    return missingBlocks(manifest);
  }

  @override
  Future<BlobManifest?> uploadManifest(String hash) async {
    final f = File('${_partialDir(hash).path}/manifest.json');
    if (!f.existsSync()) return null;
    try {
      return BlobManifest.fromJson(
          jsonDecode(await f.readAsString()) as Map<String, Object?>);
    } on Object {
      return null; // kaputt: Übertragung beginnt neu
    }
  }

  @override
  Future<int> usedBytes() async {
    var total = 0;
    for (final d in ['blobs', 'partial']) {
      final dir = Directory('$root/$d');
      if (!dir.existsSync()) continue;
      for (final e in dir.listSync(recursive: true)) {
        if (e is File) total += e.lengthSync();
      }
    }
    return total;
  }

  @override
  Future<Uint8List?> read(String hash) async {
    final f = _blobFile(hash);
    if (!f.existsSync()) return null;
    try {
      return await f.readAsBytes();
    } on PathNotFoundException {
      return null; // gerade gelöscht
    }
  }

  @override
  Future<BlobRef> put(List<int> bytes, {String? type}) async {
    final ref = BlobRef(hash: sha256Hex(bytes), size: bytes.length, type: type);
    final f = _blobFile(ref.hash);
    if (!f.existsSync()) await _writeAtomic(f, bytes);
    return ref;
  }

  @override
  Future<List<int>> missingBlocks(BlobManifest manifest) async {
    if (await has(manifest.hash)) return const [];
    final dir = _partialDir(manifest.hash);
    return [
      for (var i = 0; i < manifest.blocks.length; i++)
        if (!File('${dir.path}/$i').existsSync()) i,
    ];
  }

  @override
  Future<void> putBlock(
      BlobManifest manifest, int index, List<int> bytes) async {
    manifest.checkBlock(index, bytes);
    if (await has(manifest.hash)) return;
    await _writeAtomic(
        File('${_partialDir(manifest.hash).path}/$index'), bytes);
  }

  @override
  Future<bool> complete(BlobManifest manifest) async {
    final target = _blobFile(manifest.hash);
    final dir = _partialDir(manifest.hash);
    if (target.existsSync()) {
      if (dir.existsSync()) dir.deleteSync(recursive: true);
      return true;
    }
    if ((await missingBlocks(manifest)).isNotEmpty) return false;
    debugBeforeWrite?.call(manifest.size);
    final tmp = File('$root/tmp/${manifest.hash}-${_random.nextInt(1 << 32)}');
    try {
      final sink = tmp.openWrite();
      final digest = _DigestSink();
      final hasher = sha256.startChunkedConversion(digest);
      var size = 0;
      try {
        for (var i = 0; i < manifest.blocks.length; i++) {
          final block = await File('${dir.path}/$i').readAsBytes();
          // Blöcke wurden beim Schreiben geprüft; hier zählt das Ganze.
          size += block.length;
          hasher.add(block);
          sink.add(block);
        }
        await sink.flush();
      } finally {
        await sink.close();
      }
      hasher.close();
      if (size != manifest.size || digest.value.toString() != manifest.hash) {
        if (dir.existsSync()) dir.deleteSync(recursive: true);
        throw BlobIntegrityException('Blob ${manifest.hash} passt nicht');
      }
      target.parent.createSync(recursive: true);
      await _publish(tmp, target);
      if (dir.existsSync()) dir.deleteSync(recursive: true);
      return true;
    } on PathNotFoundException {
      // Ein gleichzeitiger Schreiber hat die Teile schon verbraucht.
      return target.existsSync();
    } finally {
      if (tmp.existsSync()) tmp.deleteSync();
    }
  }

  /// Wann der Blob abgelegt wurde (Änderungszeit der Datei), `null` wenn
  /// nicht vorhanden.
  DateTime? storedAt(String hash) {
    final f = _blobFile(hash);
    return f.existsSync() ? f.lastModifiedSync() : null;
  }

  /// Angefangene Übertragungen mit dem Zeitpunkt ihres letzten Blocks.
  Map<String, DateTime> partialUploads() => {
        for (final e in Directory('$root/partial').listSync())
          if (e is Directory &&
              isValidBlobHash(
                  e.uri.pathSegments.lastWhere((s) => s.isNotEmpty)))
            e.uri.pathSegments.lastWhere((s) => s.isNotEmpty): [
              e.statSync().modified,
              for (final f in e.listSync())
                if (f is File) f.lastModifiedSync(),
            ].reduce((a, b) => a.isAfter(b) ? a : b),
      };

  @override
  Future<BlobManifest?> manifest(String hash) async {
    final bytes = await read(hash);
    return bytes == null ? null : BlobManifest.of(bytes);
  }

  @override
  Future<void> delete(String hash) async {
    final f = _blobFile(hash);
    if (f.existsSync()) f.deleteSync();
    final dir = _partialDir(hash);
    if (dir.existsSync()) dir.deleteSync(recursive: true);
  }

  @override
  Future<List<String>> list() async {
    final dir = Directory('$root/blobs');
    if (!dir.existsSync()) return [];
    return [
      for (final e in dir.listSync(recursive: true))
        if (e is File && isValidBlobHash(e.uri.pathSegments.last))
          e.uri.pathSegments.last,
    ]..sort();
  }
}

final class _DigestSink implements Sink<Digest> {
  late Digest value;

  @override
  void add(Digest data) => value = data;

  @override
  void close() {}
}
