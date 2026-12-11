import 'dart:convert';
import 'dart:io';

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

  final Map<String, FileBlobStore> _stores = {};

  FileBlobStore _store(String app) =>
      _stores[app] ??= FileBlobStore.open(dirFor(app));

  /// Das [BlobBackend] für [app] (beim ersten Zugriff angelegt).
  BlobBackend backendFor(String app) => _backends[app] ??= StoreBlobBackend(
        _store(app),
        maxBlobBytes: maxBlobBytes,
        quotaBytes: quotaBytes,
      );

  /// Räumt in den Namensräumen [apps] auf und gibt die Zahl entfernter
  /// Blobs und Teilübertragungen zurück.
  ///
  /// Das Relay kennt keine App-Logik und damit nicht den aktuellen Zustand;
  /// sein Protokoll wird nie verdichtet. Es entfernt deshalb nur Blobs, auf
  /// die **keine** Änderung im Protokoll verweist (abgebrochene oder nie
  /// genutzte Uploads), und angefangene Übertragungen, jeweils erst, wenn
  /// sie älter als [grace] sind. Ersetzte Fotos bleiben, solange eine alte
  /// Änderung auf sie verweist. Eine falsch gehende Uhr macht das Aufräumen
  /// nur zögerlicher, nie gefährlicher (Zukunft gilt als jung).
  Future<int> collectGarbage(Relay relay, Iterable<String> apps,
      {Duration grace = const Duration(days: 7), DateTime? now}) async {
    final at = now ?? DateTime.now();
    bool old(DateTime t) => at.difference(t) >= grace;
    var removed = 0;
    for (final app in apps) {
      if (!Directory(dirFor(app)).existsSync()) continue;
      final store = _store(app);
      final referenced = <String>{};
      var after = 0;
      while (true) {
        final page = await relay.pull(app: app, after: after);
        for (final c in page.changes) {
          for (final r in blobRefsIn(c.fields)) {
            referenced.add(r.hash);
          }
        }
        after = page.lastSeq;
        if (!page.more) break;
      }
      for (final hash in await store.list()) {
        final t = store.storedAt(hash);
        if (!referenced.contains(hash) && t != null && old(t)) {
          await store.delete(hash);
          removed++;
        }
      }
      for (final MapEntry(key: hash, value: t)
          in store.partialUploads().entries) {
        if (old(t)) {
          await store.delete(hash);
          removed++;
        }
      }
    }
    return removed;
  }
}
