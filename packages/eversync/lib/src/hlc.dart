/// Hybrid Logical Clock (HLC).
///
/// Ein HLC-Zeitstempel besteht aus physischer Zeit (Millisekunden seit der
/// Epoche), einem logischen Zähler und der Kennung des Geräts. Er bleibt nahe
/// an der Wanduhr, ist aber auch dann monoton und kausal geordnet, wenn Uhren
/// falsch gehen: Wer eine Änderung gesehen hat, erzeugt danach immer einen
/// größeren Zeitstempel.
///
/// Textform (lexikografisch sortierbar für die Jahre 0000 bis 9999):
/// `2026-09-28T09:15:02.123Z-0003-a1b2`
library;

/// Größter Wert des logischen Zählers (vier Hex-Stellen).
const int maxHlcCounter = 0xFFFF;

/// Ein unveränderlicher HLC-Zeitstempel.
///
/// Die Ordnung ist total: zuerst [millis], dann [counter], dann [node]
/// (Codeeinheiten-Vergleich). Damit ist der Gleichstand zweier Geräte
/// deterministisch über die Gerätekennung aufgelöst.
final class Hlc implements Comparable<Hlc> {
  Hlc(this.millis, this.counter, this.node) {
    if (millis < 0 || millis > _maxMillis) {
      throw ArgumentError.value(millis, 'millis', 'außerhalb 0000–9999');
    }
    if (counter < 0 || counter > maxHlcCounter) {
      throw ArgumentError.value(
          counter, 'counter', 'außerhalb 0–$maxHlcCounter');
    }
    if (node.isEmpty) {
      throw ArgumentError.value(node, 'node', 'darf nicht leer sein');
    }
  }

  /// Kleinster Zeitstempel für ein Gerät, z. B. als Startwert der Uhr.
  factory Hlc.zero(String node) => Hlc(0, 0, node);

  /// Liest die Textform `yyyy-MM-ddTHH:mm:ss.SSSZ-cccc-node`.
  factory Hlc.parse(String text) {
    // Der Zeitanteil hat immer genau 24 Zeichen, danach folgen `-cccc-`.
    if (text.length < _timeLength + 7 ||
        text[_timeLength] != '-' ||
        text[_timeLength + 5] != '-') {
      throw FormatException('Ungültige HLC', text);
    }
    final int millis;
    try {
      millis = parseUtcMillis(text.substring(0, _timeLength));
    } on FormatException {
      throw FormatException('Ungültiger Zeitanteil der HLC', text);
    }
    final counterText = text.substring(_timeLength + 1, _timeLength + 5);
    if (!_hexPattern.hasMatch(counterText)) {
      throw FormatException('Ungültiger Zähler der HLC', text);
    }
    return Hlc(
      millis,
      int.parse(counterText, radix: 16),
      text.substring(_timeLength + 6),
    );
  }

  /// Millisekunden seit der Unix-Epoche (UTC).
  final int millis;

  /// Logischer Zähler für Ereignisse innerhalb derselben Millisekunde.
  final int counter;

  /// Kennung des Geräts, das den Zeitstempel erzeugt hat.
  final String node;

  static const int _timeLength = 24;
  // 9999-12-31T23:59:59.999Z
  static const int _maxMillis = 253402300799999;
  static final RegExp _hexPattern = RegExp(r'^[0-9a-f]{4}$');

  @override
  int compareTo(Hlc other) {
    if (millis != other.millis) return millis.compareTo(other.millis);
    if (counter != other.counter) return counter.compareTo(other.counter);
    return node.compareTo(other.node);
  }

  bool operator <(Hlc other) => compareTo(other) < 0;
  bool operator >(Hlc other) => compareTo(other) > 0;
  bool operator <=(Hlc other) => compareTo(other) <= 0;
  bool operator >=(Hlc other) => compareTo(other) >= 0;

  @override
  bool operator ==(Object other) =>
      other is Hlc &&
      other.millis == millis &&
      other.counter == counter &&
      other.node == node;

  @override
  int get hashCode => Object.hash(millis, counter, node);

  @override
  String toString() =>
      '${formatUtcMillis(millis)}-${counter.toRadixString(16).padLeft(4, '0')}'
      '-$node';
}

final RegExp _timePattern =
    RegExp(r'^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}\.\d{3}Z$');

/// Millisekunden seit der Epoche als `yyyy-MM-ddTHH:mm:ss.SSSZ` (UTC).
String formatUtcMillis(int millis) {
  final t = DateTime.fromMillisecondsSinceEpoch(millis, isUtc: true);
  String two(int v) => v.toString().padLeft(2, '0');
  return '${t.year.toString().padLeft(4, '0')}-${two(t.month)}-${two(t.day)}'
      'T${two(t.hour)}:${two(t.minute)}:${two(t.second)}'
      '.${t.millisecond.toString().padLeft(3, '0')}Z';
}

/// Umkehrung von [formatUtcMillis]. Akzeptiert nur genau diese Form und nur
/// gültige Daten.
int parseUtcMillis(String text) {
  if (!_timePattern.hasMatch(text)) {
    throw FormatException('Ungültiger Zeitpunkt', text);
  }
  final millis = DateTime.parse(text).millisecondsSinceEpoch;
  // DateTime.parse akzeptiert z. B. den 30. Februar und rechnet um.
  if (formatUtcMillis(millis) != text) {
    throw FormatException('Ungültiges Datum', text);
  }
  return millis;
}

/// Die Uhr eines Geräts. Erzeugt streng monotone [Hlc]-Zeitstempel.
///
/// Die Wanduhr wird injiziert, damit Tests verstellte, stehende oder
/// rückwärts laufende Uhren simulieren können. Mit [offsetMillis] lässt sich
/// ein gemessener Versatz zur Serverzeit ausgleichen.
final class HlcClock {
  HlcClock(
    this.node, {
    int Function()? wallClock,
    Hlc? last,
    Duration? maxDrift,
  })  : _wallClock = wallClock ?? _systemMillis,
        _last = last != null
            ? Hlc(last.millis, last.counter, node)
            : Hlc.zero(node),
        maxDriftMillis = maxDrift?.inMilliseconds {
    if (node.isEmpty) throw ArgumentError.value(node, 'node');
    if (maxDriftMillis case final m? when m < 0) {
      throw ArgumentError.value(maxDrift, 'maxDrift');
    }
  }

  /// Gerätekennung, die in jeden Zeitstempel eingeht.
  final String node;

  /// Wie weit [observe] die Uhr höchstens vor [nowMillis] ziehen darf.
  /// `null` heißt unbegrenzt.
  final int? maxDriftMillis;

  /// Korrektur der Wanduhr, z. B. der gemessene Versatz zur Serverzeit.
  int offsetMillis = 0;

  final int Function() _wallClock;
  Hlc _last;

  /// Der zuletzt erzeugte oder beobachtete Stand dieser Uhr.
  Hlc get last => _last;

  /// Aktuelle Zeit der Wanduhr in Millisekunden, einschließlich
  /// [offsetMillis].
  int nowMillis() => _wallClock() + offsetMillis;

  /// Erzeugt einen neuen Zeitstempel für ein lokales Ereignis.
  ///
  /// Er ist immer größer als alle bisher erzeugten oder empfangenen.
  Hlc now() {
    final wall = nowMillis();
    if (wall > _last.millis) {
      _last = Hlc(wall, 0, node);
    } else {
      _last = _increment(_last.millis, _last.counter);
    }
    return _last;
  }

  /// Berücksichtigt einen empfangenen Zeitstempel, ohne ein neues Ereignis zu
  /// erzeugen. Danach ist jeder Aufruf von [now] größer als [remote], sofern
  /// [remote] nicht weiter als [maxDriftMillis] in der Zukunft liegt.
  /// Andernfalls rückt die Uhr nur bis `nowMillis() + maxDriftMillis` vor:
  /// Eine vorgehende Uhr auf einem anderen Gerät darf diese Uhr nicht
  /// vorziehen.
  void observe(Hlc remote) {
    var target = remote;
    final limit = maxDriftMillis;
    if (limit != null) {
      final ceiling = nowMillis() + limit;
      if (remote.millis > ceiling) target = Hlc(ceiling, 0, node);
    }
    _advanceTo(target);
  }

  /// Übernimmt einen gespeicherten eigenen Stand (z. B. nach einem Neustart)
  /// ohne Begrenzung.
  void restore(Hlc saved) => _advanceTo(saved);

  /// Setzt die Uhr auf die aktuelle (korrigierte) Zeit zurück, falls sie
  /// weiter als [maxDrift] davor liegt. Gibt zurück, ob zurückgesetzt wurde.
  ///
  /// Das bricht die Monotonie eigener Zeitstempel und ist nur sicher, wenn
  /// die davor erzeugten Zukunftsänderungen ohnehin in Quarantäne landen.
  bool resetIfAhead(Duration maxDrift) {
    final now = nowMillis();
    if (_last.millis <= now + maxDrift.inMilliseconds) return false;
    _last = Hlc(now, 0, node);
    return true;
  }

  void _advanceTo(Hlc target) {
    if (target.millis > _last.millis ||
        (target.millis == _last.millis && target.counter > _last.counter)) {
      _last = Hlc(target.millis, target.counter, node);
    }
  }

  Hlc _increment(int millis, int counter) {
    if (counter < maxHlcCounter) return Hlc(millis, counter + 1, node);
    // Mehr als 65536 Ereignisse in einer Millisekunde: logisch eine
    // Millisekunde weiterrücken statt abzubrechen. Die Ordnung bleibt
    // monoton, die Abweichung zur Wanduhr ist vernachlässigbar.
    return Hlc(millis + 1, 0, node);
  }

  static int _systemMillis() => DateTime.now().millisecondsSinceEpoch;
}
