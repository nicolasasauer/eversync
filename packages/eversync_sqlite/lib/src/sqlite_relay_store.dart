import 'dart:convert';
import 'dart:io';

import 'package:eversync/eversync.dart';
import 'package:sqlite3/sqlite3.dart';

import 'compat.dart';

/// Dauerhafte Datenhaltung des Relays auf SQLite.
///
/// - Ein Protokoll aller Namensräume, `seq` lückenlos 1..n. Es wird nie
///   gelöscht oder geändert.
/// - Jeder Push-Stapel ist eine Transaktion (`BEGIN IMMEDIATE` … `COMMIT`).
/// - WAL mit `synchronous = FULL`: Was das Relay bestätigt hat, übersteht
///   auch einen Stromausfall.
/// - Die Server-Kennung steht in der Datei. Eine neue Datei ist für die
///   Geräte ein neuer Server und wird von ihnen neu befüllt.
final class SqliteRelayStore implements RelayStore {
  SqliteRelayStore._(this._db, this.serverId);

  /// Öffnet oder erstellt die Datei unter [path].
  ///
  /// Wirft [StateError], wenn die Datei keine Relay-Datenbank ist oder von
  /// einer neueren eversync-Version stammt.
  factory SqliteRelayStore.open(String path) =>
      SqliteRelayStore.fromDatabase(sqlite3.open(path));

  /// Im Arbeitsspeicher (für Tests). Nicht dauerhaft.
  factory SqliteRelayStore.inMemory() =>
      SqliteRelayStore.fromDatabase(sqlite3.openInMemory());

  /// Übernimmt eine bereits geöffnete Datenbank; [close] schließt sie.
  factory SqliteRelayStore.fromDatabase(Database db) {
    try {
      return SqliteRelayStore._(db, _setUp(db));
    } catch (_) {
      closeDatabase(db);
      rethrow;
    }
  }

  /// Kennung im Dateikopf (`PRAGMA application_id`), ASCII „EvSR“.
  static const int applicationId = 0x45765352;

  /// Aktuelle Version des Tabellenschemas (`PRAGMA user_version`).
  static const int schemaVersion = 1;

  final Database _db;

  @override
  final String serverId;

  Future<void> _tail = Future.value();
  bool _closed = false;

  /// Nur für Tests: wird unmittelbar vor `COMMIT` aufgerufen. Wirft der
  /// Aufruf, wird zurückgerollt.
  void Function()? debugBeforeCommit;

  /// Die zugrunde liegende Datenbank, z. B. für Tests oder Wartung.
  Database get database => _db;

  static String _setUp(Database db) {
    db.execute('PRAGMA busy_timeout = 5000');
    final app = db.select('PRAGMA application_id').single.columnAt(0) as int;
    final version = db.select('PRAGMA user_version').single.columnAt(0) as int;
    final hasTables = db
        .select("SELECT count(*) FROM sqlite_master WHERE type = 'table'")
        .single
        .columnAt(0) as int;
    if (app != applicationId && (app != 0 || hasTables > 0)) {
      throw StateError('Die Datei ist keine eversync-Relay-Datenbank');
    }
    if (version > schemaVersion) {
      throw StateError('Die Datei stammt von einer neueren eversync-Version '
          '(Schema $version, unterstützt bis $schemaVersion)');
    }
    db.execute('PRAGMA journal_mode = WAL');
    db.execute('PRAGMA synchronous = FULL');
    if (version < 1) {
      db.execute('BEGIN IMMEDIATE');
      try {
        db.execute('''
          CREATE TABLE log (
            seq        INTEGER PRIMARY KEY,
            id         TEXT NOT NULL UNIQUE,
            app        TEXT NOT NULL,
            collection TEXT NOT NULL,
            json       TEXT NOT NULL
          );
          CREATE INDEX log_by_app ON log (app, seq);
          CREATE INDEX log_by_collection ON log (collection, seq);

          CREATE TABLE meta (
            key   TEXT PRIMARY KEY,
            value TEXT NOT NULL
          ) WITHOUT ROWID;
        ''');
        db.execute("INSERT INTO meta (key, value) VALUES ('serverId', ?)",
            [IdGenerator().next()]);
        db.execute('PRAGMA application_id = $applicationId');
        db.execute('PRAGMA user_version = 1');
        db.execute('COMMIT');
      } catch (_) {
        if (!db.autocommit) db.execute('ROLLBACK');
        rethrow;
      }
    }
    return db
        .select("SELECT value FROM meta WHERE key = 'serverId'")
        .single
        .columnAt(0) as String;
  }

  @override
  Future<T> transaction<T>(Future<T> Function(RelayTransaction tx) action) {
    final result = _tail.then((_) async {
      if (_closed) throw StateError('Speicher ist geschlossen');
      _db.execute('BEGIN IMMEDIATE');
      final tx = _SqliteRelayTransaction(_db);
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

  /// Schreibt eine konsistente Kopie nach [path] (`VACUUM INTO`), zwischen
  /// zwei Transaktionen und im laufenden Betrieb. [path] darf noch nicht
  /// existieren. Die Kopie hat dieselbe Server-Kennung; zurückspielen nur
  /// mit [restore], das eine neue vergibt.
  Future<void> backupTo(String path) {
    final result = _tail.then((_) {
      if (_closed) throw StateError('Speicher ist geschlossen');
      _db.execute('VACUUM INTO ?', [path]);
    });
    _tail = result.then((_) {}, onError: (Object _) {});
    return result;
  }

  /// Spielt die Sicherung [from] als Relay-Datenbank [to] zurück und gibt
  /// die neue Server-Kennung zurück.
  ///
  /// Die Kopie bekommt eine **neue** Server-Kennung. Mit der alten hielten
  /// die Geräte das Relay für unverändert: Ihre Cursor stünden hinter dem
  /// Ende der Sicherung, das Relay vergäbe dieselben `seq` erneut an andere
  /// Änderungen, und die Geräte holten diese nie ab. Was seit der Sicherung
  /// bestätigt wurde, läge außerdem in keiner Outbox mehr. Mit neuer
  /// Kennung befüllen alle Geräte das Relay neu und holen alles ab; doppelt
  /// Vorhandenes erkennt das Relay an der Änderungs-ID.
  ///
  /// Eine vorhandene Datei [to] (samt `-wal` und `-shm`) wird beiseite
  /// gelegt (`<to>.vor-wiederherstellung-<zeit>`), nicht gelöscht. Das Relay
  /// darf dabei nicht laufen. Liegt neben [from] eine `-wal`-Datei, wird sie
  /// mit übernommen. Wirft [StateError], wenn [from] keine
  /// unversehrte Relay-Datenbank ist; [to] bleibt dann unverändert.
  static String restore({required String from, required String to}) {
    final staging = '$to.wiederherstellung';
    _deleteDatabase(staging);
    File(from).copySync(staging);
    // Eine Sicherung aus `backupTo` ist eine einzelne Datei. Wurde eine
    // Relay-Datenbank von Hand kopiert, steht das Neueste womöglich noch in
    // `-wal`; SQLite übernimmt es beim Öffnen der Kopie.
    final wal = File('$from-wal');
    if (wal.existsSync()) wal.copySync('$staging-wal');
    final String serverId;
    try {
      final db = sqlite3.open(staging);
      try {
        _check(db);
        serverId = IdGenerator().next();
        db.execute(
            "UPDATE meta SET value = ? WHERE key = 'serverId'", [serverId]);
        // Alles in die Datei schreiben, damit nur sie umbenannt werden muss.
        db.execute('PRAGMA journal_mode = DELETE');
      } finally {
        closeDatabase(db);
      }
    } catch (_) {
      _deleteDatabase(staging);
      rethrow;
    }
    if (File(to).existsSync()) {
      final stamp = DateTime.now()
          .toUtc()
          .toIso8601String()
          .replaceAll(RegExp(r'[:.]'), '-');
      final aside = '$to.vor-wiederherstellung-$stamp';
      for (final suffix in const ['', '-wal', '-shm']) {
        final f = File('$to$suffix');
        if (f.existsSync()) f.renameSync('$aside$suffix');
      }
    }
    File(staging).renameSync(to);
    return serverId;
  }

  /// Prüft, ob [db] eine unversehrte Relay-Datenbank ist.
  static void _check(Database db) {
    final app = db.select('PRAGMA application_id').single.columnAt(0) as int;
    if (app != applicationId) {
      throw StateError('Die Sicherung ist keine eversync-Relay-Datenbank');
    }
    final version = db.select('PRAGMA user_version').single.columnAt(0) as int;
    if (version > schemaVersion) {
      throw StateError('Die Sicherung stammt von einer neueren '
          'eversync-Version (Schema $version)');
    }
    final result =
        db.select('PRAGMA integrity_check').first.columnAt(0) as String;
    if (result != 'ok') {
      throw StateError('Die Sicherung ist beschädigt: $result');
    }
  }

  /// Prüft eine Sicherung, ohne sie zu verändern (Kennung, Schema,
  /// `PRAGMA integrity_check`). Gibt die Zahl der Änderungen zurück.
  static int verifyBackup(String path) {
    if (!File(path).existsSync()) {
      throw StateError('Sicherung fehlt: $path');
    }
    final db = sqlite3.open(path, mode: OpenMode.readOnly);
    try {
      _check(db);
      return db.select('SELECT count(*) FROM log').single.columnAt(0) as int;
    } finally {
      closeDatabase(db);
    }
  }

  static void _deleteDatabase(String path) {
    for (final suffix in const ['', '-wal', '-shm', '-journal']) {
      final f = File('$path$suffix');
      if (f.existsSync()) f.deleteSync();
    }
  }

  /// Wartet auf laufende Transaktionen und schließt die Datei.
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    await _tail;
    closeDatabase(_db);
  }
}

final class _SqliteRelayTransaction implements RelayTransaction {
  _SqliteRelayTransaction(this._database);

  final Database _database;
  bool _open = true;

  Database get _db {
    if (!_open) throw StateError('Transaktion ist beendet');
    return _database;
  }

  static Change _decode(Object? json) =>
      Change.fromJson(jsonDecode(json! as String) as Map<String, Object?>);

  @override
  Future<Change?> change(String id) async {
    final rows = _db.select('SELECT json FROM log WHERE id = ?', [id]);
    return rows.isEmpty ? null : _decode(rows.single['json']);
  }

  @override
  Future<int> append(Change change) async {
    final db = _db;
    if (db.select('SELECT 1 FROM log WHERE id = ?', [change.id]).isNotEmpty) {
      throw StateError('Änderung ${change.id} existiert bereits');
    }
    final seq = await lastSeq() + 1;
    db.execute(
      'INSERT INTO log (seq, id, app, collection, json) VALUES (?, ?, ?, ?, ?)',
      [
        seq,
        change.id,
        change.app,
        change.collection,
        jsonEncode(change.toJson()),
      ],
    );
    return seq;
  }

  @override
  Future<int> lastSeq() async =>
      _db.select('SELECT coalesce(max(seq), 0) FROM log').single.columnAt(0)
          as int;

  @override
  Future<List<(int, Change)>> changesOf(
          String app, int after, int limit) async =>
      [
        for (final row in _db.select(
            'SELECT seq, json FROM log WHERE app = ? AND seq > ? '
            'ORDER BY seq LIMIT ?',
            [app, after, limit]))
          (row['seq'] as int, _decode(row['json'])),
      ];

  @override
  Future<List<Change>> changesIn(String collection) async => [
        for (final row in _db.select(
            'SELECT json FROM log WHERE collection = ? ORDER BY seq',
            [collection]))
          _decode(row['json']),
      ];
}
