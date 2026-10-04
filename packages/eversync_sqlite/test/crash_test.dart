/// Echte Abstürze: ein eigener Prozess schreibt und wird mitten in einer
/// Transaktion beendet bzw. mit SIGKILL abgeschossen. Danach muss die Datei
/// unversehrt sein, alles Festgeschriebene enthalten und in sich stimmig
/// sein.
@TestOn('vm')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:eversync/eversync.dart';
import 'package:eversync_sqlite/eversync_sqlite.dart';
import 'package:test/test.dart';

import 'support/helpers.dart';

Future<Process> _start(String mode, String path) => Process.start(
      Platform.resolvedExecutable,
      [
        '--packages=.dart_tool/package_config.json',
        'test/support/crash_writer.dart',
        mode,
        path,
      ],
    );

/// Prüft eine Datei nach einem Absturz.
Future<List<Change>> _checkConsistent(String path) async {
  final store = SqliteStore.open(path);
  try {
    expect(store.database.select('PRAGMA integrity_check').single.columnAt(0),
        'ok');
    final replica =
        await Replica.open(schema: schema, deviceId: 'crash', store: store);
    final changes = await replica.changes();
    final ids = {for (final c in changes) c.id};
    // Outbox verweist nur auf vorhandene Änderungen.
    for (final p in await replica.pending()) {
      expect(ids, contains(p.id));
    }
    // Der materialisierte Zustand passt zum Protokoll.
    final snapshot = await replica.snapshot();
    await replica.rebuild();
    expect(await replica.snapshot(), snapshot);
    // Positionen lückenlos.
    expect(await replica.changeCount(), changes.length);
    return changes;
  } finally {
    await store.close();
  }
}

void main() {
  late Directory dir;
  setUp(() => dir = tempDir());
  tearDown(() => dir.deleteSync(recursive: true));

  test('Beenden mitten in einer Transaktion: nichts Halbes bleibt', () async {
    final path = '${dir.path}/crash.db';
    final process = await _start('exit-in-tx', path);
    final out = await process.stdout.transform(utf8.decoder).join();
    final err = await process.stderr.transform(utf8.decoder).join();
    expect(await process.exitCode, 3, reason: err);
    expect(out, contains('COMMITTED'));
    final changes = await _checkConsistent(path);
    expect(changes, hasLength(20));
    expect(changes.map((c) => c.id), isNot(contains('nie-festgeschrieben')));
  });

  test('SIGKILL mitten im Schreiben: alles Bestätigte ist da', () async {
    for (var round = 0; round < 3; round++) {
      final path = '${dir.path}/kill$round.db';
      final process = await _start('loop', path);
      final committed = <String>[];
      final enough = Completer<void>();
      final sub = process.stdout
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .listen((line) {
        committed.add(line);
        if (committed.length >= 30 + round * 40 && !enough.isCompleted) {
          enough.complete();
        }
      });
      final err = process.stderr.transform(utf8.decoder).join();
      await enough.future.timeout(const Duration(seconds: 60),
          onTimeout: () async => fail('Schreiber startet nicht: ${await err}'));
      process.kill(ProcessSignal.sigkill);
      await process.exitCode;
      await sub.cancel();

      final changes = await _checkConsistent(path);
      final ids = {for (final c in changes) c.id};
      for (final id in committed) {
        expect(ids, contains(id), reason: 'Runde $round: $id fehlt');
      }
    }
  }, testOn: '!windows');
}
