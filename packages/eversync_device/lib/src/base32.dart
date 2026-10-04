/// Crockford-Base32: 0-9 und A-Z ohne I, L, O, U. Beim Lesen werden
/// Kleinbuchstaben, `I`/`L` (als 1) und `O` (als 0) toleriert, Bindestriche
/// und Leerzeichen ignoriert.
library;

const String _alphabet = '0123456789ABCDEFGHJKMNPQRSTVWXYZ';

/// Kodiert Bytes (5 Bit pro Zeichen, am Ende mit Nullbits aufgefüllt).
String base32Encode(List<int> bytes) {
  final out = StringBuffer();
  var buffer = 0;
  var bits = 0;
  for (final b in bytes) {
    buffer = (buffer << 8) | (b & 0xff);
    bits += 8;
    while (bits >= 5) {
      bits -= 5;
      out.write(_alphabet[(buffer >> bits) & 31]);
    }
    buffer &= (1 << bits) - 1;
  }
  if (bits > 0) out.write(_alphabet[(buffer << (5 - bits)) & 31]);
  return out.toString();
}

/// Bringt eine Eingabe in die kanonische Form (Großbuchstaben, ohne
/// Trennzeichen, Verwechsler ersetzt). Wirft [FormatException] bei
/// ungültigen Zeichen.
String base32Normalize(String input) {
  final out = StringBuffer();
  for (final rune in input.toUpperCase().runes) {
    var c = String.fromCharCode(rune);
    if (c == '-' || c == ' ') continue;
    if (c == 'I' || c == 'L') c = '1';
    if (c == 'O') c = '0';
    if (!_alphabet.contains(c)) {
      throw FormatException('Ungültiges Zeichen im Code', input);
    }
    out.write(c);
  }
  return out.toString();
}
