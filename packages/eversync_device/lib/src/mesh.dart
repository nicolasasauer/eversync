import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:eversync/eversync.dart';

import 'client.dart';
import 'devices.dart';
import 'identity.dart';
import 'pairing.dart';
import 'server.dart';

/// Ein Gerät im Verbund der eigenen Geräte: Server für die anderen,
/// Sync-Client zu jedem gekoppelten Gerät, Kopplung.
///
/// Die Geräteliste wird selbst synchronisiert. Wer ein neues Gerät mit
/// irgendeinem gekoppelten Gerät koppelt, ist nach dem nächsten Sync mit
/// allen gekoppelt; ein entferntes Gerät verliert überall den Zugang.
final class DeviceMesh {
  DeviceMesh._(
    this.replica,
    this.identity,
    this.name,
    this._addresses,
    this.server,
  );

  /// Startet den Server und trägt dieses Gerät (bzw. geänderte Adressen)
  /// in die Geräteliste ein.
  ///
  /// [addresses] liefert die Adressen, unter denen dieses Gerät erreichbar
  /// ist (`host:port`, Tailscale zuerst). Ohne Angabe: alle eigenen
  /// IP-Adressen ([localAddresses]) mit dem Port des Servers.
  static Future<DeviceMesh> start({
    required Replica replica,
    required DeviceIdentity identity,
    required String name,
    Object? bindAddress,
    int port = 0,
    Future<List<String>> Function(int port)? addresses,
    int Function()? clock,
    Random? random,
  }) async {
    late final DeviceMesh mesh;
    final server = await DeviceServer.start(
      replica: replica,
      identity: identity,
      ownRecord: () => mesh.ownRecord(),
      address: bindAddress,
      port: port,
      clock: clock,
      random: random,
    );
    mesh = DeviceMesh._(
      replica,
      identity,
      name,
      addresses ?? (p) => localAddresses(p),
      server,
    );
    await mesh._publishSelf();
    return mesh;
  }

  final Replica replica;
  final DeviceIdentity identity;
  final String name;
  final Future<List<String>> Function(int port) _addresses;
  final DeviceServer server;
  final Map<String, (SyncClient, DeviceTransport)> _clients = {};

  /// Der eigene Eintrag in der Geräteliste.
  Future<DeviceRecord> ownRecord() async => DeviceRecord(
        fingerprint: identity.fingerprint,
        certificatePem: identity.certificatePem,
        deviceId: replica.deviceId,
        name: name,
        addresses: await _addresses(server.port),
      );

  /// Alle gekoppelten Geräte außer diesem.
  Future<List<DeviceRecord>> peers() async => [
        for (final d in await readDevices(replica))
          if (d.fingerprint != identity.fingerprint) d,
      ];

  /// Einladung für ein neues Gerät (QR-Code oder Code zum Abtippen).
  Future<PairingInvitation> invite(
      {Duration validFor = const Duration(minutes: 5)}) async {
    await _publishSelf();
    return server.invite(
      addresses: await _addresses(server.port),
      name: name,
      validFor: validFor,
    );
  }

  /// Koppelt dieses Gerät mit dem einladenden und synchronisiert sofort.
  /// Danach ist der Sync in beide Richtungen eingerichtet.
  Future<DeviceRecord> pair(PairingTarget target) async {
    final result = await pairWith(
      target: target,
      identity: identity,
      own: await ownRecord(),
      app: replica.schema.app,
    );
    final inviter = result.inviter;
    await writeDeviceIfChanged(replica, inviter);
    await replica.setMeta(_lastAddressKey(inviter.fingerprint), result.address);
    await _publishSelf();
    await syncWith(inviter.fingerprint);
    return inviter;
  }

  /// Entfernt ein Gerät aus dem Verbund (wirkt nach dem Sync überall).
  Future<void> remove(String fingerprint) async {
    if (fingerprint == identity.fingerprint) {
      throw ArgumentError.value(fingerprint, 'fingerprint', 'eigenes Gerät');
    }
    await replica.deleteInternal(devicesCollection, fingerprint);
    _clients.remove(fingerprint)?.$2.close();
  }

  /// Eine Runde mit einem gekoppelten Gerät.
  Future<SyncReport> syncWith(String fingerprint) =>
      _client(fingerprint).sync();

  /// Eine Runde mit jedem gekoppelten Gerät (nacheinander). Ergebnis je
  /// Fingerabdruck.
  Future<Map<String, SyncReport>> syncAll() async {
    final reports = <String, SyncReport>{};
    for (final peer in await peers()) {
      reports[peer.fingerprint] = await syncWith(peer.fingerprint);
    }
    // Entfernte Geräte nicht weiter versuchen.
    final current = {for (final p in await peers()) p.fingerprint};
    for (final fp in _clients.keys.toList()) {
      if (!current.contains(fp)) _clients.remove(fp)?.$2.close();
    }
    return reports;
  }

  /// Auftrag für den [SyncScheduler]: eine Runde mit allen gekoppelten
  /// Geräten. Erfolgreich, wenn jedes erreicht wurde; ist eines länger aus,
  /// greift die wachsende Pause des Planers (höchstens bis zum Intervall).
  SyncJob get job => () async => (await syncAll()).values.every((r) => r.ok);

  /// Sync-Status je gekoppeltem Gerät (nur für bereits versuchte).
  Map<String, SyncStatus> get statuses => {
        for (final e in _clients.entries) e.key: e.value.$1.status,
      };

  Future<void> close() async {
    for (final c in _clients.values) {
      c.$2.close();
      await c.$1.close();
    }
    _clients.clear();
    await server.close();
  }

  SyncClient _client(String fingerprint) =>
      _clients.putIfAbsent(fingerprint, () {
        final transport = DeviceTransport(
          identity: identity,
          peerFingerprint: fingerprint,
          app: replica.schema.app,
          addresses: () => _addressesOf(fingerprint),
          onReachable: (a) =>
              unawaited(replica.setMeta(_lastAddressKey(fingerprint), a)),
        );
        return (
          SyncClient(
            replica: replica,
            transport: transport,
            peer: 'device:$fingerprint',
          ),
          transport,
        );
      }).$1;

  /// Bekannte Adressen eines Geräts, die zuletzt erfolgreiche zuerst.
  Future<List<String>> _addressesOf(String fingerprint) async {
    final record = await readDevice(replica, fingerprint);
    final last = await replica.meta(_lastAddressKey(fingerprint));
    return [
      if (last != null) last,
      ...?record?.addresses.where((a) => a != last),
    ];
  }

  static String _lastAddressKey(String fp) => 'device:$fp:lastAddress';

  /// Trägt dieses Gerät ein, wenn es fehlt oder sich etwas geändert hat.
  Future<void> _publishSelf() async =>
      writeDeviceIfChanged(replica, await ownRecord());
}

/// Eigene IP-Adressen mit [port]: Tailscale (100.64.0.0/10) zuerst, dann
/// die übrigen; ohne Loopback.
Future<List<String>> localAddresses(int port) async {
  final interfaces = await NetworkInterface.list();
  final tailscale = <String>[];
  final other = <String>[];
  for (final address in [
    for (final i in interfaces)
      for (final a in i.addresses)
        if (!a.isLoopback && !a.isLinkLocal) a.address,
  ]) {
    final host = address.contains(':') ? '[$address]' : address;
    final entry = '$host:$port';
    if (_isTailscale(address)) {
      tailscale.add(entry);
    } else {
      other.add(entry);
    }
  }
  return [...tailscale, ...other];
}

bool _isTailscale(String ip) {
  final parts = ip.split('.');
  if (parts.length != 4) return ip.toLowerCase().startsWith('fd7a:115c:a1e0');
  final a = int.tryParse(parts[0]) ?? 0;
  final b = int.tryParse(parts[1]) ?? 0;
  return a == 100 && b >= 64 && b < 128;
}
