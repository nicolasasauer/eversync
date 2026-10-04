import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:eversync_device/eversync_device.dart' show DeviceIdentity;
import 'package:pointycastle/export.dart';

/// Kürzeste erlaubte Länge eines selbst gewählten Passworts.
const int minPasswordLength = 10;

/// Das Admin-Passwort der Weboberfläche, gehasht gespeichert (PBKDF2 mit
/// HMAC-SHA-256 und zufälligem Salz). Das Passwort selbst steht nirgends.
final class AdminPassword {
  AdminPassword._(this._file, this._salt, this._iterations, this._hash);

  /// Standard-Rundenzahl. Ein Kompromiss für den Pi: Das erzeugte Passwort
  /// hat ohnehin 80 Bit Zufall.
  static const int defaultIterations = 25000;

  /// Lädt das Passwort aus [path] oder erzeugt beim ersten Start ein neues.
  /// Ein neues Passwort wird über [announce] einmal ausgegeben.
  static AdminPassword loadOrCreate(String path,
      {required void Function(String password) announce,
      int iterations = defaultIterations,
      Random? random}) {
    final file = File(path);
    if (file.existsSync()) return _load(file);
    final password = generatePassword(random);
    final admin = _create(file, password, iterations, random);
    announce(password);
    return admin;
  }

  /// Setzt ein neues, zufälliges Passwort (z. B. vergessen) und gibt es
  /// zurück.
  static String reset(String path,
      {int iterations = defaultIterations, Random? random}) {
    final password = generatePassword(random);
    _create(File(path), password, iterations, random);
    return password;
  }

  /// 16 Zeichen Crockford-Base32 in Vierergruppen (80 Bit).
  static String generatePassword([Random? random]) {
    const alphabet = '0123456789ABCDEFGHJKMNPQRSTVWXYZ';
    final r = random ?? Random.secure();
    final chars = [for (var i = 0; i < 16; i++) alphabet[r.nextInt(32)]];
    return [
      for (var i = 0; i < 16; i += 4) chars.sublist(i, i + 4).join(),
    ].join('-');
  }

  final File _file;
  Uint8List _salt;
  int _iterations;
  Uint8List _hash;

  /// Prüft [password] in konstanter Zeit.
  bool verify(String password) {
    final candidate = _derive(password, _salt, _iterations);
    if (candidate.length != _hash.length) return false;
    var diff = 0;
    for (var i = 0; i < candidate.length; i++) {
      diff |= candidate[i] ^ _hash[i];
    }
    return diff == 0;
  }

  /// Ändert das Passwort. Wirft [ArgumentError], wenn es zu kurz ist.
  void change(String password, {Random? random}) {
    if (password.length < minPasswordLength) {
      throw ArgumentError.value(
          '***', 'password', 'mindestens $minPasswordLength Zeichen');
    }
    final fresh = _create(_file, password, defaultIterations, random);
    _salt = fresh._salt;
    _iterations = fresh._iterations;
    _hash = fresh._hash;
  }

  static AdminPassword _load(File file) {
    final json = jsonDecode(file.readAsStringSync());
    if (json is! Map<String, Object?> ||
        json['v'] != 1 ||
        json['salt'] is! String ||
        json['iterations'] is! int ||
        json['hash'] is! String) {
      throw FormatException('Admin-Passwortdatei ungültig', file.path);
    }
    return AdminPassword._(
      file,
      base64Decode(json['salt']! as String),
      json['iterations']! as int,
      base64Decode(json['hash']! as String),
    );
  }

  static AdminPassword _create(
      File file, String password, int iterations, Random? random) {
    final r = random ?? Random.secure();
    final salt =
        Uint8List.fromList([for (var i = 0; i < 16; i++) r.nextInt(256)]);
    final hash = _derive(password, salt, iterations);
    writePrivateFile(
        file,
        jsonEncode({
          'v': 1,
          'salt': base64Encode(salt),
          'iterations': iterations,
          'hash': base64Encode(hash),
        }));
    return AdminPassword._(file, salt, iterations, hash);
  }

  static Uint8List _derive(String password, Uint8List salt, int iterations) {
    final kdf = PBKDF2KeyDerivator(HMac(SHA256Digest(), 64))
      ..init(Pbkdf2Parameters(salt, iterations, 32));
    return kdf.process(Uint8List.fromList(utf8.encode(password)));
  }
}

/// Schreibt eine Datei, die nur der Besitzer lesen darf (Schlüssel,
/// Passwort-Hash). Erst in eine temporäre Datei, dann umbenennen: Ein
/// Absturz hinterlässt nie eine halbe Datei.
void writePrivateFile(File file, String content) {
  final tmp = File('${file.path}.tmp');
  tmp.writeAsStringSync(content, flush: true);
  if (!Platform.isWindows) {
    Process.runSync('chmod', ['600', tmp.path]);
  }
  tmp.renameSync(file.path);
}

/// Lädt die Identität des Relays aus [path] oder erzeugt beim ersten Start
/// eine neue.
DeviceIdentity loadOrCreateIdentity(String path, {required String name}) {
  final file = File(path);
  if (file.existsSync()) {
    final json = jsonDecode(file.readAsStringSync());
    if (json is! Map<String, Object?>) {
      throw FormatException('Identitätsdatei ungültig', path);
    }
    return DeviceIdentity.fromJson(json);
  }
  final identity = DeviceIdentity.generate(name: name);
  writePrivateFile(file, jsonEncode(identity.toJson()));
  return identity;
}
