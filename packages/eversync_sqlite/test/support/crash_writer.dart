/// Hilfsprogramm für crash_test.dart: schreibt in eine Datei und stürzt ab.
///
/// `exit-in-tx <pfad>`: 20 Änderungen festschreiben, dann mitten in einer
/// Transaktion beenden.
/// `loop <pfad>`: endlos schreiben; nach jedem Festschreiben die ID auf
/// stdout ausgeben (der Test beendet den Prozess mit SIGKILL).
library;

import 'dart:io';

import 'package:eversync/eversync.dart';
import 'package:eversync_sqlite/eversync_sqlite.dart';

import 'helpers.dart';

Future<void> main(List<String> args) async {
  final mode = args[0];
  final store = SqliteStore.open(args[1]);
  final replica =
      await Replica.open(schema: schema, deviceId: 'crash', store: store);
  if (mode == 'exit-in-tx') {
    for (var i = 0; i < 20; i++) {
      await replica.set('sessions', 's${i % 5}', {'note': 'n$i'});
    }
    stdout.writeln('COMMITTED');
    await stdout.flush();
    await store.transaction((tx) async {
      await tx.insertChange(sampleChange('nie-festgeschrieben'));
      await tx.addToOutbox('nie-festgeschrieben');
      exit(3);
    });
  } else {
    for (var i = 0;; i++) {
      final c = i % 7 == 0
          ? await replica.delete('sessions', 's${i % 5}')
          : await replica.set('sessions', 's${i % 5}', {'note': 'n$i'});
      stdout.writeln(c.id);
    }
  }
}
