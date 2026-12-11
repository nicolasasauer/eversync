import 'dart:convert';

import 'package:eversync/blobs_io.dart';
import 'package:eversync/eversync.dart';

/// Blobs des Relays: je Namensraum ein eigener `FileBlobStore` unter
/// [root] (Unterverzeichnis = SHA-256 des Namensraums, gekürzt). Ein Gerät
/// sieht und belegt damit nur Blobs seines Namensraums; gleicher Inhalt in
/// zwei Apps liegt zweimal da. Das Kontingent gilt je Namensraum.
final class RelayBlobs {
  RelayBlobs({required this.root, this.maxBlobBytes, this.quotaBytes});

  final String root;

  /// Größter angenommener Blob; `null`: [maxBlobSize].
  final int? maxBlobBytes;

  /// Platz je Namensraum; `null`: unbegrenzt.
  final int? quotaBytes;

  final Map<String, BlobBackend> _backends = {};

  /// Verzeichnis für [app].
  String dirFor(String app) =>
      '$root/${sha256Hex(utf8.encode(app)).substring(0, 32)}';

  /// Das [BlobBackend] für [app] (beim ersten Zugriff angelegt).
  BlobBackend backendFor(String app) => _backends[app] ??= StoreBlobBackend(
        FileBlobStore.open(dirFor(app)),
        maxBlobBytes: maxBlobBytes,
        quotaBytes: quotaBytes,
      );
}
