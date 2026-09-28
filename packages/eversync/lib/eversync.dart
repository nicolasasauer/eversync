/// eversync: offline-first Sync-Engine für Dart- und Flutter-Apps.
///
/// Meilenstein 1 enthält den Kern ohne Netzwerk: Datenmodell, Hybrid Logical
/// Clock, Last-Write-Wins pro Feld, Grabsteine, `appendOnly`-Sammlungen und
/// einen In-Memory-Speicher.
library;

export 'src/change.dart' show Change, Ops, Stamp;
export 'src/hlc.dart' show Hlc, HlcClock, maxHlcCounter;
export 'src/ids.dart' show IdGenerator;
export 'src/json.dart' show canonicalJson;
export 'src/merge.dart' show EntityState, FieldValue, affectsState, mergeChange;
export 'src/replica.dart' show Replica, ReceiveResult;
export 'src/schema.dart'
    show Collection, CollectionKind, Field, FieldRule, SyncSchema;
export 'src/store.dart' show MemoryStore, StoreTransaction, SyncStore;
