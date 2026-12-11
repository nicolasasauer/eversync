# eversync_flutter_scanner

Optionaler Kamera-Scanner für die Kopplung in
[`eversync_flutter`](../eversync_flutter). Ohne dieses Paket bleibt in
`EverSyncDevicesPage` das Abtippen des Codes.

```dart
import 'package:eversync_flutter_scanner/eversync_flutter_scanner.dart';

EverSyncDevicesPage(sync: sync, scanQrCode: scanEverSyncQrCode);
```

- `scanEverSyncQrCode(context)` öffnet `EverSyncScannerPage` und gibt den
  ersten **eversync**-QR-Code zurück (`null` bei Abbruch). Andere QR-Codes
  werden ignoriert, die Seite zeigt dann einen Hinweis.
- `pickEverSyncCode(values)` prüft Werte wie `PairingTarget.fromUri`.
- Kamera über [`mobile_scanner`](https://pub.dev/packages/mobile_scanner)
  (Mindestversion Flutter 3.38 wie `eversync_flutter`).

## Plattformen

| Plattform | Einrichtung in der App |
|---|---|
| Android | nichts weiter (die Kamera-Berechtigung bringt `mobile_scanner` mit) |
| iOS | `NSCameraUsageDescription` in `Info.plist` |
| macOS | `NSCameraUsageDescription` in `Info.plist`, Entitlement `com.apple.security.device.camera` |
| Web | HTTPS |
| Windows, Linux | keine Kamera-Unterstützung: das Paket nicht einbinden bzw. `scanQrCode` dort weglassen |

## Tests

```sh
flutter test
```

`test/scanner_test.dart`: nur gültige Einladungen werden angenommen,
fremder Code zeigt einen Hinweis, doppelt erkannter Code schließt die Seite
nur einmal, Abbrechen gibt `null` zurück. Die Kamera wird im Test ersetzt.
