import 'dart:async';
import 'dart:math';

import 'change.dart';
import 'hlc.dart';
import 'ids.dart';
import 'json.dart';
import 'merge.dart';
import 'schema.dart';
import 'store.dart';

/// Reservierte Sammlung für Änderungen, die eversync selbst erzeugt (z. B.
/// Entscheidungen über die Quarantäne). Liegt im Namensraum der App.
const String internalCollection = '_eversync';

/// Reservierte Sammlung mit den gekoppelten Geräten (Feld-LWW, Grabsteine).
/// Sie wird wie normale Daten synchronisiert, damit eine Kopplung mit einem
/// Gerät für alle gilt.
const String devicesCollection = '_devices';

/// Interne Sammlungen, die wie Datensätze materialisiert werden.
const Set<String> internalRecordCollections = {devicesCollection};

/// Ergebnis von [Replica.receive].
final class ReceiveResult {
  const ReceiveResult({
    required this.accepted,
    required this.duplicate,
    required this.conflicting,
    required this.quarantined,
    required this.flagged,
  });

  /// Neu gespeicherte Änderungen.
  final List<String> accepted;

  /// Bereits vorhandene, inhaltsgleiche Änderungen (erneute Zustellung, auch
  /// die vom Server gestempelte Kopie einer eigenen Änderung).
  final List<String> duplicate;

  /// IDs, zu denen schon eine Änderung mit **anderem** Inhalt existiert. Die
  /// vorhandene bleibt, die empfangene wird nicht übernommen. Das deutet auf
  /// einen Fehler bei einem Gerät hin und wird gemeldet, nicht verschwiegen.
  final List<String> conflicting;

  /// LWW-Änderungen, die durch diesen Empfang in Quarantäne gekommen sind
  /// (neu empfangen oder eigene, deren Serverstempel jetzt vorliegt).
  final List<String> quarantined;

  /// Zukunftsdatierte `appendOnly`-Einträge: angewandt, aber markiert.
  final List<String> flagged;
}

/// Meldung des Änderungs-Streams ([Replica.updates]): welche Datensätze sich
/// im materialisierten Zustand geändert haben. Kommt erst, nachdem die
/// Transaktion festgeschrieben ist.
final class ReplicaUpdate {
  ReplicaUpdate._(this.entities, {required this.remote, required this.rebuilt});

  /// Geänderte Datensätze je Sammlung (auch interne wie `_devices`).
  final Map<String, Set<String>> entities;

  /// `true`, wenn die Änderung empfangen wurde (Sync), `false` bei eigenen
  /// Schreibvorgängen.
  final bool remote;

  /// Der Zustand wurde vollständig neu aufgebaut; alles kann sich geändert
  /// haben.
  final bool rebuilt;

  /// Ob sich in [collection] etwas geändert hat.
  bool affects(String collection) =>
      rebuilt || entities.containsKey(collection);

  /// Geänderte Datensätze in [collection].
  Set<String> entitiesIn(String collection) => entities[collection] ?? const {};

  @override
  String toString() =>
      'ReplicaUpdate(${remote ? 'empfangen' : 'lokal'}${rebuilt ? ', neu aufgebaut' : ''}, $entities)';
}

/// Ein vorhandener Datensatz für [Replica.importRecords].
final class ImportedRecord {
  const ImportedRecord({
    required this.entity,
    this.fields = const {},
    required this.updatedAt,
    this.deleted = false,
  });

  /// ID des Datensatzes (am besten die bisherige, z. B. eine UUID).
  final String entity;

  /// Alle Felder (Namen wie im Schema). Bei [deleted] ohne Bedeutung.
  final Map<String, Object?> fields;

  /// Letzte Änderung in der alten App, Millisekunden seit der Epoche.
  final int updatedAt;

  /// In der alten App gelöscht (Grabstein): wird als Löschung importiert,
  /// damit ein anderes Gerät den Datensatz nicht zurückbringt.
  final bool deleted;
}

/// Entscheidung über eine Änderung in Quarantäne.
enum QuarantineDecision { confirmed, discarded }

/// Eine Änderung in Quarantäne und die jüngste Entscheidung darüber.
final class QuarantineEntry {
  const QuarantineEntry(this.change, this.decision, this.replacement);

  final Change change;

  /// `null`, solange niemand entschieden hat.
  final QuarantineDecision? decision;

  /// Bei [QuarantineDecision.confirmed]: ID der neu erzeugten Änderung.
  final String? replacement;

  bool get isOpen => decision == null;
}

/// Die lokale Kopie der Daten einer App auf einem Gerät.
///
/// Jede Änderung wird unveränderlich im Protokoll gespeichert. Der
/// materialisierte Zustand, aus dem die App liest, ist eine reine Funktion
/// der Menge dieser Änderungen und des Schemas. Deshalb erreichen alle Geräte
/// denselben Zustand, sobald sie dieselben Änderungen kennen, egal in welcher
/// Reihenfolge und wie oft sie ankamen.
///
/// Zukunftsdatierte LWW-Änderungen (siehe [Change.isFutureDated]) werden
/// gespeichert und weitergereicht, aber nicht materialisiert, bis jemand sie
/// mit [confirm] durch eine neue Änderung ersetzt.
final class Replica {
  Replica._(this.schema, this.deviceId, this._store, this._clock, this._ids);

  /// Öffnet die Kopie auf [store]. Die Uhr setzt beim gespeicherten Stand
  /// fort, damit Zeitstempel auch nach einem Neustart monoton bleiben.
  ///
  /// [maxClockDrift] begrenzt, wie weit empfangene Zeitstempel die eigene Uhr
  /// vor die (korrigierte) Wanduhr ziehen dürfen.
  static Future<Replica> open({
    required SyncSchema schema,
    required String deviceId,
    required SyncStore store,
    int Function()? wallClock,
    Random? random,
    Duration maxClockDrift = const Duration(minutes: 5),
  }) async {
    if (deviceId.isEmpty) throw ArgumentError.value(deviceId, 'deviceId');
    final saved = await store.transaction((tx) => tx.clock());
    final clock =
        HlcClock(deviceId, wallClock: wallClock, maxDrift: maxClockDrift);
    if (saved != null) clock.restore(saved);
    final replica = Replica._(
      schema,
      deviceId,
      store,
      clock,
      IdGenerator(random: random, wallClock: wallClock),
    );
    await replica._migrateSchema();
    return replica;
  }

  static const String _schemaVersionKey = 'self:schemaVersion';

  /// Hat sich die Schemaversion seit dem letzten Öffnen geändert (Update
  /// oder Downgrade der App), wird der Zustand aus dem Protokoll neu
  /// aufgebaut. So wird sichtbar, was die vorige Version nur aufbewahrt hat
  /// (z. B. eine Sammlung, die sie nicht kannte). Bei gleicher Version
  /// geschieht nichts.
  Future<void> _migrateSchema() async {
    final stored = await meta(_schemaVersionKey);
    final current = '${schema.version}';
    if (stored == current) return;
    // Erstes Öffnen mit dieser Prüfung: nur neu aufbauen, wenn es schon
    // Daten gibt (sonst gibt es nichts zu tun).
    if (stored != null || await changeCount() > 0) await rebuild();
    await setMeta(_schemaVersionKey, current);
  }

  final SyncSchema schema;
  final String deviceId;

  final SyncStore _store;
  final HlcClock _clock;
  final IdGenerator _ids;
  final StreamController<ReplicaUpdate> _updates =
      StreamController<ReplicaUpdate>.broadcast();
  Map<String, Set<String>>? _touched;

  /// Änderungs-Stream: eine Meldung pro festgeschriebener Transaktion, die
  /// den sichtbaren Zustand verändert hat (eigene Schreibvorgänge und
  /// empfangene Änderungen). Die Oberfläche hört darauf und lädt die
  /// betroffenen Daten neu.
  Stream<ReplicaUpdate> get updates => _updates.stream;

  final StreamController<int> _arrivals = StreamController<int>.broadcast();

  /// Meldet nach jedem festgeschriebenen [receive], das **neue** Änderungen
  /// ins Protokoll gebracht hat, wie viele es waren. Anders als [updates]
  /// auch dann, wenn die Änderungen den sichtbaren Zustand nicht ändern
  /// (z. B. eine verlierende LWW-Änderung oder eine in Quarantäne): Sie sind
  /// für andere Gegenstellen trotzdem neu und müssen weitergereicht werden.
  /// Bereits bekannte Änderungen (Duplikate, nachgetragene Stempel) melden
  /// nichts, deshalb endet jede Weiterleitung nach einem Durchlauf.
  Stream<int> get arrivals => _arrivals.stream;

  /// Beendet den Änderungs-Stream.
  Future<void> close() async {
    await _updates.close();
    await _arrivals.close();
  }

  /// Führt eine Transaktion aus, merkt sich die geänderten Datensätze und
  /// meldet sie nach dem Festschreiben.
  Future<T> _mutate<T>(
    Future<T> Function(StoreTransaction tx) action, {
    bool remote = false,
    bool rebuilt = false,
  }) async {
    final touched = <String, Set<String>>{};
    final result = await _store.transaction((tx) async {
      // Transaktionen laufen nacheinander, das Feld gehört also immer genau
      // dieser Aktion.
      _touched = touched;
      try {
        return await action(tx);
      } finally {
        _touched = null;
      }
    });
    if ((touched.isNotEmpty || rebuilt) && !_updates.isClosed) {
      _updates.add(ReplicaUpdate._(
        {for (final e in touched.entries) e.key: Set.unmodifiable(e.value)},
        remote: remote,
        rebuilt: rebuilt,
      ));
    }
    return result;
  }

  void _markTouched(String collection, String entity) =>
      (_touched?[collection] ??= {})?.add(entity);

  /// Aktueller Stand der Uhr dieses Geräts.
  Hlc get clock => _clock.last;

  /// Wie weit empfangene Zeitstempel die Uhr höchstens vor die
  /// (korrigierte) Wanduhr ziehen dürfen.
  Duration get maxClockDrift =>
      Duration(milliseconds: _clock.maxDriftMillis ?? 0);

  /// Aktuell angewandte Korrektur der Wanduhr in Millisekunden.
  int get clockOffset => _clock.offsetMillis;

  /// Aktuelle (korrigierte) Zeit dieses Geräts.
  int nowMillis() => _clock.nowMillis();

  /// Übernimmt einen gemessenen Versatz zur Serverzeit. Liegt die eigene Uhr
  /// danach weiter als [maxDrift] vor der korrigierten Zeit, wird sie
  /// zurückgesetzt (siehe [HlcClock.resetIfAhead]). Gibt zurück, ob das
  /// geschah.
  Future<bool> adjustClock({
    required int offsetMillis,
    required Duration maxDrift,
  }) {
    return _store.transaction((tx) async {
      _clock.offsetMillis = offsetMillis;
      final reset = _clock.resetIfAhead(maxDrift);
      if (reset) await tx.saveClock(_clock.last);
      return reset;
    });
  }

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
    return _writeOne(collection, entity, Ops.set, fields);
  }

  /// Übernimmt vorhandene Daten einer App einmalig als Änderungen, z. B.
  /// beim Umstieg von einer eigenen Datenbank auf eversync.
  ///
  /// - Jeder Datensatz wird **eine** Änderung (`set` mit allen Feldern bzw.
  ///   `delete` für gelöschte) mit der HLC aus [ImportedRecord.updatedAt].
  ///   So gewinnt bei Konflikten, was in der alten App zuletzt geändert
  ///   wurde, auch über Geräte hinweg, die dieselben Daten importieren.
  /// - Liegt `updatedAt` in der Zukunft (falsche Uhr), gilt die aktuelle
  ///   Zeit. Sonst landete die Änderung am Relay in Quarantäne.
  /// - Alles in einer Transaktion zusammen mit der Marke [importId]: Ein
  ///   Abbruch hinterlässt nichts Halbes, ein zweiter Aufruf mit derselben
  ///   [importId] tut nichts und gibt 0 zurück.
  /// - Die Marke gilt für die ganze Replica, **nicht je Sammlung**. Wer
  ///   mehrere Sammlungen importiert, gibt jeder eine eigene [importId]
  ///   (z. B. `'meine-app-v1:sessions'`); sonst übergeht schon der zweite
  ///   Aufruf seine Sammlung still.
  /// - Spätere eigene Änderungen liegen immer nach den importierten.
  ///
  /// Wirft [ArgumentError] vor jedem Schreiben, wenn ein Feld nicht im
  /// Schema steht, ein Datensatz doppelt vorkommt, ein nicht gelöschter
  /// keine Felder hat oder `updatedAt` negativ ist. Gibt die Zahl der
  /// importierten Datensätze zurück.
  Future<int> importRecords(
    String collection,
    Iterable<ImportedRecord> records, {
    required String importId,
  }) async {
    final def = _requireCollection(collection, CollectionKind.records);
    if (importId.isEmpty) throw ArgumentError.value(importId, 'importId');
    final list = records.toList();
    final seen = <String>{};
    for (final r in list) {
      if (r.entity.isEmpty) throw ArgumentError.value(r.entity, 'entity');
      if (!seen.add(r.entity)) {
        throw ArgumentError.value(r.entity, 'records', 'doppelt');
      }
      if (r.updatedAt < 0) {
        throw ArgumentError.value(r.updatedAt, 'updatedAt');
      }
      if (!r.deleted && r.fields.isEmpty) {
        throw ArgumentError.value(r.entity, 'records', 'keine Felder');
      }
      for (final name in r.fields.keys) {
        if (!def.fields.containsKey(name)) {
          throw ArgumentError.value(
              name, 'fields', 'nicht im Schema von "$collection"');
        }
      }
    }
    final marker = 'import:$importId';
    return _mutate((tx) async {
      if (await tx.meta(marker) != null) return 0;
      final now = _clock.nowMillis();
      for (final r in list) {
        final hlc = Hlc(r.updatedAt < now ? r.updatedAt : now, 0, deviceId);
        final change = Change(
          id: _ids.next(),
          app: schema.app,
          collection: collection,
          entity: r.entity,
          op: r.deleted ? Ops.delete : Ops.set,
          fields: r.deleted ? const {} : r.fields,
          hlc: hlc,
          device: deviceId,
          schema: schema.version,
        );
        if (await tx.change(change.id) != null) {
          throw StateError('ID-Kollision: ${change.id}');
        }
        await tx.insertChange(change);
        await tx.addToOutbox(change.id);
        await _materialize(tx, change);
        _clock.observe(hlc);
      }
      await tx.saveClock(_clock.last);
      await tx.setMeta(marker, '${list.length}');
      return list.length;
    });
  }

  /// Setzt Felder eines Datensatzes in einer internen Sammlung (z. B.
  /// [devicesCollection]). Für Bibliotheken auf eversync, nicht für Apps.
  Future<Change> setInternal(
    String collection,
    String entity,
    Map<String, Object?> fields,
  ) {
    _requireInternal(collection);
    if (fields.isEmpty) {
      throw ArgumentError.value(fields, 'fields', 'keine Felder');
    }
    return _writeOne(collection, entity, Ops.set, fields);
  }

  /// Löscht einen Datensatz einer internen Sammlung.
  Future<Change> deleteInternal(String collection, String entity) {
    _requireInternal(collection);
    return _writeOne(collection, entity, Ops.delete, const {});
  }

  /// Ein Datensatz einer internen Sammlung, falls er existiert.
  Future<EntityState?> getInternal(String collection, String entity) {
    _requireInternal(collection);
    return _store.transaction((tx) async {
      final state = await tx.entity(collection, entity);
      return state != null && state.exists ? state : null;
    });
  }

  /// Alle existierenden Datensätze einer internen Sammlung, sortiert nach ID.
  Future<List<EntityState>> listInternal(String collection) {
    _requireInternal(collection);
    return _store.transaction((tx) async => [
          for (final s in await tx.entities(collection))
            if (s.exists) s,
        ]..sort((a, b) => a.entity.compareTo(b.entity)));
  }

  void _requireInternal(String collection) {
    if (!internalRecordCollections.contains(collection)) {
      throw ArgumentError.value(collection, 'collection', 'nicht intern');
    }
  }

  /// Löscht einen Datensatz (Grabstein).
  Future<Change> delete(String collection, String entity) {
    _requireCollection(collection, CollectionKind.records);
    return _writeOne(collection, entity, Ops.delete, const {});
  }

  /// Hängt einen Eintrag an eine `appendOnly`-Sammlung an. Ohne [entity]
  /// wird eine neue ID vergeben.
  Future<Change> append(
    String collection,
    Map<String, Object?> fields, {
    String? entity,
  }) {
    _requireCollection(collection, CollectionKind.appendOnly);
    return _writeOne(collection, entity ?? _ids.next(), Ops.append, fields);
  }

  Future<Change> _writeOne(
    String collection,
    String entity,
    String op,
    Map<String, Object?> fields,
  ) =>
      _mutate((tx) => _write(tx, collection, entity, op, fields));

  Future<Change> _write(
    StoreTransaction tx,
    String collection,
    String entity,
    String op,
    Map<String, Object?> fields,
  ) async {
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
  }

  // ---------------------------------------------------------------------
  // Empfangene Änderungen
  // ---------------------------------------------------------------------

  /// Übernimmt empfangene Änderungen in einer Transaktion.
  ///
  /// Idempotent: Bereits bekannte Änderungen werden erkannt und ignoriert.
  /// Bringt eine bekannte Änderung erstmals einen Serverstempel mit, wird er
  /// ergänzt (und die Änderung ggf. nachträglich in Quarantäne genommen).
  /// Änderungen anderer Apps, unbekannter Sammlungen oder mit unbekannten
  /// Operationen werden gespeichert und weitergereicht, beeinflussen den
  /// Zustand aber nicht.
  ///
  /// [meta] wird in derselben Transaktion geschrieben, z. B. der Cursor der
  /// Gegenstelle. So geht beim Abbruch nie ein Cursor weiter als die Daten.
  Future<ReceiveResult> receive(
    Iterable<Change> changes, {
    Map<String, String?> meta = const {},
  }) async {
    final result = await _receive(changes, meta);
    if (result.accepted.isNotEmpty && !_arrivals.isClosed) {
      _arrivals.add(result.accepted.length);
    }
    return result;
  }

  Future<ReceiveResult> _receive(
      Iterable<Change> changes, Map<String, String?> meta) {
    final batch = List.of(changes);
    return _mutate(remote: true, (tx) async {
      final accepted = <String>[];
      final duplicate = <String>[];
      final conflicting = <String>[];
      final quarantined = <String>[];
      final flagged = <String>[];
      for (final change in batch) {
        final existing = await tx.change(change.id);
        if (existing != null) {
          if (!existing.sameContentAs(change)) {
            conflicting.add(change.id);
            continue;
          }
          duplicate.add(change.id);
          final stamp = change.server;
          if (existing.server == null && stamp != null) {
            final stamped = existing.withServerStamp(stamp);
            await tx.replaceChange(stamped);
            // Hat einen Server erreicht, muss nicht mehr hin.
            await tx.removeFromOutbox(stamped.id);
            if (_isQuarantined(stamped)) {
              quarantined.add(change.id);
              await _rematerialize(tx, stamped.collection, stamped.entity);
            } else if (_isFlagged(stamped)) {
              flagged.add(change.id);
            }
          }
          continue;
        }
        // Zukunftsdatierte Änderungen (Serverstempel) ziehen die Uhr gar
        // nicht nach. Sonst lägen die eigenen Änderungen danach an der
        // Quarantäne-Grenze und könnten selbst hineinrutschen.
        if (!change.isFutureDated) _clock.observe(change.hlc);
        await tx.insertChange(change);
        // Direkt von einem Gerät empfangen und noch ohne Serverstempel: an
        // den Server weiterreichen, sobald einer erreichbar ist.
        if (change.server == null) await tx.addToOutbox(change.id);
        await _materialize(tx, change);
        accepted.add(change.id);
        if (_isQuarantined(change)) quarantined.add(change.id);
        if (_isFlagged(change)) flagged.add(change.id);
      }
      for (final e in meta.entries) {
        await tx.setMeta(e.key, e.value);
      }
      await tx.saveClock(_clock.last);
      return ReceiveResult(
        accepted: accepted,
        duplicate: duplicate,
        conflicting: conflicting,
        quarantined: quarantined,
        flagged: flagged,
      );
    });
  }

  // ---------------------------------------------------------------------
  // Quarantäne
  // ---------------------------------------------------------------------

  /// Alle LWW-Änderungen in Quarantäne mit der jüngsten Entscheidung, in
  /// HLC-Reihenfolge. Das Ergebnis ist eine Funktion des Protokolls und
  /// damit auf allen Geräten gleich.
  Future<List<QuarantineEntry>> quarantine() => _store.transaction((tx) async {
        final all = await tx.changes();
        final decisions = <String, Change>{};
        for (final c in all) {
          if (_isResolve(c)) {
            final prev = decisions[c.entity];
            if (prev == null || c.stamp > prev.stamp) decisions[c.entity] = c;
          }
        }
        return [
          for (final c in all)
            if (_isQuarantined(c)) _entry(c, decisions[c.id]),
        ]..sort((x, y) => x.change.stamp.compareTo(y.change.stamp));
      });

  /// Zukunftsdatierte `appendOnly`-Einträge (angewandt, aber markiert), in
  /// HLC-Reihenfolge.
  Future<List<Change>> flagged() => _store.transaction((tx) async => [
        for (final c in await tx.changes())
          if (_isFlagged(c)) c,
      ]..sort((x, y) => x.stamp.compareTo(y.stamp)));

  /// Bestätigt eine Änderung in Quarantäne: Erzeugt eine neue Änderung mit
  /// gleichem Inhalt und aktueller HLC und verteilt die Entscheidung. Das
  /// Original bleibt in Quarantäne. Gibt die neue Änderung zurück.
  Future<Change> confirm(String changeId) => _mutate((tx) async {
        final original = await _requireQuarantined(tx, changeId);
        final replacement = await _write(tx, original.collection,
            original.entity, original.op, original.fields);
        await _write(tx, internalCollection, changeId, Ops.resolve, {
          'decision': QuarantineDecision.confirmed.name,
          'replacement': replacement.id,
        });
        return replacement;
      });

  /// Verwirft eine Änderung in Quarantäne. Sie bleibt dauerhaft in
  /// Quarantäne, die Entscheidung wird verteilt.
  Future<void> discard(String changeId) => _mutate((tx) async {
        await _requireQuarantined(tx, changeId);
        await _write(tx, internalCollection, changeId, Ops.resolve, {
          'decision': QuarantineDecision.discarded.name,
        });
      });

  Future<Change> _requireQuarantined(StoreTransaction tx, String id) async {
    final change = await tx.change(id);
    if (change == null || !_isQuarantined(change)) {
      throw ArgumentError.value(id, 'changeId', 'nicht in Quarantäne');
    }
    return change;
  }

  QuarantineEntry _entry(Change change, Change? resolve) {
    final decision = switch (resolve?.fields['decision']) {
      'confirmed' => QuarantineDecision.confirmed,
      'discarded' => QuarantineDecision.discarded,
      _ => null,
    };
    final replacement = resolve?.fields['replacement'];
    return QuarantineEntry(
        change, decision, replacement is String ? replacement : null);
  }

  // ---------------------------------------------------------------------
  // Outbox
  // ---------------------------------------------------------------------

  /// Änderungen, die noch keinen Server erreicht haben, in
  /// Speicherreihenfolge: eigene und direkt von anderen Geräten empfangene.
  /// Ein Server bestätigt sie beim Push; eine gestempelte Kopie, die auf
  /// anderem Weg ankommt, erledigt sie ebenfalls.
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

  /// Anzahl der Änderungen im Protokoll (siehe [changesAfter]).
  Future<int> changeCount() => _store.transaction((tx) => tx.changeCount());

  /// Höchstens [limit] Änderungen ab Protokollposition `position + 1`.
  /// Positionen sind stabil und dienen Gegenstellen als Cursor.
  Future<List<Change>> changesAfter(int position, int limit) =>
      _store.transaction((tx) => tx.changesAfter(position, limit));

  /// Kennung dieses Speichers als Gegenstelle. Wird beim ersten Aufruf
  /// erzeugt und gespeichert; ein gelöschter Speicher bekommt eine neue, und
  /// die anderen Geräte befüllen ihn neu.
  Future<String> storeId() => _store.transaction((tx) async {
        final existing = await tx.meta(_storeIdKey);
        if (existing != null) return existing;
        final id = _ids.next();
        await tx.setMeta(_storeIdKey, id);
        return id;
      });

  static const String _storeIdKey = 'self:storeId';

  /// Liest einen Metadaten-Eintrag (siehe [receive]).
  Future<String?> meta(String key) => _store.transaction((tx) => tx.meta(key));

  /// Schreibt einen Metadaten-Eintrag.
  Future<void> setMeta(String key, String? value) =>
      _store.transaction((tx) => tx.setMeta(key, value));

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
        final names = [
          ...schema.collections.keys,
          ...internalRecordCollections,
        ]..sort();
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
  Future<void> rebuild() => _mutate(rebuilt: true, (tx) async {
        await tx.clearEntities();
        for (final change in await tx.changes()) {
          await _materialize(tx, change);
        }
      });

  // ---------------------------------------------------------------------

  CollectionKind? _kindOf(Change change) {
    if (change.app != schema.app) return null;
    if (internalRecordCollections.contains(change.collection)) {
      return CollectionKind.records;
    }
    return schema.collections[change.collection]?.kind;
  }

  /// LWW-Änderung, die zukunftsdatiert ist und deshalb nicht materialisiert
  /// wird.
  bool _isQuarantined(Change change) =>
      change.isFutureDated &&
      _kindOf(change) == CollectionKind.records &&
      affectsState(CollectionKind.records, change);

  bool _isFlagged(Change change) =>
      change.isFutureDated &&
      _kindOf(change) == CollectionKind.appendOnly &&
      affectsState(CollectionKind.appendOnly, change);

  bool _isResolve(Change change) =>
      change.app == schema.app &&
      change.collection == internalCollection &&
      change.op == Ops.resolve;

  Future<void> _materialize(StoreTransaction tx, Change change) async {
    final kind = _kindOf(change);
    if (kind == null || !affectsState(kind, change)) return;
    if (_isQuarantined(change)) return;
    final current = await tx.entity(change.collection, change.entity);
    final next = mergeChange(current, kind, change);
    if (!identical(next, current)) {
      await tx.putEntity(next);
      _markTouched(change.collection, change.entity);
    }
  }

  /// Berechnet einen Datensatz aus allen seinen Änderungen neu.
  Future<void> _rematerialize(
    StoreTransaction tx,
    String collection,
    String entity,
  ) async {
    await tx.removeEntity(collection, entity);
    _markTouched(collection, entity);
    for (final change in await tx.changesFor(collection, entity)) {
      await _materialize(tx, change);
    }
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
