/// Fähigkeiten in `hello` statt Rolle: Der Client richtet sich danach, ob die
/// Gegenstelle stempelt und eine Zeitquelle ist.
library;

import 'package:eversync/eversync.dart';
import 'package:test/test.dart';

import 'support/harness.dart';
import 'support/sync_harness.dart';

/// Gibt ein anderes `hello` aus, sonst wie [inner].
final class _OverrideHello implements SyncTransport {
  _OverrideHello(this.inner, this.change);

  final SyncTransport inner;
  final Hello Function(Hello) change;

  @override
  Future<Hello> hello() async => change(await inner.hello());

  @override
  Future<PushResult> push(List<Change> changes) => inner.push(changes);

  @override
  Future<PullResult> pull({
    required String app,
    required int after,
    int limit = maxBatchSize,
  }) =>
      inner.pull(app: app, after: after, limit: limit);
}

Hello _copy(Hello h, {PeerRole? role, Set<String>? capabilities}) => Hello(
      serverId: h.serverId,
      protocol: h.protocol,
      time: h.time,
      maxDrift: h.maxDrift,
      role: role ?? h.role,
      device: h.device,
      capabilities: capabilities ?? h.capabilities,
    );

void main() {
  group('Hello', () {
    test('ohne Feld ergeben sich die Fähigkeiten aus der Rolle', () {
      final relay = Hello.fromJson(
          {'serverId': 's', 'protocol': 1, 'time': 0, 'maxDrift': 0});
      expect(relay.capabilities, {capabilityStamps, capabilityTimeSource});
      expect(relay.stamps && relay.timeSource, isTrue);
      final device = Hello.fromJson({
        'serverId': 's',
        'protocol': 1,
        'time': 0,
        'maxDrift': 0,
        'role': 'device',
        'device': 'd',
      });
      expect(device.capabilities, isEmpty);
      expect(device.stamps || device.timeSource, isFalse);
    });

    test('das Feld hat Vorrang; unbekannte Fähigkeiten bleiben erhalten', () {
      final h = Hello.fromJson({
        'serverId': 's',
        'protocol': 1,
        'time': 0,
        'maxDrift': 0,
        'role': 'device',
        'capabilities': ['stamps', 'zukunft', 7],
      });
      expect(h.stamps, isTrue);
      expect(h.timeSource, isFalse);
      expect(h.capabilities, {'stamps', 'zukunft'});
      expect(Hello.fromJson(h.toJson()).capabilities, h.capabilities);
    });

    test('Relay und Gerät melden ihre Fähigkeiten', () async {
      final relay = await Relay().hello();
      expect(relay.toJson()['capabilities'], ['stamps', 'timeSource']);
      final d = await Device.create('a');
      final device = await ReplicaPeer(d.replica).hello();
      expect(device.toJson()['capabilities'], isEmpty);
    });
  });

  group('SyncClient richtet sich nach den Fähigkeiten', () {
    test('Rolle device, aber stempelt: Outbox wird bestätigt', () async {
      final server = TestServer();
      final d = await Device.create('a');
      await d.replica.set('sessions', 's1', {'note': 'x'});
      final client = SyncClient(
        replica: d.replica,
        transport: _OverrideHello(
            server.transport(),
            (h) => _copy(h,
                role: PeerRole.device,
                capabilities: {capabilityStamps, capabilityTimeSource})),
      );
      expect((await client.sync()).ok, isTrue);
      expect(await d.replica.pending(), isEmpty);
    });

    test('Rolle relay, aber ohne Fähigkeiten: gilt als einfaches Gerät',
        () async {
      final server = TestServer();
      final d = await Device.create('a');
      await d.replica.set('sessions', 's1', {'note': 'x'});
      final client = SyncClient(
        replica: d.replica,
        transport: _OverrideHello(server.transport(),
            (h) => _copy(h, role: PeerRole.relay, capabilities: <String>{})),
      );
      expect((await client.sync()).ok, isTrue);
      // Nichts gestempelt und keine Outbox-Bestätigung wie bei einem Relay:
      // Der Push läuft als Geräte-Push ab dem Push-Cursor.
      expect(await d.replica.meta('peer:relay:pushed'), '1');
      expect(client.status.state, SyncState.synced);
    });

    test('ohne Zeitquelle wird die Uhr nicht korrigiert', () async {
      final server = TestServer();
      final d = await SyncDevice.create('a', server,
          clockSkew: const Duration(minutes: 10));
      final client = SyncClient(
        replica: d.replica,
        transport: _OverrideHello(server.transport(),
            (h) => _copy(h, capabilities: {capabilityStamps})),
      );
      await client.sync();
      expect(client.status.clockCorrected, isFalse);
      expect(client.status.clockOffset, isNonZero);
    });
  });

  group('zugestandene Fähigkeiten (trustedCapabilities)', () {
    /// Gerät B, das behauptet, zu stempeln und Zeitquelle zu sein.
    Future<SyncTransport> boastingDevice() async {
      final b = await Device.create('b');
      return _OverrideHello(
          InMemoryTransport.backend(ReplicaPeer(b.replica)),
          (h) =>
              _copy(h, capabilities: {capabilityStamps, capabilityTimeSource}));
    }

    test(
        'ohne Zugeständnis leert ein Gerät, das Stempeln behauptet, die Outbox',
        () async {
      final a = await Device.create('a');
      await a.replica.set('sessions', 's1', {'note': 'x'});
      final client =
          SyncClient(replica: a.replica, transport: await boastingDevice());
      expect((await client.sync()).ok, isTrue);
      expect(await a.replica.pending(), isEmpty);
    });

    test('Gegenstelle behauptet mehr als zugestanden: Outbox bleibt', () async {
      final a = await Device.create('a');
      await a.replica.set('sessions', 's1', {'note': 'x'});
      final client = SyncClient(
        replica: a.replica,
        transport: await boastingDevice(),
        trustedCapabilities: () => const <String>{},
      );
      expect((await client.sync()).ok, isTrue);
      expect(await a.replica.pending(), hasLength(1));
      expect(client.status.state, SyncState.synced);
    });

    test('Zeitquelle nicht zugestanden: Uhr bleibt', () async {
      final server = TestServer();
      final d = await SyncDevice.create('a', server,
          clockSkew: const Duration(minutes: 10));
      final client = SyncClient(
        replica: d.replica,
        transport: server.transport(),
        trustedCapabilities: () => const {capabilityStamps},
      );
      await client.sync();
      expect(client.status.clockCorrected, isFalse);
      expect(client.status.clockOffset, isNonZero);
    });

    test('zugestanden und gemeldet: wirkt wie bisher', () async {
      final server = TestServer();
      final d = await SyncDevice.create('a', server,
          clockSkew: const Duration(minutes: 10));
      await d.replica.set('sessions', 's1', {'note': 'x'});
      final client = SyncClient(
        replica: d.replica,
        transport: server.transport(),
        trustedCapabilities: () async =>
            const {capabilityStamps, capabilityTimeSource},
      );
      expect((await client.sync()).ok, isTrue);
      expect(await d.replica.pending(), isEmpty);
      expect(await d.replica.meta('peer:relay:pushed'), isNull);
      expect(client.status.clockCorrected, isTrue);
    });

    test('zugestanden, aber nicht gemeldet: wirkt nicht', () async {
      final a = await Device.create('a');
      final b = await Device.create('b');
      await a.replica.set('sessions', 's1', {'note': 'x'});
      final client = SyncClient(
        replica: a.replica,
        transport: InMemoryTransport.backend(ReplicaPeer(b.replica)),
        trustedCapabilities: () =>
            const {capabilityStamps, capabilityTimeSource},
      );
      expect((await client.sync()).ok, isTrue);
      expect(await a.replica.pending(), hasLength(1));
    });
  });
}
