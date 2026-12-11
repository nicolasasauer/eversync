import 'dart:convert';
import 'dart:io';

import 'package:eversync_device/eversync_device.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

/// Wo der private Schlüssel des Geräts liegt.
///
/// Entschieden 10.12.2026 (`docs/PLAN.md`, A1): im sicheren Speicher des
/// Systems ([SecureIdentityVault]), nur unter Linux als Datei
/// ([FileIdentityVault]), weil dort kein Schlüsselbund-Dienst vorausgesetzt
/// werden soll.
abstract interface class IdentityVault {
  /// Die gespeicherte Identität als JSON, `null` wenn keine (oder keine
  /// lesbare) da ist.
  Future<String?> read();

  /// Speichert die Identität (ersetzt eine vorhandene).
  Future<void> write(String json);

  /// Entfernt sie.
  Future<void> delete();
}

/// Datei, auf Desktop-Systemen nur für den Besitzer lesbar (0600).
/// Geschrieben über eine Zwischendatei, nie halb.
final class FileIdentityVault implements IdentityVault {
  FileIdentityVault(this.path);

  final String path;

  @override
  Future<String?> read() async {
    final f = File(path);
    return f.existsSync() ? f.readAsString() : null;
  }

  @override
  Future<void> write(String json) async {
    final tmp = File('$path.tmp')..writeAsStringSync(json, flush: true);
    if (!Platform.isWindows && !Platform.isAndroid && !Platform.isIOS) {
      Process.runSync('chmod', ['600', tmp.path]);
    }
    tmp.renameSync(path);
  }

  @override
  Future<void> delete() async {
    final f = File(path);
    if (f.existsSync()) f.deleteSync();
  }
}

/// Sicherer Speicher des Systems (`flutter_secure_storage`): Keychain auf
/// iOS und macOS, Keystore auf Android, Anmeldeinformationen unter
/// Windows.
///
/// - Apple: erreichbar nach dem ersten Entsperren, **nur auf diesem Gerät**
///   und nicht über iCloud synchronisiert. Eine auf ein anderes Gerät
///   zurückgespielte Sicherung bringt den Schlüssel nicht mit.
/// - Android: Der Schlüssel liegt im Keystore und wird nie gesichert; nach
///   einer zurückgespielten Sicherung ist der Eintrag nicht lesbar und wird
///   verworfen (`resetOnError`).
///
/// In beiden Fällen bekommt ein wiederhergestelltes oder geklontes Gerät
/// eine **neue** Identität und gilt für die anderen als neues Gerät. Zwei
/// Geräte mit demselben Schlüssel (`docs/PLAN.md`, A2) entstehen so nicht.
final class SecureIdentityVault implements IdentityVault {
  SecureIdentityVault({required this.key, FlutterSecureStorage? storage})
      : _storage = storage ?? defaultStorage;

  /// Die Einstellungen ohne eigenes `storage`.
  static const FlutterSecureStorage defaultStorage = FlutterSecureStorage(
    aOptions: AndroidOptions(resetOnError: true),
    iOptions: IOSOptions(
      accessibility: KeychainAccessibility.first_unlock_this_device,
      synchronizable: false,
    ),
    mOptions: MacOsOptions(
      accessibility: KeychainAccessibility.first_unlock_this_device,
      synchronizable: false,
    ),
  );

  /// Schlüssel im sicheren Speicher, z. B. `eversync:identity:<app>`.
  final String key;
  final FlutterSecureStorage _storage;

  @override
  Future<String?> read() => _storage.read(key: key);

  @override
  Future<void> write(String json) => _storage.write(key: key, value: json);

  @override
  Future<void> delete() => _storage.delete(key: key);
}

/// Lädt die Identität aus [vault] oder legt eine neue an.
///
/// [legacy]: ältere Ablage (z. B. `identity.json` vor dem Umzug in den
/// sicheren Speicher). Ist [vault] leer und [legacy] gefüllt, zieht die
/// Identität um: in [vault] schreiben, zurücklesen und vergleichen, erst
/// dann [legacy] löschen. Bricht das dazwischen ab, wird beim nächsten
/// Start nur noch aufgeräumt; die Identität bleibt dieselbe.
///
/// Wirft [FormatException], wenn die gespeicherte Identität kaputt ist.
Future<DeviceIdentity> loadOrCreateIdentityIn(
  IdentityVault vault, {
  required String name,
  IdentityVault? legacy,
}) async {
  DeviceIdentity parse(String text) {
    final json = jsonDecode(text);
    if (json is! Map<String, Object?>) {
      throw const FormatException('Identität ungültig');
    }
    return DeviceIdentity.fromJson(json);
  }

  final stored = await vault.read();
  if (stored != null) {
    if (legacy != null && await legacy.read() != null) {
      await legacy.delete(); // Rest eines unterbrochenen Umzugs
    }
    return parse(stored);
  }
  final old = legacy == null ? null : await legacy.read();
  if (old != null) {
    final identity = parse(old);
    await vault.write(old);
    if (await vault.read() != old) {
      throw StateError('Identität ließ sich nicht sicher ablegen');
    }
    await legacy!.delete();
    return identity;
  }
  final identity = DeviceIdentity.generate(name: name);
  await vault.write(jsonEncode(identity.toJson()));
  return identity;
}
