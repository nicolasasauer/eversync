import 'dart:convert';
import 'dart:math';

import 'change.dart';
import 'ids.dart';
import 'protocol.dart';

/// Datenhaltung eines Relays. Überlebt einen Neustart von [Relay], solange
/// dasselbe Objekt weiterverwendet wird. Die SQLite-Variante folgt mit
/// Meilenstein 4.
final class RelayStorage {
  RelayStorage({Random? random})
      : serverId = IdGenerator(random: random).next();

  /// Kennung dieser Datenhaltung. Eine neue (leere) Datenhaltung ist für die
  /// Geräte ein neuer Server.
  final String serverId;

  final List<Change> _log = [];
  final Map<String, int> _index = {};

  /// Höchste vergebene `seq` (0, wenn leer).
  int get lastSeq => _log.length;
}

/// Die Server-Logik ohne Socket: speichert Änderungen unverändert, vergibt
/// `seq`, stempelt `receivedAt` und `maxDrift` beim ersten Empfang und
/// verteilt die Änderungen. Kennt keine App-Logik.
final class Relay implements SyncBackend {
  Relay({
    RelayStorage? storage,
    int Function()? clock,
    this.maxDrift = const Duration(minutes: 5),
    this.maxChangeBytes = 256 * 1024,
  })  : storage = storage ?? RelayStorage(),
        _clock = clock ?? (() => DateTime.now().millisecondsSinceEpoch);

  final RelayStorage storage;

  /// Erlaubter Vorlauf von HLCs, wird in jede neue Änderung gestempelt.
  final Duration maxDrift;

  /// Größte erlaubte JSON-Größe einer einzelnen Änderung.
  final int maxChangeBytes;

  final int Function() _clock;

  @override
  Future<Hello> hello() async => Hello(
        serverId: storage.serverId,
        protocol: protocolVersion,
        time: _clock(),
        maxDrift: maxDrift.inMilliseconds,
      );

  /// Nimmt Änderungen an. Bereits bekannte (gleiche ID, gleicher Inhalt)
  /// gelten als `duplicate`, gleiche ID mit anderem Inhalt wird abgelehnt.
  @override
  Future<PushResult> push(List<Change> changes) async {
    if (changes.length > maxBatchSize) {
      throw const ProtocolException(413, 'mehr als $maxBatchSize Änderungen');
    }
    final accepted = <String>[];
    final duplicate = <String>[];
    final rejected = <Rejection>[];
    final now = _clock();
    for (final change in changes) {
      final known = storage._index[change.id];
      if (known != null) {
        if (storage._log[known - 1].sameContentAs(change)) {
          duplicate.add(change.id);
        } else {
          rejected.add(Rejection(change.id, 'andere Änderung mit dieser ID'));
        }
        continue;
      }
      if (utf8.encode(jsonEncode(change.toJson())).length > maxChangeBytes) {
        rejected.add(Rejection(change.id, 'zu groß'));
        continue;
      }
      // Ein vorhandener Stempel (z. B. vom vorigen Server) bleibt.
      storage._log.add(change.withServerStamp(
          ServerStamp(receivedAt: now, maxDrift: maxDrift.inMilliseconds)));
      storage._index[change.id] = storage._log.length;
      accepted.add(change.id);
    }
    return PushResult(
        accepted: accepted, duplicate: duplicate, rejected: rejected);
  }

  /// Änderungen der App [app] mit `seq > after`, höchstens [limit].
  ///
  /// [PullResult.lastSeq] ist die letzte durchsuchte `seq`, auch wenn
  /// dazwischen Änderungen anderer Apps lagen.
  @override
  Future<PullResult> pull({
    required String app,
    int after = 0,
    int limit = maxBatchSize,
  }) async {
    if (after < 0) throw const ProtocolException(400, 'after < 0');
    final max = limit.clamp(1, maxBatchSize);
    final out = <Change>[];
    final seqs = <int>[];
    var seq = after;
    final last = storage.lastSeq;
    while (seq < last && out.length < max) {
      seq++;
      final change = storage._log[seq - 1];
      if (change.app == app) {
        out.add(change);
        seqs.add(seq);
      }
    }
    return PullResult(changes: out, lastSeq: seq, more: seq < last, seqs: seqs);
  }
}
