import 'package:eversync/eversync.dart';
import 'package:eversync_device/eversync_device.dart';

/// Größte Länge eines Namensraums.
const int maxNamespaceLength = 200;

/// Ob [app] als Namensraum taugt: nicht leer, nicht zu lang, keine
/// Steuerzeichen. Mehr prüft das Relay nicht (keine App-Logik).
bool isValidNamespace(String app) =>
    app.isNotEmpty &&
    app.length <= maxNamespaceLength &&
    app.trim() == app &&
    !app.codeUnits.any((c) => c < 0x20 || c == 0x7f);

/// Die Gerätelisten aller Namensräume auf dem Relay.
///
/// Das Relay kennt keine App-Logik, wohl aber die interne Sammlung
/// `_devices`: Je Namensraum führt es eine kleine [Replica], die nur diese
/// Änderungen aus seinem Protokoll bekommt. Damit gelten genau dieselben
/// Regeln wie auf den Geräten (Feld-LWW, Grabsteine, Quarantäne).
///
/// Schreibt das Relay selbst (Kopplung, Entfernen in der Weboberfläche),
/// landen die Änderungen über [Relay.push] im Protokoll und erreichen so
/// alle Geräte.
final class RelayMembership implements Membership {
  RelayMembership._(this.relay, this.ownRecord, this.deviceId);

  /// Lädt die Gerätelisten aus dem Protokoll von [relay]. [relay] muss
  /// [observe] als `onAccepted` aufrufen.
  static Future<RelayMembership> load({
    required Relay relay,
    required Future<DeviceRecord> Function() ownRecord,
    required String deviceId,
  }) async {
    final m = RelayMembership._(relay, ownRecord, deviceId);
    await m._loadAll();
    return m;
  }

  final Relay relay;

  /// Der eigene Eintrag (mit aktuellen Adressen, Rolle `relay`).
  final Future<DeviceRecord> Function() ownRecord;

  /// HLC-Kennung des Relays für eigene Änderungen.
  final String deviceId;

  final Map<String, Replica> _lists = {};

  /// Namensräume mit Geräteliste, sortiert.
  List<String> get namespaces => _lists.keys.toList()..sort();

  /// Die Geräte eines Namensraums (auch das Relay selbst).
  Future<List<DeviceRecord>> devices(String app) async {
    final list = _lists[app];
    return list == null ? const [] : readDevices(list);
  }

  @override
  bool acceptsApp(String app) => isValidNamespace(app);

  @override
  Future<DeviceRecord?> member(String app, String fingerprint) async {
    final list = _lists[app];
    return list == null ? null : readDevice(list, fingerprint);
  }

  @override
  Future<DeviceRecord> admit(String app, DeviceRecord joiner) async {
    final own = await ownRecord();
    await _write(app, (list) async {
      await writeDeviceIfChanged(list, joiner);
      await writeDeviceIfChanged(list, own);
    });
    return own;
  }

  /// Entfernt ein Gerät aus der Liste von [app] (wirkt nach dem Sync auf
  /// allen Geräten). Gibt `false` zurück, wenn es nicht gekoppelt war.
  Future<bool> remove(String app, String fingerprint) async {
    if (await member(app, fingerprint) == null) return false;
    await _write(
        app, (list) => list.deleteInternal(devicesCollection, fingerprint));
    return true;
  }

  /// Aktualisiert den eigenen Eintrag (z. B. neue Adressen) in allen
  /// Namensräumen, in denen das Relay steht.
  Future<void> publishSelf() async {
    final own = await ownRecord();
    for (final app in namespaces) {
      if (await member(app, own.fingerprint) != null) {
        await _write(app, (list) => writeDeviceIfChanged(list, own));
      }
    }
  }

  /// Nimmt neu im Protokoll gespeicherte Änderungen auf (mit
  /// Serverstempel). Als `onAccepted` des [Relay] eintragen.
  Future<void> observe(List<Change> stamped) async {
    final byApp = <String, List<Change>>{};
    for (final c in stamped) {
      if (c.collection == devicesCollection && isValidNamespace(c.app)) {
        (byApp[c.app] ??= []).add(c);
      }
    }
    for (final MapEntry(key: app, value: changes) in byApp.entries) {
      await (await _list(app)).receive(changes);
    }
  }

  /// Schreibt über die Liste von [app] und legt die neuen Änderungen im
  /// Protokoll ab. Schlägt das fehl, wird die Liste aus dem Protokoll neu
  /// geladen: Was nicht im Protokoll steht, gilt nicht.
  Future<void> _write(
      String app, Future<void> Function(Replica list) action) async {
    final list = await _list(app);
    try {
      await action(list);
      final pending = await list.pending();
      if (pending.isEmpty) return;
      final result = await relay.push(pending);
      if (result.rejected.isNotEmpty) {
        throw StateError('Relay lehnt eigene Änderung ab: '
            '${result.rejected.first.reason}');
      }
      await list.acknowledge([for (final c in pending) c.id]);
    } catch (_) {
      await _reload(app);
      rethrow;
    }
  }

  Future<Replica> _list(String app) async => _lists[app] ??= await Replica.open(
        schema: SyncSchema(app: app, version: 1, collections: const {}),
        deviceId: deviceId,
        store: MemoryStore(),
        wallClock: relay.now,
        maxClockDrift: relay.maxDrift,
      );

  Future<void> _loadAll() async {
    final byApp = <String, List<Change>>{};
    for (final c in await relay.changesIn(devicesCollection)) {
      if (isValidNamespace(c.app)) (byApp[c.app] ??= []).add(c);
    }
    for (final MapEntry(key: app, value: changes) in byApp.entries) {
      await _receiveAll(await _list(app), changes);
    }
  }

  Future<void> _reload(String app) async {
    _lists.remove(app);
    final changes = [
      for (final c in await relay.changesIn(devicesCollection))
        if (c.app == app) c
    ];
    if (changes.isNotEmpty) await _receiveAll(await _list(app), changes);
  }

  static Future<void> _receiveAll(Replica list, List<Change> changes) async {
    for (var i = 0; i < changes.length; i += maxBatchSize) {
      await list.receive(changes.sublist(
          i,
          i + maxBatchSize > changes.length
              ? changes.length
              : i + maxBatchSize));
    }
  }
}
