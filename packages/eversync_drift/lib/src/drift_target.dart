import 'dart:convert';

import 'package:drift/drift.dart';
import 'package:eversync/eversync.dart';

/// Wie eine eversync-Sammlung in einer Tabelle der App liegt.
final class DriftTableMapping {
  DriftTableMapping({
    required this.table,
    required Map<String, String> columns,
    this.idColumn = 'id',
  }) : columns = Map.unmodifiable(columns) {
    for (final name in [table, idColumn, ...columns.values]) {
      if (name.isEmpty) {
        throw ArgumentError('leerer Tabellen- oder Spaltenname');
      }
    }
    if (columns.values.contains(idColumn)) {
      throw ArgumentError.value(idColumn, 'columns', 'ID-Spalte doppelt');
    }
  }

  /// SQL-Name der Tabelle (wie in Drift, z. B. `sessions`).
  final String table;

  /// Spalte mit der ID des Datensatzes (Primärschlüssel oder `UNIQUE`).
  final String idColumn;

  /// Feld im eversync-Schema → Spalte der Tabelle.
  final Map<String, String> columns;
}

/// Schreibt eine [ReplicaProjection] in die Tabellen einer bestehenden
/// Drift-Datenbank. Die App liest wie bisher mit ihren Drift-Abfragen und
/// Streams; geschrieben wird nur noch über eversync (`replica.set`/`delete`).
///
/// - Jeder Aufruf ist **eine** Drift-Transaktion; danach meldet Drift die
///   Tabellen als geändert (`notifyUpdates`), `watch()`-Abfragen laden neu.
/// - Ein Datensatz wird per Upsert über [DriftTableMapping.idColumn]
///   geschrieben. Felder ohne Wert werden `NULL`; die Spalten müssen das
///   erlauben oder einen Standardwert haben, der in eversync gesetzt wird.
/// - Werte: Text, Zahl und `NULL` unverändert, `bool` als 0/1, Listen und
///   Objekte als JSON-Text.
final class DriftProjectionTarget implements ProjectionTarget {
  DriftProjectionTarget(this.db, Map<String, DriftTableMapping> mappings)
      : mappings = Map.unmodifiable(mappings);

  final GeneratedDatabase db;

  /// Sammlung → Tabelle.
  final Map<String, DriftTableMapping> mappings;

  @override
  Future<void> apply(List<ProjectedRecord> records) async {
    final tables = <String>{};
    await db.transaction(() async {
      for (final r in records) {
        final m = _mapping(r.collection);
        tables.add(m.table);
        await _write(m, r);
      }
    });
    _notify(tables);
  }

  @override
  Future<void> replaceAll(
      Set<String> collections, List<ProjectedRecord> records) async {
    final tables = {for (final c in collections) _mapping(c).table};
    await db.transaction(() async {
      for (final t in tables) {
        await db.customStatement('DELETE FROM ${_q(t)}');
      }
      for (final r in records) {
        await _write(_mapping(r.collection), r);
      }
    });
    _notify(tables);
  }

  DriftTableMapping _mapping(String collection) {
    final m = mappings[collection];
    if (m == null) {
      throw StateError('Keine Tabelle für die Sammlung "$collection"');
    }
    return m;
  }

  Future<void> _write(DriftTableMapping m, ProjectedRecord r) async {
    final values = r.values;
    if (values == null) {
      await db.customStatement(
          'DELETE FROM ${_q(m.table)} WHERE ${_q(m.idColumn)} = ?', [r.entity]);
      return;
    }
    final cols = [m.idColumn, ...m.columns.values];
    final args = [
      r.entity,
      for (final field in m.columns.keys) _sqlValue(values[field]),
    ];
    final update = [
      for (final c in m.columns.values) '${_q(c)} = excluded.${_q(c)}',
    ];
    await db.customStatement(
        'INSERT INTO ${_q(m.table)} (${cols.map(_q).join(', ')}) '
        'VALUES (${List.filled(cols.length, '?').join(', ')}) '
        'ON CONFLICT(${_q(m.idColumn)}) DO '
        '${update.isEmpty ? 'NOTHING' : 'UPDATE SET ${update.join(', ')}'}',
        args);
  }

  void _notify(Set<String> tables) {
    if (tables.isEmpty) return;
    db.notifyUpdates({for (final t in tables) TableUpdate(t)});
  }
}

/// Liest eine bestehende Tabelle für [Replica.importRecords] (einmalige
/// Übernahme beim Umstieg auf eversync).
///
/// [updatedAt] liefert die letzte Änderung einer Zeile in ms seit der
/// Epoche, [deleted] markiert Grabsteine der alten App (z. B. `isDeleted`).
/// JSON-Text in Spalten bleibt Text; wer Listen oder Objekte gespeichert
/// hat, wandelt sie in [transform] zurück.
Future<List<ImportedRecord>> recordsFromDrift(
  GeneratedDatabase db,
  DriftTableMapping mapping, {
  required int Function(Map<String, Object?> row) updatedAt,
  bool Function(Map<String, Object?> row)? deleted,
  Map<String, Object?> Function(Map<String, Object?> fields)? transform,
}) async {
  final rows =
      await db.customSelect('SELECT * FROM ${_q(mapping.table)}').get();
  return [
    for (final row in rows)
      () {
        final data = row.data;
        final fields = <String, Object?>{
          for (final MapEntry(key: field, value: column)
              in mapping.columns.entries)
            if (data[column] != null) field: data[column],
        };
        final isDeleted = deleted?.call(data) ?? false;
        return ImportedRecord(
          entity: '${data[mapping.idColumn]}',
          fields: transform?.call(fields) ?? fields,
          updatedAt: updatedAt(data),
          deleted: isDeleted,
        );
      }(),
  ];
}

Object? _sqlValue(Object? v) => switch (v) {
      null || String() || int() || double() => v,
      bool() => v ? 1 : 0,
      _ => jsonEncode(v),
    };

/// SQL-Bezeichner in Anführungszeichen.
String _q(String name) => '"${name.replaceAll('"', '""')}"';
