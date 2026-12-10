/// Laufende Sicherung, `backup` und `restore`.
@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';

import 'package:eversync_device/eversync_device.dart';
import 'package:eversync_server/eversync_server.dart';
import 'package:eversync_sqlite/eversync_sqlite.dart';
import 'package:test/test.dart';

import 'support/harness.dart';

void main() {
  late Directory dir;
  String path(String name) => '${dir.path}/$name';

  setUp(() => dir = tempDir());
  tearDown(() => dir.deleteSync(recursive: true));

  /// Ein Datenverzeichnis mit Relay-Datenbank und Schlüsseldateien.
  SqliteRelayStore dataDir() {
    Directory(path('data')).createSync();
    loadOrCreateIdentity(path('data/identity.json'), name: 'pi');
    AdminPassword.loadOrCreate(path('data/admin.json'),
        announce: (_) {}, iterations: 1000);
    return SqliteRelayStore.open(path('data/relay.db'));
  }

  int mode(String p) => FileStat.statSync(p).mode & 0x1ff;

  group('writeBackup', () {
    test('vollständig, geprüft, nur für den Besitzer lesbar', () async {
      final store = dataDir();
      addTearDown(store.close);
      final backup = await writeBackup(
          store: store, dataDir: path('data'), backupDir: path('backups'));
      expect(File('$backup/relay.db').existsSync(), isTrue);
      expect(File('$backup/identity.json').readAsStringSync(),
          File(path('data/identity.json')).readAsStringSync());
      expect(File('$backup/admin.json').existsSync(), isTrue);
      expect(SqliteRelayStore.verifyBackup('$backup/relay.db'), 0);
      if (!Platform.isWindows) {
        expect(mode(path('backups')), 0x1c0); // 0700
        expect(mode(backup), 0x1c0);
        expect(mode('$backup/identity.json'), 0x180); // 0600
        expect(mode('$backup/relay.db'), 0x180);
      }
    });

    test('Aufräumen: die neuesten bleiben, halbe verschwinden', () async {
      final store = dataDir();
      addTearDown(store.close);
      final base = DateTime.utc(2026, 10, 1, 3);
      for (var i = 0; i < 5; i++) {
        await writeBackup(
            store: store,
            dataDir: path('data'),
            backupDir: path('backups'),
            now: base.add(Duration(days: i)));
      }
      Directory(path('backups/.tmp-eversync-x')).createSync();
      final removed = pruneBackups(path('backups'), keep: 3);
      expect(removed, hasLength(2));
      final left = listBackups(path('backups'));
      expect([for (final d in left) backupTime(d)!.day], [3, 4, 5]);
      expect(Directory(path('backups/.tmp-eversync-x')).existsSync(), isFalse);
    });
  });

  group('BackupSchedule', () {
    test('sichert, wenn fällig, sonst nicht; Fehler nur im Log', () async {
      final store = dataDir();
      addTearDown(store.close);
      var now = DateTime.utc(2026, 10, 11, 12);
      final log = <String>[];
      BackupSchedule schedule(String backupDir) => BackupSchedule(
            config: BackupConfig(
                dir: backupDir, interval: const Duration(hours: 24), keep: 2),
            store: store,
            dataDir: path('data'),
            log: log.add,
            now: () => now,
          );

      final s = schedule(path('backups'));
      await s.check();
      expect(listBackups(path('backups')), hasLength(1));
      now = now.add(const Duration(hours: 23));
      await s.check();
      expect(listBackups(path('backups')), hasLength(1));
      for (var i = 0; i < 3; i++) {
        now = now.add(const Duration(hours: 25));
        await s.check();
      }
      expect(listBackups(path('backups')), hasLength(2));
      expect(log.where((l) => l.startsWith('Sicherung geschrieben')),
          hasLength(4));

      // Ziel nicht beschreibbar (eine Datei statt eines Verzeichnisses).
      File(path('kein-verzeichnis')).writeAsStringSync('x');
      await schedule(path('kein-verzeichnis')).check();
      expect(log.last, startsWith('Sicherung fehlgeschlagen'));
    });

    test('Ziel nicht lesbar: Fehler nur im Log, kein Absturz', () async {
      // Vorher warf das Auflisten außerhalb von try; `start()` ruft check()
      // ohne await auf, der Fehler hätte den Server beendet. Als root lässt
      // sich ein unlesbares Verzeichnis nicht herstellen, daher die
      // Auflistung über den Parameter `list`.
      final store = dataDir();
      addTearDown(store.close);
      final log = <String>[];
      final s = BackupSchedule(
        config: BackupConfig(dir: path('backups')),
        store: store,
        dataDir: path('data'),
        log: log.add,
        list: (dir) => throw FileSystemException('Directory listing failed',
            dir, const OSError('Permission denied', 13)),
      );
      await s.check();
      expect(log.single, startsWith('Sicherung fehlgeschlagen'));
    });

    test('Uhr lief vor: danach weiter täglich, Vordatiertes geht zuerst',
        () async {
      final store = dataDir();
      addTearDown(store.close);
      final log = <String>[];
      var now = DateTime.utc(2030, 1, 1);
      final s = BackupSchedule(
        config: BackupConfig(dir: path('backups'), keep: 2),
        store: store,
        dataDir: path('data'),
        log: log.add,
        now: () => now,
      );
      await s.check(); // mit falscher Uhr: eversync-2030…
      now = DateTime.utc(2026, 10, 11, 12); // Uhr korrigiert
      await s.check();
      expect(
          [for (final d in listBackups(path('backups'))) backupTime(d)!.year],
          containsAll([2026, 2030]));
      now = now.add(const Duration(hours: 25));
      await s.check();
      // keep: 2 → die vordatierte (in Wahrheit älteste) ist weg, die beiden
      // echten bleiben.
      expect([for (final d in listBackups(path('backups'))) backupTime(d)],
          [DateTime.utc(2026, 10, 11, 12), DateTime.utc(2026, 10, 12, 13)]);
      expect(log.where((l) => l.startsWith('Sicherung geschrieben')),
          hasLength(3));
    });

    test('Uhr springt zurück: eine neue Sicherung, nicht bei jeder Prüfung',
        () async {
      final store = dataDir();
      addTearDown(store.close);
      var now = DateTime.utc(2026, 10, 11, 12);
      final s = BackupSchedule(
        config: BackupConfig(dir: path('backups')),
        store: store,
        dataDir: path('data'),
        log: (_) {},
        now: () => now,
      );
      await s.check();
      now = DateTime.utc(2026, 10, 1); // zehn Tage zurück
      await s.check(); // die vom 11. gilt als vordatiert: fällig
      for (var i = 0; i < 5; i++) {
        now = now.add(const Duration(hours: 1));
        await s.check();
      }
      expect(listBackups(path('backups')), hasLength(2));
    });
  });

  test('pruneBackups: leeres oder fehlendes Verzeichnis', () {
    Directory(path('leer')).createSync();
    expect(pruneBackups(path('leer'), keep: 3), isEmpty);
    expect(pruneBackups(path('fehlt'), keep: 3), isEmpty);
  });

  group('Ende zu Ende', () {
    late int port;
    final nodes = <Node>[];
    RunningServer? server;

    setUp(() async {
      final socket = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      port = socket.port;
      await socket.close();
    });

    tearDown(() async {
      for (final n in nodes) {
        await n.close();
      }
      nodes.clear();
      await server?.close();
      server = null;
    });

    Future<RunningServer> start() async => server = await startServer(
          ServerConfig(
            dataDir: path('data'),
            port: port,
            adminPort: 0,
            bindAddress: '127.0.0.1',
            name: 'Test-Pi',
            addresses: ['127.0.0.1:$port'],
            backupInterval: null,
          ),
          log: (_) {},
        );

    Future<Node> node(String name) async {
      final n = await Node.start(name);
      nodes.add(n);
      return n;
    }

    Future<void> pair(Node n) async {
      final invitation = await server!.relay.invite();
      await n.mesh.pair(PairingTarget.fromUri(invitation.uri));
    }

    test(
        'Sicherung im Betrieb, Ausfall, restore: nichts verloren, '
        'ohne neue Kopplung', () async {
      await start();
      final laptop = await node('laptop');
      await pair(laptop);
      await laptop.replica.set('lectures', 'l1', {'name': 'Analysis'});
      expect((await laptop.mesh.syncRound()).route, MeshRoute.relay);

      // Sicherung über die Kommandozeile neben dem laufenden Server.
      final log = <String>[];
      expect(
          await runCli([
            'backup',
            '--data',
            path('data'),
            '--backup-dir',
            path('backups'),
          ], log: log.add),
          0,
          reason: log.join('\n'));
      final backup = listBackups(path('backups')).single.path;

      // Danach bestätigt, also nicht mehr in der Outbox des Laptops.
      await laptop.replica.set('lectures', 'l2', {'name': 'Lineare Algebra'});
      await laptop.mesh.syncRound();
      expect(await laptop.replica.pending(), isEmpty);
      final fingerprint = server!.relay.identity.fingerprint;

      // Die Datenbank ist hin; die Sicherung wird zurückgespielt.
      await server!.close();
      server = null;
      expect(
          await runCli(['restore', backup, '--data', path('data')],
              log: log.add),
          0,
          reason: log.join('\n'));
      await start();
      expect(server!.relay.identity.fingerprint, fingerprint);

      // Der Laptop erkennt das Relay wieder (gleicher Schlüssel) und lädt
      // hoch, was der Sicherung fehlt.
      final round = await laptop.mesh.syncRound();
      expect(round.route, MeshRoute.relay);
      expect(round.ok, isTrue);

      // Ein neues Gerät bekommt alles vom Relay.
      final handy = await node('handy');
      await pair(handy);
      await handy.mesh.syncRound();
      expect(await handy.lecture('l1'), {'name': 'Analysis'});
      expect(await handy.lecture('l2'), {'name': 'Lineare Algebra'});
    });

    test('restore neben einem laufenden Server wird abgelehnt', () async {
      await start();
      // Eigener Prozess: Dateisperren gelten zwischen Prozessen.
      final result = await Process.run(Platform.resolvedExecutable, [
        'run',
        'bin/eversync_server.dart',
        'restore',
        path('kopie'),
        '--data',
        path('data'),
      ]);
      expect(result.exitCode, 1, reason: '${result.stdout}${result.stderr}');
      expect('${result.stdout}', contains('läuft bereits'));
    }, testOn: '!windows');
  });
}
