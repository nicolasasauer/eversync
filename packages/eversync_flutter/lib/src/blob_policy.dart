import 'package:eversync/eversync.dart';

/// Wie `EverSync` mit Blobs (Bildern, Dateien) umgeht. Nach jeder
/// Sync-Runde: hochladen zum Relay, vorab laden nach dieser Richtlinie,
/// höchstens einmal am Tag aufräumen.
final class BlobPolicy {
  const BlobPolicy({
    this.prefetchMaxBytes = 0,
    this.prefetch,
    this.allowPrefetch,
    this.collectAfter = const Duration(days: 7),
  });

  /// Blobs bis zu dieser Größe vorab laden, damit sie offline da sind.
  /// `0` (Standard): nichts vorab laden, nur bei Bedarf (`EverSync.blob`).
  final int prefetchMaxBytes;

  /// Auswahl fürs Vorabladen, z. B. nur Vorschaubilder.
  final bool Function(BlobRef ref)? prefetch;

  /// Wird vor jedem Blob gefragt, z. B. „noch im WLAN?“ (die App kennt das
  /// Netz, das Paket bringt dafür keine Abhängigkeit mit).
  final bool Function()? allowPrefetch;

  /// Lokale Blobs ohne Verweis nach dieser Frist entfernen; `null`: nie.
  final Duration? collectAfter;
}
