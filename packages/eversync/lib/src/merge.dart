import 'change.dart';
import 'hlc.dart';
import 'schema.dart';

/// Wert eines Felds samt der Änderung, von der er stammt.
final class FieldValue {
  const FieldValue(this.value, this.stamp);

  final Object? value;
  final Stamp stamp;

  Map<String, Object?> toJson() => {
        'value': value,
        'hlc': stamp.hlc.toString(),
        'change': stamp.changeId,
      };

  static FieldValue fromJson(Map<String, Object?> json) => FieldValue(
        json['value'],
        Stamp(Hlc.parse(json['hlc']! as String), json['change']! as String),
      );
}

/// Materialisierter Zustand eines Datensatzes.
///
/// Der Zustand ist eine reine Funktion der Menge der angewandten Änderungen:
/// Jede Komponente ist ein Maximum (bzw. bei Anhängen ein Minimum) über
/// [Stamp]s. Deshalb ist [mergeChange] kommutativ, assoziativ und idempotent.
final class EntityState {
  const EntityState({
    required this.collection,
    required this.entity,
    required this.kind,
    this.fields = const {},
    this.lastWrite,
    this.deleted,
  });

  final String collection;
  final String entity;
  final CollectionKind kind;

  /// Bei Datensätzen: der Gewinner je Feld, sofern er jünger ist als die
  /// letzte Löschung. Ältere Werte werden beim Löschen entfernt, weil sie nie
  /// wieder sichtbar werden können.
  ///
  /// Bei Anhängen: der Inhalt des Eintrags.
  final Map<String, FieldValue> fields;

  /// Bei Datensätzen: die jüngste `set`-Änderung. Bei Anhängen: die Änderung,
  /// deren Inhalt gilt (die älteste, falls es mehrere gibt).
  final Stamp? lastWrite;

  /// Die jüngste Löschung (Grabstein), nur bei Datensätzen.
  final Stamp? deleted;

  /// Ob der Datensatz aus Sicht der App existiert.
  bool get exists {
    final w = lastWrite;
    if (w == null) return false;
    final d = deleted;
    return d == null || w > d;
  }

  /// Ob ein Grabstein den Datensatz verdeckt.
  bool get isDeleted => deleted != null && !exists;

  /// Die sichtbaren Feldwerte.
  Map<String, Object?> get values => {
        for (final e in fields.entries) e.key: e.value.value,
      };

  Map<String, Object?> toJson() => {
        'collection': collection,
        'entity': entity,
        'kind': kind.name,
        'fields': {for (final e in fields.entries) e.key: e.value.toJson()},
        if (lastWrite case final w?) 'lastWrite': _stampJson(w),
        if (deleted case final d?) 'deleted': _stampJson(d),
      };

  static EntityState fromJson(Map<String, Object?> json) => EntityState(
        collection: json['collection']! as String,
        entity: json['entity']! as String,
        kind: CollectionKind.values.byName(json['kind']! as String),
        fields: {
          for (final e in (json['fields']! as Map<String, Object?>).entries)
            e.key: FieldValue.fromJson(e.value! as Map<String, Object?>),
        },
        lastWrite: _stampFromJson(json['lastWrite']),
        deleted: _stampFromJson(json['deleted']),
      );

  static Map<String, Object?> _stampJson(Stamp s) =>
      {'hlc': s.hlc.toString(), 'change': s.changeId};

  static Stamp? _stampFromJson(Object? json) {
    if (json == null) return null;
    final map = json as Map<String, Object?>;
    return Stamp(Hlc.parse(map['hlc']! as String), map['change']! as String);
  }
}

/// Ob [change] in einer Sammlung der Art [kind] den Zustand beeinflusst.
/// Andere Operationen bleiben nur im Protokoll.
bool affectsState(CollectionKind kind, Change change) => switch (kind) {
      CollectionKind.records => change.op == Ops.set || change.op == Ops.delete,
      CollectionKind.appendOnly => change.op == Ops.append,
    };

/// Führt eine Änderung in den Zustand eines Datensatzes ein.
///
/// [state] muss zu `change.collection`/`change.entity` gehören oder `null`
/// sein. Gibt den neuen Zustand zurück (bei wirkungslosen Änderungen den
/// alten).
EntityState mergeChange(
  EntityState? state,
  CollectionKind kind,
  Change change,
) {
  final current = state ??
      EntityState(
        collection: change.collection,
        entity: change.entity,
        kind: kind,
      );
  assert(current.collection == change.collection);
  assert(current.entity == change.entity);
  assert(current.kind == kind);
  if (!affectsState(kind, change)) return current;

  return switch (kind) {
    CollectionKind.records => change.op == Ops.set
        ? _mergeSet(current, change)
        : _mergeDelete(current, change),
    CollectionKind.appendOnly => _mergeAppend(current, change),
  };
}

EntityState _mergeSet(EntityState s, Change c) {
  final stamp = c.stamp;
  final deleted = s.deleted;
  final fields = Map.of(s.fields);
  var changed = false;
  if (deleted == null || stamp > deleted) {
    for (final e in c.fields.entries) {
      final existing = fields[e.key];
      if (existing == null || stamp > existing.stamp) {
        fields[e.key] = FieldValue(e.value, stamp);
        changed = true;
      }
    }
  }
  final lastWrite = s.lastWrite;
  // Nichts gewonnen: derselbe Zustand, damit niemand eine Änderung meldet.
  if (!changed && lastWrite != null && !(stamp > lastWrite)) return s;
  return EntityState(
    collection: s.collection,
    entity: s.entity,
    kind: s.kind,
    fields: Map.unmodifiable(fields),
    lastWrite: lastWrite == null || stamp > lastWrite ? stamp : lastWrite,
    deleted: deleted,
  );
}

EntityState _mergeDelete(EntityState s, Change c) {
  final stamp = c.stamp;
  final deleted = s.deleted;
  if (deleted != null && !(stamp > deleted)) return s;
  return EntityState(
    collection: s.collection,
    entity: s.entity,
    kind: s.kind,
    fields: Map.unmodifiable({
      for (final e in s.fields.entries)
        if (e.value.stamp > stamp) e.key: e.value,
    }),
    lastWrite: s.lastWrite,
    deleted: stamp,
  );
}

EntityState _mergeAppend(EntityState s, Change c) {
  final stamp = c.stamp;
  final lastWrite = s.lastWrite;
  // Einträge ändern sich nie. Gibt es (fehlerhaft) mehrere Anhänge mit
  // derselben Entity-ID, gilt deterministisch der älteste. Die anderen
  // bleiben im Protokoll erhalten.
  if (lastWrite != null && !(stamp < lastWrite)) return s;
  return EntityState(
    collection: s.collection,
    entity: s.entity,
    kind: s.kind,
    fields: Map.unmodifiable({
      for (final e in c.fields.entries) e.key: FieldValue(e.value, stamp),
    }),
    lastWrite: stamp,
  );
}
