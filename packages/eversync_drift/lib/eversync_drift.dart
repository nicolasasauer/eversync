/// eversync mit einer bestehenden Drift-Datenbank.
///
/// ```dart
/// final projection = ReplicaProjection(
///   replica: sync.replica,
///   target: DriftProjectionTarget(db, {
///     'sessions': DriftTableMapping(table: 'sessions', columns: {
///       'note': 'note',
///       'durationSeconds': 'duration_seconds',
///     }),
///   }),
///   collections: {'sessions'},
/// );
/// await projection.start();
/// ```
library;

export 'src/drift_target.dart'
    show DriftProjectionTarget, DriftTableMapping, recordsFromDrift;
