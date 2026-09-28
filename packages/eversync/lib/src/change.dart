import 'dart:convert';

import 'hlc.dart';
import 'json.dart';

/// Bekannte Operationen. Andere Werte (von neueren App-Versionen) werden als
/// Text aufbewahrt und weitergereicht.
abstract final class Ops {
  static const String set = 'set';
  static const String delete = 'delete';
  static const String append = 'append';

  /// Entscheidung über eine Änderung in Quarantäne (Sammlung `_eversync`).
  static const String resolve = 'resolve';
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

/// Stempel, den der Server beim **ersten** Empfang einer Änderung setzt.
///
/// Er wird nie überschrieben, auch nicht von einem neuen Server, und reist
/// mit der Änderung. Daraus entscheidet jedes Gerät gleich, ob eine Änderung
/// zukunftsdatiert ist.
final class ServerStamp {
  ServerStamp({required this.receivedAt, required this.maxDrift}) {
    if (receivedAt < 0) throw ArgumentError.value(receivedAt, 'receivedAt');
    if (maxDrift < 0) throw ArgumentError.value(maxDrift, 'maxDrift');
  }

  /// Serverzeit des ersten Empfangs, Millisekunden seit der Epoche.
  final int receivedAt;

  /// Erlaubter Vorlauf der HLC gegenüber [receivedAt] in Millisekunden.
  final int maxDrift;

  @override
  bool operator ==(Object other) =>
      other is ServerStamp &&
      other.receivedAt == receivedAt &&
      other.maxDrift == maxDrift;

  @override
  int get hashCode => Object.hash(receivedAt, maxDrift);
}

/// Eine unveränderliche Änderung. Alles, was synchronisiert wird, ist eine
/// Änderung.
///
/// Unbekannte Schlüssel der JSON-Form (z. B. Felder neuerer
/// Protokollversionen) landen in [extra] und werden beim Serialisieren
/// unverändert wieder ausgegeben. `seq` ist eine Nummer pro Server und
/// gehört nicht zur Änderung; es wird beim Lesen ignoriert.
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
    this.server,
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
      if (_reservedKeys.contains(key)) {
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
    final hasReceivedAt = json.containsKey('receivedAt');
    if (hasReceivedAt != json.containsKey('maxDrift')) {
      throw FormatException('Change: "receivedAt" und "maxDrift" nur gemeinsam',
          jsonEncode(json));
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
        server: hasReceivedAt
            ? ServerStamp(
                receivedAt: parseUtcMillis(field<String>('receivedAt')),
                maxDrift: field<int>('maxDrift'),
              )
            : null,
        extra: {
          for (final e in json.entries)
            if (!_reservedKeys.contains(e.key)) e.key: e.value,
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

  /// Stempel des Servers, `null` solange die Änderung keinen Server erreicht
  /// hat.
  final ServerStamp? server;

  /// Unbekannte Schlüssel, unverändert aufbewahrt.
  final Map<String, Object?> extra;

  Stamp get stamp => Stamp(hlc, id);

  /// Ob die HLC weiter als erlaubt vor der Serverzeit des ersten Empfangs
  /// liegt. Ohne Serverstempel nie.
  bool get isFutureDated {
    final s = server;
    return s != null && hlc.millis > s.receivedAt + s.maxDrift;
  }

  /// Kopie mit Serverstempel. Ein vorhandener Stempel bleibt erhalten.
  Change withServerStamp(ServerStamp stamp) => server != null
      ? this
      : Change(
          id: id,
          app: app,
          collection: collection,
          entity: entity,
          op: op,
          fields: fields,
          hlc: hlc,
          device: device,
          schema: schema,
          server: stamp,
          extra: extra,
        );

  static const Set<String> _contentKeys = {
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

  static const Set<String> _reservedKeys = {
    ..._contentKeys,
    'receivedAt',
    'maxDrift',
    'seq',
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
        if (server case final s?) ...{
          'receivedAt': formatUtcMillis(s.receivedAt),
          'maxDrift': s.maxDrift,
        },
      };

  /// Inhaltsgleichheit ohne Serverstempel, unabhängig von der Reihenfolge
  /// der Schlüssel. Dieselbe Änderung vor und nach dem Server ist gleich.
  bool sameContentAs(Change other) =>
      canonicalJson(_content()) == canonicalJson(other._content());

  /// Gleich einschließlich Serverstempel.
  bool identicalTo(Change other) =>
      canonicalJson(toJson()) == canonicalJson(other.toJson());

  Map<String, Object?> _content() => toJson()
    ..remove('receivedAt')
    ..remove('maxDrift');

  @override
  String toString() => 'Change(${canonicalJson(toJson())})';

  static void _requireNonEmpty(String value, String name) {
    if (value.isEmpty) throw ArgumentError.value(value, name, 'leer');
  }
}
