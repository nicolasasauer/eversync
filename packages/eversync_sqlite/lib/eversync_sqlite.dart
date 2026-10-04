/// Dauerhafter SQLite-Speicher für eversync.
///
/// ```dart
/// final store = SqliteStore.open('${dir.path}/studiplan.eversync.db');
/// final replica = await Replica.open(
///     schema: schema, deviceId: deviceId, store: store);
/// ```
library;

export 'src/sqlite_store.dart' show SqliteStore;
