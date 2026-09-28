import 'dart:convert';

import 'hlc.dart';
import 'json.dart';

/// Bekannte Operationen. Andere Werte (von neueren App-Versionen) werden als
/// Text aufbewahrt und weitergereicht.
abstract final class Ops {
  static const String set = 'set';
  static const String delete = 'delete';
  static const String append = 'append';
}

/// Ordnungsschlüssel einer Änderung: HLC, bei Gleichstand die Änderungs-ID.
///
/// Die HLC enthält bereits das Gerät, die ID macht die Ordnung auch dann
/// total, wenn ein Gerät (z. B. beim Import) zwei Änderungen mit derselben
/// HLC erzeugt.
final class Stamp implements Comparable<Stamp> {
  const Stamp(this.hlc, this.changeId);

  final Hlc hlc;
  final String changeId;

  @override
  int compareTo(Stamp other) {
    final c = hlc.compareTo(other.hlc);
    return c != 0 ? c : changeId.compareTo(other.changeId);
  }

  bool operator <(Stamp other) => compareTo(other) < 0;
  bool operator >(Stamp other) => compareTo(other) > 0;

  @override
  bool operator ==(Object other) =>
      other is Stamp && other.hlc == hlc && other.changeId == changeId;

  @override
  int get hashCode => Object.hash(hlc, changeId);

  @override
  String toString() => '$hlc/$changeId';
}

/// Eine unveränderliche Änderung. Alles, was synchronisiert wird, ist eine
/// Änderung.
///
/// Unbekannte Schlüssel der JSON-Form (z. B. `seq` und `receivedAt` vom
/// Server oder Felder neuerer Protokollversionen) landen in [extra] und werden
/// beim Serialisieren unverändert wieder ausgegeben.
final class Change {
  Change({
    required this.id,
    required this.app,
    required this.collection,
    required this.entity,
    required this.op,
    Map<String, Object?> fields = const {},
    required this.hlc,
    required this.device,
    required this.schema,
    Map<String, Object?> extra = const {},
  })  : fields = freezeJsonMap(fields, 'fields'),
        extra = freezeJsonMap(extra, 'extra') {
    _requireNonEmpty(id, 'id');
    _requireNonEmpty(app, 'app');
    _requireNonEmpty(collection, 'collection');
    _requireNonEmpty(entity, 'entity');
    _requireNonEmpty(op, 'op');
    _requireNonEmpty(device, 'device');
    for (final key in this.extra.keys) {
      if (_knownKeys.contains(key)) {
        throw ArgumentError.value(key, 'extra', 'reservierter Schlüssel');
      }
    }
  }

  /// Liest die JSON-Form. Wirft [FormatException] bei fehlerhafter Form.
  factory Change.fromJson(Map<String, Object?> json) {
    T field<T>(String key) {
      final value = json[key];
      if (value is! T) {
        throw FormatException(
            'Change: "$key" fehlt oder hat falschen Typ', jsonEncode(json));
      }
      return value;
    }

    final rawFields = json['fields'];
    if (rawFields != null && rawFields is! Map<String, Object?>) {
      throw FormatException(
          'Change: "fields" ist kein Objekt', jsonEncode(json));
    }
    try {
      return Change(
        id: field<String>('id'),
        app: field<String>('app'),
        collection: field<String>('collection'),
        entity: field<String>('entity'),
        op: field<String>('op'),
        fields: (rawFields as Map<String, Object?>?) ?? const {},
        hlc: Hlc.parse(field<String>('hlc')),
        device: field<String>('device'),
        schema: field<int>('schema'),
        extra: {
          for (final e in json.entries)
            if (!_knownKeys.contains(e.key)) e.key: e.value,
        },
      );
    } on ArgumentError catch (e) {
      throw FormatException('Change: ${e.message}', jsonEncode(json));
    }
  }

  /// Weltweit eindeutige ID der Änderung.
  final String id;

  /// Namensraum, z. B. `focus-flow`.
  final String app;

  /// Sammlung innerhalb der App.
  final String collection;

  /// ID des Datensatzes.
  final String entity;

  /// Operation, siehe [Ops]. Unbekannte Werte sind erlaubt.
  final String op;

  /// Bei `set` nur die geänderten Felder, bei `append` der Inhalt.
  final Map<String, Object?> fields;

  final Hlc hlc;

  /// Gerät, das die Änderung erzeugt hat.
  final String device;

  /// Schemaversion der App, mit der die Änderung erzeugt wurde.
  final int schema;

  /// Unbekannte Schlüssel, unverändert aufbewahrt.
  final Map<String, Object?> extra;

  Stamp get stamp => Stamp(hlc, id);

  static const Set<String> _knownKeys = {
    'id',
    'app',
    'collection',
    'entity',
    'op',
    'fields',
    'hlc',
    'device',
    'schema',
  };

  Map<String, Object?> toJson() => {
        ...extra,
        'id': id,
        'app': app,
        'collection': collection,
        'entity': entity,
        'op': op,
        'fields': fields,
        'hlc': hlc.toString(),
        'device': device,
        'schema': schema,
      };

  /// Inhaltsgleichheit, unabhängig von der Reihenfolge der Schlüssel.
  bool sameContentAs(Change other) =>
      canonicalJson(toJson()) == canonicalJson(other.toJson());

  @override
  String toString() => 'Change(${canonicalJson(toJson())})';

  static void _requireNonEmpty(String value, String name) {
    if (value.isEmpty) throw ArgumentError.value(value, name, 'leer');
  }
}
