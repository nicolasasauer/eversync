/// Geräteschlüssel im sicheren Speicher (`docs/PLAN.md`, A1/A2): Ablage,
/// Umzug aus `identity.json`, unterbrochener Umzug, neue Identität nach
/// zurückgespielter Sicherung.
@TestOn('vm')
library;

import 'dart:convert';
import 'dart:io';

import 'package:eversync_flutter/eversync_flutter.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';

/// Ablage im Speicher; kann Schreibvorgänge verschlucken.
final class MemoryVault implements IdentityVault {
  String? value;
  bool dropWrites = false;

  @override
  Future<String?> read() async => value;

  @override
  Future<void> write(String json) async {
    if (!dropWrites) value = json;
  }

  @override
  Future<void> delete() async => value = null;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  setUp(() => dir = Directory.systemTemp.createTempSync('eversync_vault_'));
  tearDown(() => dir.deleteSync(recursive: true));

  final schema = SyncSchema(
    app: 'focus-flow',
    version: 1,
    collections: {
      'sessions': Collection(fields: {'note': const Field.lww()}),
    },
  );

  test(
    'SecureIdentityVault: nur dieses Gerät, keine iCloud, Keystore',
    () async {
      FlutterSecureStorage.setMockInitialValues({});
      final vault = SecureIdentityVault(key: 'eversync:identity:focus-flow');
      expect(await vault.read(), isNull);
      await vault.write('{"x":1}');
      expect(await vault.read(), '{"x":1}');
      await vault.delete();
      expect(await vault.read(), isNull);

      const defaults = SecureIdentityVault.defaultStorage;
      for (final o in [defaults.iOptions, defaults.mOptions]) {
        expect(o.accessibility, KeychainAccessibility.first_unlock_this_device);
        expect(o.synchronizable, isFalse);
      }
      expect(defaults.aOptions.toMap()['resetOnError'], 'true');
    },
  );

  test('neu angelegt und danach dieselbe', () async {
    final vault = MemoryVault();
    final a = await loadOrCreateIdentityIn(vault, name: 'Handy');
    final b = await loadOrCreateIdentityIn(vault, name: 'Handy');
    expect(b.fingerprint, a.fingerprint);
  });

  test('Umzug aus identity.json: gleiche Identität, Datei weg', () async {
    final file = FileIdentityVault('${dir.path}/identity.json');
    final old = DeviceIdentity.generate(name: 'Laptop');
    await file.write(jsonEncode(old.toJson()));
    final vault = MemoryVault();
    final moved = await loadOrCreateIdentityIn(
      vault,
      name: 'Laptop',
      legacy: file,
    );
    expect(moved.fingerprint, old.fingerprint);
    expect(File('${dir.path}/identity.json').existsSync(), isFalse);
    expect(
      (jsonDecode(vault.value!) as Map)['certificate'],
      old.certificatePem,
    );
  });

  test(
    'unterbrochener Umzug (beides da): Ablage gilt, Datei wird entfernt',
    () async {
      final file = FileIdentityVault('${dir.path}/identity.json');
      final id = DeviceIdentity.generate(name: 'Laptop');
      await file.write(jsonEncode(id.toJson()));
      final vault = MemoryVault()..value = jsonEncode(id.toJson());
      final loaded = await loadOrCreateIdentityIn(
        vault,
        name: 'Laptop',
        legacy: file,
      );
      expect(loaded.fingerprint, id.fingerprint);
      expect(File('${dir.path}/identity.json').existsSync(), isFalse);
    },
  );

  test('Ablage verschluckt das Schreiben: Fehler, Datei bleibt', () async {
    final file = FileIdentityVault('${dir.path}/identity.json');
    final id = DeviceIdentity.generate(name: 'Laptop');
    await file.write(jsonEncode(id.toJson()));
    final vault = MemoryVault()..dropWrites = true;
    await expectLater(
      loadOrCreateIdentityIn(vault, name: 'Laptop', legacy: file),
      throwsStateError,
    );
    expect(File('${dir.path}/identity.json').existsSync(), isTrue);
  });

  test('zurückgespielte Sicherung auf anderem Gerät: Schlüssel nicht lesbar, '
      'neue Identität', () async {
    final original = MemoryVault();
    final first = await loadOrCreateIdentityIn(original, name: 'Handy');
    // Keystore/Keychain „nur dieses Gerät“: Auf dem neuen Gerät ist der
    // Eintrag weg bzw. verworfen.
    final restored = MemoryVault();
    final second = await loadOrCreateIdentityIn(restored, name: 'Handy');
    expect(second.fingerprint, isNot(first.fingerprint));
    expect(deviceIdFor(second), isNot(deviceIdFor(first)));
  });

  test(
    'EverSync.open mit Ablage: keine identity.json, Identität bleibt',
    () async {
      final vault = MemoryVault();
      Future<EverSync> open() => EverSync.open(
        schema: schema,
        deviceName: 'Handy',
        directory: '${dir.path}/app',
        observeLifecycle: false,
        startScheduler: false,
        identityVault: vault,
        bindAddress: InternetAddress.loopbackIPv4,
        addresses: (port) async => ['127.0.0.1:$port'],
      );
      final a = await open();
      final fp = a.mesh.identity.fingerprint;
      await a.close();
      expect(File('${dir.path}/app/identity.json').existsSync(), isFalse);
      expect(vault.value, isNotNull);
      final b = await open();
      expect(b.mesh.identity.fingerprint, fp);
      await b.close();
    },
  );
}
