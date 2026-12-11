/// `EverSyncBlobImage`: Anzeige während des Ladens, Bild, Fehlerzeichen.
/// Das echte Laden über Geräte prüft `blobs_test.dart`.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:eversync_flutter/eversync_flutter.dart';
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

/// 1×1 PNG.
final png = base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg==',
);

void main() {
  testWidgets('lädt, zeigt das Bild, sonst ein Fehlerzeichen', (tester) async {
    final ok = BlobRef(hash: sha256Hex(png), size: png.length);
    final missing = BlobRef(hash: sha256Hex([9]), size: 1);
    final pending = <BlobRef, Completer<Uint8List>>{
      ok: Completer(),
      missing: Completer(),
    };
    await tester.pumpWidget(
      MaterialApp(
        home: Column(
          children: [
            for (final r in [ok, missing])
              EverSyncBlobImage.loader(
                load: (ref) => pending[ref]!.future,
                ref: r,
                width: 10,
                height: 10,
              ),
          ],
        ),
      ),
    );
    expect(find.byType(CircularProgressIndicator), findsNWidgets(2));
    pending[ok]!.complete(png);
    pending[missing]!.completeError(StateError('offline'));
    await tester.pump();
    expect(find.byType(Image), findsOneWidget);
    expect(find.bySemanticsLabel('Bild nicht verfügbar'), findsOneWidget);
  });

  testWidgets('neuer Verweis lädt neu', (tester) async {
    final loads = <BlobRef>[];
    Widget image(BlobRef r) => MaterialApp(
      home: EverSyncBlobImage.loader(
        load: (ref) {
          loads.add(ref);
          return Completer<Uint8List>().future;
        },
        ref: r,
      ),
    );
    final a = BlobRef(hash: sha256Hex([1]), size: 1);
    final b = BlobRef(hash: sha256Hex([2]), size: 1);
    await tester.pumpWidget(image(a));
    await tester.pumpWidget(image(a));
    await tester.pumpWidget(image(b));
    expect(loads, [a, b]);
  });
}
