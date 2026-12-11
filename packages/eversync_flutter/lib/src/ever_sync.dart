import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:eversync/blobs_io.dart';
import 'package:eversync/eversync.dart';
import 'package:eversync_device/eversync_device.dart';
import 'package:eversync_sqlite/eversync_sqlite.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:path_provider/path_provider.dart';

import 'blob_policy.dart';
import 'identity_vault.dart';

/// Zustand für die Oberfläche, zusammengefasst aus Planer und Mesh.
@immutable
final class EverSyncState {
  const EverSyncState({
    this.running = false,
    this.lastRun,
    this.route,
    this.devices = const [],
    this.peers = const {},
  });

  /// Eine Runde läuft gerade.
  final bool running;

  /// Die letzte Runde des Planers (`null` vor der ersten).
  final SyncRun? lastRun;

  /// Weg der letzten Runde: über das Relay, direkt oder ohne Gegenstelle.
  final MeshRoute? route;

  /// Die gekoppelten Geräte und Relays (ohne dieses Gerät).
  final List<DeviceRecord> devices;

  /// Das Relay, über das synchronisiert wird (vorerst höchstens eines).
  DeviceRecord? get relay => activeRelayOf(devices);

  /// Relays, die nicht genutzt werden (vorerst gilt nur eines, siehe
  /// [activeRelayOf]); die Oberfläche sollte anbieten, sie zu entfernen.
  List<DeviceRecord> get ignoredRelays => [
    for (final d in devices)
      if (d.isRelay && d.fingerprint != relay?.fingerprint) d,
  ];

  /// Sync-Status je Gegenstelle (Fingerabdruck), nur für schon versuchte.
  final Map<String, SyncStatus> peers;

  /// Letzte erfolgreiche Runde mit irgendeiner Gegenstelle (ms seit Epoche).
  int? get lastSyncAt {
    int? best;
    for (final s in peers.values) {
      final t = s.lastSyncAt;
      if (t != null && (best == null || t > best)) best = t;
    }
    return best;
  }
}

/// eversync in einer Flutter-App: Speicher, Identität, Server auf dem
/// Gerät, Sync-Planer am Lebenszyklus der App.
///
/// ```dart
/// final sync = await EverSync.open(schema: schema, deviceName: 'Handy');
/// await sync.replica.set('lectures', id, {'name': 'Analysis'});
/// // beim Beenden
/// await sync.close();
/// ```
///
/// Im Verzeichnis ([open], `directory`) liegen `eversync.db` (SQLite) und
/// `identity.json` (Schlüssel des Geräts, nur für den Besitzer lesbar).
/// Geht die Identität verloren, ist das Gerät für die anderen ein neues und
/// muss neu gekoppelt werden; die Daten bleiben.
///
/// Lebenszyklus: Geht die App in den Hintergrund
/// ([AppLifecycleState.paused]), hält der Planer an; kommt sie zurück, läuft
/// sofort eine Runde. Auf dem Desktop läuft der Sync, solange die App offen
/// ist. Netzwechsel meldet die App über `networkChanges` ([open]);
/// Hintergrund-Sync des Betriebssystems kommt später.
final class EverSync with WidgetsBindingObserver {
  EverSync._(
    this.replica,
    this.mesh,
    this.scheduler,
    this._store,
    this.directory,
    this._observeLifecycle,
  ) {
    _subscriptions = [
      scheduler.runs.listen((_) => unawaited(_refresh())),
      mesh.routes.listen((_) => unawaited(_refresh())),
    ];
    if (_observeLifecycle) WidgetsBinding.instance.addObserver(this);
    unawaited(_refresh());
  }

  /// Öffnet Speicher und Identität (beim ersten Mal neu angelegt), startet
  /// den Server auf dem Gerät und den Planer.
  ///
  /// [directory]: Standard ist `<Application Support>/eversync/<app>`.
  /// [port]: fester Port für den Server auf dem Gerät. Ohne Angabe wählt
  /// das System beim ersten Start einen, der danach wiederverwendet wird,
  /// damit gekoppelte Geräte das Gerät unter der bekannten Adresse finden.
  /// [identityVault]: Ablage des Geräteschlüssels. Standard: sicherer
  /// Speicher des Systems ([SecureIdentityVault]), unter Linux die Datei
  /// `identity.json` ([FileIdentityVault]). Eine vorhandene `identity.json`
  /// zieht beim ersten Start in den sicheren Speicher um.
  /// [observeLifecycle]: an den App-Lebenszyklus koppeln (Standard: ja, in
  /// Tests ohne `WidgetsBinding` abschalten).
  /// [networkChanges]: ein Ereignis je Netzwechsel (z. B.
  /// `Connectivity().onConnectivityChanged` aus `connectivity_plus`). Danach
  /// folgt eine Runde wie nach einem Hinweis (`SyncSchedule.afterPoke`,
  /// entprellt, nicht im Hintergrund). Das Paket bringt dafür keine eigene
  /// Abhängigkeit mit.
  static Future<EverSync> open({
    required SyncSchema schema,
    required String deviceName,
    String? directory,
    int? port,
    SyncSchedule schedule = const SyncSchedule(),
    bool observeLifecycle = true,
    bool startScheduler = true,
    Future<List<String>> Function(int port)? addresses,
    Object? bindAddress,
    Stream<Object?>? networkChanges,
    bool blobs = true,
    BlobPolicy blobPolicy = const BlobPolicy(),
    IdentityVault? identityVault,
  }) async {
    final dir =
        directory ??
        '${(await getApplicationSupportDirectory()).path}/eversync/'
            '${_safeName(schema.app)}';
    Directory(dir).createSync(recursive: true);
    final file = FileIdentityVault('$dir/identity.json');
    final IdentityVault vault =
        identityVault ??
        (Platform.isLinux
            ? file
            : SecureIdentityVault(key: 'eversync:identity:${schema.app}'));
    final identity = await loadOrCreateIdentityIn(
      vault,
      name: deviceName,
      legacy: identical(vault, file) ? null : file,
    );
    final store = SqliteStore.open('$dir/eversync.db');
    try {
      final replica = await Replica.open(
        schema: schema,
        deviceId: deviceIdFor(identity),
        store: store,
      );
      final savedPort = int.tryParse(await replica.meta(_portKey) ?? '');
      final mesh = await _startMesh(
        replica: replica,
        identity: identity,
        name: deviceName,
        port: port ?? savedPort ?? 0,
        fallbackToAnyPort: port == null,
        addresses: addresses,
        bindAddress: bindAddress,
        blobs: blobs ? FileBlobStore.open('$dir/blobs') : null,
      );
      await replica.setMeta(_portKey, '${mesh.server.port}');
      final scheduler = SyncScheduler(
        replica: replica,
        outcomeJobs: [mesh.outcomeJob, if (blobs) _blobJob(mesh, blobPolicy)],
        triggers: [mesh.pokes, ?networkChanges],
        schedule: schedule,
      );
      final sync = EverSync._(
        replica,
        mesh,
        scheduler,
        store,
        dir,
        observeLifecycle,
      );
      if (startScheduler) scheduler.start();
      return sync;
    } catch (_) {
      await store.close();
      rethrow;
    }
  }

  static Future<DeviceMesh> _startMesh({
    required Replica replica,
    required DeviceIdentity identity,
    required String name,
    required int port,
    required bool fallbackToAnyPort,
    Future<List<String>> Function(int port)? addresses,
    Object? bindAddress,
    BlobStore? blobs,
  }) async {
    Future<DeviceMesh> start(int p) => DeviceMesh.start(
      replica: replica,
      identity: identity,
      name: name,
      port: p,
      addresses: addresses,
      bindAddress: bindAddress,
      blobs: blobs,
    );
    try {
      return await start(port);
    } on SocketException {
      // Der gemerkte Port ist belegt: einen neuen nehmen. Die anderen
      // Geräte erfahren die neue Adresse über die Geräteliste.
      if (!fallbackToAnyPort || port == 0) rethrow;
      return start(0);
    }
  }

  static const _portKey = 'eversync_flutter:port';

  /// Auftrag nach jeder Runde: Blobs zum Relay hochladen, nach [policy]
  /// vorab laden, höchstens einmal am Tag aufräumen. Ein Fehler (z. B.
  /// Relay weg) gilt als Teil-Erfolg: Der Planer versucht es bald wieder,
  /// der Sync der Änderungen ist davon unberührt.
  static SyncOutcomeJob _blobJob(DeviceMesh mesh, BlobPolicy policy) {
    DateTime? lastCollect;
    return () async {
      var outcome = SyncOutcome.done;
      try {
        await mesh.uploadBlobsToRelay();
      } on Object {
        outcome = SyncOutcome.partial;
      }
      if (policy.prefetchMaxBytes > 0) {
        await mesh.prefetchBlobs(
          maxBlobBytes: policy.prefetchMaxBytes,
          include: policy.prefetch,
          allowed: policy.allowPrefetch,
        );
      }
      final grace = policy.collectAfter;
      final now = DateTime.now();
      if (grace != null &&
          (lastCollect == null ||
              now.difference(lastCollect!) >= const Duration(days: 1))) {
        lastCollect = now;
        await mesh.collectBlobGarbage(grace: grace);
      }
      return outcome;
    };
  }

  /// Legt einen Blob (Bild, Datei) ab und gibt den Verweis zurück, den die
  /// App in ein Feld schreibt (`ref.toJson()`). Gleicher Inhalt liegt nur
  /// einmal da. Hochgeladen wird nach der nächsten Runde.
  Future<BlobRef> putBlob(List<int> bytes, {String? type}) {
    final store = mesh.blobs;
    if (store == null) throw StateError('EverSync ohne Blobs geöffnet');
    return store.put(bytes, type: type);
  }

  /// Der Inhalt von [ref]: lokal, sonst bei Bedarf vom Relay oder einem
  /// gekoppelten Gerät (geprüft). Wirft `BlobUnavailable`, wenn niemand ihn
  /// liefern kann (z. B. offline und nie geladen).
  Future<Uint8List> blob(BlobRef ref) => mesh.fetchBlob(ref);

  /// Die Daten der App: lesen, schreiben, `updates` beobachten.
  final Replica replica;

  /// Geräteverbund: Koppeln, Geräteliste, Entfernen.
  final DeviceMesh mesh;

  /// Planer: `syncNow()` für „Jetzt synchronisieren“.
  final SyncScheduler scheduler;

  /// Verzeichnis mit Datenbank und Identität.
  final String directory;

  final SqliteStore _store;
  final bool _observeLifecycle;
  late final List<StreamSubscription<Object?>> _subscriptions;
  final ValueNotifier<EverSyncState> _state = ValueNotifier(
    const EverSyncState(),
  );
  bool _closed = false;

  /// Zustand für die Oberfläche; ändert sich nach jeder Runde.
  ValueListenable<EverSyncState> get state => _state;

  /// Eine Runde sofort (z. B. „Jetzt synchronisieren“ oder nach dem
  /// Koppeln). Läuft schon eine, folgt genau eine weitere.
  Future<SyncRun> syncNow() {
    if (_closed) throw StateError('EverSync ist geschlossen');
    _state.value = _snapshot(running: true);
    return scheduler.syncNow();
  }

  /// Eine Runde mit Bericht je Gegenstelle, ohne den Planer (für Tests und
  /// Diagnose).
  Future<MeshRound> syncRound() async {
    final round = await mesh.syncRound();
    await _refresh();
    return round;
  }

  /// Koppelt mit einem Gerät oder dem Relay (QR-Code oder Code) und
  /// synchronisiert danach sofort. Wirft z. B. [RelayAlreadyPaired] oder
  /// [PeerUnreachable].
  Future<DeviceRecord> pair(PairingTarget target) async {
    final record = await mesh.pair(target);
    await _refresh();
    if (!_closed) unawaited(syncNow());
    return record;
  }

  /// Entfernt ein Gerät oder Relay aus dem Verbund (wirkt nach dem Sync
  /// überall) und synchronisiert sofort.
  Future<void> remove(String fingerprint) async {
    await mesh.remove(fingerprint);
    await _refresh();
    if (!_closed) unawaited(syncNow());
  }

  /// Einladung für ein neues Gerät (QR-Code und Code).
  Future<PairingInvitation> invite() => mesh.invite();

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (_closed) return;
    switch (state) {
      case AppLifecycleState.paused:
        scheduler.pause();
      case AppLifecycleState.resumed:
        scheduler.resume();
      default:
        break;
    }
  }

  /// Liest Geräteliste und Status neu (nach jeder Runde automatisch).
  Future<void> _refresh() async {
    if (_closed) return;
    final devices = await mesh.peers();
    if (_closed) return;
    _devices = devices;
    _state.value = _snapshot(running: scheduler.isRunning);
  }

  List<DeviceRecord> _devices = const [];

  EverSyncState _snapshot({required bool running}) => EverSyncState(
    running: running,
    lastRun: scheduler.lastRun,
    route: mesh.lastRoute,
    devices: _devices,
    peers: mesh.statuses,
  );

  /// Hält Planer und Server an und schließt die Datenbank.
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    if (_observeLifecycle) WidgetsBinding.instance.removeObserver(this);
    for (final s in _subscriptions) {
      await s.cancel();
    }
    await scheduler.close();
    await mesh.close();
    await replica.close();
    await _store.close();
    _state.dispose();
  }
}

/// Gerätekennung für die HLC, aus dem Fingerabdruck abgeleitet: bleibt mit
/// der Identität gleich und ist zwischen Geräten eindeutig.
String deviceIdFor(DeviceIdentity identity) =>
    'd-${identity.fingerprint.substring(0, 12).toLowerCase()}';

/// Lädt die Identität des Geräts aus [path] oder legt beim ersten Start eine
/// neue an (nur für den Besitzer lesbar).
DeviceIdentity loadOrCreateDeviceIdentity(String path, {required String name}) {
  final file = File(path);
  if (file.existsSync()) {
    final json = jsonDecode(file.readAsStringSync());
    if (json is! Map<String, Object?>) {
      throw FormatException('Identitätsdatei ungültig', path);
    }
    return DeviceIdentity.fromJson(json);
  }
  final identity = DeviceIdentity.generate(name: name);
  final tmp = File('$path.tmp')
    ..writeAsStringSync(jsonEncode(identity.toJson()), flush: true);
  if (!Platform.isWindows && !Platform.isAndroid && !Platform.isIOS) {
    // Auf Android und iOS ist das App-Verzeichnis ohnehin privat.
    Process.runSync('chmod', ['600', tmp.path]);
  }
  tmp.renameSync(path);
  return identity;
}

String _safeName(String app) => app.replaceAll(RegExp(r'[^A-Za-z0-9._-]'), '_');
