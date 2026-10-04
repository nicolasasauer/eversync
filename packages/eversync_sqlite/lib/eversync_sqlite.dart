/// Dauerhafter SQLite-Speicher für eversync: [SqliteStore] für die Kopie
/// einer App, [SqliteRelayStore] für das Relay.
///
/// ```dart
/// final store = SqliteStore.open('${dir.path}/studiplan.eversync.db');
/// final replica = await Replica.open(
///     schema: schema, deviceId: deviceId, store: store);
/// ```
library;

export 'src/sqlite_relay_store.dart' show SqliteRelayStore;
export 'src/sqlite_store.dart' show SqliteStore;
