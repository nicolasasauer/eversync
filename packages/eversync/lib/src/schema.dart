/// Beschreibung der synchronisierten Daten einer App.
///
/// Das Schema legt fest, wie Änderungen einer Sammlung zusammengeführt werden,
/// und prüft lokale Schreibvorgänge. Empfangene Änderungen werden nie wegen
/// des Schemas verworfen: Unbekannte Sammlungen, Felder und Operationen
/// bleiben im Änderungsprotokoll und werden weitergereicht.
final class SyncSchema {
  SyncSchema({
    required this.app,
    required this.version,
    required Map<String, Collection> collections,
  }) : collections = Map.unmodifiable(collections) {
    if (app.isEmpty) throw ArgumentError.value(app, 'app');
    if (version < 1) throw ArgumentError.value(version, 'version');
    for (final name in collections.keys) {
      if (name.isEmpty || name.startsWith('_')) {
        // Namen mit `_` sind für eversync reserviert (z. B. `_eversync`).
        throw ArgumentError.value(name, 'collections', 'leer oder reserviert');
      }
    }
  }

  final String app;
  final int version;
  final Map<String, Collection> collections;
}

/// Art einer Sammlung.
enum CollectionKind {
  /// Änderbare Datensätze: Felder mit eigener Zusammenführungsregel,
  /// Löschen über Grabsteine.
  records,

  /// Reine Anhänge: Vereinigungsmenge, Einträge ändern sich nie.
  appendOnly,
}

/// Eine Sammlung innerhalb einer App.
final class Collection {
  /// Änderbare Datensätze mit den angegebenen Feldern.
  Collection({required Map<String, Field> fields})
      : kind = CollectionKind.records,
        fields = Map.unmodifiable(fields) {
    for (final name in fields.keys) {
      if (name.isEmpty) throw ArgumentError.value(name, 'fields');
    }
  }

  /// Unveränderliches Ereignisprotokoll. Der Inhalt eines Eintrags ist frei.
  Collection.appendOnly()
      : kind = CollectionKind.appendOnly,
        fields = const {};

  final CollectionKind kind;
  final Map<String, Field> fields;
}

/// Zusammenführungsregel eines Felds.
enum FieldRule {
  /// Die Änderung mit der höchsten HLC gewinnt, Gleichstand über das Gerät.
  lww,
}

/// Ein Feld eines Datensatzes.
final class Field {
  const Field._(this.rule);

  /// Last-Write-Wins pro Feld.
  const Field.lww() : this._(FieldRule.lww);

  final FieldRule rule;
}
