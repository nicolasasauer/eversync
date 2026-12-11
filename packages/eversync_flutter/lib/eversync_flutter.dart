/// eversync in Flutter-Apps: [EverSync] öffnet Speicher und Identität,
/// startet Server und Planer und hängt am Lebenszyklus der App. Dazu
/// Widgets für Status, Geräte koppeln und „Powered by EverSync“.
library;

export 'package:eversync/eversync.dart';
export 'package:eversync_device/eversync_device.dart';

export 'src/ever_sync.dart'
    show
        EverSync,
        EverSyncState,
        deviceIdFor,
        loadOrCreateDeviceIdentity,
        useSystemSqliteOnLinux;
export 'src/identity_vault.dart'
    show
        FileIdentityVault,
        IdentityVault,
        SecureIdentityVault,
        loadOrCreateIdentityIn;
export 'src/widgets/devices_page.dart'
    show
        EverSyncDevicesPage,
        ScanQrCode,
        confirmRemove,
        connectDevice,
        pairingErrorText,
        showInvitation;
export 'src/widgets/powered_by.dart' show PoweredByEverSync;
export 'src/widgets/qr_view.dart' show QrCodeView;
export 'src/widgets/status.dart'
    show EverSyncStatusTile, SyncStatusText, describeSyncState;
