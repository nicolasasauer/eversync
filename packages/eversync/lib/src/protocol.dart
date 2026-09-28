import 'change.dart';

/// Version des Sync-Protokolls.
const int protocolVersion = 1;

/// Höchstzahl an Änderungen pro Stapel (Push und Pull).
const int maxBatchSize = 500;

/// Antwort auf `GET /v1/hello`.
final class Hello {
  const Hello({
    required this.serverId,
    required this.protocol,
    required this.time,
    required this.maxDrift,
  });

  factory Hello.fromJson(Map<String, Object?> json) => Hello(
        serverId: _get<String>(json, 'serverId'),
        protocol: _get<int>(json, 'protocol'),
        time: _get<int>(json, 'time'),
        maxDrift: _get<int>(json, 'maxDrift'),
      );

  /// Kennung der Server-Instanz. Ändert sie sich (neuer Server, Daten
  /// verloren), befüllen die Geräte den Server neu.
  final String serverId;

  final int protocol;

  /// Serverzeit in Millisekunden seit der Epoche.
  final int time;

  /// Erlaubter Vorlauf von HLCs gegenüber der Serverzeit in Millisekunden.
  final int maxDrift;

  Map<String, Object?> toJson() => {
        'serverId': serverId,
        'protocol': protocol,
        'time': time,
        'maxDrift': maxDrift,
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

  Map<String, Object?> toJson({List<int>? seqs}) => {
        'changes': [
          for (var i = 0; i < changes.length; i++)
            {...changes[i].toJson(), if (seqs != null) 'seq': seqs[i]},
        ],
        'lastSeq': lastSeq,
        'more': more,
      };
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
