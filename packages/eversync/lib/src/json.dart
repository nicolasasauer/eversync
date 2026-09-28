import 'dart:convert';

/// Prüft, dass [value] ein JSON-Wert ist, und gibt eine tief unveränderliche
/// Kopie zurück. So kann niemand eine gespeicherte Änderung nachträglich
/// verändern.
Object? freezeJson(Object? value, [String path = r'$']) {
  if (value == null || value is String || value is bool) return value;
  if (value is num) {
    if (value is double && !value.isFinite) {
      throw ArgumentError.value(value, path, 'NaN/Infinity ist kein JSON');
    }
    return value;
  }
  if (value is List) {
    return List<Object?>.unmodifiable([
      for (var i = 0; i < value.length; i++) freezeJson(value[i], '$path[$i]'),
    ]);
  }
  if (value is Map) {
    return Map<String, Object?>.unmodifiable({
      for (final e in value.entries)
        _key(e.key, path): freezeJson(e.value, '$path.${e.key}'),
    });
  }
  throw ArgumentError.value(value, path, 'kein JSON-Wert');
}

/// Wie [freezeJson], aber für ein JSON-Objekt.
Map<String, Object?> freezeJsonMap(Map<String, Object?> value, String path) =>
    freezeJson(value, path)! as Map<String, Object?>;

String _key(Object? key, String path) {
  if (key is String) return key;
  throw ArgumentError.value(key, path, 'Schlüssel muss ein String sein');
}

/// Kanonische JSON-Kodierung mit sortierten Schlüsseln. Zwei inhaltsgleiche
/// Werte ergeben denselben Text.
String canonicalJson(Object? value) => jsonEncode(_sorted(value));

Object? _sorted(Object? value) {
  if (value is Map) {
    final keys = value.keys.cast<String>().toList()..sort();
    return {for (final k in keys) k: _sorted(value[k])};
  }
  if (value is List) return [for (final v in value) _sorted(v)];
  return value;
}
