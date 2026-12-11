import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:qr/qr.dart';

import 'relay_server.dart';

/// Pfad des Steuer-Sockets im Datenverzeichnis. Er liegt in einem eigenen
/// Verzeichnis mit 0700, damit zwischen dem Anlegen und dem Setzen der
/// Rechte niemand anderes verbinden kann.
String controlSocketPath(String dataDir) => '$dataDir/run/control.sock';

/// Ob diese Plattform den Steuer-Socket kann (Unix-Domain-Sockets).
bool get controlSocketSupported => !Platform.isWindows;

/// Steuerung des laufenden Servers über einen Unix-Socket im
/// Datenverzeichnis, z. B. `eversync-server invite` neben dem laufenden
/// Server (im Container mit `docker exec`). Wer den Socket öffnen darf, darf
/// auch die Dateien des Relays lesen; mehr Rechte gibt er nicht.
///
/// Protokoll: eine Zeile JSON hin (`{"cmd": "invite"}`), eine Zeile JSON
/// zurück.
final class ControlServer {
  ControlServer._(this._socket, this.path);

  /// Startet den Socket. Ein liegen gebliebener Socket (nach einem Absturz)
  /// wird ersetzt; das ist sicher, weil der Aufrufer die Sperre
  /// `relay.lock` hält.
  static Future<ControlServer> start({
    required String dataDir,
    required RelayServer relay,
  }) async {
    final path = controlSocketPath(dataDir);
    final dir = Directory('$dataDir/run')..createSync(recursive: true);
    Process.runSync('chmod', ['700', dir.path]);
    final stale = File(path);
    if (FileSystemEntity.typeSync(path, followLinks: false) !=
        FileSystemEntityType.notFound) {
      stale.deleteSync();
    }
    final socket = await ServerSocket.bind(
        InternetAddress(path, type: InternetAddressType.unix), 0);
    final server = ControlServer._(socket, path);
    socket.listen((client) => unawaited(server._handle(client, relay)));
    return server;
  }

  final ServerSocket _socket;
  final String path;

  Future<void> _handle(Socket client, RelayServer relay) async {
    try {
      final line = await utf8.decoder
          .bind(client)
          .transform(const LineSplitter())
          .first
          .timeout(const Duration(seconds: 5));
      final request = jsonDecode(line);
      final Map<String, Object?> response;
      if (request is Map && request['cmd'] == 'invite') {
        final minutes = request['minutes'];
        final invitation = await relay.invite(
            validFor: Duration(
                minutes: minutes is int && minutes > 0 && minutes <= 60
                    ? minutes
                    : 5));
        response = {
          'uri': invitation.uri.toString(),
          'code': invitation.code,
          'expiresAt': invitation.expiresAt,
          'name': invitation.name,
          'addresses': invitation.addresses,
        };
      } else {
        response = {'error': 'unbekannter Befehl'};
      }
      client.writeln(jsonEncode(response));
    } catch (e) {
      client.writeln(jsonEncode({'error': '$e'}));
    } finally {
      await client.flush().catchError((Object _) {});
      await client.close().catchError((Object _) {});
    }
  }

  Future<void> close() async {
    await _socket.close();
    final f = File(path);
    if (FileSystemEntity.typeSync(path, followLinks: false) !=
        FileSystemEntityType.notFound) {
      f.deleteSync();
    }
  }
}

/// Fragt den laufenden Server über den Steuer-Socket in [dataDir] nach
/// einer Einladung. Wirft [StateError], wenn kein Server läuft.
Future<Map<String, Object?>> requestInvitation(String dataDir,
    {int minutes = 5}) async {
  final path = controlSocketPath(dataDir);
  final Socket socket;
  try {
    socket = await Socket.connect(
            InternetAddress(path, type: InternetAddressType.unix), 0)
        .timeout(const Duration(seconds: 5));
  } on Object {
    throw StateError('Kein laufender eversync-server in $dataDir '
        '(Steuer-Socket $path nicht erreichbar).');
  }
  try {
    socket.writeln(jsonEncode({'cmd': 'invite', 'minutes': minutes}));
    await socket.flush();
    final line = await utf8.decoder
        .bind(socket)
        .transform(const LineSplitter())
        .first
        .timeout(const Duration(seconds: 10));
    final json = jsonDecode(line);
    if (json is! Map<String, Object?>) {
      throw StateError('Ungültige Antwort des Servers');
    }
    final error = json['error'];
    if (error != null) throw StateError('Server: $error');
    return json;
  } finally {
    socket.destroy();
  }
}

/// [data] als QR-Code für das Terminal: zwei Modulzeilen je Textzeile mit
/// Halbblöcken, Ruhezone 2 Module. Mit [ansi] (Standard) werden Vorder- und
/// Hintergrund fest auf Schwarz und Weiß gesetzt, damit der Code auch in
/// hellen Terminals richtig herum erscheint.
String qrTerminal(String data, {bool ansi = true}) {
  final image = QrImage(
      QrCode.fromData(data: data, errorCorrectLevel: QrErrorCorrectLevel.M));
  const quiet = 2;
  final n = image.moduleCount;
  bool dark(int row, int col) =>
      row >= 0 && col >= 0 && row < n && col < n && image.isDark(row, col);
  final out = StringBuffer();
  for (var row = -quiet; row < n + quiet; row += 2) {
    if (ansi) out.write('\x1b[30;107m'); // schwarz auf hellweiß
    for (var col = -quiet; col < n + quiet; col++) {
      final top = dark(row, col);
      final bottom = dark(row + 1, col);
      out.write(top && bottom
          ? '█'
          : top
              ? '▀'
              : bottom
                  ? '▄'
                  : ' ');
    }
    if (ansi) out.write('\x1b[0m');
    out.writeln();
  }
  return out.toString();
}
