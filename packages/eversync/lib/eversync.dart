/// eversync: offline-first Sync-Engine für Dart- und Flutter-Apps.
///
/// Kern ohne Netzwerkzwang: Datenmodell, Hybrid Logical Clock,
/// Last-Write-Wins pro Feld, Grabsteine, `appendOnly`-Sammlungen,
/// Quarantäne zukunftsdatierter Änderungen, In-Memory-Speicher, Protokoll,
/// Relay-Logik ohne Socket, Geräte als Gegenstelle (Mesh), In-Memory-Transport,
/// Sync-Client, Sync-Planer und Änderungs-Stream.
///
/// Der HTTP-Transport liegt in `package:eversync/http.dart`.
///
/// Apps mit eversync zeigen [poweredByEverSync] an (siehe README).
library;

export 'src/api.dart' show ApiRequest, ApiResponse, SyncApi;
export 'src/attribution.dart' show everSyncUrl, poweredByEverSync;
export 'src/blob.dart'
    show
        BlobIntegrityException,
        BlobManifest,
        BlobRef,
        BlobStore,
        MemoryBlobStore,
        blobAlgSha256,
        blobBlockSize,
        blobRefsIn,
        isValidBlobHash,
        maxBlobSize,
        sha256Hex;
export 'src/blob_transfer.dart'
    show
        BlobBackend,
        BlobClient,
        BlobTransfer,
        BlobUploadState,
        ProtocolRequest,
        StoreBlobBackend,
        capabilityBlobs;
export 'src/change.dart' show Change, Ops, ServerStamp, Stamp;
export 'src/hlc.dart' show Hlc, HlcClock, maxHlcCounter;
export 'src/ids.dart' show IdGenerator;
export 'src/json.dart' show canonicalJson;
export 'src/merge.dart' show EntityState, FieldValue, affectsState, mergeChange;
export 'src/peer.dart' show ReplicaPeer;
export 'src/protocol.dart'
    show
        Hello,
        PeerRole,
        ProtocolException,
        PullResult,
        PushResult,
        Rejection,
        SyncBackend,
        capabilityStamps,
        capabilityTimeSource,
        maxBatchSize,
        protocolVersion;
export 'src/projection.dart'
    show ProjectedRecord, ProjectionTarget, ReplicaProjection;
export 'src/relay.dart' show Relay, RelayStorage, RelayStore, RelayTransaction;
export 'src/replica.dart'
    show
        ImportedRecord,
        QuarantineDecision,
        QuarantineEntry,
        ReceiveResult,
        Replica,
        ReplicaUpdate,
        devicesCollection,
        internalCollection,
        internalRecordCollections;
export 'src/scheduler.dart'
    show
        SyncJob,
        SyncOutcome,
        SyncOutcomeJob,
        SyncReason,
        SyncRun,
        SyncSchedule,
        SyncScheduler;
export 'src/schema.dart'
    show Collection, CollectionKind, Field, FieldRule, SyncSchema;
export 'src/store.dart' show MemoryStore, StoreTransaction, SyncStore;
export 'src/sync_client.dart'
    show Backoff, SyncClient, SyncReport, SyncState, SyncStatus, pullAll;
export 'src/transport.dart' show InMemoryTransport, SyncTransport;
