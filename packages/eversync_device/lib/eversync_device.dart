/// Geräte als Gegenstelle für eversync: Server auf dem Gerät (TLS mit
/// geprüften Fingerabdrücken), Kopplung per QR-Code oder Code zum Abtippen,
/// synchronisierte Geräteliste.
///
/// ```dart
/// final mesh = await DeviceMesh.start(
///     replica: replica, identity: identity, name: 'Laptop');
/// // Gerät A:
/// final invitation = await mesh.invite(); // invitation.uri als QR-Code
/// // Gerät B:
/// await mesh.pair(PairingTarget.fromUri(gescannt));
/// // danach regelmäßig auf allen Geräten:
/// await mesh.syncAll();
/// ```
library;

export 'src/client.dart'
    show
        DeviceTransport,
        PairingResult,
        PeerUnreachable,
        RelayAlreadyPaired,
        fallbackHeader,
        pairWith;
export 'src/devices.dart'
    show
        DeviceRecord,
        activeRelayOf,
        deviceRole,
        readDevice,
        readDevices,
        relayRole,
        writeDeviceIfChanged;
export 'src/gate.dart'
    show GateSession, Membership, PeerGate, readBody, readJson, respondJson;
export 'src/identity.dart' show DeviceIdentity;
export 'src/mesh.dart'
    show BlobUnavailable, DeviceMesh, MeshRound, MeshRoute, localAddresses;
export 'src/pairing.dart'
    show
        PairingInvitation,
        PairingTarget,
        codeFingerprintChars,
        maxPairingAttempts,
        secretChars;
export 'src/server.dart' show DeviceServer;
