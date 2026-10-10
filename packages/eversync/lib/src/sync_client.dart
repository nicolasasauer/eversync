import 'dart:async';
import 'dart:math';

import 'change.dart';
import 'peer.dart';
import 'protocol.dart';
import 'replica.dart';
import 'transport.dart';

/// Zustand der Synchronisation für die Oberfläche.
enum SyncState {
  /// Noch nie synchronisiert.
  idle,

  /// Eine Runde läuft.
  syncing,

  /// Letzte Runde erfolgreich, nichts ausstehend.
  synced,

  /// Letzte Runde mit dem Relay erfolgreich, aber Änderungen noch
  /// unbestätigt (z. B. während der Runde entstanden). Bei einem Gerät als
  /// Gegenstelle gilt eine erfolgreiche Runde als [synced], auch wenn die
  /// Outbox noch auf das Relay wartet ([SyncStatus.pendingChanges]).
  pending,

  /// Gegenstelle nicht erreichbar.
  offline,

  /// Gegenstelle erreichbar, aber ein Fehler (Protokoll, Speicher).
  error,
}

/// Momentaufnahme des Sync-Status.
final class SyncStatus {
  const SyncStatus({
    this.state = SyncState.idle,
    this.pendingChanges = 0,
    this.lastSyncAt,
    this.lastContactAt,
    this.lastError,
    this.clockOffset,
    this.clockCorrected = false,
    this.clockReset = false,
    this.openQuarantine = 0,
    this.rejected = const [],
  });

  final SyncState state;

  /// Änderungen, die noch keinen Server erreicht haben (Outbox).
  final int pendingChanges;

  /// Ende der letzten erfolgreichen Runde (korrigierte Gerätezeit, ms).
  final int? lastSyncAt;

  /// Letzte erfolgreiche Antwort der Gegenstelle (korrigierte Gerätezeit,
  /// ms). Daraus ergibt sich „Server seit x nicht erreichbar“.
  final int? lastContactAt;

  final String? lastError;

  /// Gemessener Versatz Serverzeit − Gerätezeit in ms (`null` = noch nicht
  /// gemessen).
  final int? clockOffset;

  /// Ob die HLC mit dem Versatz korrigiert wird (ab [SyncClient.clockOffsetThreshold]).
  final bool clockCorrected;

  /// Ob die HLC in der letzten Runde zurückgesetzt wurde, weil sie zu weit
  /// vorlief.
  final bool clockReset;

  /// Änderungen in Quarantäne ohne Entscheidung.
  final int openQuarantine;

  /// Vom Server abgelehnte eigene Änderungen der letzten Runde. Sie bleiben
  /// in der Outbox.
  final List<Rejection> rejected;

  SyncStatus copyWith({
    SyncState? state,
    int? pendingChanges,
    int? lastSyncAt,
    int? lastContactAt,
    String? Function()? lastError,
    int? clockOffset,
    bool? clockCorrected,
    bool? clockReset,
    int? openQuarantine,
    List<Rejection>? rejected,
  }) =>
      SyncStatus(
        state: state ?? this.state,
        pendingChanges: pendingChanges ?? this.pendingChanges,
        lastSyncAt: lastSyncAt ?? this.lastSyncAt,
        lastContactAt: lastContactAt ?? this.lastContactAt,
        lastError: lastError != null ? lastError() : this.lastError,
        clockOffset: clockOffset ?? this.clockOffset,
        clockCorrected: clockCorrected ?? this.clockCorrected,
        clockReset: clockReset ?? this.clockReset,
        openQuarantine: openQuarantine ?? this.openQuarantine,
        rejected: rejected ?? this.rejected,
      );

  @override
  String toString() => 'SyncStatus(${state.name}, pending: $pendingChanges, '
      'offset: $clockOffset, quarantine: $openQuarantine, '
      'error: $lastError)';
}

/// Ergebnis einer Sync-Runde.
final class SyncReport {
  const SyncReport({
    required this.ok,
    this.pushed = 0,
    this.pulled = 0,
    this.refilled = false,
    this.error,
  });

  final bool ok;

  /// Vom Server neu angenommene Änderungen.
  final int pushed;

  /// Neu empfangene Änderungen.
  final int pulled;

  /// Ob der Server neu befüllt wurde (neue oder unbekannte Server-ID).
  final bool refilled;

  final Object? error;
}

/// Exponentielles Backoff mit Zufallsanteil.
final class Backoff {
  Backoff({
    this.base = const Duration(seconds: 1),
    this.max = const Duration(minutes: 5),
    Random? random,
  }) : _random = random ?? Random();

  final Duration base;
  final Duration max;
  final Random _random;

  /// Wartezeit vor dem Versuch nach [failures] Fehlschlägen in Folge:
  /// zufällig zwischen der Hälfte und dem Ganzen von `base · 2^(failures−1)`,
  /// höchstens [max].
  Duration delay(int failures) {
    if (failures <= 0) return Duration.zero;
    final exp = min(failures - 1, 30);
    final full = min(base.inMilliseconds * (1 << exp), max.inMilliseconds);
    final half = full ~/ 2;
    return Duration(milliseconds: half + _random.nextInt(full - half + 1));
  }
}

/// Synchronisiert eine [Replica] mit einer Gegenstelle: einem Relay oder
/// einem anderen Gerät ([ReplicaPeer]); die Rolle meldet `hello`.
///
/// Eine Runde: `hello` (Rolle, Uhrversatz, Kennung der Gegenstelle), Push,
/// Pull ab dem Cursor. Pro Gegenstelle ein eigener [SyncClient] mit
/// eigenem [peer]-Namen. Jeder Schritt ist wiederholbar: Abbrüche an
/// beliebiger Stelle verlieren nichts und erzeugen keine Duplikate.
final class SyncClient {
  SyncClient({
    required this.replica,
    required this.transport,
    this.peer = 'relay',
    this.batchSize = maxBatchSize,
    this.clockOffsetThreshold = const Duration(minutes: 1),
    this.trustedCapabilities,
    Backoff? backoff,
  }) : backoff = backoff ?? Backoff() {
    if (batchSize < 1 || batchSize > maxBatchSize) {
      throw ArgumentError.value(batchSize, 'batchSize');
    }
  }

  final Replica replica;
  final SyncTransport transport;

  /// Name der Gegenstelle; Cursor und Server-ID werden pro Gegenstelle
  /// gespeichert.
  final String peer;

  final int batchSize;

  /// Ab diesem Versatz zur Serverzeit wird die HLC korrigiert.
  final Duration clockOffsetThreshold;

  /// Fähigkeiten, die dieser Gegenstelle zugestanden werden, vor jeder Runde
  /// neu erfragt (z. B. aus der Geräteliste). Wirksam ist nur, was die
  /// Gegenstelle in `hello` meldet **und** hier zugestanden wird. Behauptet
  /// eine Gegenstelle mehr (etwa [capabilityStamps]), leert sie nicht die
  /// Outbox und stellt nicht die Uhr. `null`: alles, was die Gegenstelle
  /// meldet (die App hat sie selbst als Relay eingetragen).
  final FutureOr<Set<String>> Function()? trustedCapabilities;

  final Backoff backoff;

  SyncStatus _status = const SyncStatus();
  final _statusController = StreamController<SyncStatus>.broadcast();
  Future<SyncReport>? _running;
  int _failures = 0;

  SyncStatus get status => _status;

  /// Jede Statusänderung.
  Stream<SyncStatus> get statusChanges => _statusController.stream;

  /// Empfohlene Wartezeit bis zum nächsten Versuch nach Fehlschlägen.
  Duration get nextRetryDelay => backoff.delay(_failures);

  String get _cursorKey => 'peer:$peer:cursor';
  String get _serverKey => 'peer:$peer:serverId';
  String get _pushedKey => 'peer:$peer:pushed';

  /// Führt eine Runde aus. Läuft bereits eine, wird deren Ergebnis
  /// zurückgegeben. Wirft nie; Fehler stehen im [SyncReport] und im
  /// [status].
  Future<SyncReport> sync() => _running ??= _run().whenComplete(() {
        _running = null;
      });

  Future<void> close() => _statusController.close();

  Future<SyncReport> _run() async {
    _emit(_status.copyWith(state: SyncState.syncing));
    var pushed = 0;
    var pulled = 0;
    var refilled = false;
    try {
      // 1. hello: Fähigkeiten und Versatz. Nur eine Zeitquelle (Relay) ist
      //    maßgeblich; bei einem Gerät wird der Versatz gemeldet, die Uhr
      //    aber nicht korrigiert.
      final rawBefore = replica.nowMillis() - replica.clockOffset;
      final hello = await transport.hello();
      final rawAfter = replica.nowMillis() - replica.clockOffset;
      if (hello.protocol != protocolVersion) {
        throw ProtocolException(
            0, 'Protokoll ${hello.protocol} statt $protocolVersion');
      }
      final trusted = await trustedCapabilities?.call();
      bool has(String c) =>
          hello.capabilities.contains(c) && (trusted?.contains(c) ?? true);
      final stamps = has(capabilityStamps);
      if (!stamps && hello.device == replica.deviceId) {
        throw const ProtocolException(0, 'Sync mit sich selbst');
      }
      final offset = hello.time - (rawBefore + rawAfter) ~/ 2;
      var corrected = false;
      var reset = false;
      if (has(capabilityTimeSource)) {
        corrected = offset.abs() >= clockOffsetThreshold.inMilliseconds;
        reset = await replica.adjustClock(
          offsetMillis: corrected ? offset : 0,
          maxDrift: Duration(milliseconds: hello.maxDrift),
        );
      }
      _emit(_status.copyWith(
        clockOffset: offset,
        clockCorrected: corrected,
        clockReset: reset,
        lastContactAt: replica.nowMillis(),
      ));

      // 2. Neue oder unbekannte Gegenstelle: Cursor zurücksetzen und alles
      //    hochladen, was dieses Gerät kennt. Die Kennung erst danach
      //    speichern, damit ein Abbruch die Neubefüllung wiederholt.
      if (await replica.meta(_serverKey) != hello.serverId) {
        await replica.setMeta(_cursorKey, null);
        await replica.setMeta(_pushedKey, null);
        if (stamps) {
          final all = await replica.changes();
          for (var i = 0; i < all.length; i += batchSize) {
            final batch = all.sublist(i, min(i + batchSize, all.length));
            final result = await transport.push(batch);
            pushed += result.accepted.length;
            // Was der Server angenommen hat, ist bestätigt.
            await replica
                .acknowledge([...result.accepted, ...result.duplicate]);
          }
        }
        // Bei einem Gerät erledigt das der Push ab Position 0 (Schritt 3).
        await replica.setMeta(_serverKey, hello.serverId);
        refilled = true;
      }

      // 3. Push. Relay: die Outbox (alles ohne Serverstempel). Gerät: das
      //    ganze Protokoll ab dem Push-Cursor, damit auch Weitergereichtes
      //    ankommt.
      final rejected = <Rejection>[];
      if (stamps) {
        final outbox = await replica.pending();
        for (var i = 0; i < outbox.length; i += batchSize) {
          final batch = outbox.sublist(i, min(i + batchSize, outbox.length));
          final result = await transport.push(batch);
          pushed += result.accepted.length;
          await replica.acknowledge([...result.accepted, ...result.duplicate]);
          rejected.addAll(result.rejected);
        }
      } else {
        var position = int.tryParse(await replica.meta(_pushedKey) ?? '') ?? 0;
        while (true) {
          final batch = await replica.changesAfter(position, batchSize);
          if (batch.isEmpty) break;
          final result = await transport.push(batch);
          pushed += result.accepted.length;
          rejected.addAll(result.rejected);
          position += batch.length;
          await replica.setMeta(_pushedKey, '$position');
        }
      }

      // 4. Pull ab dem Cursor. Daten und Cursor in einer Transaktion.
      var cursor = int.tryParse(await replica.meta(_cursorKey) ?? '') ?? 0;
      while (true) {
        final page = await transport.pull(
            app: replica.schema.app, after: cursor, limit: batchSize);
        final received = await replica
            .receive(page.changes, meta: {_cursorKey: '${page.lastSeq}'});
        pulled += received.accepted.length;
        cursor = page.lastSeq;
        if (!page.more) break;
      }

      final pending = (await replica.pending()).length;
      final open = (await replica.quarantine()).where((e) => e.isOpen).length;
      _failures = 0;
      final now = replica.nowMillis();
      _emit(_status.copyWith(
        state: rejected.isNotEmpty
            ? SyncState.error
            : pending > 0 && stamps
                ? SyncState.pending
                : SyncState.synced,
        pendingChanges: pending,
        lastSyncAt: now,
        lastContactAt: now,
        lastError: () => rejected.isEmpty
            ? null
            : '${rejected.length} Änderung(en) abgelehnt',
        openQuarantine: open,
        rejected: rejected,
      ));
      return SyncReport(
          ok: true, pushed: pushed, pulled: pulled, refilled: refilled);
    } catch (e) {
      _failures++;
      final pending = await _safePendingCount();
      _emit(_status.copyWith(
        state: _isOffline(e) ? SyncState.offline : SyncState.error,
        pendingChanges: pending,
        lastError: () => e.toString(),
      ));
      return SyncReport(
          ok: false,
          pushed: pushed,
          pulled: pulled,
          refilled: refilled,
          error: e);
    }
  }

  Future<int> _safePendingCount() async {
    try {
      return (await replica.pending()).length;
    } catch (_) {
      return _status.pendingChanges;
    }
  }

  static bool _isOffline(Object e) => !(e is ProtocolException ||
      e is FormatException ||
      e is StateError ||
      e is ArgumentError ||
      e is TypeError);

  void _emit(SyncStatus status) {
    _status = status;
    if (!_statusController.isClosed) _statusController.add(status);
  }
}

/// Nur für Tests und Werkzeuge: alle Änderungen, die eine Gegenstelle für
/// [app] bereithält.
Future<List<Change>> pullAll(SyncTransport transport, String app) async {
  final out = <Change>[];
  var cursor = 0;
  while (true) {
    final page = await transport.pull(app: app, after: cursor);
    out.addAll(page.changes);
    cursor = page.lastSeq;
    if (!page.more) return out;
  }
}
