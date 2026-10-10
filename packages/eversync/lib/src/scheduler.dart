import 'dart:async';

import 'replica.dart';
import 'sync_client.dart';

/// Wann synchronisiert wird. Alle Werte sind anpassbar; die Standardwerte
/// sind auf geringen Akkuverbrauch ausgelegt.
final class SyncSchedule {
  const SyncSchedule({
    this.onStart = true,
    this.afterLocalChange = const Duration(seconds: 2),
    this.afterArrival = const Duration(seconds: 1),
    this.afterPoke = const Duration(milliseconds: 200),
    this.foregroundInterval = const Duration(minutes: 5),
    this.retryBase = const Duration(seconds: 15),
    this.backgroundInterval = const Duration(minutes: 30),
    this.backgroundRequiresNetwork = true,
    this.backgroundSkipOnLowBattery = true,
    this.backgroundOnlyOnUnmeteredNetwork = false,
  });

  /// Beim Start des Planers sofort synchronisieren.
  final bool onStart;

  /// Wartezeit nach einer eigenen Änderung (entprellt: mehrere Änderungen
  /// kurz hintereinander ergeben eine Runde). `null` schaltet das ab.
  final Duration? afterLocalChange;

  /// Wartezeit nach **neu** empfangenen Änderungen (von einer Gegenstelle
  /// geholt oder von einem Gerät geschickt), bis sie weitergereicht werden.
  /// So wandert eine Änderung entlang einer Kette von Geräten in Sekunden
  /// statt in Intervallen. Duplikate lösen nichts aus, die Weitergabe endet
  /// also. `null` schaltet das ab.
  final Duration? afterArrival;

  /// Wartezeit nach einem Hinweis „es gibt Neues“ (`triggers` des Planers,
  /// z. B. `DeviceMesh.pokes`). `null` schaltet das ab.
  final Duration? afterPoke;

  /// Abstand der regelmäßigen Runden, solange die App im Vordergrund ist.
  /// `null` schaltet das ab.
  final Duration? foregroundInterval;

  /// Erste Wartezeit nach einem Fehlschlag; sie verdoppelt sich bis höchstens
  /// [foregroundInterval].
  final Duration retryBase;

  // Die folgenden Werte nutzt `eversync_flutter` für den Hintergrund-Sync
  // (WorkManager, BGAppRefreshTask). Der Planer selbst läuft nur im
  // Vordergrund; im Hintergrund wird [SyncScheduler.runOnce] aufgerufen.

  /// Abstand im Hintergrund. Android erlaubt frühestens 15 Minuten, iOS
  /// entscheidet selbst.
  final Duration backgroundInterval;

  /// Hintergrund-Sync nur mit Netzverbindung starten.
  final bool backgroundRequiresNetwork;

  /// Hintergrund-Sync bei niedrigem Akku auslassen.
  final bool backgroundSkipOnLowBattery;

  /// Hintergrund-Sync nur im WLAN (nicht über mobile Daten).
  final bool backgroundOnlyOnUnmeteredNetwork;
}

/// Ergebnis einer Runde des Planers.
final class SyncRun {
  const SyncRun({
    required this.reason,
    required this.startedAt,
    required this.finishedAt,
    required this.ok,
    this.partial = false,
    this.error,
  });

  /// Anlass der Runde.
  final SyncReason reason;
  final DateTime startedAt;
  final DateTime finishedAt;

  /// Kein Auftrag ist gescheitert (ein teilweiser Erfolg zählt mit).
  final bool ok;

  /// Mindestens ein Auftrag hat nur einen Teil seiner Gegenstellen erreicht;
  /// die Runde wird deshalb bald wiederholt, ohne als Fehler zu gelten.
  final bool partial;

  final Object? error;
}

/// Anlass einer Runde.
enum SyncReason {
  start,
  localChange,
  arrival,
  poke,
  interval,
  retry,
  resume,
  manual,
  background
}

/// Ein Auftrag des Planers, z. B. eine Runde mit dem Relay
/// ([SyncScheduler.client]) oder mit allen gekoppelten Geräten. Gibt `true`
/// zurück, wenn alles erfolgreich war.
typedef SyncJob = Future<bool> Function();

/// Ergebnis eines Auftrags mit Zwischenstufe.
enum SyncOutcome {
  /// Alles erreicht.
  done,

  /// Es ging etwas durch, aber nicht jede Gegenstelle wurde erreicht
  /// (z. B. ein Gerät ist aus, ein anderes antwortet). Kein Fehler, aber
  /// der Planer wiederholt nach kurzer Pause statt erst im Intervall.
  partial,

  /// Nichts erreicht.
  failed,
}

/// Auftrag mit Zwischenstufe, z. B. `DeviceMesh.outcomeJob`.
typedef SyncOutcomeJob = Future<SyncOutcome> Function();

/// Entscheidet, wann synchronisiert wird: beim Start, kurz nach eigenen
/// Änderungen, regelmäßig im Vordergrund und nach Fehlern mit wachsender
/// Pause. Die App startet ihn einmal; der Lebenszyklus (Vordergrund,
/// Hintergrund) kommt über [pause] und [resume], der Hintergrund-Sync über
/// [runOnce].
///
/// Runden laufen nie gleichzeitig. Kommt während einer Runde ein neuer
/// Anlass, folgt genau eine weitere Runde direkt danach.
///
/// Anlässe sind eigene Änderungen und **neu** empfangene Änderungen
/// ([SyncSchedule.afterArrival]). Bereits bekannte Änderungen lösen nichts
/// aus; sonst würden sich zwei Geräte gegenseitig anstoßen.
final class SyncScheduler {
  SyncScheduler({
    required this.replica,
    List<SyncJob> jobs = const [],
    List<SyncOutcomeJob> outcomeJobs = const [],
    this.triggers = const [],
    this.schedule = const SyncSchedule(),
  }) : _jobs = List.unmodifiable([
          for (final j in jobs)
            () async => await j() ? SyncOutcome.done : SyncOutcome.failed,
          ...outcomeJobs,
        ]);

  /// Auftrag für einen [SyncClient] (Relay oder einzelnes Gerät).
  static SyncJob client(SyncClient client) =>
      () async => (await client.sync()).ok;

  final Replica replica;

  /// Weitere Anlässe von außen, z. B. `[mesh.pokes]`: Jedes Ereignis löst nach
  /// [SyncSchedule.afterPoke] eine Runde aus.
  final List<Stream<Object?>> triggers;
  final SyncSchedule schedule;
  final List<SyncOutcomeJob> _jobs;

  final _runs = StreamController<SyncRun>.broadcast();
  StreamSubscription<ReplicaUpdate>? _localChanges;
  StreamSubscription<int>? _arrivals;
  List<StreamSubscription<Object?>>? _triggerSubs;
  Timer? _pokeDebounce;
  Timer? _arrivalDebounce;
  Timer? _debounce;
  Timer? _next;
  Future<SyncRun>? _running;
  SyncReason? _queued;
  int _failures = 0;
  int _retries = 0;
  bool _active = false;
  SyncRun? _last;

  /// Jede abgeschlossene Runde.
  Stream<SyncRun> get runs => _runs.stream;

  /// Die letzte abgeschlossene Runde.
  SyncRun? get lastRun => _last;

  /// Ob gerade eine Runde läuft.
  bool get isRunning => _running != null;

  /// Ob der Planer aktiv ist (gestartet und nicht pausiert).
  bool get isActive => _active;

  /// Fehlschläge in Folge.
  int get failures => _failures;

  /// Startet den Planer (App-Start oder Rückkehr in den Vordergrund).
  void start() {
    if (_active) return;
    _active = true;
    _listen();
    if (schedule.onStart) {
      unawaited(_trigger(SyncReason.start));
    } else {
      _scheduleNext();
    }
  }

  /// App geht in den Hintergrund: keine Timer mehr. Eine laufende Runde
  /// wird zu Ende geführt, eine vorgemerkte entfällt.
  void pause() {
    _active = false;
    _debounce?.cancel();
    _arrivalDebounce?.cancel();
    _pokeDebounce?.cancel();
    _next?.cancel();
  }

  /// App kommt zurück in den Vordergrund: sofort eine Runde, dann wieder
  /// regelmäßig.
  void resume() {
    if (_active) return;
    _active = true;
    _listen();
    unawaited(_trigger(SyncReason.resume));
  }

  /// Sofort eine Runde (z. B. „Jetzt synchronisieren“ in der App).
  Future<SyncRun> syncNow() => _trigger(SyncReason.manual);

  /// Genau eine Runde ohne Timer, für den Hintergrund-Sync des
  /// Betriebssystems.
  Future<SyncRun> runOnce() => _trigger(SyncReason.background);

  /// Beendet den Planer endgültig.
  Future<void> close() async {
    pause();
    // Abmelden vom Broadcast-Stream ist sofort wirksam, Warten unnötig.
    unawaited(_localChanges?.cancel());
    _localChanges = null;
    unawaited(_arrivals?.cancel());
    _arrivals = null;
    for (final sub in _triggerSubs ?? const <StreamSubscription<Object?>>[]) {
      unawaited(sub.cancel());
    }
    _triggerSubs = null;
    await _running;
    await _runs.close();
  }

  void _listen() {
    _localChanges ??= replica.updates.listen((u) {
      if (!u.remote) _onLocalChange();
    });
    _arrivals ??= replica.arrivals.listen((_) => _onArrival());
    _triggerSubs ??= [
      for (final t in triggers) t.listen((_) => _onPoke()),
    ];
  }

  void _onPoke() {
    final delay = schedule.afterPoke;
    if (!_active || delay == null) return;
    _pokeDebounce?.cancel();
    _pokeDebounce = Timer(delay, () => _trigger(SyncReason.poke));
  }

  void _onArrival() {
    final delay = schedule.afterArrival;
    if (!_active || delay == null) return;
    _arrivalDebounce?.cancel();
    _arrivalDebounce = Timer(delay, () => _trigger(SyncReason.arrival));
  }

  void _onLocalChange() {
    final delay = schedule.afterLocalChange;
    if (!_active || delay == null) return;
    _debounce?.cancel();
    _debounce = Timer(delay, () => _trigger(SyncReason.localChange));
  }

  Future<SyncRun> _trigger(SyncReason reason) {
    final running = _running;
    if (running != null) {
      // Während einer Runde: genau eine weitere danach. Wer wartet, bekommt
      // das Ergebnis der laufenden Runde.
      _queued ??= reason;
      return running;
    }
    _next?.cancel();
    final run = _runAll(reason);
    _running = run;
    return run.whenComplete(() {
      _running = null;
      final queued = _queued;
      _queued = null;
      if (queued != null && _active) {
        unawaited(_trigger(queued));
      } else {
        _scheduleNext();
      }
    });
  }

  Future<SyncRun> _runAll(SyncReason reason) async {
    final started = DateTime.now();
    var ok = true;
    var partial = false;
    Object? error;
    for (final job in _jobs) {
      try {
        switch (await job()) {
          case SyncOutcome.done:
            break;
          case SyncOutcome.partial:
            partial = true;
          case SyncOutcome.failed:
            ok = false;
        }
      } catch (e) {
        ok = false;
        error ??= e;
      }
    }
    _failures = ok ? 0 : _failures + 1;
    _retries = ok && !partial ? 0 : _retries + 1;
    final run = SyncRun(
      reason: reason,
      startedAt: started,
      finishedAt: DateTime.now(),
      ok: ok,
      partial: ok && partial,
      error: error,
    );
    _last = run;
    if (!_runs.isClosed) _runs.add(run);
    return run;
  }

  /// Nächste Runde: regelmäßig, nach Fehlern früher (wachsende Pause), aber
  /// nie öfter als nötig.
  void _scheduleNext() {
    _next?.cancel();
    if (!_active) return;
    final interval = schedule.foregroundInterval;
    Duration? delay = interval;
    if (_retries > 0) {
      final exp = (_retries - 1).clamp(0, 20);
      final backoff = schedule.retryBase * (1 << exp);
      delay = interval == null || backoff < interval ? backoff : interval;
    }
    if (delay == null) return;
    final reason = _retries > 0 ? SyncReason.retry : SyncReason.interval;
    _next = Timer(delay, () => _trigger(reason));
  }
}
