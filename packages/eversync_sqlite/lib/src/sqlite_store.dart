import 'dart:async';
import 'dart:convert';

import 'package:eversync/eversync.dart';
import 'package:sqlite3/sqlite3.dart';

import 'compat.dart';

/// Dauerhafter Speicher für eine [Replica] in einer SQLite-Datei.
///
/// - Jede [transaction] ist eine SQLite-Transaktion (`BEGIN IMMEDIATE` …
///   `COMMIT`). Wirft die Aktion oder schlägt das Festschreiben fehl (z. B.
///   volle Platte), wird zurückgerollt und nichts bleibt zurück.
/// - WAL-Modus mit `synchronous = FULL`: Was bestätigt ist, übersteht auch
///   einen Stromausfall.
/// - Transaktionen laufen nacheinander. Mehrere Prozesse auf derselben Datei
///   warten aufeinander (`busy_timeout`).
///
/// Eine Datei gehört genau einer [Replica]. Für mehrere Apps oder Konten je
/// eine eigene Datei verwenden.
final class SqliteStore implements SyncStore {
  SqliteStore._(this._db);

  /// Öffnet oder erstellt die Datei unter [path].
  ///
  /// Wirft [StateError], wenn die Datei zu einer anderen Anwendung gehört
  /// oder mit einer neueren eversync-Version angelegt wurde. Ältere
  /// Versionen werden beim Öffnen migriert.
  factory SqliteStore.open(String path) =>
      SqliteStore.fromDatabase(sqlite3.open(path));

  /// Speicher im Arbeitsspeicher (für Tests). Nicht dauerhaft.
  factory SqliteStore.inMemory() =>
      SqliteStore.fromDatabase(sqlite3.openInMemory());

  /// Übernimmt eine bereits geöffnete Datenbank (z. B. mit eigenem
  /// Dateipfad aus `path_provider`). Der Speicher schließt sie in [close].
  factory SqliteStore.fromDatabase(Database db) {
    final store = SqliteStore._(db);
    try {
      store._setUp();
    } catch (_) {
      closeDatabase(db);
      rethrow;
    }
    return store;
  }

  /// Kennung im Dateikopf (`PRAGMA application_id`), ASCII „EvSy“.
  static const int applicationId = 0x45765379;

  /// Aktuelle Version des Tabellenschemas (`PRAGMA user_version`).
  static const int schemaVersion = 1;

  final Database _db;
  Future<void> _tail = Future.value();
  bool _closed = false;

  /// Nur für Tests: wird unmittelbar vor `COMMIT` aufgerufen. Wirft der
  /// Aufruf, wird zurückgerollt.
  void Function()? debugBeforeCommit;

  /// Die zugrunde liegende Datenbank, z. B. für Tests oder Wartung.
  Database get database => _db;

  void _setUp() {
    _db.execute('PRAGMA busy_timeout = 5000');
    final app = _db.select('PRAGMA application_id').single.columnAt(0) as int;
    final version = _db.select('PRAGMA user_version').single.columnAt(0) as int;
    final hasTables = _db
        .select("SELECT count(*) FROM sqlite_master WHERE type = 'table'")
        .single
        .columnAt(0) as int;
    if (app != applicationId && (app != 0 || hasTables > 0)) {
      throw StateError('Die Datei ist keine eversync-Datenbank');
    }
    if (version > schemaVersion) {
      throw StateError('Die Datei stammt von einer neueren eversync-Version '
          '(Schema $version, unterstützt bis $schemaVersion)');
    }
    // WAL bleibt in der Datei gespeichert; im Arbeitsspeicher gibt es keinen.
    _db.execute('PRAGMA journal_mode = WAL');
    _db.execute('PRAGMA synchronous = FULL');
    if (version < 1) _migrateTo1();
  }

  void _migrateTo1() {
    _db.execute('BEGIN IMMEDIATE');
    try {
      _db.execute('''
        CREATE TABLE changes (
          id         TEXT PRIMARY KEY,
          collection TEXT NOT NULL,
          entity     TEXT NOT NULL,
          first_pos  INTEGER NOT NULL,
          json       TEXT NOT NULL
        );
        CREATE INDEX changes_by_entity ON changes (collection, entity, first_pos);

        -- Protokoll: jede neue Änderung und jeder nachgetragene Serverstempel
        -- belegt eine Position. Es wird nie gelöscht, die Positionen sind
        -- also lückenlos 1..n und dienen Gegenstellen als Cursor.
        CREATE TABLE log (
          pos       INTEGER PRIMARY KEY,
          change_id TEXT NOT NULL REFERENCES changes (id)
        );

        CREATE TABLE entities (
          collection TEXT NOT NULL,
          entity     TEXT NOT NULL,
          json       TEXT NOT NULL,
          PRIMARY KEY (collection, entity)
        ) WITHOUT ROWID;

        CREATE TABLE outbox (
          pos       INTEGER PRIMARY KEY,
          change_id TEXT NOT NULL UNIQUE
        );

        CREATE TABLE meta (
          key   TEXT PRIMARY KEY,
          value TEXT NOT NULL
        ) WITHOUT ROWID;

        -- Eigene Werte des Speichers (z. B. der Uhrstand), getrennt von meta.
        CREATE TABLE internal (
          key   TEXT PRIMARY KEY,
          value TEXT NOT NULL
        ) WITHOUT ROWID;
      ''');
      _db.execute('PRAGMA application_id = $applicationId');
      _db.execute('PRAGMA user_version = 1');
      _db.execute('COMMIT');
    } catch (_) {
      if (!_db.autocommit) _db.execute('ROLLBACK');
      rethrow;
    }
  }

  @override
  Future<T> transaction<T>(Future<T> Function(StoreTransaction tx) action) {
    final result = _tail.then((_) async {
      if (_closed) throw StateError('Speicher ist geschlossen');
      _db.execute('BEGIN IMMEDIATE');
      final tx = _SqliteTransaction(_db);
      try {
        final value = await action(tx);
        tx._open = false;
        debugBeforeCommit?.call();
        _db.execute('COMMIT');
        return value;
      } catch (_) {
        tx._open = false;
        // Nach manchen Fehlern (z. B. SQLITE_FULL) hat SQLite schon selbst
        // zurückgerollt.
        if (!_db.autocommit) _db.execute('ROLLBACK');
        rethrow;
      }
    });
    _tail = result.then((_) {}, onError: (Object _) {});
    return result;
  }

  /// Wartet auf laufende Transaktionen und schließt die Datei.
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    await _tail;
    closeDatabase(_db);
  }
}

final class _SqliteTransaction implements StoreTransaction {
  _SqliteTransaction(this._database);

  final Database _database;
  bool _open = true;

  Database get _db {
    if (!_open) throw StateError('Transaktion ist beendet');
    return _database;
  }

  static Change _decodeChange(Object? json) =>
      Change.fromJson(jsonDecode(json! as String) as Map<String, Object?>);

  static EntityState _decodeEntity(Object? json) =>
      EntityState.fromJson(jsonDecode(json! as String) as Map<String, Object?>);

  @override
  Future<Change?> change(String id) async {
    final rows = _db.select('SELECT json FROM changes WHERE id = ?', [id]);
    return rows.isEmpty ? null : _decodeChange(rows.single['json']);
  }

  @override
  Future<void> insertChange(Change change) async {
    final db = _db;
    if (db
        .select('SELECT 1 FROM changes WHERE id = ?', [change.id]).isNotEmpty) {
      throw StateError('Änderung ${change.id} existiert bereits');
    }
    final pos = _nextPos(db);
    db.execute(
      'INSERT INTO changes (id, collection, entity, first_pos, json) '
      'VALUES (?, ?, ?, ?, ?)',
      [
        change.id,
        change.collection,
        change.entity,
        pos,
        jsonEncode(change.toJson()),
      ],
    );
    db.execute(
        'INSERT INTO log (pos, change_id) VALUES (?, ?)', [pos, change.id]);
  }

  @override
  Future<void> replaceChange(Change change) async {
    final db = _db;
    final rows = db.select(
        'SELECT collection, entity FROM changes WHERE id = ?', [change.id]);
    if (rows.isEmpty ||
        rows.single['collection'] != change.collection ||
        rows.single['entity'] != change.entity) {
      throw StateError('Änderung ${change.id} fehlt oder passt nicht');
    }
    db.execute('UPDATE changes SET json = ? WHERE id = ?',
        [jsonEncode(change.toJson()), change.id]);
    db.execute('INSERT INTO log (pos, change_id) VALUES (?, ?)',
        [_nextPos(db), change.id]);
  }

  static int _nextPos(Database db) => (db
      .select('SELECT coalesce(max(pos), 0) + 1 AS next FROM log')
      .single['next'] as int);

  @override
  Future<List<Change>> changesFor(String collection, String entity) async => [
        for (final row in _db.select(
            'SELECT json FROM changes WHERE collection = ? AND entity = ? '
            'ORDER BY first_pos',
            [collection, entity]))
          _decodeChange(row['json']),
      ];

  @override
  Future<List<Change>> changes() async => [
        for (final row
            in _db.select('SELECT json FROM changes ORDER BY first_pos'))
          _decodeChange(row['json']),
      ];

  @override
  Future<int> changeCount() async =>
      _db.select('SELECT count(*) AS n FROM log').single['n'] as int;

  @override
  Future<List<Change>> changesAfter(int position, int limit) async {
    if (limit <= 0) return const [];
    return [
      for (final row in _db.select(
          'SELECT c.json FROM log l JOIN changes c ON c.id = l.change_id '
          'WHERE l.pos > ? ORDER BY l.pos LIMIT ?',
          [position < 0 ? 0 : position, limit]))
        _decodeChange(row['json']),
    ];
  }

  @override
  Future<EntityState?> entity(String collection, String entity) async {
    final rows = _db.select(
        'SELECT json FROM entities WHERE collection = ? AND entity = ?',
        [collection, entity]);
    return rows.isEmpty ? null : _decodeEntity(rows.single['json']);
  }

  @override
  Future<List<EntityState>> entities(String collection) async => [
        for (final row in _db.select(
            'SELECT json FROM entities WHERE collection = ? ORDER BY entity',
            [collection]))
          _decodeEntity(row['json']),
      ];

  @override
  Future<void> putEntity(EntityState state) async => _db.execute(
        'INSERT INTO entities (collection, entity, json) VALUES (?, ?, ?) '
        'ON CONFLICT (collection, entity) DO UPDATE SET json = excluded.json',
        [state.collection, state.entity, jsonEncode(state.toJson())],
      );

  @override
  Future<void> removeEntity(String collection, String entity) async =>
      _db.execute('DELETE FROM entities WHERE collection = ? AND entity = ?',
          [collection, entity]);

  @override
  Future<void> clearEntities() async => _db.execute('DELETE FROM entities');

  @override
  Future<List<String>> outbox() async => [
        for (final row
            in _db.select('SELECT change_id FROM outbox ORDER BY pos'))
          row['change_id'] as String,
      ];

  @override
  Future<void> addToOutbox(String changeId) async => _db.execute(
      'INSERT OR IGNORE INTO outbox (change_id) VALUES (?)', [changeId]);

  @override
  Future<void> removeFromOutbox(String changeId) async =>
      _db.execute('DELETE FROM outbox WHERE change_id = ?', [changeId]);

  @override
  Future<String?> meta(String key) async {
    final rows = _db.select('SELECT value FROM meta WHERE key = ?', [key]);
    return rows.isEmpty ? null : rows.single['value'] as String;
  }

  @override
  Future<void> setMeta(String key, String? value) async {
    if (value == null) {
      _db.execute('DELETE FROM meta WHERE key = ?', [key]);
    } else {
      _db.execute(
          'INSERT INTO meta (key, value) VALUES (?, ?) '
          'ON CONFLICT (key) DO UPDATE SET value = excluded.value',
          [key, value]);
    }
  }

  @override
  Future<Hlc?> clock() async {
    final rows = _db.select("SELECT value FROM internal WHERE key = 'clock'");
    return rows.isEmpty ? null : Hlc.parse(rows.single['value'] as String);
  }

  @override
  Future<void> saveClock(Hlc hlc) async => _db.execute(
      "INSERT INTO internal (key, value) VALUES ('clock', ?) "
      'ON CONFLICT (key) DO UPDATE SET value = excluded.value',
      [hlc.toString()]);
}
