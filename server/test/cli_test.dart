/// Kommandozeile, Datenverzeichnis, Admin-Passwort.
@TestOn('vm')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:eversync_server/eversync_server.dart';
import 'package:test/test.dart';

import 'support/harness.dart';

void main() {
  late Directory dir;
  setUp(() => dir = tempDir());
  tearDown(() => dir.deleteSync(recursive: true));

  group('AdminPassword', () {
    test('beim ersten Start erzeugt und einmal ausgegeben', () {
      final path = '${dir.path}/admin.json';
      final announced = <String>[];
      final first = AdminPassword.loadOrCreate(path,
          announce: announced.add, iterations: 1000);
      expect(announced, hasLength(1));
      expect(
          announced.single, matches(RegExp(r'^[0-9A-Z]{4}(-[0-9A-Z]{4}){3}$')));
      expect(first.verify(announced.single), isTrue);
      expect(first.verify('falsch'), isFalse);
      // Das Passwort steht nicht in der Datei.
      expect(File(path).readAsStringSync(), isNot(contains(announced.single)));

      final again = AdminPassword.loadOrCreate(path,
          announce: announced.add, iterations: 1000);
      expect(announced, hasLength(1));
      expect(again.verify(announced.single), isTrue);
    }, testOn: '!windows');

    test('nur für den Besitzer lesbar', () {
      final path = '${dir.path}/admin.json';
      AdminPassword.loadOrCreate(path, announce: (_) {}, iterations: 1000);
      final mode = File(path).statSync().mode & 0x1ff;
      expect(mode, 0x180, reason: mode.toRadixString(8)); // 0600
    }, testOn: '!windows');

    test('zurücksetzen, ändern, kaputte Datei', () {
      final path = '${dir.path}/admin.json';
      final a =
          AdminPassword.loadOrCreate(path, announce: (_) {}, iterations: 1000);
      expect(() => a.change('kurz'), throwsArgumentError);
      a.change('ein-langes-passwort');
      expect(a.verify('ein-langes-passwort'), isTrue);
      final fresh = AdminPassword.reset(path, iterations: 1000);
      expect(AdminPassword.loadOrCreate(path, announce: (_) {}).verify(fresh),
          isTrue);
      File(path).writeAsStringSync('{"v":2}');
      expect(() => AdminPassword.loadOrCreate(path, announce: (_) {}),
          throwsFormatException);
    });
  });

  group('runCli', () {
    test('Start, Neustart mit derselben Identität, Beenden', () async {
      Future<List<String>> run() async {
        final log = <String>[];
        final stop = Completer<void>();
        final done = runCli([
          '--data',
          dir.path,
          '--port',
          '0',
          '--admin-port',
          '0',
          '--bind',
          '127.0.0.1',
          '--name',
          'Test-Pi',
          '--address',
          '127.0.0.1:1234',
        ], log: log.add, stop: stop.future);
        while (!log.any((l) => l.startsWith('Fingerabdruck'))) {
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }
        stop.complete();
        expect(await done, 0);
        return log;
      }

      final first = await run();
      expect(
          first.where((l) => l.contains('Neues Admin-Passwort')), hasLength(1));
      expect(first, contains('Adressen: 127.0.0.1:1234'));
      final fp = first.firstWhere((l) => l.startsWith('Fingerabdruck'));
      expect(File('${dir.path}/relay.db').existsSync(), isTrue);

      final second = await run();
      expect(second.where((l) => l.contains('Admin-Passwort')), isEmpty);
      expect(second.firstWhere((l) => l.startsWith('Fingerabdruck')), fp);
      final identity =
          jsonDecode(File('${dir.path}/identity.json').readAsStringSync())
              as Map;
      expect(identity.keys, containsAll(['certificate', 'privateKey']));
    });

    test('reset-admin-password, Hilfe, Fehler', () async {
      final log = <String>[];
      expect(
          await runCli(['--data', dir.path, 'reset-admin-password'],
              log: log.add),
          0);
      final password = log.first.split(': ').last;
      expect(
          AdminPassword.loadOrCreate('${dir.path}/admin.json', announce: (_) {})
              .verify(password),
          isTrue);
      expect(await runCli(['--help'], log: log.add), 0);
      expect(log.last, contains('reset-admin-password'));
      expect(await runCli(['unsinn'], log: log.add), 64);
      expect(await runCli(['--port', 'x'], log: log.add), 64);
      expect(await runCli(['--gibtsnicht'], log: log.add), 64);
    });
  });

  test('QR-Code als SVG ohne Skripte', () {
    final svg = qrSvg('eversync://pair?v=1&fp=ABC&s=DEF');
    expect(svg, startsWith('<svg'));
    expect(svg, isNot(contains('script')));
    expect(svg, contains('<path d="M'));
  });

  test('Namensräume', () {
    expect(isValidNamespace('studiplan/bachelor'), isTrue);
    expect(isValidNamespace(''), isFalse);
    expect(isValidNamespace(' x'), isFalse);
    expect(isValidNamespace('a\nb'), isFalse);
    expect(isValidNamespace('x' * (maxNamespaceLength + 1)), isFalse);
  });
}
