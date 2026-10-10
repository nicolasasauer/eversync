import 'package:eversync/eversync.dart';
import 'package:fake_async/fake_async.dart';
import 'package:test/test.dart';

import 'support/harness.dart';

/// Ein Auftrag, der seine Aufrufe zählt. [results] bestimmt der Reihe nach
/// den Ausgang (danach immer Erfolg), [duration] die Laufzeit.
final class FakeJob {
  FakeJob({List<Object> results = const [], this.duration = Duration.zero})
      : _results = List.of(results);

  final List<Object> _results;
  final Duration duration;
  int calls = 0;
  int running = 0;
  int maxParallel = 0;

  Future<bool> call() async {
    calls++;
    running++;
    if (running > maxParallel) maxParallel = running;
    try {
      if (duration > Duration.zero) await Future<void>.delayed(duration);
      final result = _results.isEmpty ? true : _results.removeAt(0);
      if (result is bool) return result;
      throw result;
    } finally {
      running--;
    }
  }
}

/// Planer mit Kopie und Aufträgen, alles innerhalb von [FakeAsync].
final class Setup {
  Setup(this.async, {List<FakeJob>? jobs, SyncSchedule? schedule})
      : jobs = jobs ?? [FakeJob()] {
    Device.create('a').then((d) => device = d);
    Device.create('b').then((d) => other = d);
    async.flushMicrotasks();
    scheduler = SyncScheduler(
      replica: device.replica,
      jobs: [for (final j in this.jobs) j.call],
      schedule: schedule ?? const SyncSchedule(),
    );
    scheduler.runs.listen(runs.add);
  }

  final FakeAsync async;
  final List<FakeJob> jobs;
  late final Device device;
  late final Device other;
  late final SyncScheduler scheduler;
  final List<SyncRun> runs = [];

  List<SyncReason> get reasons => [for (final r in runs) r.reason];

  void elapse(Duration d) => async.elapse(d);

  void write(String note) {
    device.replica.set('sessions', 's1', {'note': note});
    async.flushMicrotasks();
  }
}

const s = Duration(seconds: 1);
const min = Duration(minutes: 1);

void main() {
  test('beim Start sofort, dann regelmäßig', () {
    fakeAsync((async) {
      final t = Setup(async);
      t.scheduler.start();
      async.flushMicrotasks();
      expect(t.reasons, [SyncReason.start]);
      expect(t.scheduler.lastRun!.ok, isTrue);
      t.elapse(min * 5 - s);
      expect(t.runs, hasLength(1));
      t.elapse(s);
      expect(t.reasons, [SyncReason.start, SyncReason.interval]);
      t.elapse(min * 10);
      expect(t.runs, hasLength(4));
    });
  });

  test('ohne onStart erst nach dem Intervall', () {
    fakeAsync((async) {
      final t = Setup(async, schedule: const SyncSchedule(onStart: false));
      t.scheduler.start();
      t.elapse(min * 5 - s);
      expect(t.runs, isEmpty);
      t.elapse(s);
      expect(t.reasons, [SyncReason.interval]);
    });
  });

  test('eigene Änderungen: entprellt, eine Runde nach der letzten', () {
    fakeAsync((async) {
      final t = Setup(async);
      t.scheduler.start();
      async.flushMicrotasks();
      t.runs.clear();
      t.write('1');
      t.elapse(s);
      t.write('2');
      t.elapse(s);
      t.write('3');
      t.elapse(s * 2 - const Duration(milliseconds: 1));
      expect(t.runs, isEmpty);
      t.elapse(const Duration(milliseconds: 1));
      expect(t.reasons, [SyncReason.localChange]);
      // Das Intervall beginnt nach der Runde neu.
      t.elapse(min * 5 - s);
      expect(t.runs, hasLength(1));
      t.elapse(s);
      expect(t.reasons, [SyncReason.localChange, SyncReason.interval]);
    });
  });

  test('empfangene Änderungen lösen ohne afterArrival keine Runde aus', () {
    fakeAsync((async) {
      final t = Setup(async, schedule: const SyncSchedule(afterArrival: null));
      t.scheduler.start();
      async.flushMicrotasks();
      t.runs.clear();
      t.other.replica.set('sessions', 's9', {'note': 'von b'});
      async.flushMicrotasks();
      push(t.other, t.device);
      async.flushMicrotasks();
      expect(t.device.replica.get('sessions', 's9'), completion(isNotNull));
      t.elapse(min);
      expect(t.runs, isEmpty);
    });
  });

  test('afterLocalChange null: eigene Änderungen warten aufs Intervall', () {
    fakeAsync((async) {
      final t =
          Setup(async, schedule: const SyncSchedule(afterLocalChange: null));
      t.scheduler.start();
      async.flushMicrotasks();
      t.write('x');
      t.elapse(min);
      expect(t.reasons, [SyncReason.start]);
    });
  });

  test('Fehlschläge: wachsende Pause bis zum Intervall, Erfolg setzt zurück',
      () {
    fakeAsync((async) {
      final job = FakeJob(results: [false, false, false, false, false, false]);
      final t = Setup(async, jobs: [job]);
      t.scheduler.start();
      async.flushMicrotasks();
      expect(t.scheduler.failures, 1);
      final times = <Duration>[];
      final start = async.elapsed;
      t.scheduler.runs.listen((_) => times.add(async.elapsed - start));
      t.elapse(min * 20);
      // 15 s, 30 s, 60 s, 120 s, 240 s, dann höchstens 5 Minuten.
      final gaps = [
        for (var i = 0; i < times.length; i++)
          times[i] - (i == 0 ? Duration.zero : times[i - 1]),
      ];
      expect(gaps.take(7).toList(), [
        s * 15,
        s * 30,
        s * 60,
        s * 120,
        s * 240,
        min * 5,
        min * 5,
      ]);
      // Die sechste Wiederholung (nach 5 Minuten) klappt, danach regulär.
      expect(t.reasons.sublist(1, 7), everyElement(SyncReason.retry));
      expect(t.reasons[7], SyncReason.interval);
      expect(t.scheduler.failures, 0);
    });
  });

  test('ein werfender Auftrag hält die anderen nicht auf', () {
    fakeAsync((async) {
      final broken = FakeJob(results: [StateError('kaputt')]);
      final fine = FakeJob();
      final t = Setup(async, jobs: [broken, fine]);
      t.scheduler.start();
      async.flushMicrotasks();
      expect(fine.calls, 1);
      final run = t.runs.single;
      expect(run.ok, isFalse);
      expect(run.error, isA<StateError>());
      expect(t.scheduler.failures, 1);
    });
  });

  test('nie zwei Runden gleichzeitig, Anlässe währenddessen ergeben eine', () {
    fakeAsync((async) {
      final job = FakeJob(duration: s * 10);
      final t = Setup(async, jobs: [job]);
      t.scheduler.start();
      async.flushMicrotasks();
      expect(t.scheduler.isRunning, isTrue);
      SyncRun? manual;
      t.scheduler.syncNow().then((r) => manual = r);
      t.scheduler.syncNow();
      t.write('x');
      t.elapse(s * 5);
      expect(job.calls, 1);
      t.elapse(s * 5);
      // Wer während der Runde fragt, bekommt deren Ergebnis.
      expect(manual?.reason, SyncReason.start);
      t.elapse(s * 10);
      expect(job.calls, 2);
      expect(job.maxParallel, 1);
      expect(t.reasons, [SyncReason.start, SyncReason.manual]);
      expect(t.scheduler.isRunning, isFalse);
    });
  });

  test('pause stoppt alle Timer, resume synchronisiert sofort', () {
    fakeAsync((async) {
      final t = Setup(async);
      t.scheduler.start();
      async.flushMicrotasks();
      t.scheduler.pause();
      expect(t.scheduler.isActive, isFalse);
      t.write('im Hintergrund');
      t.elapse(const Duration(hours: 2));
      expect(t.reasons, [SyncReason.start]);
      expect(async.pendingTimers, isEmpty);
      t.scheduler.resume();
      async.flushMicrotasks();
      expect(t.reasons, [SyncReason.start, SyncReason.resume]);
      t.elapse(min * 5);
      expect(t.reasons.last, SyncReason.interval);
    });
  });

  test('pause während einer Runde: vorgemerkte Runde entfällt', () {
    fakeAsync((async) {
      final job = FakeJob(duration: s * 10);
      final t = Setup(async, jobs: [job]);
      t.scheduler.start();
      async.flushMicrotasks();
      t.scheduler.syncNow();
      t.scheduler.pause();
      t.elapse(min * 30);
      expect(job.calls, 1);
      expect(async.pendingTimers, isEmpty);
    });
  });

  test('runOnce für den Hintergrund: eine Runde, keine Timer', () {
    fakeAsync((async) {
      final t = Setup(async);
      SyncRun? run;
      t.scheduler.runOnce().then((r) => run = r);
      async.flushMicrotasks();
      expect(run?.reason, SyncReason.background);
      expect(run?.ok, isTrue);
      expect(async.pendingTimers, isEmpty);
    });
  });

  test('resume ohne start hört trotzdem auf eigene Änderungen', () {
    fakeAsync((async) {
      final t = Setup(async);
      t.scheduler.resume();
      async.flushMicrotasks();
      t.write('x');
      t.elapse(s * 2);
      expect(t.reasons, [SyncReason.resume, SyncReason.localChange]);
    });
  });

  test('close wartet die laufende Runde ab und beendet den Stream', () {
    fakeAsync((async) {
      final job = FakeJob(duration: s * 10);
      final t = Setup(async, jobs: [job]);
      var done = false;
      t.scheduler.runs.listen(null, onDone: () => done = true);
      t.scheduler.start();
      async.flushMicrotasks();
      var closed = false;
      t.scheduler.close().then((_) => closed = true);
      t.elapse(s * 5);
      expect(closed, isFalse);
      t.elapse(s * 5);
      expect(closed, isTrue);
      expect(done, isTrue);
      expect(t.runs, hasLength(1));
      t.write('nach close');
      t.elapse(min * 30);
      expect(job.calls, 1);
      expect(async.pendingTimers, isEmpty);
    });
  });

  test('SyncScheduler.client nutzt das Ergebnis von SyncClient.sync', () {
    fakeAsync((async) {
      late Device a;
      Device.create('a').then((d) => a = d);
      async.flushMicrotasks();
      final relay = Relay();
      final client = SyncClient(
        replica: a.replica,
        transport: InMemoryTransport(SyncApi(relay)),
      );
      final scheduler = SyncScheduler(
          replica: a.replica, jobs: [SyncScheduler.client(client)]);
      a.replica.set('sessions', 's1', {'note': 'x'});
      SyncRun? run;
      scheduler.syncNow().then((r) => run = r);
      async.flushMicrotasks();
      expect(run?.ok, isTrue);
      expect(a.replica.pending(), completion(isEmpty));
      async.flushMicrotasks();
    });
  });

  test('teilweiser Erfolg: kein Fehler, aber kurze Wiederholung', () {
    fakeAsync((async) {
      final t = Setup(async);
      var outcome = SyncOutcome.partial;
      final scheduler = SyncScheduler(
        replica: t.device.replica,
        outcomeJobs: [() async => outcome],
        schedule: const SyncSchedule(afterLocalChange: null),
      );
      final runs = <SyncRun>[];
      scheduler.runs.listen(runs.add);
      scheduler.start();
      async.flushMicrotasks();
      expect(runs.single.ok, isTrue);
      expect(runs.single.partial, isTrue);
      expect(scheduler.failures, 0);

      // Wiederholung nach retryBase (15 s), danach doppelt so lange.
      async.elapse(s * 14);
      expect(runs, hasLength(1));
      async.elapse(s);
      expect([for (final r in runs) r.reason],
          [SyncReason.start, SyncReason.retry]);
      async.elapse(s * 29);
      expect(runs, hasLength(2));
      async.elapse(s);
      expect(runs, hasLength(3));

      // Alles erreicht: wieder das normale Intervall.
      outcome = SyncOutcome.done;
      async.elapse(s * 60);
      expect(runs.last.partial, isFalse);
      final before = runs.length;
      async.elapse(min * 5 - s);
      expect(runs, hasLength(before));
      async.elapse(s);
      expect(runs.last.reason, SyncReason.interval);
      scheduler.close();
      async.flushMicrotasks();
    });
  });

  group('neu empfangene Änderungen', () {
    test('lösen nach afterArrival eine Runde aus, Duplikate nicht', () {
      fakeAsync((async) {
        final t = Setup(async,
            schedule: const SyncSchedule(
                onStart: false,
                afterLocalChange: null,
                foregroundInterval: null));
        t.scheduler.start();
        async.flushMicrotasks();

        // Eine Änderung eines anderen Geräts kommt an.
        final c = t.other.replica.set('sessions', 's1', {'note': 'x'});
        async.flushMicrotasks();
        late Change change;
        c.then((v) => change = v);
        async.flushMicrotasks();
        t.device.replica.receive([change]);
        async.flushMicrotasks();
        async.elapse(s * 1 - const Duration(milliseconds: 1));
        expect(t.runs, isEmpty);
        async.elapse(const Duration(milliseconds: 1));
        expect(t.reasons, [SyncReason.arrival]);

        // Dieselbe Änderung noch einmal: nichts Neues, keine Runde.
        t.device.replica.receive([change]);
        async.flushMicrotasks();
        async.elapse(s * 10);
        expect(t.runs, hasLength(1));
      });
    });

    test('mehrere Ankünfte kurz hintereinander ergeben eine Runde', () {
      fakeAsync((async) {
        final t = Setup(async,
            schedule: const SyncSchedule(
                onStart: false,
                afterLocalChange: null,
                foregroundInterval: null));
        t.scheduler.start();
        final changes = <Change>[];
        for (var i = 0; i < 3; i++) {
          t.other.replica
              .set('sessions', 's$i', {'note': '$i'}).then(changes.add);
        }
        async.flushMicrotasks();
        for (final c in changes) {
          t.device.replica.receive([c]);
          async.flushMicrotasks();
          async.elapse(const Duration(milliseconds: 300));
        }
        async.elapse(s * 5);
        expect(t.reasons, [SyncReason.arrival]);
      });
    });

    test('afterArrival null schaltet es ab', () {
      fakeAsync((async) {
        final t = Setup(async,
            schedule: const SyncSchedule(
                onStart: false,
                afterLocalChange: null,
                afterArrival: null,
                foregroundInterval: null));
        t.scheduler.start();
        late Change change;
        t.other.replica
            .set('sessions', 's1', {'note': 'x'}).then((c) => change = c);
        async.flushMicrotasks();
        t.device.replica.receive([change]);
        async.elapse(s * 10);
        expect(t.runs, isEmpty);
      });
    });
  });
}
