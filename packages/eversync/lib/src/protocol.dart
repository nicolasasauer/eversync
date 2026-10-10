import 'change.dart';

/// Version des Sync-Protokolls.
const int protocolVersion = 1;

/// Höchstzahl an Änderungen pro Stapel (Push und Pull).
const int maxBatchSize = 500;

/// Rolle einer Gegenstelle.
enum PeerRole {
  /// Relay (Server): stempelt Änderungen, gilt als Zeitquelle.
  relay,

  /// Ein anderes Gerät (Mesh): stempelt nicht, ist keine Zeitquelle.
  device,
}

/// Fähigkeit: stempelt Änderungen beim ersten Empfang (`seq`, `receivedAt`,
/// `maxDrift`) und bestätigt sie dauerhaft, sodass die Outbox sich leert.
const String capabilityStamps = 'stamps';

/// Fähigkeit: ist eine verlässliche Zeitquelle; Clients korrigieren ihre Uhr
/// danach.
const String capabilityTimeSource = 'timeSource';

/// Antwort auf `GET /v1/hello`.
final class Hello {
  Hello({
    required this.serverId,
    required this.protocol,
    required this.time,
    required this.maxDrift,
    this.role = PeerRole.relay,
    this.device,
    Set<String>? capabilities,
  }) : capabilities = Set.unmodifiable(capabilities ??
            (role == PeerRole.relay
                ? const {capabilityStamps, capabilityTimeSource}
                : const <String>{}));

  /// Fehlt `role`, ist die Gegenstelle ein Relay.
  factory Hello.fromJson(Map<String, Object?> json) => Hello(
        serverId: _get<String>(json, 'serverId'),
        protocol: _get<int>(json, 'protocol'),
        time: _get<int>(json, 'time'),
        maxDrift: _get<int>(json, 'maxDrift'),
        role: switch (json['role']) {
          null || 'relay' => PeerRole.relay,
          'device' => PeerRole.device,
          final other => throw FormatException('unbekannte Rolle: $other'),
        },
        device: json['device'] is String ? json['device']! as String : null,
        // Ältere Gegenstellen kennen keine Fähigkeiten: dann gilt, was die
        // Rolle verspricht. Unbekannte Fähigkeiten bleiben erhalten.
        capabilities: json['capabilities'] is List<Object?>
            ? {
                for (final c in json['capabilities']! as List<Object?>)
                  if (c is String) c
              }
            : null,
      );

  /// Kennung der Server-Instanz. Ändert sie sich (neuer Server, Daten
  /// verloren), befüllen die Geräte den Server neu.
  final String serverId;

  final int protocol;

  /// Serverzeit in Millisekunden seit der Epoche.
  final int time;

  /// Erlaubter Vorlauf von HLCs gegenüber der Serverzeit in Millisekunden.
  final int maxDrift;

  final PeerRole role;

  /// Was die Gegenstelle kann ([capabilityStamps], [capabilityTimeSource],
  /// künftige unbekannte). Fehlt das Feld in der Antwort, ergibt es sich aus
  /// der [role]. Der Client richtet sich nach den Fähigkeiten, nicht nach der
  /// Rolle.
  final Set<String> capabilities;

  /// Stempelt und bestätigt dauerhaft: Push der Outbox, Neubefüllung, Status
  /// `pending`.
  bool get stamps => capabilities.contains(capabilityStamps);

  /// Verlässliche Zeitquelle: Uhrkorrektur nach dieser Gegenstelle.
  bool get timeSource => capabilities.contains(capabilityTimeSource);

  /// Bei [PeerRole.device]: Gerätekennung, zum Schutz vor Sync mit sich
  /// selbst.
  final String? device;

  Map<String, Object?> toJson() => {
        'serverId': serverId,
        'protocol': protocol,
        'time': time,
        'maxDrift': maxDrift,
        'role': role.name,
        'capabilities': capabilities.toList()..sort(),
        if (device != null) 'device': device,
      };
}

/// Grund, aus dem der Server eine Änderung nicht annimmt.
final class Rejection {
  const Rejection(this.id, this.reason);

  factory Rejection.fromJson(Map<String, Object?> json) => Rejection(
        json['id'] is String ? json['id']! as String : null,
        _get<String>(json, 'reason'),
      );

  /// `null`, wenn die Änderung so kaputt war, dass keine ID lesbar war.
  final String? id;
  final String reason;

  Map<String, Object?> toJson() => {'id': id, 'reason': reason};

  @override
  String toString() => 'Rejection($id: $reason)';
}

/// Antwort auf `POST /v1/changes`.
final class PushResult {
  const PushResult({
    required this.accepted,
    required this.duplicate,
    required this.rejected,
  });

  factory PushResult.fromJson(Map<String, Object?> json) => PushResult(
        accepted: _stringList(json, 'accepted'),
        duplicate: _stringList(json, 'duplicate'),
        rejected: [
          for (final r in _get<List<Object?>>(json, 'rejected'))
            Rejection.fromJson(_asMap(r)),
        ],
      );

  final List<String> accepted;
  final List<String> duplicate;
  final List<Rejection> rejected;

  Map<String, Object?> toJson() => {
        'accepted': accepted,
        'duplicate': duplicate,
        'rejected': [for (final r in rejected) r.toJson()],
      };
}

/// Antwort auf `GET /v1/changes`.
final class PullResult {
  const PullResult({
    required this.changes,
    required this.lastSeq,
    required this.more,
    this.seqs,
  });

  /// Liest die Antwort. `seq` der einzelnen Änderungen wird ignoriert; der
  /// Cursor ist allein [lastSeq].
  factory PullResult.fromJson(Map<String, Object?> json) => PullResult(
        changes: [
          for (final c in _get<List<Object?>>(json, 'changes'))
            Change.fromJson(_asMap(c)),
        ],
        lastSeq: _get<int>(json, 'lastSeq'),
        more: _get<bool>(json, 'more'),
      );

  final List<Change> changes;

  /// Cursor für die nächste Anfrage (`after`).
  final int lastSeq;

  /// Ob weitere Änderungen bereitliegen.
  final bool more;

  /// Optional die `seq` jeder Änderung (nur zur Information in der
  /// Antwort; beim Lesen ignoriert).
  final List<int>? seqs;

  Map<String, Object?> toJson() => {
        'changes': [
          for (var i = 0; i < changes.length; i++)
            {...changes[i].toJson(), if (seqs != null) 'seq': seqs![i]},
        ],
        'lastSeq': lastSeq,
        'more': more,
      };
}

/// Was eine Gegenstelle anbietet: ein Relay oder ein Gerät. [SyncApi]
/// macht daraus das HTTP-Protokoll.
abstract interface class SyncBackend {
  Future<Hello> hello();

  /// Höchstens [maxBatchSize] Änderungen, sonst [ProtocolException] 413.
  Future<PushResult> push(List<Change> changes);

  /// Änderungen der App [app] mit `seq > after`. [PullResult.lastSeq] ist
  /// der Cursor für die nächste Anfrage.
  Future<PullResult> pull({
    required String app,
    int after = 0,
    int limit = maxBatchSize,
  });
}

/// Fehler, den eine Gegenstelle gemeldet hat (HTTP-Status ≠ 2xx).
final class ProtocolException implements Exception {
  const ProtocolException(this.status, this.message);

  final int status;
  final String message;

  @override
  String toString() => 'ProtocolException($status): $message';
}

T _get<T>(Map<String, Object?> json, String key) {
  final value = json[key];
  if (value is! T) {
    throw FormatException('"$key" fehlt oder hat falschen Typ');
  }
  return value;
}

Map<String, Object?> _asMap(Object? value) {
  if (value is Map<String, Object?>) return value;
  throw const FormatException('Objekt erwartet');
}

List<String> _stringList(Map<String, Object?> json, String key) => [
      for (final v in _get<List<Object?>>(json, key))
        if (v is String) v else throw FormatException('"$key": kein String'),
    ];
