import 'dart:async';

import 'replica.dart';
import 'schema.dart';

/// Ein Datensatz, wie ihn [ReplicaProjection] an ein [ProjectionTarget]
/// gibt: die aktuellen Werte oder `null`, wenn er nicht (mehr) existiert.
final class ProjectedRecord {
  const ProjectedRecord(this.collection, this.entity, this.values);

  final String collection;
  final String entity;

  /// Aktuelle Werte; `null` heißt gelöscht bzw. nicht vorhanden.
  final Map<String, Object?>? values;

  @override
  String toString() => 'ProjectedRecord($collection/$entity: $values)';
}

/// Wohin [ReplicaProjection] schreibt, z. B. die Tabellen einer bestehenden
/// Drift-Datenbank (`eversync_drift`).
///
/// Beide Methoden müssen **idempotent** sein und ihre Einträge in **einer**
/// Transaktion schreiben: Nach einem Absturz kann derselbe Stand noch einmal
/// kommen. Löschen eines nicht vorhandenen Datensatzes ist kein Fehler.
abstract interface class ProjectionTarget {
  /// Schreibt bzw. löscht die Datensätze.
  Future<void> apply(List<ProjectedRecord> records);

  /// Ersetzt den gesamten Inhalt der genannten Sammlungen durch [records]
  /// (erster Start, nach `Replica.rebuild` oder neuer Schemaversion).
  Future<void> replaceAll(
      Set<String> collections, List<ProjectedRecord> records);
}

/// Hält ein [ProjectionTarget] auf dem Stand der [Replica]: Die App schreibt
/// über eversync und liest weiter aus ihrer eigenen Datenbank.
///
/// Absturzsicher ohne gemeinsame Transaktion: Der Fortschritt ist die
/// Position im Änderungsprotokoll (`Replica.changesAfter`) und wird erst
/// **nach** dem Schreiben ins Ziel gespeichert (in den Metadaten der Replica).
/// Bricht etwas dazwischen ab, kommt derselbe Abschnitt beim nächsten
/// [catchUp] noch einmal; geschrieben wird immer der aktuelle Zustand, nicht
/// die einzelne Änderung, deshalb ist das unschädlich. Ändert sich die
/// Schemaversion oder baut die Replica neu auf, wird alles ersetzt.
final class ReplicaProjection {
  ReplicaProjection({
    required this.replica,
    required this.target,
    required Set<String> collections,
    this.name = 'default',
    this.batchSize = 500,
  }) : collections = Set.unmodifiable(collections) {
    for (final c in collections) {
      final def = replica.schema.collections[c];
      if (def == null || def.kind != CollectionKind.records) {
        throw ArgumentError.value(
            c, 'collections', 'keine Datensatz-Sammlung im Schema');
      }
    }
    if (batchSize < 1) throw ArgumentError.value(batchSize, 'batchSize');
  }

  final Replica replica;
  final ProjectionTarget target;

  /// Abgebildete Sammlungen (nur `records`).
  final Set<String> collections;

  /// Unterscheidet mehrere Abbildungen derselben Replica.
  final String name;

  /// Änderungen je Schritt (und je Aufruf von [ProjectionTarget.apply]).
  final int batchSize;

  StreamSubscription<ReplicaUpdate>? _subscription;
  Future<void>? _running;
  bool _again = false;
  bool _refreshNext = false;

  /// Letzter Fehler des Ziels beim automatischen Nachziehen (nach [start]),
  /// `null` nach einem erfolgreichen Durchlauf. Der nächste Anlass versucht
  /// es erneut.
  Object? lastError;

  String get _positionKey => 'projection:$name:position';
  String get _schemaKey => 'projection:$name:schema';

  /// Zieht nach und folgt danach jeder Änderung der Replica. Wirft, wenn
  /// das erste Nachziehen scheitert.
  Future<void> start() async {
    _subscription ??= replica.updates.listen((u) {
      if (u.rebuilt) _refreshNext = true;
      if (u.rebuilt || collections.any(u.affects)) {
        unawaited(catchUp().then((_) => lastError = null,
            onError: (Object e) => lastError = e));
      }
    });
    await catchUp();
  }

  /// Hört auf zu folgen und wartet einen laufenden Durchlauf ab.
  Future<void> stop() async {
    await _subscription?.cancel();
    _subscription = null;
    try {
      await _running;
    } catch (_) {
      // Fehler hat der Aufrufer von catchUp schon bekommen.
    }
  }

  /// Bringt das Ziel auf den aktuellen Stand. Läuft schon ein Durchlauf,
  /// folgt genau ein weiterer.
  Future<void> catchUp() {
    final running = _running;
    if (running != null) {
      _again = true;
      return running;
    }
    final run = _loop();
    _running = run;
    return run.whenComplete(() => _running = null);
  }

  /// Ersetzt den Inhalt des Ziels vollständig (z. B. nach einem Wechsel der
  /// Datenbank der App).
  Future<void> refreshAll() {
    _refreshNext = true;
    return catchUp();
  }

  Future<void> _loop() async {
    do {
      _again = false;
      await _once();
    } while (_again);
  }

  Future<void> _once() async {
    final position = int.tryParse(await replica.meta(_positionKey) ?? '');
    final schema = await replica.meta(_schemaKey);
    if (_refreshNext ||
        position == null ||
        schema != '${replica.schema.version}') {
      _refreshNext = false;
      await _replaceAll();
      return;
    }
    var pos = position;
    while (true) {
      final batch = await replica.changesAfter(pos, batchSize);
      if (batch.isEmpty) break;
      final touched = <(String, String)>{
        for (final c in batch)
          if (collections.contains(c.collection)) (c.collection, c.entity),
      };
      if (touched.isNotEmpty) {
        await target.apply([
          for (final (collection, entity) in touched)
            ProjectedRecord(collection, entity,
                (await replica.get(collection, entity))?.values),
        ]);
      }
      pos += batch.length;
      await replica.setMeta(_positionKey, '$pos');
    }
  }

  Future<void> _replaceAll() async {
    // Erst die Position, dann der Zustand: Was dazwischen geschieht, kommt
    // beim nächsten Durchlauf noch einmal (unschädlich).
    final position = await replica.changeCount();
    final records = [
      for (final c in collections)
        for (final s in await replica.list(c))
          ProjectedRecord(c, s.entity, s.values),
    ];
    await target.replaceAll(collections, records);
    await replica.setMeta(_schemaKey, '${replica.schema.version}');
    await replica.setMeta(_positionKey, '$position');
  }
}
