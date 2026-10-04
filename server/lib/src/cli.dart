import 'dart:async';
import 'dart:ffi';
import 'dart:io';

import 'package:args/args.dart';
import 'package:eversync_sqlite/eversync_sqlite.dart';
import 'package:sqlite3/open.dart';

import 'admin.dart';
import 'admin_password.dart';
import 'relay_server.dart';

/// Ein laufendes `eversync-server`: Relay und Weboberfläche.
final class RunningServer {
  RunningServer._(this.relay, this.admin, this._store);

  final RelayServer relay;
  final AdminServer admin;
  final SqliteRelayStore _store;

  /// Beendet beide Server und schließt die Datenbank (wartet laufende
  /// Transaktionen ab).
  Future<void> close() async {
    await admin.close();
    await relay.close();
    await _store.close();
  }
}

/// Einstellungen für [startServer].
final class ServerConfig {
  const ServerConfig({
    required this.dataDir,
    this.port = 8443,
    this.adminPort = 8444,
    this.bindAddress = '0.0.0.0',
    this.name,
    this.addresses = const [],
    this.maxDrift = const Duration(minutes: 5),
  });

  /// Verzeichnis für `relay.db`, `identity.json` und `admin.json`.
  final String dataDir;

  /// Port der Sync-API (Geräte).
  final int port;

  /// Port der Weboberfläche.
  final int adminPort;

  final String bindAddress;

  /// Name des Relays in den Gerätelisten (Standard: Rechnername).
  final String? name;

  /// Feste Adressen (`host:port`) statt der automatisch ermittelten,
  /// z. B. hinter einer Portweiterleitung.
  final List<String> addresses;

  final Duration maxDrift;
}

/// Startet Relay und Weboberfläche. Beim ersten Start entstehen Identität
/// und Admin-Passwort; das Passwort geht einmal an [log].
Future<RunningServer> startServer(ServerConfig config,
    {void Function(String message)? log}) async {
  final out = log ?? _defaultLog;
  useSystemSqlite();
  final dir = Directory(config.dataDir)..createSync(recursive: true);
  final name = config.name ?? Platform.localHostname;
  final identity =
      loadOrCreateIdentity('${dir.path}/identity.json', name: name);
  final password = AdminPassword.loadOrCreate('${dir.path}/admin.json',
      announce: (p) => out('Neues Admin-Passwort für die Weboberfläche: $p '
          '(bitte notieren; ändern unter "Passwort ändern")'));
  final store = SqliteRelayStore.open('${dir.path}/relay.db');
  RelayServer? relay;
  try {
    relay = await RelayServer.start(
      storage: store,
      identity: identity,
      name: name,
      bindAddress: config.bindAddress,
      port: config.port,
      addresses: config.addresses.isEmpty
          ? null
          : (_) async => List.of(config.addresses),
      maxDrift: config.maxDrift,
      log: out,
    );
    final admin = await AdminServer.start(
      relay: relay,
      password: password,
      bindAddress: config.bindAddress,
      port: config.adminPort,
      log: out,
    );
    out('eversync-server "$name" läuft. Sync-Port ${relay.port}, '
        'Weboberfläche https://<adresse>:${admin.port}');
    out('Adressen: ${(await relay.addresses()).join(', ')}');
    out('Fingerabdruck (im Browser zu vergleichen): ${identity.fingerprint}');
    return RunningServer._(relay, admin, store);
  } catch (_) {
    await relay?.close();
    await store.close();
    rethrow;
  }
}

/// Einstiegspunkt von `eversync-server`. Gibt den Exit-Code zurück.
Future<int> runCli(List<String> arguments,
    {void Function(String message)? log, Future<void>? stop}) async {
  final out = log ?? _defaultLog;
  final parser = ArgParser()
    ..addOption('data',
        help: 'Datenverzeichnis', defaultsTo: _env('EVERSYNC_DATA', 'data'))
    ..addOption('port',
        help: 'Port der Sync-API', defaultsTo: _env('EVERSYNC_PORT', '8443'))
    ..addOption('admin-port',
        help: 'Port der Weboberfläche',
        defaultsTo: _env('EVERSYNC_ADMIN_PORT', '8444'))
    ..addOption('bind',
        help: 'Adresse zum Lauschen',
        defaultsTo: _env('EVERSYNC_BIND', '0.0.0.0'))
    ..addOption('name',
        help: 'Name in den Gerätelisten (Standard: Rechnername)',
        defaultsTo: Platform.environment['EVERSYNC_NAME'])
    ..addMultiOption('address',
        help: 'Feste Adresse host:port statt automatischer Erkennung '
            '(mehrfach möglich)')
    ..addOption('max-drift-minutes',
        help: 'Erlaubter Uhrvorlauf der Geräte',
        defaultsTo: _env('EVERSYNC_MAX_DRIFT_MINUTES', '5'))
    ..addFlag('help', abbr: 'h', negatable: false, help: 'Diese Hilfe');

  final ArgResults args;
  try {
    args = parser.parse(arguments);
  } on FormatException catch (e) {
    out('${e.message}\n\n${_usage(parser)}');
    return 64;
  }
  if (args.flag('help')) {
    out(_usage(parser));
    return 0;
  }
  final dataDir = args.option('data')!;
  final command = args.rest.isEmpty ? 'serve' : args.rest.first;
  switch (command) {
    case 'reset-admin-password':
      Directory(dataDir).createSync(recursive: true);
      final password = AdminPassword.reset('$dataDir/admin.json');
      out('Neues Admin-Passwort: $password');
      out('Ein laufender Server muss neu gestartet werden.');
      return 0;
    case 'serve':
      break;
    default:
      out('Unbekannter Befehl "$command".\n\n${_usage(parser)}');
      return 64;
  }

  final port = int.tryParse(args.option('port')!);
  final adminPort = int.tryParse(args.option('admin-port')!);
  final drift = int.tryParse(args.option('max-drift-minutes')!);
  if (port == null || adminPort == null || drift == null || drift < 1) {
    out('Ungültige Zahl bei --port, --admin-port oder --max-drift-minutes.');
    return 64;
  }
  final addresses = [
    ...args.multiOption('address'),
    ...?Platform.environment['EVERSYNC_ADDRESSES']
        ?.split(',')
        .map((a) => a.trim())
        .where((a) => a.isNotEmpty),
  ];
  final server = await startServer(
    ServerConfig(
      dataDir: dataDir,
      port: port,
      adminPort: adminPort,
      bindAddress: args.option('bind')!,
      name: args.option('name'),
      addresses: addresses,
      maxDrift: Duration(minutes: drift),
    ),
    log: out,
  );
  await (stop ?? _signals());
  out('Wird beendet …');
  await server.close();
  return 0;
}

/// `package:sqlite3` lädt unter Linux `libsqlite3.so`, das es nur mit dem
/// Entwicklerpaket gibt. Auf dem Pi und im Docker-Image ist meist nur die
/// Laufzeitbibliothek `libsqlite3.so.0` installiert.
void useSystemSqlite() {
  if (!Platform.isLinux) return;
  open.overrideFor(OperatingSystem.linux, () {
    try {
      return DynamicLibrary.open('libsqlite3.so');
    } on ArgumentError {
      return DynamicLibrary.open('libsqlite3.so.0');
    }
  });
}

String _usage(ArgParser parser) => 'eversync-server [Befehl] [Optionen]\n\n'
    'Befehle:\n'
    '  serve                  Relay und Weboberfläche starten (Standard)\n'
    '  reset-admin-password   Neues Admin-Passwort erzeugen und ausgeben\n\n'
    'Optionen (auch als Umgebungsvariable EVERSYNC_…):\n${parser.usage}';

String _env(String key, String fallback) =>
    Platform.environment[key] ?? fallback;

/// Wartet auf SIGINT oder SIGTERM (`docker stop`). Die Abos werden danach
/// beendet, sonst liefe der Prozess weiter.
Future<void> _signals() async {
  final done = Completer<void>();
  void finish(ProcessSignal _) {
    if (!done.isCompleted) done.complete();
  }

  final subscriptions = [
    ProcessSignal.sigint.watch().listen(finish),
    if (!Platform.isWindows) ProcessSignal.sigterm.watch().listen(finish),
  ];
  await done.future;
  for (final s in subscriptions) {
    await s.cancel();
  }
}

void _defaultLog(String message) =>
    stdout.writeln('${DateTime.now().toUtc().toIso8601String()} $message');
