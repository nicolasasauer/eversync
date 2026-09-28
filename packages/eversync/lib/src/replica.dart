import 'dart:math';

import 'change.dart';
import 'hlc.dart';
import 'ids.dart';
import 'json.dart';
import 'merge.dart';
import 'schema.dart';
import 'store.dart';

/// Ergebnis von [Replica.receive].
final class ReceiveResult {
  const ReceiveResult({
    required this.accepted,
    required this.duplicate,
    required this.conflicting,
    required this.futureDated,
  });

  /// Neu gespeicherte Änderungen.
  final List<String> accepted;

  /// Bereits vorhandene, inhaltsgleiche Änderungen (erneute Zustellung).
  final List<String> duplicate;

  /// IDs, zu denen schon eine Änderung mit **anderem** Inhalt existiert. Die
  /// vorhandene bleibt, die empfangene wird nicht übernommen. Das deutet auf
  /// einen Fehler bei einem Gerät hin und wird gemeldet, nicht verschwiegen.
  final List<String> conflicting;

  /// Angenommene Änderungen, deren HLC weit in der Zukunft liegt. Sie sind
  /// gespeichert und zusammengeführt, aber markiert (siehe
  /// [Replica.flagged]), und die eigene Uhr springt nicht mit.
  final List<String> futureDated;
}

/// Die lokale Kopie der Daten einer App auf einem Gerät.
///
/// Jede Änderung wird unveränderlich im Protokoll gespeichert. Der
/// materialisierte Zustand, aus dem die App liest, ist eine reine Funktion
/// der Menge dieser Änderungen und des Schemas. Deshalb erreichen alle Geräte
/// denselben Zustand, sobald sie dieselben Änderungen kennen, egal in welcher
/// Reihenfolge und wie oft sie ankamen.
final class Replica {
  Replica._(
    this.schema,
    this.deviceId,
    this._store,
    this._clock,
    this._ids,
    this.maxClockDrift,
  );

  /// Öffnet die Kopie auf [store]. Die Uhr setzt beim gespeicherten Stand
  /// fort, damit Zeitstempel auch nach einem Neustart monoton bleiben.
  static Future<Replica> open({
    required SyncSchema schema,
    required String deviceId,
    required SyncStore store,
    int Function()? wallClock,
    Random? random,
    Duration maxClockDrift = const Duration(days: 1),
  }) async {
    if (deviceId.isEmpty) throw ArgumentError.value(deviceId, 'deviceId');
    final saved = await store.transaction((tx) => tx.clock());
    final clock = HlcClock(deviceId, wallClock: wallClock);
    if (saved != null) clock.observe(saved);
    return Replica._(
      schema,
      deviceId,
      store,
      clock,
      IdGenerator(random: random, wallClock: wallClock),
      maxClockDrift,
    );
  }

  final SyncSchema schema;
  final String deviceId;

  /// Empfangene Änderungen mit einer HLC, die mehr als diese Spanne vor der
  /// eigenen Wanduhr liegt, werden markiert.
  final Duration maxClockDrift;

  final SyncStore _store;
  final HlcClock _clock;
  final IdGenerator _ids;

  /// Aktueller Stand der Uhr dieses Geräts.
  Hlc get clock => _clock.last;

  // ---------------------------------------------------------------------
  // Lokale Änderungen
  // ---------------------------------------------------------------------

  /// Setzt Felder eines Datensatzes. Nur die übergebenen Felder ändern sich.
  /// Ein gelöschter Datensatz wird damit wieder sichtbar, aber nur mit den
  /// Feldern, die nach der Löschung gesetzt wurden.
  Future<Change> set(
    String collection,
    String entity,
    Map<String, Object?> fields,
  ) {
    final def = _requireCollection(collection, CollectionKind.records);
    if (fields.isEmpty) {
      throw ArgumentError.value(fields, 'fields', 'keine Felder');
    }
    for (final name in fields.keys) {
      if (!def.fields.containsKey(name)) {
        throw ArgumentError.value(
            name, 'fields', 'nicht im Schema von "$collection"');
      }
    }
    return _write(collection, entity, Ops.set, fields);
  }

  /// Löscht einen Datensatz (Grabstein).
  Future<Change> delete(String collection, String entity) {
    _requireCollection(collection, CollectionKind.records);
    return _write(collection, entity, Ops.delete, const {});
  }

  /// Hängt einen Eintrag an eine `appendOnly`-Sammlung an. Ohne [entity]
  /// wird eine neue ID vergeben.
  Future<Change> append(
    String collection,
    Map<String, Object?> fields, {
    String? entity,
  }) {
    _requireCollection(collection, CollectionKind.appendOnly);
    return _write(collection, entity ?? _ids.next(), Ops.append, fields);
  }

  Future<Change> _write(
    String collection,
    String entity,
    String op,
    Map<String, Object?> fields,
  ) {
    return _store.transaction((tx) async {
      final change = Change(
        id: _ids.next(),
        app: schema.app,
        collection: collection,
        entity: entity,
        op: op,
        fields: fields,
        hlc: _clock.now(),
        device: deviceId,
        schema: schema.version,
      );
      if (await tx.change(change.id) != null) {
        // Bei 80 Bit Zufall praktisch ausgeschlossen, aber nie still
        // überschreiben.
        throw StateError('ID-Kollision: ${change.id}');
      }
      await tx.insertChange(change);
      await tx.addToOutbox(change.id);
      await _materialize(tx, change);
      await tx.saveClock(_clock.last);
      return change;
    });
  }

  // ---------------------------------------------------------------------
  // Empfangene Änderungen
  // ---------------------------------------------------------------------

  /// Übernimmt empfangene Änderungen in einer Transaktion.
  ///
  /// Idempotent: Bereits bekannte Änderungen werden erkannt und ignoriert.
  /// Änderungen anderer Apps, unbekannter Sammlungen oder mit unbekannten
  /// Operationen werden gespeichert und weitergereicht, beeinflussen den
  /// Zustand aber nicht.
  Future<ReceiveResult> receive(Iterable<Change> changes) {
    final batch = List.of(changes);
    return _store.transaction((tx) async {
      final accepted = <String>[];
      final duplicate = <String>[];
      final conflicting = <String>[];
      final futureDated = <String>[];
      final limit = _clock.wallMillis() + maxClockDrift.inMilliseconds;
      for (final change in batch) {
        final existing = await tx.change(change.id);
        if (existing != null) {
          (existing.sameContentAs(change) ? duplicate : conflicting)
              .add(change.id);
          continue;
        }
        if (change.hlc.millis > limit) {
          futureDated.add(change.id);
          await tx.flag(change.id);
        } else {
          _clock.observe(change.hlc);
        }
        await tx.insertChange(change);
        await _materialize(tx, change);
        accepted.add(change.id);
      }
      await tx.saveClock(_clock.last);
      return ReceiveResult(
        accepted: accepted,
        duplicate: duplicate,
        conflicting: conflicting,
        futureDated: futureDated,
      );
    });
  }

  // ---------------------------------------------------------------------
  // Outbox
  // ---------------------------------------------------------------------

  /// Eigene Änderungen, die noch nicht bestätigt sind, in Erzeugungsreihenfolge.
  Future<List<Change>> pending() => _store.transaction((tx) async => [
        for (final id in await tx.outbox()) (await tx.change(id))!,
      ]);

  /// Markiert Änderungen als bestätigt. Unbekannte IDs werden ignoriert.
  Future<void> acknowledge(Iterable<String> ids) {
    final list = List.of(ids);
    return _store.transaction((tx) async {
      for (final id in list) {
        await tx.removeFromOutbox(id);
      }
    });
  }

  // ---------------------------------------------------------------------
  // Lesen
  // ---------------------------------------------------------------------

  /// Alle bekannten Änderungen (eigene und empfangene) in
  /// Speicherreihenfolge, einschließlich unbekannter Sammlungen und
  /// Operationen.
  Future<List<Change>> changes() => _store.transaction((tx) => tx.changes());

  /// IDs markierter Änderungen (siehe [ReceiveResult.futureDated]).
  Future<List<String>> flagged() => _store.transaction((tx) => tx.flagged());

  /// Der Datensatz, falls er existiert (nicht gelöscht).
  Future<EntityState?> get(String collection, String entity) {
    _requireCollection(collection, CollectionKind.records);
    return _store.transaction((tx) async {
      final state = await tx.entity(collection, entity);
      return state != null && state.exists ? state : null;
    });
  }

  /// Alle existierenden Datensätze einer Sammlung, sortiert nach ID.
  Future<List<EntityState>> list(String collection) {
    _requireCollection(collection, CollectionKind.records);
    return _store.transaction((tx) async {
      final all = await tx.entities(collection);
      return [
        for (final s in all)
          if (s.exists) s,
      ]..sort((a, b) => a.entity.compareTo(b.entity));
    });
  }

  /// Alle Einträge einer `appendOnly`-Sammlung in HLC-Reihenfolge.
  Future<List<EntityState>> entries(String collection) {
    _requireCollection(collection, CollectionKind.appendOnly);
    return _store.transaction((tx) async {
      final all = await tx.entities(collection);
      return all..sort((a, b) => a.lastWrite!.compareTo(b.lastWrite!));
    });
  }

  /// Der gesamte materialisierte Zustand in kanonischer Form (inkl.
  /// Grabsteinen und HLC je Feld). Zwei Geräte sind genau dann konvergiert,
  /// wenn ihre Snapshots gleich sind.
  Future<String> snapshot() => _store.transaction((tx) async {
        final names = schema.collections.keys.toList()..sort();
        return canonicalJson({
          for (final name in names)
            name: {
              for (final s in await tx.entities(name)) s.entity: s.toJson(),
            },
        });
      });

  /// Baut den materialisierten Zustand vollständig aus dem Protokoll neu
  /// auf, z. B. nach einem Schema-Update, das bisher unbekannte Sammlungen
  /// kennt.
  Future<void> rebuild() => _store.transaction((tx) async {
        await tx.clearEntities();
        for (final change in await tx.changes()) {
          await _materialize(tx, change);
        }
      });

  // ---------------------------------------------------------------------

  Future<void> _materialize(StoreTransaction tx, Change change) async {
    if (change.app != schema.app) return;
    final def = schema.collections[change.collection];
    if (def == null || !affectsState(def.kind, change)) return;
    final current = await tx.entity(change.collection, change.entity);
    final next = mergeChange(current, def.kind, change);
    if (!identical(next, current)) await tx.putEntity(next);
  }

  Collection _requireCollection(String name, CollectionKind kind) {
    final def = schema.collections[name];
    if (def == null) {
      throw ArgumentError.value(name, 'collection', 'nicht im Schema');
    }
    if (def.kind != kind) {
      throw ArgumentError.value(
          name, 'collection', 'ist ${def.kind.name}, nicht ${kind.name}');
    }
    return def;
  }
}
