import 'package:eversync/eversync.dart';

import 'identity.dart';

/// Ein gekoppeltes Gerät, wie es in der synchronisierten Geräteliste
/// ([devicesCollection]) steht. Schlüssel ist der Fingerabdruck.
final class DeviceRecord {
  DeviceRecord({
    required this.fingerprint,
    required this.certificatePem,
    required this.deviceId,
    required this.name,
    this.addresses = const [],
    this.role = deviceRole,
  }) {
    if (DeviceIdentity.fingerprintOfPem(certificatePem) != fingerprint) {
      throw ArgumentError.value(
          fingerprint, 'fingerprint', 'passt nicht zum Zertifikat');
    }
  }

  /// Aus einem Eintrag der Geräteliste. Wirft [FormatException], wenn der
  /// Eintrag unvollständig ist oder Zertifikat und Fingerabdruck nicht
  /// zusammenpassen.
  factory DeviceRecord.fromState(EntityState state) =>
      DeviceRecord.fromJson({...state.values, 'fingerprint': state.entity});

  factory DeviceRecord.fromJson(Map<String, Object?> json) {
    final fp = json['fingerprint'];
    final cert = json['certificate'];
    final deviceId = json['deviceId'];
    final name = json['name'];
    final addresses = json['addresses'] ?? const <Object?>[];
    final role = json['role'] ?? deviceRole;
    if (fp is! String ||
        cert is! String ||
        deviceId is! String ||
        name is! String ||
        addresses is! List<Object?> ||
        addresses.any((a) => a is! String) ||
        role is! String) {
      throw const FormatException('Geräteeintrag unvollständig');
    }
    try {
      return DeviceRecord(
        fingerprint: fp,
        certificatePem: cert,
        deviceId: deviceId,
        name: name,
        addresses: addresses.cast<String>(),
        role: role,
      );
    } on ArgumentError catch (e) {
      throw FormatException('Geräteeintrag: ${e.message}');
    }
  }

  final String fingerprint;
  final String certificatePem;

  /// Gerätekennung in der HLC ([Replica.deviceId]).
  final String deviceId;

  final String name;

  /// Bekannte Adressen (`host:port`), wichtigste zuerst.
  final List<String> addresses;

  /// [deviceRole] oder [relayRole]. Unbekannte Rollen bleiben erhalten.
  final String role;

  /// Ob der Eintrag ein Relay ist.
  bool get isRelay => role == relayRole;

  /// Fähigkeiten, die diesem Eintrag zugestanden werden: einem Relay
  /// Stempeln und Zeitquelle, einem Gerät keine. Der `SyncClient` richtet
  /// sich nur nach Fähigkeiten, die hier stehen und die die Gegenstelle
  /// selbst meldet. Später kann der Eintrag sie ausdrücklich tragen.
  Set<String> get capabilities => isRelay
      ? const {capabilityStamps, capabilityTimeSource}
      : const <String>{};

  Map<String, Object?> toFields() => {
        'certificate': certificatePem,
        'deviceId': deviceId,
        'name': name,
        'addresses': addresses,
        // Nur abweichende Rollen speichern, damit ältere Einträge gleich
        // bleiben.
        if (role != deviceRole) 'role': role,
      };

  Map<String, Object?> toJson() => {'fingerprint': fingerprint, ...toFields()};
}

/// Das maßgebliche Relay unter [records], oder `null`.
///
/// Vorerst gilt höchstens ein Relay je Verbund (entschieden 11.10.2026): Die
/// Outbox gilt für alle Relays zusammen, ein zweites bekäme also nicht, was
/// das erste schon bestätigt hat (auch kein Entfernen eines Geräts).
/// `DeviceMesh.pair` lehnt ein zweites Relay deshalb ab. Kommen trotzdem
/// zwei zusammen (zwei Verbünde mit je eigenem Relay werden gekoppelt), gilt
/// auf allen Geräten dasselbe: das mit dem kleinsten Fingerabdruck. Die
/// übrigen werden nicht synchronisiert, bis sie entfernt sind.
DeviceRecord? activeRelayOf(Iterable<DeviceRecord> records) {
  DeviceRecord? best;
  for (final r in records) {
    if (!r.isRelay) continue;
    if (best == null || r.fingerprint.compareTo(best.fingerprint) < 0) {
      best = r;
    }
  }
  return best;
}

/// Rolle eines gewöhnlichen Geräts.
const String deviceRole = 'device';

/// Rolle des Relays (Server auf dem Pi).
const String relayRole = 'relay';

/// Liest die Geräteliste; unlesbare Einträge werden übersprungen (aber nie
/// gelöscht).
Future<List<DeviceRecord>> readDevices(Replica replica) async => [
      for (final state in await replica.listInternal(devicesCollection))
        if (_tryParse(state) case final record?) record,
    ];

/// Ein Gerät aus der Liste oder `null`, wenn es nicht (mehr) gekoppelt ist.
Future<DeviceRecord?> readDevice(Replica replica, String fingerprint) async {
  final state = await replica.getInternal(devicesCollection, fingerprint);
  return state == null ? null : _tryParse(state);
}

DeviceRecord? _tryParse(EntityState state) {
  try {
    return DeviceRecord.fromState(state);
  } on FormatException {
    return null;
  }
}

/// Schreibt einen Geräteeintrag nur, wenn er fehlt oder sich unterscheidet.
/// So entstehen keine überflüssigen Änderungen in der Geräteliste.
Future<void> writeDeviceIfChanged(Replica replica, DeviceRecord record) async {
  final current = await readDevice(replica, record.fingerprint);
  if (current != null &&
      canonicalJson(current.toJson()) == canonicalJson(record.toJson())) {
    return;
  }
  await replica.setInternal(
      devicesCollection, record.fingerprint, record.toFields());
}
