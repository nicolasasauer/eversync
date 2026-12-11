import 'dart:convert';
import 'dart:typed_data';

import 'blob.dart';
import 'protocol.dart';

/// Fähigkeit in `hello`: Die Gegenstelle nimmt Blobs an und liefert sie aus
/// (`/v1/blobs/…`).
const String capabilityBlobs = 'blobs';

/// Stand einer Übertragung nach einem Block.
typedef BlobUploadState = ({List<int> missing, bool complete});

/// Was eine Gegenstelle für Blobs anbietet. [SyncApi] macht daraus
/// `/v1/blobs/<hash>` und `/v1/blobs/<hash>/<block>`.
///
/// Fehler werden als [ProtocolException] gemeldet: 404 (unbekannt), 409
/// (Block ohne begonnene Übertragung), 413 (zu groß), 422 (Inhalt passt
/// nicht), 507 (Kontingent erschöpft).
abstract interface class BlobBackend {
  /// Manifest eines vollständig vorhandenen Blobs, sonst `null`.
  Future<BlobManifest?> manifest(String hash);

  /// Block [index] eines vorhandenen Blobs.
  Future<Uint8List> block(String hash, int index);

  /// Beginnt oder setzt eine Übertragung fort; die fehlenden Blöcke.
  Future<List<int>> offer(BlobManifest manifest);

  /// Nimmt Block [index] an.
  Future<BlobUploadState> putBlock(String hash, int index, List<int> bytes);
}

/// [BlobBackend] auf einem [BlobStore], mit Grenzen für Größe und Platz.
final class StoreBlobBackend implements BlobBackend {
  StoreBlobBackend(this.store,
      {this.maxBlobBytes, this.quotaBytes, this.acceptUploads = true});

  final BlobStore store;

  /// `false`: nur ausliefern, Uploads mit 403 ablehnen (Server auf einem
  /// Gerät: Andere sollen nicht dessen Speicher füllen).
  final bool acceptUploads;

  /// Größter angenommener Blob; `null`: [maxBlobSize].
  final int? maxBlobBytes;

  /// Höchstens so viel Platz insgesamt; `null`: unbegrenzt.
  final int? quotaBytes;

  @override
  Future<BlobManifest?> manifest(String hash) async =>
      isValidBlobHash(hash) ? store.manifest(hash) : null;

  @override
  Future<Uint8List> block(String hash, int index) async {
    final bytes = isValidBlobHash(hash) ? await store.read(hash) : null;
    if (bytes == null) throw const ProtocolException(404, 'Blob unbekannt');
    final count = BlobManifest.blockCount(bytes.length);
    if (index < 0 || index >= count) {
      throw const ProtocolException(404, 'Block unbekannt');
    }
    return Uint8List.fromList(BlobManifest.blockOf(bytes, index));
  }

  @override
  Future<List<int>> offer(BlobManifest manifest) async {
    if (!acceptUploads) {
      throw const ProtocolException(403, 'nimmt keine Blobs an');
    }
    if (await store.has(manifest.hash)) return const [];
    if (manifest.size > (maxBlobBytes ?? maxBlobSize)) {
      throw const ProtocolException(413, 'Blob zu groß');
    }
    final quota = quotaBytes;
    if (quota != null && await store.usedBytes() + manifest.size > quota) {
      throw const ProtocolException(507, 'Kontingent für Blobs erschöpft');
    }
    final missing = await store.startUpload(manifest);
    // Nichts fehlt (leerer Blob oder alle Blöcke schon da, etwa nach einem
    // Neustart): Dann kommt kein Block mehr, der abschließen würde.
    if (missing.isEmpty) await store.complete(manifest);
    return missing;
  }

  @override
  Future<BlobUploadState> putBlock(
      String hash, int index, List<int> bytes) async {
    if (!acceptUploads) {
      throw const ProtocolException(403, 'nimmt keine Blobs an');
    }
    if (!isValidBlobHash(hash)) {
      throw const ProtocolException(400, 'ungültiger Hash');
    }
    if (await store.has(hash)) return (missing: const <int>[], complete: true);
    final manifest = await store.uploadManifest(hash);
    if (manifest == null) {
      throw const ProtocolException(409, 'Übertragung nicht begonnen');
    }
    if (index < 0 || index >= manifest.blocks.length) {
      throw const ProtocolException(400, 'Block außerhalb des Blobs');
    }
    try {
      await store.putBlock(manifest, index, bytes);
      final missing = await store.missingBlocks(manifest);
      if (missing.isEmpty) {
        return (
          missing: const <int>[],
          complete: await store.complete(manifest)
        );
      }
      return (missing: missing, complete: false);
    } on BlobIntegrityException catch (e) {
      throw ProtocolException(422, e.message);
    }
  }
}

/// Eine Anfrage an die Gegenstelle (JSON hin und zurück), wie sie
/// `InMemoryTransport.request`, `HttpTransport.request` oder der Transport
/// zu einem Gerät anbieten. Wirft [ProtocolException] bei Status ≠ 2xx.
typedef ProtocolRequest = Future<Map<String, Object?>>
    Function(String method, String path, {Object? body});

/// Client für `/v1/blobs/…` über eine beliebige [ProtocolRequest].
final class BlobClient {
  BlobClient(this._request);

  final ProtocolRequest _request;

  /// Manifest bei der Gegenstelle, `null` wenn sie den Blob nicht hat.
  Future<BlobManifest?> manifest(String hash) async {
    try {
      return BlobManifest.fromJson(await _request('GET', '/v1/blobs/$hash'));
    } on ProtocolException catch (e) {
      if (e.status == 404) return null;
      rethrow;
    }
  }

  Future<Uint8List> block(String hash, int index) async {
    final json = await _request('GET', '/v1/blobs/$hash/$index');
    final data = json['data'];
    if (data is! String) throw const FormatException('"data" fehlt');
    return base64Decode(data);
  }

  Future<List<int>> offer(BlobManifest manifest) async => _ints(
      await _request('PUT', '/v1/blobs/${manifest.hash}',
          body: manifest.toJson()),
      'missing');

  Future<BlobUploadState> putBlock(
      String hash, int index, List<int> bytes) async {
    final json = await _request('PUT', '/v1/blobs/$hash/$index',
        body: {'data': base64Encode(bytes)});
    return (
      missing: _ints(json, 'missing'),
      complete: json['complete'] == true
    );
  }

  static List<int> _ints(Map<String, Object?> json, String key) {
    final v = json[key];
    if (v is! List || v.any((e) => e is! int)) {
      throw FormatException('"$key" fehlt oder ist keine Zahlenliste');
    }
    return v.cast<int>();
  }
}

/// Hoch- und Herunterladen von Blobs zwischen einem lokalen [BlobStore] und
/// einer Gegenstelle. Beide Richtungen sind fortsetzbar: Abgebrochenes wird
/// beim nächsten Aufruf ab den fehlenden Blöcken weitergeführt, jeder Block
/// wird geprüft.
final class BlobTransfer {
  BlobTransfer({required this.local, required this.remote});

  final BlobStore local;
  final BlobClient remote;

  /// Lädt den lokal vorhandenen Blob [ref] hoch (nichts, wenn die
  /// Gegenstelle ihn schon hat). Wirft [StateError], wenn er lokal fehlt.
  Future<void> upload(BlobRef ref) async {
    final manifest = await local.manifest(ref.hash);
    if (manifest == null) {
      throw StateError('Blob ${ref.hash} liegt nicht auf diesem Gerät');
    }
    final bytes = (await local.read(ref.hash))!;
    var missing = await remote.offer(manifest);
    var complete = missing.isEmpty;
    for (final i in missing) {
      final state =
          await remote.putBlock(ref.hash, i, BlobManifest.blockOf(bytes, i));
      complete = state.complete;
    }
    if (!complete && missing.isNotEmpty) {
      // Ein gleichzeitiger Upload kann Blöcke schon geliefert haben; was
      // jetzt noch fehlt, nachreichen.
      missing = await remote.offer(manifest);
      for (final i in missing) {
        await remote.putBlock(ref.hash, i, BlobManifest.blockOf(bytes, i));
      }
    }
  }

  /// Lädt [ref] von der Gegenstelle. Wirft [BlobIntegrityException], wenn
  /// sie Falsches liefert (nichts davon wird sichtbar), und
  /// [ProtocolException] 404, wenn sie den Blob nicht hat.
  Future<void> download(BlobRef ref) async {
    if (!ref.isLoadable) {
      throw ArgumentError.value(ref.alg, 'ref', 'unbekanntes Verfahren');
    }
    if (await local.has(ref.hash)) return;
    final manifest = await remote.manifest(ref.hash);
    if (manifest == null) {
      throw const ProtocolException(404, 'Gegenstelle hat den Blob nicht');
    }
    if (manifest.hash != ref.hash || manifest.size != ref.size) {
      throw BlobIntegrityException(
          'Manifest passt nicht zum Verweis ${ref.hash}');
    }
    for (final i in await local.startUpload(manifest)) {
      await local.putBlock(manifest, i, await remote.block(ref.hash, i));
    }
    if (!await local.complete(manifest)) {
      throw StateError('Blob ${ref.hash} unvollständig');
    }
  }
}
