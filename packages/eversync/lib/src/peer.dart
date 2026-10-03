import 'change.dart';
import 'protocol.dart';
import 'replica.dart';

/// Ein Gerät als Gegenstelle (Mesh): bietet dieselbe API wie das Relay,
/// aber auf seiner lokalen [Replica].
///
/// - `seq` ist die Position im lokalen Protokoll (stabil, nur wachsend).
/// - Es wird nicht gestempelt: Direkt empfangene Änderungen kommen in die
///   Outbox des Geräts und erreichen so später das Relay.
/// - Die Uhr des Geräts ist keine Zeitquelle; Clients messen den Versatz
///   nur und korrigieren ihre Uhr nicht danach.
/// - `serverId` ist die Kennung des Speichers ([Replica.storeId]). Nach
///   dem Löschen der App-Daten ist das Gerät eine neue Gegenstelle.
final class ReplicaPeer implements SyncBackend {
  ReplicaPeer(this.replica);

  final Replica replica;

  @override
  Future<Hello> hello() async => Hello(
        serverId: await replica.storeId(),
        protocol: protocolVersion,
        time: replica.nowMillis(),
        maxDrift: replica.maxClockDrift.inMilliseconds,
        role: PeerRole.device,
        device: replica.deviceId,
      );

  @override
  Future<PushResult> push(List<Change> changes) async {
    if (changes.length > maxBatchSize) {
      throw const ProtocolException(413, 'mehr als $maxBatchSize Änderungen');
    }
    final result = await replica.receive(changes);
    return PushResult(
      accepted: result.accepted,
      duplicate: result.duplicate,
      rejected: [
        for (final id in result.conflicting)
          Rejection(id, 'andere Änderung mit dieser ID'),
      ],
    );
  }

  @override
  Future<PullResult> pull({
    required String app,
    int after = 0,
    int limit = maxBatchSize,
  }) async {
    if (after < 0) throw const ProtocolException(400, 'after < 0');
    final max = limit.clamp(1, maxBatchSize);
    final count = await replica.changeCount();
    // Höchstens [max] Positionen durchsuchen; fremde Apps werden
    // übersprungen, der Cursor rückt trotzdem vor.
    final window = await replica.changesAfter(after, max);
    final changes = <Change>[];
    final seqs = <int>[];
    for (var i = 0; i < window.length; i++) {
      if (window[i].app == app) {
        changes.add(window[i]);
        seqs.add(after + i + 1);
      }
    }
    final lastSeq = after + window.length;
    return PullResult(
        changes: changes, lastSeq: lastSeq, more: lastSeq < count, seqs: seqs);
  }
}
