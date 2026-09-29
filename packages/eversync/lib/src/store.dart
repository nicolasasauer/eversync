import 'change.dart';
import 'hlc.dart';
import 'merge.dart';

/// Speicher-Schnittstelle eines Geräts.
///
/// Alles, was zusammengehört (Änderung, Outbox-Eintrag, materialisierter
/// Zustand, Uhrstand), wird in **einer** [transaction] geschrieben. Wirft die
/// Aktion, bleibt der Speicher unverändert.
///
/// Die Schnittstelle ist asynchron, damit spätere Implementierungen (SQLite)
/// sie ohne Umbau erfüllen können.
abstract interface class SyncStore {
  /// Führt [action] atomar aus. Transaktionen laufen nacheinander.
  Future<T> transaction<T>(Future<T> Function(StoreTransaction tx) action);
}

/// Zugriff innerhalb einer Transaktion. Nur gültig, solange die Aktion läuft.
abstract interface class StoreTransaction {
  /// Die Änderung mit dieser ID oder `null`.
  Future<Change?> change(String id);

  /// Speichert eine neue Änderung. Die ID darf noch nicht vorhanden sein.
  Future<void> insertChange(Change change);

  /// Ersetzt eine vorhandene Änderung gleicher ID (nur um den Serverstempel
  /// zu ergänzen). Die bisherige Position bleibt, zusätzlich belegt die
  /// Änderung eine neue Position am Ende, damit Gegenstellen, deren Cursor
  /// schon dahinter steht, den Stempel auch bekommen.
  Future<void> replaceChange(Change change);

  /// Alle Änderungen eines Datensatzes in Speicherreihenfolge.
  Future<List<Change>> changesFor(String collection, String entity);

  /// Alle Änderungen (je einmal) in der Reihenfolge, in der sie zuerst
  /// gespeichert wurden, jeweils in der aktuellen Fassung.
  Future<List<Change>> changes();

  /// Anzahl der belegten Positionen im Protokoll (siehe [changesAfter]).
  Future<int> changeCount();

  /// Die Einträge ab Position `position + 1` (1-basiert), höchstens
  /// [limit], jeweils in der aktuellen Fassung der Änderung.
  ///
  /// Jede neue Änderung und jeder nachgetragene Serverstempel belegt eine
  /// neue Position; dieselbe Änderung kann also mehrfach vorkommen.
  /// Positionen sind stabil (das Protokoll wächst nur) und taugen deshalb
  /// als Cursor für Gegenstellen.
  Future<List<Change>> changesAfter(int position, int limit);

  /// Materialisierter Zustand eines Datensatzes oder `null`.
  Future<EntityState?> entity(String collection, String entity);

  /// Alle materialisierten Datensätze einer Sammlung (auch gelöschte).
  Future<List<EntityState>> entities(String collection);

  Future<void> putEntity(EntityState state);

  Future<void> removeEntity(String collection, String entity);

  /// Verwirft den gesamten materialisierten Zustand (für den Neuaufbau aus
  /// dem Protokoll).
  Future<void> clearEntities();

  /// IDs der Änderungen, die noch keinen Server erreicht haben (eigene und
  /// direkt von Geräten empfangene), in Einfügereihenfolge.
  Future<List<String>> outbox();

  Future<void> addToOutbox(String changeId);

  Future<void> removeFromOutbox(String changeId);

  /// Kleine Schlüssel-Wert-Daten, z. B. Cursor und Server-ID je
  /// Gegenstelle.
  Future<String?> meta(String key);

  Future<void> setMeta(String key, String? value);

  /// Letzter Stand der Geräte-Uhr, damit sie nach einem Neustart monoton
  /// bleibt.
  Future<Hlc?> clock();

  Future<void> saveClock(Hlc hlc);
}

/// Speicher im Arbeitsspeicher, für Tests und flüchtige Nutzung.
///
/// Transaktionen arbeiten auf einer Kopie, die erst am Ende übernommen wird.
/// Mit [failCommits] und [failChangeCommits] lässt sich ein Fehler beim
/// Festschreiben simulieren (z. B. volle Platte).
final class MemoryStore implements SyncStore {
  _Data _data = _Data();
  Future<void> _tail = Future.value();

  /// Wenn `true`, schlägt jede Transaktion beim Festschreiben fehl.
  bool failCommits = false;

  /// Wenn `true`, schlagen nur Transaktionen fehl, die Änderungen einfügen
  /// oder ersetzen. Andere (z. B. reine Metadaten) gelingen.
  bool failChangeCommits = false;

  @override
  Future<T> transaction<T>(
    Future<T> Function(StoreTransaction tx) action,
  ) {
    final result = _tail.then((_) async {
      final tx = _MemoryTransaction(_data.copy());
      try {
        final value = await action(tx);
        if (failCommits || (failChangeCommits && tx._wroteChanges)) {
          throw StateError('Festschreiben fehlgeschlagen (simuliert)');
        }
        _data = tx._data;
        return value;
      } finally {
        tx._open = false;
      }
    });
    _tail = result.then((_) {}, onError: (Object _) {});
    return result;
  }
}

final class _Data {
  _Data();

  _Data._(
    this.changeOrder,
    this.changes,
    this.entities,
    this.byEntity,
    this.outbox,
    this.meta,
    this.clock,
  );

  List<String> changeOrder = [];
  Map<String, Change> changes = {};
  Map<String, Map<String, EntityState>> entities = {};
  Map<(String, String), List<String>> byEntity = {};
  List<String> outbox = [];
  Map<String, String> meta = {};
  Hlc? clock;

  // Änderungen und Zustände sind unveränderlich, eine flache Kopie genügt.
  _Data copy() => _Data._(
        List.of(changeOrder),
        Map.of(changes),
        {for (final e in entities.entries) e.key: Map.of(e.value)},
        {for (final e in byEntity.entries) e.key: List.of(e.value)},
        List.of(outbox),
        Map.of(meta),
        clock,
      );
}

final class _MemoryTransaction implements StoreTransaction {
  _MemoryTransaction(this._data);

  final _Data _data;
  bool _open = true;
  bool _wroteChanges = false;

  _Data get _d {
    if (!_open) throw StateError('Transaktion ist beendet');
    return _data;
  }

  @override
  Future<Change?> change(String id) async => _d.changes[id];

  @override
  Future<void> insertChange(Change change) async {
    if (_d.changes.containsKey(change.id)) {
      throw StateError('Änderung ${change.id} existiert bereits');
    }
    _wroteChanges = true;
    _d.changes[change.id] = change;
    _d.changeOrder.add(change.id);
    (_d.byEntity[(change.collection, change.entity)] ??= []).add(change.id);
  }

  @override
  Future<void> replaceChange(Change change) async {
    final existing = _d.changes[change.id];
    if (existing == null ||
        existing.collection != change.collection ||
        existing.entity != change.entity) {
      throw StateError('Änderung ${change.id} fehlt oder passt nicht');
    }
    _wroteChanges = true;
    _d.changes[change.id] = change;
    _d.changeOrder.add(change.id);
  }

  @override
  Future<List<Change>> changesFor(String collection, String entity) async => [
        for (final id in _d.byEntity[(collection, entity)] ?? const <String>[])
          _d.changes[id]!,
      ];

  @override
  Future<List<Change>> changes() async {
    final seen = <String>{};
    return [
      for (final id in _d.changeOrder)
        if (seen.add(id)) _d.changes[id]!,
    ];
  }

  @override
  Future<int> changeCount() async => _d.changeOrder.length;

  @override
  Future<List<Change>> changesAfter(int position, int limit) async {
    final order = _d.changeOrder;
    final start = position.clamp(0, order.length);
    final end = (start + limit).clamp(start, order.length);
    return [for (final id in order.sublist(start, end)) _d.changes[id]!];
  }

  @override
  Future<EntityState?> entity(String collection, String entity) async =>
      _d.entities[collection]?[entity];

  @override
  Future<List<EntityState>> entities(String collection) async =>
      [...?_d.entities[collection]?.values];

  @override
  Future<void> putEntity(EntityState state) async {
    (_d.entities[state.collection] ??= {})[state.entity] = state;
  }

  @override
  Future<void> removeEntity(String collection, String entity) async =>
      _d.entities[collection]?.remove(entity);

  @override
  Future<void> clearEntities() async => _d.entities.clear();

  @override
  Future<List<String>> outbox() async => List.of(_d.outbox);

  @override
  Future<void> addToOutbox(String changeId) async {
    if (!_d.outbox.contains(changeId)) _d.outbox.add(changeId);
  }

  @override
  Future<void> removeFromOutbox(String changeId) async =>
      _d.outbox.remove(changeId);

  @override
  Future<String?> meta(String key) async => _d.meta[key];

  @override
  Future<void> setMeta(String key, String? value) async {
    if (value == null) {
      _d.meta.remove(key);
    } else {
      _d.meta[key] = value;
    }
  }

  @override
  Future<Hlc?> clock() async => _d.clock;

  @override
  Future<void> saveClock(Hlc hlc) async => _d.clock = hlc;
}
