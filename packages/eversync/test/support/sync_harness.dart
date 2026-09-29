import 'dart:math';

import 'package:eversync/eversync.dart';

import 'harness.dart';

/// Simulierter Netzwerkfehler: Gegenstelle nicht erreichbar.
final class NetworkDown implements Exception {
  const NetworkDown(this.where);

  final String where;

  @override
  String toString() => 'NetworkDown($where)';
}

/// Arten eingeschleuster Fehler.
enum Fault {
  none,

  /// Die Anfrage erreicht die Gegenstelle nicht.
  dropRequest,

  /// Die Gegenstelle verarbeitet die Anfrage, die Antwort geht verloren.
  dropResponse,

  /// Pull: Änderungen der Antwort doppelt und vertauscht.
  scramble,
}

/// Transport mit Fehlerinjektion: erst das [script], danach zufällig mit
/// [rate].
final class FaultyTransport implements SyncTransport {
  FaultyTransport(this.inner,
      {Random? random, this.rate = 0, List<Fault>? script})
      : _random = random ?? Random(0),
        script = script ?? [];

  final SyncTransport inner;
  final Random _random;
  double rate;
  final List<Fault> script;

  /// Gegenstelle ganz abgeschaltet.
  bool down = false;

  Fault _next() {
    if (script.isNotEmpty) return script.removeAt(0);
    if (rate > 0 && _random.nextDouble() < rate) {
      return Fault.values[1 + _random.nextInt(Fault.values.length - 1)];
    }
    return Fault.none;
  }

  Future<T> _wrap<T>(String where, Future<T> Function() call,
      [T Function(T)? scramble]) async {
    if (down) throw NetworkDown('$where (abgeschaltet)');
    final fault = _next();
    if (fault == Fault.dropRequest) throw NetworkDown('$where: Anfrage');
    final result = await call();
    if (fault == Fault.dropResponse) throw NetworkDown('$where: Antwort');
    if (fault == Fault.scramble && scramble != null) return scramble(result);
    return result;
  }

  @override
  Future<Hello> hello() => _wrap('hello', inner.hello);

  @override
  Future<PushResult> push(List<Change> changes) =>
      _wrap('push', () => inner.push(changes));

  @override
  Future<PullResult> pull({
    required String app,
    required int after,
    int limit = maxBatchSize,
  }) =>
      _wrap('pull', () => inner.pull(app: app, after: after, limit: limit),
          (r) {
        final changes = [...r.changes, ...r.changes.take(_random.nextInt(3))]
          ..shuffle(_random);
        return PullResult(changes: changes, lastSeq: r.lastSeq, more: r.more);
      });
}

/// Ein Relay mit eigener, von Hand gestellter Uhr.
final class TestServer {
  TestServer({RelayStorage? storage, ManualClock? clock, Duration? maxDrift})
      : clock = clock ?? ManualClock(),
        storage = storage ?? RelayStorage(random: Random(1)) {
    relay = Relay(
      storage: this.storage,
      clock: this.clock.call,
      maxDrift: maxDrift ?? const Duration(minutes: 5),
    );
  }

  final ManualClock clock;
  final RelayStorage storage;
  late Relay relay;

  /// Neustart: neues Relay-Objekt auf derselben Datenhaltung.
  void restart() {
    relay =
        Relay(storage: storage, clock: clock.call, maxDrift: relay.maxDrift);
  }

  SyncTransport transport() => _RelayTransport(this);
}

/// Folgt [TestServer.relay], damit ein Neustart für Clients sichtbar ist.
final class _RelayTransport implements SyncTransport {
  _RelayTransport(this.server);

  final TestServer server;

  InMemoryTransport get _t => InMemoryTransport.relay(server.relay);

  @override
  Future<Hello> hello() => _t.hello();

  @override
  Future<PushResult> push(List<Change> changes) => _t.push(changes);

  @override
  Future<PullResult> pull({
    required String app,
    required int after,
    int limit = maxBatchSize,
  }) =>
      _t.pull(app: app, after: after, limit: limit);
}

/// Ein Gerät mit Sync-Client an einem [TestServer].
final class SyncDevice {
  SyncDevice._(this.device, this.faults, this.client);

  static Future<SyncDevice> create(
    String id,
    TestServer server, {
    SyncSchema? schema,
    Duration clockSkew = Duration.zero,
    MemoryStore? store,
    int batchSize = maxBatchSize,
    Random? faultRandom,
    double faultRate = 0,
    int seed = 0,
  }) async {
    final device = await Device.create(
      id,
      schema: schema,
      clock: ManualClock(server.clock.millis + clockSkew.inMilliseconds),
      store: store,
      seed: seed,
    );
    final faults = FaultyTransport(server.transport(),
        random: faultRandom, rate: faultRate);
    final client = SyncClient(
      replica: device.replica,
      transport: faults,
      batchSize: batchSize,
    );
    return SyncDevice._(device, faults, client);
  }

  final Device device;
  final FaultyTransport faults;
  final SyncClient client;

  Replica get replica => device.replica;
  ManualClock get clock => device.clock;
  String get id => device.id;

  Future<SyncReport> sync() => client.sync();

  final Map<String, (SyncClient, FaultyTransport)> _peers = {};

  /// Verbindung zu einem anderen Gerät (Mesh), mit eigener Fehlerinjektion.
  (SyncClient, FaultyTransport) peerLink(SyncDevice other,
      {Random? faultRandom,
      double faultRate = 0,
      int batchSize = maxBatchSize}) {
    return _peers.putIfAbsent(other.id, () {
      final faults = FaultyTransport(
          InMemoryTransport.backend(ReplicaPeer(other.replica)),
          random: faultRandom,
          rate: faultRate);
      return (
        SyncClient(
          replica: replica,
          transport: faults,
          peer: 'device:${other.id}',
          batchSize: batchSize,
        ),
        faults,
      );
    });
  }

  /// Eine Runde direkt mit einem anderen Gerät.
  Future<SyncReport> syncWith(SyncDevice other) => peerLink(other).$1.sync();

  Future<Map<String, Object?>?> values(String collection, String entity) =>
      device.values(collection, entity);
}

/// Stellt alle Uhren (Server und Geräte) gleichmäßig vor.
void advanceAll(TestServer server, List<SyncDevice> devices, Duration d) {
  server.clock.advance(d);
  for (final x in devices) {
    x.clock.advance(d);
  }
}

/// Zwei fehlerfreie Runden für alle Geräte.
Future<void> settle(List<SyncDevice> devices) async {
  for (var round = 0; round < 2; round++) {
    for (final d in devices) {
      final saved = d.faults.rate;
      d.faults
        ..rate = 0
        ..script.clear()
        ..down = false;
      final report = await d.sync();
      d.faults.rate = saved;
      if (!report.ok) throw StateError('${d.id}: ${report.error}');
    }
  }
}
