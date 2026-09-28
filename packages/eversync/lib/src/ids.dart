import 'dart:math';

/// Erzeugt weltweit eindeutige, zeitlich sortierbare IDs im ULID-Format:
/// 48 Bit Millisekunden plus 80 Bit Zufall, 26 Zeichen Crockford-Base32.
///
/// Die zeitliche Sortierbarkeit ist nur eine Bequemlichkeit (z. B. für
/// Datenbank-Indizes). Für die Reihenfolge von Änderungen zählt allein die
/// HLC.
final class IdGenerator {
  IdGenerator({Random? random, int Function()? wallClock})
      : _random = random ?? Random.secure(),
        _wallClock = wallClock ?? (() => DateTime.now().millisecondsSinceEpoch);

  final Random _random;
  final int Function() _wallClock;

  static const String _alphabet = '0123456789ABCDEFGHJKMNPQRSTVWXYZ';
  static const int _maxTime = 0xFFFFFFFFFFFF;

  /// Eine neue ID.
  String next() {
    var time = _wallClock().clamp(0, _maxTime);
    final chars = List<String>.filled(26, '0');
    for (var i = 9; i >= 0; i--) {
      chars[i] = _alphabet[time % 32];
      time ~/= 32;
    }
    for (var i = 10; i < 26; i++) {
      chars[i] = _alphabet[_random.nextInt(32)];
    }
    return chars.join();
  }
}
