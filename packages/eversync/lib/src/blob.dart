import 'dart:typed_data';

import 'package:crypto/crypto.dart';

/// Größe eines Blocks bei der Übertragung und Prüfung von Blobs (256 KiB).
/// Teil des Protokolls v1; ändert sich nur mit einer neuen Manifest-Version.
const int blobBlockSize = 256 * 1024;

/// Größter erlaubter Blob (4 GiB). Größere Dateien gehören nicht in einen
/// Sync für eigene Geräte.
const int maxBlobSize = 4 * 1024 * 1024 * 1024;

/// Verfahren der Blob-Adresse. Später kommt `sha256-enc` (Hash über das
/// Chiffrat, siehe `docs/PLAN.md` 3.4) dazu.
const String blobAlgSha256 = 'sha256';

final RegExp _hexHash = RegExp(r'^[0-9a-f]{64}$');

/// Ob [hash] eine gültige Blob-Adresse ist (64 Hex-Ziffern, klein). Schützt
/// auch Dateipfade vor `../` und Ähnlichem.
bool isValidBlobHash(String hash) => _hexHash.hasMatch(hash);

/// SHA-256 von [bytes] als Hex-Text.
String sha256Hex(List<int> bytes) => sha256.convert(bytes).toString();

/// Fehler: Inhalt passt nicht zum erwarteten Hash oder zum Manifest.
final class BlobIntegrityException implements Exception {
  const BlobIntegrityException(this.message);

  final String message;

  @override
  String toString() => 'BlobIntegrityException: $message';
}

/// Verweis auf einen Blob in einem Feld einer Änderung. Inhaltsadressiert
/// und unveränderlich: Ein geändertes Bild ist ein neuer Blob mit neuem
/// Verweis.
///
/// JSON-Form (Protokoll v1):
/// `{"$blob": "sha256:<hex>", "size": 1234, "type": "image/jpeg"}`.
/// Für die Zusammenführung ist der Verweis ein gewöhnlicher Wert (Feld-LWW).
final class BlobRef {
  BlobRef({
    required this.hash,
    required this.size,
    this.type,
    this.alg = blobAlgSha256,
  }) {
    if (!isValidBlobHash(hash)) throw ArgumentError.value(hash, 'hash');
    if (size < 0 || size > maxBlobSize) throw ArgumentError.value(size, 'size');
    if (alg.isEmpty || alg.contains(':')) throw ArgumentError.value(alg, 'alg');
  }

  /// Liest die JSON-Form, `null` wenn [value] kein Blob-Verweis ist.
  /// Verweise mit unbekanntem Verfahren werden gelesen (und aufbewahrt),
  /// aber nicht als ladbar betrachtet ([isLoadable]).
  static BlobRef? tryParse(Object? value) {
    if (value is! Map) return null;
    final address = value[r'$blob'];
    final size = value['size'];
    final type = value['type'];
    if (address is! String || size is! int) return null;
    final colon = address.indexOf(':');
    if (colon <= 0) return null;
    try {
      return BlobRef(
        alg: address.substring(0, colon),
        hash: address.substring(colon + 1),
        size: size,
        type: type is String ? type : null,
      );
    } on ArgumentError {
      return null;
    }
  }

  final String alg;

  /// SHA-256 über den Inhalt (Hex, klein).
  final String hash;

  final int size;

  /// MIME-Typ, nur zur Information.
  final String? type;

  /// Ob dieses Gerät das Verfahren kennt.
  bool get isLoadable => alg == blobAlgSha256;

  Map<String, Object?> toJson() => {
        r'$blob': '$alg:$hash',
        'size': size,
        if (type != null) 'type': type,
      };

  @override
  bool operator ==(Object other) =>
      other is BlobRef &&
      other.alg == alg &&
      other.hash == hash &&
      other.size == size &&
      other.type == type;

  @override
  int get hashCode => Object.hash(alg, hash, size, type);

  @override
  String toString() => 'BlobRef($alg:$hash, $size)';
}

/// Alle Blob-Verweise in [value] (z. B. den Feldern einer Änderung oder
/// eines Datensatzes), auch verschachtelt.
List<BlobRef> blobRefsIn(Object? value) {
  final found = <BlobRef>[];
  void walk(Object? v) {
    final ref = BlobRef.tryParse(v);
    if (ref != null) {
      found.add(ref);
    } else if (v is Map) {
      v.values.forEach(walk);
    } else if (v is List) {
      v.forEach(walk);
    }
  }

  walk(value);
  return found;
}

/// Bauplan eines Blobs für die Übertragung in Blöcken: Hash und Größe des
/// Ganzen, Hash je Block. Damit lässt sich jeder Block einzeln prüfen und
/// eine abgebrochene Übertragung fortsetzen.
final class BlobManifest {
  BlobManifest({
    required this.hash,
    required this.size,
    required List<String> blocks,
    this.blockSize = blobBlockSize,
  }) : blocks = List.unmodifiable(blocks) {
    if (!isValidBlobHash(hash)) throw ArgumentError.value(hash, 'hash');
    if (blockSize != blobBlockSize) {
      throw ArgumentError.value(blockSize, 'blockSize');
    }
    if (size < 0 || size > maxBlobSize) throw ArgumentError.value(size, 'size');
    if (blocks.length != blockCount(size)) {
      throw ArgumentError.value(blocks.length, 'blocks', 'passt nicht zu size');
    }
    if (!blocks.every(isValidBlobHash)) {
      throw ArgumentError.value(blocks, 'blocks');
    }
  }

  /// Manifest für [bytes].
  factory BlobManifest.of(List<int> bytes) => BlobManifest(
        hash: sha256Hex(bytes),
        size: bytes.length,
        blocks: [
          for (var i = 0; i < blockCount(bytes.length); i++)
            sha256Hex(blockOf(bytes, i)),
        ],
      );

  /// Liest die JSON-Form; wirft [FormatException].
  factory BlobManifest.fromJson(Map<String, Object?> json) {
    try {
      return BlobManifest(
        hash: json['hash']! as String,
        size: json['size']! as int,
        blockSize: json['blockSize']! as int,
        blocks: [for (final b in json['blocks']! as List) b as String],
      );
    } on Object catch (e) {
      throw FormatException('Ungültiges Blob-Manifest: $e');
    }
  }

  final String hash;
  final int size;
  final int blockSize;
  final List<String> blocks;

  /// Anzahl der Blöcke für [size] Bytes.
  static int blockCount(int size) =>
      (size + blobBlockSize - 1) ~/ blobBlockSize;

  /// Block [index] aus [bytes].
  static List<int> blockOf(List<int> bytes, int index) {
    final start = index * blobBlockSize;
    final end = start + blobBlockSize < bytes.length
        ? start + blobBlockSize
        : bytes.length;
    return bytes is Uint8List
        ? Uint8List.sublistView(bytes, start, end)
        : bytes.sublist(start, end);
  }

  /// Erwartete Länge von Block [index].
  int blockLength(int index) {
    RangeError.checkValidIndex(index, blocks, 'index');
    return index == blocks.length - 1 ? size - index * blockSize : blockSize;
  }

  /// Prüft Block [index]; wirft [BlobIntegrityException].
  void checkBlock(int index, List<int> bytes) {
    if (bytes.length != blockLength(index) ||
        sha256Hex(bytes) != blocks[index]) {
      throw BlobIntegrityException('Block $index von $hash ist fehlerhaft');
    }
  }

  BlobRef ref({String? type}) => BlobRef(hash: hash, size: size, type: type);

  Map<String, Object?> toJson() => {
        'hash': hash,
        'size': size,
        'blockSize': blockSize,
        'blocks': blocks,
      };
}

/// Lokaler Speicher für Blobs. Implementierungen: [MemoryBlobStore],
/// `FileBlobStore` (`package:eversync/blobs_io.dart`).
///
/// Zusagen:
/// - Ein Blob ist erst sichtbar ([has], [read], [list]), wenn er vollständig
///   und gegen seinen Hash geprüft ist. Halbe Blobs gibt es nie.
/// - Jeder Block wird beim Schreiben gegen das Manifest geprüft.
/// - Eine abgebrochene Übertragung lässt sich fortsetzen ([missingBlocks]).
/// - Derselbe Inhalt liegt nur einmal da, egal wie viele Verweise.
/// - Mehrere gleichzeitige Schreiber desselben Blobs stören sich nicht.
abstract interface class BlobStore {
  Future<bool> has(String hash);

  /// Der Inhalt, `null` wenn nicht (vollständig) vorhanden.
  Future<Uint8List?> read(String hash);

  /// Legt [bytes] ab (nichts geschieht, wenn schon vorhanden) und gibt den
  /// Verweis zurück.
  Future<BlobRef> put(List<int> bytes, {String? type});

  /// Blöcke, die für [manifest] noch fehlen (leer, wenn der Blob schon da
  /// ist).
  Future<List<int>> missingBlocks(BlobManifest manifest);

  /// Beginnt (oder setzt fort) eine Übertragung: merkt sich [manifest]
  /// dauerhaft, damit Blöcke auch nach einem Neustart zugeordnet werden
  /// können, und gibt die fehlenden Blöcke zurück.
  Future<List<int>> startUpload(BlobManifest manifest);

  /// Das Manifest einer begonnenen, noch nicht fertigen Übertragung.
  Future<BlobManifest?> uploadManifest(String hash);

  /// Belegter Platz in Bytes (fertige Blobs und angefangene Blöcke).
  Future<int> usedBytes();

  /// Legt Block [index] ab; wirft [BlobIntegrityException], wenn er nicht
  /// zum Manifest passt.
  Future<void> putBlock(BlobManifest manifest, int index, List<int> bytes);

  /// Setzt den Blob zusammen, sobald alle Blöcke da sind, prüft den
  /// Gesamt-Hash und macht ihn sichtbar. `true`, wenn der Blob danach
  /// vorhanden ist; `false`, wenn noch Blöcke fehlen. Wirft
  /// [BlobIntegrityException], wenn das Ganze nicht zum Hash passt (die
  /// Teile werden dann verworfen).
  Future<bool> complete(BlobManifest manifest);

  /// Manifest eines vorhandenen Blobs (zum Ausliefern), sonst `null`.
  Future<BlobManifest?> manifest(String hash);

  /// Entfernt einen Blob (und eine angefangene Übertragung dafür).
  Future<void> delete(String hash);

  /// Hashes aller vollständigen Blobs.
  Future<List<String>> list();
}

/// [BlobStore] im Arbeitsspeicher, für Tests und kleine Werkzeuge.
final class MemoryBlobStore implements BlobStore {
  final Map<String, Uint8List> _blobs = {};
  final Map<String, Map<int, Uint8List>> _partial = {};
  final Map<String, BlobManifest> _uploads = {};

  @override
  Future<List<int>> startUpload(BlobManifest manifest) async {
    if (!_blobs.containsKey(manifest.hash)) _uploads[manifest.hash] = manifest;
    return missingBlocks(manifest);
  }

  @override
  Future<BlobManifest?> uploadManifest(String hash) async => _uploads[hash];

  @override
  Future<int> usedBytes() async {
    var total = 0;
    for (final b in _blobs.values) {
      total += b.length;
    }
    for (final parts in _partial.values) {
      for (final b in parts.values) {
        total += b.length;
      }
    }
    return total;
  }

  /// Nur für Tests: wird vor jedem Ablegen eines Blocks aufgerufen und kann
  /// werfen (z. B. volle Platte).
  void Function(int bytes)? debugBeforeWrite;

  @override
  Future<bool> has(String hash) async => _blobs.containsKey(hash);

  @override
  Future<Uint8List?> read(String hash) async {
    final b = _blobs[hash];
    return b == null ? null : Uint8List.fromList(b);
  }

  @override
  Future<BlobRef> put(List<int> bytes, {String? type}) async {
    final m = BlobManifest.of(bytes);
    if (!_blobs.containsKey(m.hash)) {
      debugBeforeWrite?.call(bytes.length);
      _blobs[m.hash] = Uint8List.fromList(bytes);
    }
    return m.ref(type: type);
  }

  @override
  Future<List<int>> missingBlocks(BlobManifest manifest) async {
    if (_blobs.containsKey(manifest.hash)) return const [];
    final have = _partial[manifest.hash] ?? const {};
    return [
      for (var i = 0; i < manifest.blocks.length; i++)
        if (!have.containsKey(i)) i,
    ];
  }

  @override
  Future<void> putBlock(
      BlobManifest manifest, int index, List<int> bytes) async {
    manifest.checkBlock(index, bytes);
    if (_blobs.containsKey(manifest.hash)) return;
    debugBeforeWrite?.call(bytes.length);
    (_partial[manifest.hash] ??= {})[index] = Uint8List.fromList(bytes);
  }

  @override
  Future<bool> complete(BlobManifest manifest) async {
    if (_blobs.containsKey(manifest.hash)) {
      _partial.remove(manifest.hash);
      _uploads.remove(manifest.hash);
      return true;
    }
    if ((await missingBlocks(manifest)).isNotEmpty) return false;
    final parts = _partial[manifest.hash];
    // Ein gleichzeitiger Aufruf hat die Teile schon zusammengesetzt (oder
    // es sind gar keine nötig: leerer Blob).
    if (parts == null && manifest.blocks.isNotEmpty) {
      return _blobs.containsKey(manifest.hash);
    }
    final all = BytesBuilder(copy: false);
    for (var i = 0; i < manifest.blocks.length; i++) {
      all.add(parts![i]!);
    }
    final bytes = all.takeBytes();
    _partial.remove(manifest.hash);
    _uploads.remove(manifest.hash);
    if (bytes.length != manifest.size || sha256Hex(bytes) != manifest.hash) {
      throw BlobIntegrityException('Blob ${manifest.hash} passt nicht');
    }
    _blobs[manifest.hash] = bytes;
    return true;
  }

  @override
  Future<BlobManifest?> manifest(String hash) async {
    final b = _blobs[hash];
    return b == null ? null : BlobManifest.of(b);
  }

  @override
  Future<void> delete(String hash) async {
    _blobs.remove(hash);
    _partial.remove(hash);
    _uploads.remove(hash);
  }

  @override
  Future<List<String>> list() async => _blobs.keys.toList()..sort();
}
