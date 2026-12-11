/// Begrenzung der Anfragen je Schlüssel (Gerät oder IP-Adresse) nach dem
/// Token-Bucket-Verfahren: [burst] Anfragen sofort, danach [perMinute]
/// je Minute. Die Uhr ist monoton ([Stopwatch]), eine verstellte Wanduhr
/// ändert nichts.
final class RateLimiter {
  RateLimiter(
      {required this.perMinute, required this.burst, int Function()? clock})
      : _clock = clock ?? _monotonic {
    if (perMinute < 1) throw ArgumentError.value(perMinute, 'perMinute');
    if (burst < 1) throw ArgumentError.value(burst, 'burst');
  }

  final int perMinute;
  final int burst;
  final int Function() _clock;
  final Map<String, ({double tokens, int at})> _buckets = {};

  static final Stopwatch _watch = Stopwatch()..start();
  static int _monotonic() => _watch.elapsedMilliseconds;

  /// Höchstzahl gemerkter Schlüssel; volle Eimer werden dann verworfen.
  static const int maxKeys = 10000;

  /// `null`, wenn die Anfrage erlaubt ist (und verbucht wird), sonst die
  /// Wartezeit bis zur nächsten erlaubten Anfrage.
  Duration? check(String key) {
    final now = _clock();
    final b = _buckets[key];
    var tokens = b == null
        ? burst.toDouble()
        : (b.tokens + (now - b.at) * perMinute / 60000)
            .clamp(0, burst)
            .toDouble();
    if (tokens >= 1) {
      tokens -= 1;
      _buckets[key] = (tokens: tokens, at: now);
      if (_buckets.length > maxKeys) _prune(now);
      return null;
    }
    _buckets[key] = (tokens: tokens, at: now);
    final waitMs = ((1 - tokens) * 60000 / perMinute).ceil();
    return Duration(milliseconds: waitMs);
  }

  void _prune(int now) {
    _buckets.removeWhere(
        (_, b) => b.tokens + (now - b.at) * perMinute / 60000 >= burst);
  }
}
