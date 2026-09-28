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

  /// Alle Änderungen in der Reihenfolge, in der sie gespeichert wurden.
  Future<List<Change>> changes();

  /// Materialisierter Zustand eines Datensatzes oder `null`.
  Future<EntityState?> entity(String collection, String entity);

  /// Alle materialisierten Datensätze einer Sammlung (auch gelöschte).
  Future<List<EntityState>> entities(String collection);

  Future<void> putEntity(EntityState state);

  /// Verwirft den gesamten materialisierten Zustand (für den Neuaufbau aus
  /// dem Protokoll).
  Future<void> clearEntities();

  /// IDs eigener Änderungen, die noch nicht bestätigt sind, in
  /// Einfügereihenfolge.
  Future<List<String>> outbox();

  Future<void> addToOutbox(String changeId);

  Future<void> removeFromOutbox(String changeId);

  /// IDs empfangener Änderungen, die auffällig sind (z. B. HLC weit in der
  /// Zukunft) und in der Oberfläche angezeigt werden sollen.
  Future<List<String>> flagged();

  Future<void> flag(String changeId);

  /// Letzter Stand der Geräte-Uhr, damit sie nach einem Neustart monoton
  /// bleibt.
  Future<Hlc?> clock();

  Future<void> saveClock(Hlc hlc);
}

/// Speicher im Arbeitsspeicher, für Tests und flüchtige Nutzung.
///
/// Transaktionen arbeiten auf einer Kopie, die erst am Ende übernommen wird.
/// Mit [failCommits] lässt sich ein Fehler beim Festschreiben simulieren.
final class MemoryStore implements SyncStore {
  _Data _data = _Data();
  Future<void> _tail = Future.value();

  /// Wenn `true`, schlägt jede Transaktion beim Festschreiben fehl.
  bool failCommits = false;

  @override
  Future<T> transaction<T>(
    Future<T> Function(StoreTransaction tx) action,
  ) {
    final result = _tail.then((_) async {
      final tx = _MemoryTransaction(_data.copy());
      try {
        final value = await action(tx);
        if (failCommits) {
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
    this.outbox,
    this.flagged,
    this.clock,
  );

  List<String> changeOrder = [];
  Map<String, Change> changes = {};
  Map<String, Map<String, EntityState>> entities = {};
  List<String> outbox = [];
  List<String> flagged = [];
  Hlc? clock;

  // Änderungen und Zustände sind unveränderlich, eine flache Kopie genügt.
  _Data copy() => _Data._(
        List.of(changeOrder),
        Map.of(changes),
        {for (final e in entities.entries) e.key: Map.of(e.value)},
        List.of(outbox),
        List.of(flagged),
        clock,
      );
}

final class _MemoryTransaction implements StoreTransaction {
  _MemoryTransaction(this._data);

  final _Data _data;
  bool _open = true;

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
    _d.changes[change.id] = change;
    _d.changeOrder.add(change.id);
  }

  @override
  Future<List<Change>> changes() async =>
      [for (final id in _d.changeOrder) _d.changes[id]!];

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
  Future<List<String>> flagged() async => List.of(_d.flagged);

  @override
  Future<void> flag(String changeId) async {
    if (!_d.flagged.contains(changeId)) _d.flagged.add(changeId);
  }

  @override
  Future<Hlc?> clock() async => _d.clock;

  @override
  Future<void> saveClock(Hlc hlc) async => _d.clock = hlc;
}
