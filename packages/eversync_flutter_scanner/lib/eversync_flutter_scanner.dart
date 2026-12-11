/// Kamera-Scanner für die Kopplung in `eversync_flutter`.
///
/// ```dart
/// EverSyncDevicesPage(sync: sync, scanQrCode: scanEverSyncQrCode);
/// ```
library;

export 'src/scanner.dart'
    show EverSyncScannerPage, pickEverSyncCode, scanEverSyncQrCode;
