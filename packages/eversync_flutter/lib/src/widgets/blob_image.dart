import 'dart:typed_data';

import 'package:eversync/eversync.dart';
// Ab Flutter 3.47 heißt das Paket `material_ui`; das gibt es unter der
// Mindestversion 3.38 nicht. Umstellen, wenn die Mindestversion steigt.
// ignore: deprecated_member_use
import 'package:flutter/material.dart';

import '../ever_sync.dart';

/// Ein Bild aus einem Blob-Verweis: lokal sofort, sonst bei Bedarf vom
/// Relay oder einem gekoppelten Gerät geladen. Während des Ladens
/// [placeholder], wenn es nicht geht (offline, nie geladen) [error].
class EverSyncBlobImage extends StatefulWidget {
  EverSyncBlobImage({
    super.key,
    required EverSync sync,
    required this.ref,
    this.fit,
    this.width,
    this.height,
    this.placeholder,
    this.error,
  }) : load = sync.blob;

  /// Mit eigener Ladefunktion (z. B. für Tests oder einen Zwischenspeicher).
  const EverSyncBlobImage.loader({
    super.key,
    required this.load,
    required this.ref,
    this.fit,
    this.width,
    this.height,
    this.placeholder,
    this.error,
  });

  /// Lädt den Inhalt eines Verweises (Standard: `EverSync.blob`).
  final Future<Uint8List> Function(BlobRef ref) load;

  /// Verweis aus einem Feld (`BlobRef.tryParse(values['foto'])`).
  final BlobRef ref;
  final BoxFit? fit;
  final double? width;
  final double? height;
  final Widget? placeholder;
  final Widget? error;

  @override
  State<EverSyncBlobImage> createState() => _EverSyncBlobImageState();
}

class _EverSyncBlobImageState extends State<EverSyncBlobImage> {
  late Future<Uint8List> _bytes = widget.load(widget.ref);

  @override
  void didUpdateWidget(EverSyncBlobImage old) {
    super.didUpdateWidget(old);
    if (old.ref != widget.ref) _bytes = widget.load(widget.ref);
  }

  @override
  Widget build(BuildContext context) => FutureBuilder<Uint8List>(
    future: _bytes,
    builder: (context, snapshot) {
      if (snapshot.hasData) {
        return Image.memory(
          snapshot.data!,
          fit: widget.fit,
          width: widget.width,
          height: widget.height,
          errorBuilder: (_, _, _) => _error(),
        );
      }
      if (snapshot.hasError) return _error();
      return SizedBox(
        width: widget.width,
        height: widget.height,
        child:
            widget.placeholder ??
            const Center(child: CircularProgressIndicator()),
      );
    },
  );

  Widget _error() => SizedBox(
    width: widget.width,
    height: widget.height,
    child:
        widget.error ??
        const Center(
          child: Icon(
            Icons.image_not_supported_outlined,
            semanticLabel: 'Bild nicht verfügbar',
          ),
        ),
  );
}
