import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:eversync/eversync.dart';

import 'client.dart';
import 'devices.dart';
import 'identity.dart';
import 'pairing.dart';
import 'server.dart';

/// Über welchen Weg eine Runde von [DeviceMesh.syncRound] gelaufen ist.
enum MeshRoute {
  /// Mindestens ein Relay war erreichbar und wurde synchronisiert.
  relay,

  /// Kein Relay erreicht (oder keines bekannt): direkt mit den Geräten.
  p2p,

  /// Weder Relay noch ein anderes Gerät bekannt.
  none,
}

/// Ergebnis von [DeviceMesh.syncRound].
final class MeshRound {
  const MeshRound({
    required this.route,
    required this.reports,
    required this.ok,
    required this.complete,
    this.ignoredRelays = const {},
  });

  final MeshRoute route;

  /// Berichte der tatsächlich versuchten Gegenstellen, je Fingerabdruck. Ein
  /// Relay ohne Antwort steht mit einem fehlgeschlagenen Bericht darin.
  final Map<String, SyncReport> reports;

  /// Ob der Auftrag als erfolgreich gilt: Ein Relay wurde synchronisiert,
  /// oder (ohne Relay-Weg) mindestens eine direkte Runde war erfolgreich.
  /// Ein Relay-Ausfall bei funktionierendem p2p ist also kein Fehler, und
  /// ein ausgeschaltetes Gerät lässt die Runde nicht scheitern, solange ein
  /// anderes erreicht wurde (es holt später über seinen Cursor nach).
  final bool ok;

  /// Ob außerdem keine versuchte direkte Runde gescheitert ist. `ok` und nicht
  /// `complete` heißt: Es ging etwas durch, aber ein Gerät wurde nicht
  /// erreicht. Ein Relay-Ausfall bei funktionierendem p2p ist vollständig.
  final bool complete;

  /// Relays der Geräteliste, die nicht genutzt werden, weil vorerst nur
  /// eines gilt ([activeRelayOf]). Die Oberfläche sollte anbieten, sie zu
  /// entfernen.
  final Set<String> ignoredRelays;
}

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
    this._now,
    this.probeTimeout,
    this.peerFallbackTtl,
    this.silentPeerProbe,
    this._canReach,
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
    Duration probeTimeout = const Duration(seconds: 3),
    Duration peerFallbackTtl = const Duration(minutes: 10),
    Duration silentPeerProbe = const Duration(minutes: 30),
    bool Function(String fingerprint)? canReach,
    BlobStore? blobs,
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
      onFallbackPeer: (fp) => mesh._fallbackSeen[fp] = mesh._now(),
      onPoke: (fp) => mesh._handlePoke(fp),
      blobs: blobs,
    );
    mesh = DeviceMesh._(
      replica,
      identity,
      name,
      addresses ?? (p) => localAddresses(p),
      server,
      clock ?? (() => DateTime.now().millisecondsSinceEpoch),
      probeTimeout,
      peerFallbackTtl,
      silentPeerProbe,
      canReach,
    ).._blobs = blobs;
    await mesh._publishSelf();
    return mesh;
  }

  final Replica replica;
  final DeviceIdentity identity;
  final String name;

  BlobStore? _blobs;

  /// Lokaler Blob-Speicher (`null`: ohne Blobs).
  BlobStore? get blobs => _blobs;

  /// Blobs mit dem gekoppelten Gerät oder Relay [fingerprint] austauschen
  /// (über dieselbe angemeldete TLS-Verbindung wie der Sync). `null` ohne
  /// lokalen Blob-Speicher. Geräte liefern nur aus; hochgeladen wird zum
  /// Relay ([uploadBlobsToRelay]).
  BlobTransfer? blobTransfer(String fingerprint) {
    final local = _blobs;
    if (local == null) return null;
    _client(fingerprint);
    final transport = _clients[fingerprint]!.$2;
    return BlobTransfer(local: local, remote: BlobClient(transport.request));
  }

  /// Lädt alle Blobs, auf die der aktuelle Zustand verweist und die hier
  /// liegen, zum Relay hoch (nicht zu anderen Geräten). Was das Relay schon
  /// bestätigt hat, merkt sich das Gerät und fragt nicht erneut. Gibt die
  /// Zahl der hochgeladenen Blobs zurück; ohne Relay oder ohne
  /// Blob-Speicher 0. Fehler einzelner Blobs brechen ab (nächste Runde
  /// setzt fort).
  Future<int> uploadBlobsToRelay() async {
    final local = _blobs;
    if (local == null) return 0;
    final relay = activeRelayOf(await peers());
    if (relay == null) return 0;
    final transfer = blobTransfer(relay.fingerprint)!;
    var uploaded = 0;
    for (final ref in await referencedBlobs()) {
      final key = 'blob:uploaded:${relay.fingerprint}:${ref.hash}';
      if (!ref.isLoadable || await replica.meta(key) != null) continue;
      if (!await local.has(ref.hash)) continue;
      await transfer.upload(ref);
      await replica.setMeta(key, '1');
      uploaded++;
    }
    return uploaded;
  }

  /// Den Blob [ref] bei Bedarf holen: lokal, sonst vom Relay, sonst direkt
  /// von einem gekoppelten Gerät (die liefern ihre eigenen aus). Jede Quelle
  /// wird geprüft; liefert eine Falsches, kommt die nächste dran. Wirft
  /// [BlobUnavailable], wenn keine Quelle ihn hat.
  Future<Uint8List> fetchBlob(BlobRef ref) async {
    final local = _blobs;
    if (local == null) throw StateError('DeviceMesh ohne Blob-Speicher');
    final have = await local.read(ref.hash);
    if (have != null) return have;
    if (!ref.isLoadable) throw BlobUnavailable(ref, 'unbekanntes Verfahren');
    final all = await peers();
    final relay = activeRelayOf(all);
    final sources = [
      if (relay != null) relay.fingerprint,
      for (final p in all)
        if (!p.isRelay) p.fingerprint,
    ];
    final errors = <Object>[];
    for (final fp in sources) {
      try {
        await blobTransfer(fp)!.download(ref);
        final bytes = await local.read(ref.hash);
        if (bytes != null) return bytes;
      } on Object catch (e) {
        // Nicht erreichbar, hat ihn nicht (404) oder lieferte Falsches:
        // nächste Quelle.
        errors.add(e);
      }
    }
    throw BlobUnavailable(
        ref, errors.isEmpty ? 'keine Gegenstelle' : '$errors');
  }

  /// Lädt Blobs, auf die der Zustand verweist, vorab (z. B. im WLAN), damit
  /// sie offline da sind. [include] wählt aus (etwa nur Vorschaubilder),
  /// [maxBlobBytes] begrenzt die Größe je Blob, [allowed] wird vor jedem
  /// Blob gefragt (z. B. „noch im WLAN?“). Fehler einzelner Blobs werden
  /// übersprungen. Gibt die Zahl der geladenen Blobs zurück.
  Future<int> prefetchBlobs({
    int maxBlobBytes = 10 * 1024 * 1024,
    bool Function(BlobRef ref)? include,
    bool Function()? allowed,
  }) async {
    final local = _blobs;
    if (local == null) return 0;
    var loaded = 0;
    for (final ref in await referencedBlobs()) {
      if (allowed != null && !allowed()) break;
      if (!ref.isLoadable || ref.size > maxBlobBytes) continue;
      if (include != null && !include(ref)) continue;
      if (await local.has(ref.hash)) continue;
      try {
        await fetchBlob(ref);
        loaded++;
      } on BlobUnavailable {
        // später erneut
      }
    }
    return loaded;
  }

  /// Entfernt lokale Blobs, auf die nichts mehr verweist (weder der
  /// Zustand noch in Quarantäne gehaltene Änderungen),
  /// sobald das seit [grace] so ist. Gibt die entfernten Hashes zurück.
  ///
  /// Die Wartefrist schützt Blobs, deren Verweis noch unterwegs ist (z. B.
  /// gerade abgelegt, Änderung noch nicht geschrieben).
  Future<List<String>> collectBlobGarbage(
      {Duration grace = const Duration(days: 7)}) async {
    final local = _blobs;
    if (local == null) return const [];
    final keep = {
      for (final r in await referencedBlobs()) r.hash,
      // Quarantäne: kann noch bestätigt werden und braucht dann den Blob.
      // Ausstehende Änderungen nicht: Ihr Verweis ist entweder im Zustand
      // oder ersetzt (und wird nirgends mehr gebraucht); ohne Relay leerte
      // sich die Outbox sonst nie.
      for (final q in await replica.quarantine())
        for (final r in blobRefsIn(q.change.fields)) r.hash,
    };
    final now = _now();
    final removed = <String>[];
    for (final hash in await local.list()) {
      final key = 'blob:orphan:$hash';
      if (keep.contains(hash)) {
        if (await replica.meta(key) != null) await replica.setMeta(key, null);
        continue;
      }
      final since = int.tryParse(await replica.meta(key) ?? '');
      if (since == null) {
        await replica.setMeta(key, '$now');
      } else if (now - since >= grace.inMilliseconds) {
        await local.delete(hash);
        await replica.setMeta(key, null);
        removed.add(hash);
      }
    }
    return removed;
  }

  /// Alle Blob-Verweise im aktuellen Zustand der App (ohne Duplikate).
  Future<List<BlobRef>> referencedBlobs() async {
    final found = <String, BlobRef>{};
    for (final MapEntry(key: name, value: def)
        in replica.schema.collections.entries) {
      final states = def.kind == CollectionKind.records
          ? await replica.list(name)
          : await replica.entries(name);
      for (final s in states) {
        for (final ref in blobRefsIn(s.values)) {
          found.putIfAbsent(ref.hash, () => ref);
        }
      }
    }
    return found.values.toList();
  }

  final Future<List<String>> Function(int port) _addresses;
  final DeviceServer server;
  final int Function() _now;

  /// Wie lange ein Relay oder Gerät auf `GET /v1/challenge` antworten darf,
  /// bevor [syncRound] es für diese Runde übergeht.
  final Duration probeTimeout;

  /// Wie lange ein Gerät, das zuletzt selbst ohne Relay angefragt hat
  /// ([fallbackHeader]), weiter in den direkten Runden bleibt, auch wenn
  /// dieses Gerät das Relay erreicht.
  final Duration peerFallbackTtl;

  /// Abstand, in dem ein Gerät ohne Lebenszeichen trotz Relay einmal direkt
  /// versucht wird (für den Fall, dass es dieses Gerät nicht erreicht, aber
  /// von hier erreichbar ist).
  final Duration silentPeerProbe;

  /// Nur für Tests: simuliert fehlende Netzverbindung zu einer Gegenstelle
  /// (`false` = nicht erreichbar, ohne sie anzufragen).
  final bool Function(String fingerprint)? _canReach;

  final Map<String, (SyncClient, DeviceTransport)> _clients = {};

  /// Fingerabdruck → Zeit der letzten Anfrage mit [fallbackHeader].
  final Map<String, int> _fallbackSeen = {};

  /// Fingerabdruck → Zeit der letzten direkten Runde trotz Relay-Weg.
  final Map<String, int> _lastDirect = {};
  final _routes = StreamController<MeshRoute>.broadcast();
  final _pokes = StreamController<String>.broadcast();
  MeshRoute? _lastRoute;

  /// Ende der letzten Runde von [syncRound] (zu [_lastRoute]).
  int? _lastRoundAt;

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
  ///
  /// Vorerst gilt höchstens ein Relay ([activeRelayOf]): Ist schon ein
  /// anderes gekoppelt, scheitert die Kopplung mit einem Relay mit
  /// [RelayAlreadyPaired], ohne dass sich etwas ändert.
  Future<DeviceRecord> pair(PairingTarget target) async {
    final existingRelay = activeRelayOf(await peers());
    final result = await pairWith(
      target: target,
      identity: identity,
      own: await ownRecord(),
      app: replica.schema.app,
      existingRelay: existingRelay,
    );
    final inviter = result.inviter;
    // Ältere Relays nennen ihre Rolle vor der Kopplung nicht. Dann trägt
    // dieses Gerät das zweite Relay wenigstens nicht ein; dort bleibt ein
    // Eintrag für dieses Gerät, den die Weboberfläche entfernen kann.
    if (inviter.isRelay &&
        existingRelay != null &&
        inviter.fingerprint != existingRelay.fingerprint) {
      throw RelayAlreadyPaired(existingRelay.name);
    }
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
  Future<SyncReport> syncWith(String fingerprint) async {
    if (_canReach?.call(fingerprint) == false) {
      return const SyncReport(
          ok: false, error: PeerUnreachable('Verbindung unterbrochen (Test)'));
    }
    return _client(fingerprint).sync();
  }

  /// Eine Runde mit jedem gekoppelten Gerät (nacheinander), von den Relays
  /// nur mit dem maßgeblichen ([activeRelayOf]). Ergebnis je Fingerabdruck.
  Future<Map<String, SyncReport>> syncAll() async {
    final reports = <String, SyncReport>{};
    final all = await peers();
    final active = activeRelayOf(all);
    for (final peer in all) {
      // Weitere Relays nicht (vorerst gilt nur eines, [activeRelayOf]).
      if (peer.isRelay && peer.fingerprint != active?.fingerprint) continue;
      reports[peer.fingerprint] = await syncWith(peer.fingerprint);
    }
    _dropRemovedClients(await peers());
    return reports;
  }

  /// Entfernte Geräte nicht weiter versuchen.
  void _dropRemovedClients(List<DeviceRecord> current) {
    final known = {for (final p in current) p.fingerprint};
    for (final fp in _clients.keys.toList()) {
      if (!known.contains(fp)) {
        _clients.remove(fp)?.$2.close();
        _fallbackSeen.remove(fp);
        _lastDirect.remove(fp);
      }
    }
  }

  /// Eine Runde nach der Regel „Relay zuerst, sonst direkt“.
  ///
  /// 1. Jedes Relay der Geräteliste wird kurz angefragt ([probeTimeout]),
  ///    alle gleichzeitig; die erreichbaren werden synchronisiert.
  /// 2. War mindestens eine Relay-Runde erfolgreich, laufen Geräte nur noch
  ///    mit, wenn sie zuletzt selbst ohne Relay angefragt haben
  ///    ([peerFallbackTtl]) oder lange nichts von ihnen kam
  ///    ([silentPeerProbe]).
  /// 3. Sonst wird mit allen Geräten direkt synchronisiert und ihnen
  ///    mitgeteilt, dass dieses Gerät gerade kein Relay erreicht.
  ///
  /// Auch jedes Gerät wird vor seiner Runde kurz angefragt. Die Anfragen
  /// laufen gleichzeitig; liegt die letzte Runde nicht über das Relay, schon
  /// zusammen mit denen der Relays. Nicht erreichbare Gegenstellen halten die
  /// Runde so höchstens um [probeTimeout] auf (nach einer Relay-Runde, die
  /// jetzt ausfällt, einmalig um zweimal).
  ///
  /// Das Relay lädt per Outbox alles hoch, was nur direkt weitergereicht
  /// wurde; beim Rückfall holt der Push-Cursor je Gerät nach, was in der
  /// Relay-Zeit übersprungen wurde.
  Future<MeshRound> syncRound() async {
    final all = await peers();
    final active = activeRelayOf(all);
    final relays = [if (active != null) active];
    final ignoredRelays = {
      for (final p in all)
        if (p.isRelay && p.fingerprint != active?.fingerprint) p.fingerprint
    };
    final devices = [
      for (final p in all)
        if (!p.isRelay) p
    ];
    final reports = <String, SyncReport>{};

    final probes = <String, Future<bool>>{};
    Future<bool> probe(String fp) =>
        probes.putIfAbsent(fp, () => _reachable(fp));
    for (final relay in relays) {
      unawaited(probe(relay.fingerprint));
    }
    // Läuft die Runde vermutlich im Rückfall, die Geräte gleich mitprüfen.
    if (_lastRoute != MeshRoute.relay) {
      for (final d in devices) {
        unawaited(probe(d.fingerprint));
      }
    }

    var relayOk = false;
    for (final relay in relays) {
      final fp = relay.fingerprint;
      if (!await probe(fp)) {
        reports[fp] = const SyncReport(
            ok: false, error: PeerUnreachable('Relay antwortet nicht'));
        continue;
      }
      final report = await syncWith(fp);
      reports[fp] = report;
      if (report.ok) relayOk = true;
    }

    final now = _now();
    final targets = <DeviceRecord>[];
    if (!relayOk) {
      targets.addAll(devices);
    } else {
      for (final d in devices) {
        final seen = _fallbackSeen[d.fingerprint];
        final direct = _lastDirect[d.fingerprint];
        final needed =
            seen != null && now - seen <= peerFallbackTtl.inMilliseconds;
        final due = (direct == null ||
                now - direct >= silentPeerProbe.inMilliseconds) &&
            !needed;
        if (needed || due) targets.add(d);
      }
    }
    final reachable =
        await Future.wait([for (final d in targets) probe(d.fingerprint)]);
    final deviceReports = <String, SyncReport>{};
    for (var i = 0; i < targets.length; i++) {
      final fp = targets[i].fingerprint;
      if (relayOk) _lastDirect[fp] = now;
      if (!reachable[i]) {
        deviceReports[fp] = const SyncReport(
            ok: false, error: PeerUnreachable('Gerät antwortet nicht'));
        continue;
      }
      _clients[fp]!.$2.announceFallback = !relayOk;
      deviceReports[fp] = await syncWith(fp);
    }
    reports.addAll(deviceReports);

    // Hat dieses Gerät dem Relay Neues gebracht, erfahren es die übrigen
    // erreichbaren Geräte sofort und holen es dort (oder werden, falls sie
    // kein Relay erreichen, direkt versorgt).
    final uploaded = relays.fold<int>(
        0, (n, r) => n + (reports[r.fingerprint]?.pushed ?? 0));
    if (relayOk && uploaded > 0) {
      final served = {for (final d in targets) d.fingerprint};
      final others = [
        for (final d in devices)
          if (!served.contains(d.fingerprint)) d
      ];
      reports.addAll(await _pokeDevices(others));
    }
    _dropRemovedClients(all);

    final route = relayOk
        ? MeshRoute.relay
        : devices.isEmpty
            ? MeshRoute.none
            : MeshRoute.p2p;
    final ok = relayOk ||
        (devices.isNotEmpty
            ? deviceReports.values.any((r) => r.ok)
            : relays.isEmpty);
    _lastRoute = route;
    _lastRoundAt = _now();
    if (!_routes.isClosed) _routes.add(route);
    final complete = ok && (relayOk || deviceReports.values.every((r) => r.ok));
    return MeshRound(
        route: route,
        reports: reports,
        ok: ok,
        complete: complete,
        ignoredRelays: ignoredRelays);
  }

  /// Auftrag für den [SyncScheduler]: eine Runde nach [syncRound]. Ein
  /// Relay-Ausfall bei funktionierendem p2p zählt nicht als Fehler, ebenso
  /// wenig ein einzelnes unerreichbares Gerät, solange ein anderes erreicht
  /// wurde. Ist nichts erreichbar, greift die wachsende Pause des Planers
  /// (höchstens bis zum Intervall).
  SyncJob get job => () async => (await syncRound()).ok;

  /// Wie [job], aber mit Zwischenstufe: Wurde ein Gerät nicht erreicht,
  /// obwohl andere Gegenstellen durchkamen, meldet der Auftrag
  /// [SyncOutcome.partial], und der Planer wiederholt nach kurzer Pause statt
  /// erst im Intervall. Für `SyncScheduler(outcomeJobs: [mesh.outcomeJob])`.
  SyncOutcomeJob get outcomeJob => () async {
        final round = await syncRound();
        if (!round.ok) return SyncOutcome.failed;
        return round.complete ? SyncOutcome.done : SyncOutcome.partial;
      };

  /// Der Weg der letzten Runde (`null` vor der ersten).
  MeshRoute? get lastRoute => _lastRoute;

  /// Meldet den Weg nach jeder Runde von [syncRound].
  Stream<MeshRoute> get routes => _routes.stream;

  /// Ein Gerät hat „es gibt Neues“ gemeldet (`POST /v1/poke`) und dieses
  /// Gerät erreicht ein Relay: Eine Runde holt das Neue dort. Ereignis =
  /// Fingerabdruck des Absenders. Für
  /// `SyncScheduler(triggers: [mesh.pokes])`.
  Stream<String> get pokes => _pokes.stream;

  /// Antwort auf einen Hinweis: erreicht dieses Gerät ein Relay? Wenn ja,
  /// holt es das Neue dort selbst ([pokes]); wenn nein, muss der Absender
  /// dieses Gerät direkt versorgen.
  Future<bool> _handlePoke(String fingerprint) async {
    final viaRelay = await _reachesRelay();
    if (viaRelay && !_pokes.isClosed) _pokes.add(fingerprint);
    return viaRelay;
  }

  /// Ob dieses Gerät gerade ein Relay erreicht, schnell genug für die
  /// Antwort auf einen Hinweis. Der Absender wartet höchstens
  /// [probeTimeout]; eine volle Prüfung dauert bei einem Relay, das Pakete
  /// verschluckt, genauso lange, und die Antwort käme genau dann zu spät, wenn
  /// sie „nein“ lautet. Deshalb gilt der Weg der letzten Runde, solange sie
  /// nicht älter als [peerFallbackTtl] ist. Sonst wird mit halber Frist
  /// geprüft; ohne Antwort heißt es „nein“, und dieses Gerät wird direkt
  /// versorgt (das kommt höchstens doppelt an).
  Future<bool> _reachesRelay() async {
    final last = _lastRoundAt;
    if (last != null && _now() - last <= peerFallbackTtl.inMilliseconds) {
      return _lastRoute == MeshRoute.relay;
    }
    final relay = activeRelayOf(await peers());
    if (relay == null) return false;
    return _reachable(relay.fingerprint, timeout: probeTimeout ~/ 2);
  }

  Future<bool> _reachable(String fingerprint, {Duration? timeout}) {
    _client(fingerprint); // legt den Transport an
    if (_canReach?.call(fingerprint) == false) return Future.value(false);
    return _clients[fingerprint]!
        .$2
        .isReachable(timeout: timeout ?? probeTimeout);
  }

  /// Sagt einem Gerät, das in dieser Runde nicht dran war, dass es beim Relay
  /// Neues gibt. Antwortet es, dass es kein Relay erreicht (oder keinen
  /// Hinweis versteht), wird es sofort direkt versorgt.
  Future<Map<String, SyncReport>> _pokeDevices(
      List<DeviceRecord> devices) async {
    final answers = await Future.wait([
      for (final d in devices)
        () async {
          _client(d.fingerprint);
          if (_canReach?.call(d.fingerprint) == false) return null;
          return _clients[d.fingerprint]!.$2.poke(timeout: probeTimeout);
        }()
    ]);
    final served = <String, SyncReport>{};
    for (var i = 0; i < devices.length; i++) {
      final fp = devices[i].fingerprint;
      // `null`: nicht erreichbar oder versteht den Hinweis nicht; dort hilft
      // erst die stille Probe oder dessen eigene Runde.
      if (answers[i] != false) continue;
      _fallbackSeen[fp] = _now();
      _clients[fp]!.$2.announceFallback = false;
      served[fp] = await syncWith(fp);
    }
    return served;
  }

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
    await _routes.close();
    await _pokes.close();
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
            // Was die Gegenstelle darf, sagt die Geräteliste, nicht sie
            // selbst. Ein entfernter Eintrag darf nichts.
            trustedCapabilities: () async =>
                (await readDevice(replica, fingerprint))?.capabilities ??
                const <String>{},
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

/// Kein Gerät und kein Relay konnte den Blob liefern.
final class BlobUnavailable implements Exception {
  const BlobUnavailable(this.ref, this.reason);

  final BlobRef ref;
  final String reason;

  @override
  String toString() => 'BlobUnavailable(${ref.hash}): $reason';
}
