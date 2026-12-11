import 'package:sqlite3/sqlite3.dart';

/// Schließt [db] mit `sqlite3` 2.x und 3.x.
///
/// 3.x ersetzt `dispose()` durch `close()`, 2.x kennt nur `dispose()`.
/// Solange beide Hauptversionen erlaubt sind (Dart 3.5 bekommt nur 2.x),
/// bleibt es bei `dispose()`. Beim Anheben der Mindestversion auf
/// `sqlite3` 3.x durch `db.close()` ersetzen und diese Datei löschen.
void closeDatabase(Database db) {
  // ignore: deprecated_member_use
  db.dispose();
}
