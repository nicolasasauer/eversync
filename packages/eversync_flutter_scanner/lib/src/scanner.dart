// Ab Flutter 3.47 heißt das Paket `material_ui`; das gibt es unter der
// Mindestversion 3.24 nicht. Umstellen, wenn die Mindestversion steigt.
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:eversync_flutter/eversync_flutter.dart';
import 'package:mobile_scanner/mobile_scanner.dart';

/// Öffnet den Scanner und gibt den Inhalt des ersten eversync-QR-Codes
/// zurück, `null` bei Abbruch. Passt als `scanQrCode` für
/// [EverSyncDevicesPage] und [connectDevice].
Future<String?> scanEverSyncQrCode(BuildContext context) =>
    Navigator.push<String>(context,
        MaterialPageRoute(builder: (_) => const EverSyncScannerPage()));

/// Der erste Wert, der eine gültige eversync-Einladung ist (wie
/// `PairingTarget.fromUri` sie liest), sonst `null`.
String? pickEverSyncCode(Iterable<String?> values) {
  for (final v in values) {
    if (v == null) continue;
    final uri = Uri.tryParse(v.trim());
    if (uri == null) continue;
    try {
      PairingTarget.fromUri(uri);
      return v.trim();
    } on FormatException {
      continue;
    }
  }
  return null;
}

/// Vollbild-Scanner: schließt sich mit dem ersten eversync-QR-Code. Andere
/// QR-Codes werden ignoriert, mit einem Hinweis.
class EverSyncScannerPage extends StatefulWidget {
  const EverSyncScannerPage({super.key, this.camera});

  /// Nur für Tests: ersetzt die Kamera. Bekommt den Rückruf für erkannte
  /// Werte.
  final Widget Function(void Function(Iterable<String?> values) onValues)?
      camera;

  @override
  State<EverSyncScannerPage> createState() => _EverSyncScannerPageState();
}

class _EverSyncScannerPageState extends State<EverSyncScannerPage> {
  MobileScannerController? _controller;
  bool _done = false;
  bool _foreign = false;

  @override
  void initState() {
    super.initState();
    if (widget.camera == null) {
      _controller = MobileScannerController(formats: [BarcodeFormat.qrCode]);
    }
  }

  @override
  void dispose() {
    _controller?.dispose();
    super.dispose();
  }

  void _onValues(Iterable<String?> values) {
    if (_done || !mounted) return;
    final code = pickEverSyncCode(values);
    if (code == null) {
      if (values.any((v) => v != null) && !_foreign) {
        setState(() => _foreign = true);
      }
      return;
    }
    _done = true;
    Navigator.pop(context, code);
  }

  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(title: const Text('QR-Code scannen')),
        body: Column(
          children: [
            Expanded(
              child: widget.camera?.call(_onValues) ??
                  MobileScanner(
                    controller: _controller,
                    onDetect: (capture) => _onValues(
                        [for (final b in capture.barcodes) b.rawValue]),
                  ),
            ),
            Padding(
              padding: const EdgeInsets.all(16),
              child: Text(
                _foreign
                    ? 'Das ist kein eversync-QR-Code. Bitte den Code von '
                        '„Gerät hinzufügen“ scannen.'
                    : 'Den QR-Code von „Gerät hinzufügen“ auf dem anderen '
                        'Gerät oder in der Weboberfläche des Relays scannen.',
                textAlign: TextAlign.center,
              ),
            ),
          ],
        ),
      );
}
