/// `eversync-server invite`: Einladung vom laufenden Server über den
/// Steuer-Socket, QR-Code im Terminal, Kopplung mit dem ausgegebenen Code.
@TestOn('vm && !windows')
library;

import 'dart:io';

import 'package:eversync_device/eversync_device.dart';
import 'package:eversync_server/eversync_server.dart';
import 'package:qr/qr.dart';
import 'package:test/test.dart';

import 'support/harness.dart';

void main() {
  late Directory dir;
  String path(String name) => '${dir.path}/$name';
  RunningServer? server;
  final nodes = <Node>[];

  setUp(() => dir = tempDir());
  tearDown(() async {
    for (final n in nodes) {
      await n.mesh.close();
    }
    nodes.clear();
    await server?.close();
    server = null;
    dir.deleteSync(recursive: true);
  });

  Future<int> freePort() async {
    final s = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final port = s.port;
    await s.close();
    return port;
  }

  Future<RunningServer> start() async {
    final port = await freePort();
    return server = await startServer(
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
  }

  test('QR-Code und Code im Terminal; das Gerät koppelt mit dem Code',
      () async {
    await start();
    final log = <String>[];
    expect(await runCli(['--data', path('data'), 'invite'], log: log.add), 0);
    final code = log.map((l) => l.trim()).firstWhere(
        (l) => RegExp(r'^[0-9A-Z]{4}(-[0-9A-Z]{4}){3}$').hasMatch(l));
    expect(log.first, contains('▀'));
    expect(log, contains('Adressen: 127.0.0.1:${server!.relay.port}'));

    final handy = await Node.start('handy');
    nodes.add(handy);
    await handy.mesh.pair(PairingTarget.fromCode(code,
        addresses: ['127.0.0.1:${server!.relay.port}']));
    expect({
      for (final d in await server!.relay.membership.devices(bachelor)) d.name
    }, containsAll(['handy', 'Test-Pi']));

    // Einmal genutzt: derselbe Code geht nicht noch einmal.
    final tablet = await Node.start('tablet');
    nodes.add(tablet);
    await expectLater(
        tablet.mesh.pair(PairingTarget.fromCode(code,
            addresses: ['127.0.0.1:${server!.relay.port}'])),
        throwsA(isA<Exception>()));
  });

  test('Steuer-Socket nur für den Besitzer, nach dem Beenden weg', () async {
    await start();
    expect(FileStat.statSync(path('data/run')).mode & 0x1ff, 0x1c0); // 0700
    expect(File(controlSocketPath(path('data'))).statSync().type,
        FileSystemEntityType.unixDomainSock);
    await server!.close();
    server = null;
    expect(
        FileSystemEntity.typeSync(controlSocketPath(path('data')),
            followLinks: false),
        FileSystemEntityType.notFound);
  });

  test('liegen gebliebener Socket nach Absturz wird ersetzt', () async {
    Directory(path('data/run')).createSync(recursive: true);
    File(controlSocketPath(path('data'))).writeAsStringSync('alt');
    await start();
    expect((await requestInvitation(path('data')))['code'], isA<String>());
  });

  test('ohne laufenden Server: verständlicher Fehler, Exit 1', () async {
    final log = <String>[];
    expect(await runCli(['--data', path('data'), 'invite'], log: log.add), 1);
    expect(log.single, contains('Kein laufender eversync-server'));
  });

  test('Terminal-QR enthält genau die Module des QR-Codes', () {
    const data = 'eversync://pair?v=1&fp=ABC&s=K7Q2X9';
    final text = qrTerminal(data, ansi: false);
    final lines = text.split('\n')..removeLast();
    final image = QrImage(
        QrCode.fromData(data: data, errorCorrectLevel: QrErrorCorrectLevel.M));
    final n = image.moduleCount;
    const quiet = 2;
    expect(lines.map((l) => l.runes.length).toSet(), {n + 2 * quiet});
    // Aus den Halbblöcken die Module zurückgewinnen.
    for (var r = -quiet; r < n + quiet; r++) {
      for (var c = -quiet; c < n + quiet; c++) {
        final ch = String.fromCharCode(
            lines[(r + quiet) ~/ 2].runes.elementAt(c + quiet));
        final top = (r + quiet).isEven;
        final darkHere =
            top ? (ch == '█' || ch == '▀') : (ch == '█' || ch == '▄');
        final expected =
            r >= 0 && c >= 0 && r < n && c < n && image.isDark(r, c);
        expect(darkHere, expected, reason: 'Modul $r/$c');
      }
    }
    expect(qrTerminal(data), startsWith('\x1b[30;107m'));
  });
}
