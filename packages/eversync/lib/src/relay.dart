import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'change.dart';
import 'ids.dart';
import 'protocol.dart';

/// Datenhaltung eines Relays: ein Protokoll aller Änderungen aller
/// Namensräume, nummeriert mit `seq` (1, 2, 3, … ohne Lücken).
///
/// Implementierungen: [RelayStorage] (im Speicher) und `SqliteRelayStore`
/// (`package:eversync_sqlite`).
abstract interface class RelayStore {
  /// Kennung dieser Datenhaltung. Eine neue (leere) Datenhaltung ist für die
  /// Geräte ein neuer Server.
  String get serverId;

  /// Führt [action] atomar aus: Wirft sie oder schlägt das Festschreiben
  /// fehl, bleibt nichts zurück. Transaktionen laufen nacheinander.
  Future<T> transaction<T>(Future<T> Function(RelayTransaction tx) action);
}

/// Zugriff innerhalb einer Transaktion. Nur gültig, solange die Aktion läuft.
abstract interface class RelayTransaction {
  /// Die Änderung mit dieser ID oder `null`.
  Future<Change?> change(String id);

  /// Hängt eine neue Änderung an und gibt ihre `seq` zurück. Die ID darf
  /// noch nicht vorhanden sein.
  Future<int> append(Change change);

  /// Höchste vergebene `seq` (0, wenn leer).
  Future<int> lastSeq();

  /// Änderungen des Namensraums [app] mit `seq > after`, aufsteigend,
  /// höchstens [limit].
  Future<List<(int, Change)>> changesOf(String app, int after, int limit);

  /// Alle Änderungen einer Sammlung über alle Namensräume, aufsteigend nach
  /// `seq` (z. B. die Gerätelisten beim Start).
  Future<List<Change>> changesIn(String collection);
}

/// Datenhaltung eines Relays im Speicher. Überlebt einen Neustart von
/// [Relay], solange dasselbe Objekt weiterverwendet wird.
final class RelayStorage implements RelayStore {
  RelayStorage({math.Random? random})
      : serverId = IdGenerator(random: random).next();

  @override
  final String serverId;

  List<Change> _log = [];
  Map<String, int> _index = {};
  Future<void> _tail = Future.value();

  /// Wenn `true`, schlägt jede Transaktion beim Festschreiben fehl.
  bool failCommits = false;

  /// Höchste vergebene `seq` (0, wenn leer).
  int get lastSeq => _log.length;

  @override
  Future<T> transaction<T>(Future<T> Function(RelayTransaction tx) action) {
    final result = _tail.then((_) async {
      final tx = _MemoryRelayTransaction(List.of(_log), Map.of(_index));
      try {
        final value = await action(tx);
        if (failCommits) {
          throw StateError('Festschreiben fehlgeschlagen (simuliert)');
        }
        _log = tx._log;
        _index = tx._index;
        return value;
      } finally {
        tx._open = false;
      }
    });
    _tail = result.then((_) {}, onError: (Object _) {});
    return result;
  }
}

final class _MemoryRelayTransaction implements RelayTransaction {
  _MemoryRelayTransaction(this._log, this._index);

  final List<Change> _log;
  final Map<String, int> _index;
  bool _open = true;

  void _check() {
    if (!_open) throw StateError('Transaktion ist beendet');
  }

  @override
  Future<Change?> change(String id) async {
    _check();
    final seq = _index[id];
    return seq == null ? null : _log[seq - 1];
  }

  @override
  Future<int> append(Change change) async {
    _check();
    if (_index.containsKey(change.id)) {
      throw StateError('Änderung ${change.id} existiert bereits');
    }
    _log.add(change);
    return _index[change.id] = _log.length;
  }

  @override
  Future<int> lastSeq() async {
    _check();
    return _log.length;
  }

  @override
  Future<List<(int, Change)>> changesOf(
      String app, int after, int limit) async {
    _check();
    final out = <(int, Change)>[];
    for (var seq = after + 1; seq <= _log.length && out.length < limit; seq++) {
      final change = _log[seq - 1];
      if (change.app == app) out.add((seq, change));
    }
    return out;
  }

  @override
  Future<List<Change>> changesIn(String collection) async {
    _check();
    return [
      for (final c in _log)
        if (c.collection == collection) c
    ];
  }
}

/// Die Server-Logik ohne Socket: speichert Änderungen unverändert, vergibt
/// `seq`, stempelt `receivedAt` und `maxDrift` beim ersten Empfang und
/// verteilt die Änderungen. Kennt keine App-Logik.
final class Relay implements SyncBackend {
  Relay({
    RelayStore? storage,
    int Function()? clock,
    this.maxDrift = const Duration(minutes: 5),
    this.maxChangeBytes = 256 * 1024,
    this.onAccepted,
  })  : storage = storage ?? RelayStorage(),
        _clock = clock ?? (() => DateTime.now().millisecondsSinceEpoch);

  final RelayStore storage;

  /// Erlaubter Vorlauf von HLCs, wird in jede neue Änderung gestempelt.
  final Duration maxDrift;

  /// Größte erlaubte JSON-Größe einer einzelnen Änderung.
  final int maxChangeBytes;

  /// Wird nach dem Festschreiben mit den neu angenommenen Änderungen (mit
  /// Serverstempel) aufgerufen, z. B. um Gerätelisten nachzuführen.
  final FutureOr<void> Function(List<Change> stamped)? onAccepted;

  final int Function() _clock;

  /// Aktuelle Serverzeit.
  int now() => _clock();

  @override
  Future<Hello> hello() async => Hello(
        serverId: storage.serverId,
        protocol: protocolVersion,
        time: _clock(),
        maxDrift: maxDrift.inMilliseconds,
      );

  /// Nimmt Änderungen an. Bereits bekannte (gleiche ID, gleicher Inhalt)
  /// gelten als `duplicate`, gleiche ID mit anderem Inhalt wird abgelehnt.
  /// Ein Stapel wird in einer Transaktion gespeichert: ganz oder gar nicht.
  @override
  Future<PushResult> push(List<Change> changes) async {
    if (changes.length > maxBatchSize) {
      throw const ProtocolException(413, 'mehr als $maxBatchSize Änderungen');
    }
    final stamped = <Change>[];
    final result = await storage.transaction((tx) async {
      final accepted = <String>[];
      final duplicate = <String>[];
      final rejected = <Rejection>[];
      final now = _clock();
      // Auch innerhalb eines Stapels kann dieselbe ID zweimal vorkommen.
      final seen = <String, Change>{};
      for (final change in changes) {
        final known = seen[change.id] ?? await tx.change(change.id);
        if (known != null) {
          if (known.sameContentAs(change)) {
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
        final withStamp = change.withServerStamp(
            ServerStamp(receivedAt: now, maxDrift: maxDrift.inMilliseconds));
        await tx.append(withStamp);
        seen[change.id] = withStamp;
        stamped.add(withStamp);
        accepted.add(change.id);
      }
      return PushResult(
          accepted: accepted, duplicate: duplicate, rejected: rejected);
    });
    if (stamped.isNotEmpty) await onAccepted?.call(stamped);
    return result;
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
    final limitClamped = limit.clamp(1, maxBatchSize);
    return storage.transaction((tx) async {
      final last = await tx.lastSeq();
      final found = await tx.changesOf(app, after, limitClamped);
      // Weniger als verlangt: bis zum Ende durchsucht.
      final seq =
          found.length < limitClamped ? math.max(after, last) : found.last.$1;
      return PullResult(
        changes: [for (final (_, c) in found) c],
        lastSeq: seq,
        more: seq < last,
        seqs: [for (final (s, _) in found) s],
      );
    });
  }

  /// Alle Änderungen einer Sammlung über alle Namensräume.
  Future<List<Change>> changesIn(String collection) =>
      storage.transaction((tx) => tx.changesIn(collection));
}
