import 'dart:async';
import 'dart:ffi';
import 'dart:io';

import 'package:args/args.dart';
import 'package:eversync_sqlite/eversync_sqlite.dart';
import 'package:sqlite3/open.dart';

import 'admin.dart';
import 'admin_password.dart';
import 'backup.dart';
import 'blobs.dart';
import 'control.dart';
import 'rate_limit.dart';
import 'relay_server.dart';

/// Ein laufendes `eversync-server`: Relay und Weboberfläche.
final class RunningServer {
  RunningServer._(this.relay, this.admin, this._store, this.backups, this._lock,
      this._control, this.blobs, this._blobGc);

  /// Blobs je Namensraum.
  final RelayBlobs blobs;
  final Timer _blobGc;

  final RelayServer relay;
  final AdminServer admin;
  final SqliteRelayStore _store;

  /// Die laufende Sicherung.
  final BackupSchedule backups;
  final DataLock? _lock;
  final ControlServer? _control;

  /// Beendet beide Server und schließt die Datenbank (wartet laufende
  /// Transaktionen und eine laufende Sicherung ab).
  Future<void> close() async {
    _blobGc.cancel();
    await backups.stop();
    await _control?.close();
    await admin.close();
    await relay.close();
    await _store.close();
    _lock?.release();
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
    this.backupDir,
    this.backupInterval = const Duration(hours: 24),
    this.backupKeep = 7,
    this.ratePerMinute = 600,
    this.blobDir,
    this.blobMaxBytes = 1024 * 1024 * 1024,
    this.blobQuotaBytes = 10 * 1024 * 1024 * 1024,
    this.backupBlobs = false,
  });

  /// Anfragen je Gerät und Minute (Spitzen bis zur Hälfte sofort). Die
  /// Anmeldung ist zusätzlich je IP-Adresse begrenzt (30 je Minute).
  final int ratePerMinute;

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

  /// Ziel der laufenden Sicherung (Standard: `<dataDir>/backups`).
  final String? backupDir;

  /// Abstand der Sicherungen; `null` schaltet sie ab.
  final Duration? backupInterval;

  /// Wie viele Sicherungen bleiben.
  final int backupKeep;

  /// Verzeichnis der Blobs (Standard: `<dataDir>/blobs`).
  final String? blobDir;

  /// Größter angenommener Blob; `null`: unbegrenzt bis zur Protokollgrenze.
  final int? blobMaxBytes;

  /// Platz für Blobs je Namensraum; `null`: unbegrenzt.
  final int? blobQuotaBytes;

  /// Blobs in die laufende Sicherung aufnehmen (Standard: nein).
  final bool backupBlobs;

  BackupConfig get backup => BackupConfig(
        dir: backupDir ?? '$dataDir/backups',
        interval: backupInterval,
        keep: backupKeep,
        blobDir: backupBlobs ? (blobDir ?? '$dataDir/blobs') : null,
      );
}

/// Startet Relay und Weboberfläche. Beim ersten Start entstehen Identität
/// und Admin-Passwort; das Passwort geht einmal an [log].
Future<RunningServer> startServer(ServerConfig config,
    {void Function(String message)? log}) async {
  final out = log ?? _defaultLog;
  useSystemSqlite();
  final dir = Directory(config.dataDir)..createSync(recursive: true);
  final lock = DataLock.acquire(dir.path);
  try {
    return await _start(config, dir, lock, out);
  } catch (_) {
    lock.release();
    rethrow;
  }
}

Future<RunningServer> _start(ServerConfig config, Directory dir, DataLock lock,
    void Function(String message) out) async {
  final name = config.name ?? Platform.localHostname;
  final identity =
      loadOrCreateIdentity('${dir.path}/identity.json', name: name);
  final password = AdminPassword.loadOrCreate('${dir.path}/admin.json',
      announce: (p) => out('Neues Admin-Passwort für die Weboberfläche: $p '
          '(bitte notieren; ändern unter "Passwort ändern")'));
  final store = SqliteRelayStore.open('${dir.path}/relay.db');
  RelayServer? relay;
  final blobs = RelayBlobs(
    root: config.blobDir ?? '${dir.path}/blobs',
    maxBlobBytes: config.blobMaxBytes,
    quotaBytes: config.blobQuotaBytes,
  );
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
      deviceLimit: RateLimiter(
          perMinute: config.ratePerMinute,
          burst: config.ratePerMinute ~/ 2 < 1 ? 1 : config.ratePerMinute ~/ 2),
      blobsFor: blobs.backendFor,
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
    final backups = BackupSchedule(
        config: config.backup, store: store, dataDir: dir.path, log: out);
    if (config.backupInterval == null) {
      out('Laufende Sicherung abgeschaltet.');
    } else {
      out('Sicherung alle ${config.backupInterval!.inHours} h nach '
          '${config.backup.dir} (die neuesten ${config.backupKeep} bleiben'
          '${config.backupBlobs ? ', mit Blobs' : ', ohne Blobs'}).');
      backups.start();
    }
    ControlServer? control;
    if (controlSocketSupported) {
      try {
        control = await ControlServer.start(dataDir: dir.path, relay: relay);
      } catch (e) {
        // Ohne Steuer-Socket läuft alles außer `eversync-server invite`.
        out('Steuer-Socket nicht verfügbar ($e); Einladungen dann über die '
            'Weboberfläche.');
      }
    }
    // Einmal am Tag: Blobs ohne Verweis und liegen gebliebene
    // Teilübertragungen (älter als 7 Tage) entfernen.
    final running = relay;
    Future<void> collect() async {
      try {
        final n = await blobs.collectGarbage(
            running.relay, running.membership.namespaces);
        if (n > 0) out('Blobs aufgeräumt: $n entfernt');
      } catch (e) {
        out('Aufräumen der Blobs fehlgeschlagen: $e');
      }
    }

    final blobGc =
        Timer.periodic(const Duration(hours: 24), (_) => unawaited(collect()));
    return RunningServer._(
        relay, admin, store, backups, lock, control, blobs, blobGc);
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
    ..addOption('backup-dir',
        help: 'Ziel der laufenden Sicherung (Standard: <data>/backups)',
        defaultsTo: Platform.environment['EVERSYNC_BACKUP_DIR'])
    ..addOption('backup-hours',
        help: 'Abstand der Sicherungen in Stunden, 0 schaltet sie ab',
        defaultsTo: _env('EVERSYNC_BACKUP_HOURS', '24'))
    ..addOption('rate-per-minute',
        help: 'Anfragen je Gerät und Minute',
        defaultsTo: _env('EVERSYNC_RATE_PER_MINUTE', '600'))
    ..addOption('blob-dir',
        help: 'Verzeichnis der Blobs (Standard: <data>/blobs)',
        defaultsTo: Platform.environment['EVERSYNC_BLOB_DIR'])
    ..addOption('blob-max-mb',
        help: 'Größter Blob in MB, 0 = bis zur Protokollgrenze (4 GiB)',
        defaultsTo: _env('EVERSYNC_BLOB_MAX_MB', '1024'))
    ..addOption('blob-quota-mb',
        help: 'Platz für Blobs je Namensraum in MB, 0 = unbegrenzt',
        defaultsTo: _env('EVERSYNC_BLOB_QUOTA_MB', '10240'))
    ..addOption('backup-keep',
        help: 'Wie viele Sicherungen bleiben',
        defaultsTo: _env('EVERSYNC_BACKUP_KEEP', '7'))
    ..addFlag('backup-blobs',
        help: 'Blobs in die Sicherung aufnehmen (geteilt über harte Links)',
        defaultsTo: _env('EVERSYNC_BACKUP_BLOBS', '0') == '1')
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
  final backupDir = args.option('backup-dir') ?? '$dataDir/backups';
  final command = args.rest.isEmpty ? 'serve' : args.rest.first;
  switch (command) {
    case 'backup':
      return _backupNow(dataDir, backupDir, out,
          blobDir: args.flag('backup-blobs')
              ? (args.option('blob-dir') ?? '$dataDir/blobs')
              : null);
    case 'restore':
      if (args.rest.length != 2) {
        out('Aufruf: eversync-server restore <Sicherungsverzeichnis>');
        return 64;
      }
      return _restore(args.rest[1], dataDir, out,
          blobDir: args.option('blob-dir') ?? '$dataDir/blobs');
    case 'invite':
      return _invite(dataDir, log ?? stdout.writeln);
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
  final backupHours = int.tryParse(args.option('backup-hours')!);
  final backupKeep = int.tryParse(args.option('backup-keep')!);
  final rate = int.tryParse(args.option('rate-per-minute')!);
  final blobMaxMb = int.tryParse(args.option('blob-max-mb')!);
  final blobQuotaMb = int.tryParse(args.option('blob-quota-mb')!);
  if (port == null ||
      adminPort == null ||
      drift == null ||
      drift < 1 ||
      backupHours == null ||
      backupHours < 0 ||
      backupKeep == null ||
      backupKeep < 1 ||
      rate == null ||
      rate < 1 ||
      blobMaxMb == null ||
      blobMaxMb < 0 ||
      blobQuotaMb == null ||
      blobQuotaMb < 0) {
    out('Ungültige Zahl bei --port, --admin-port, --max-drift-minutes, '
        '--backup-hours, --backup-keep, --rate-per-minute, --blob-max-mb '
        'oder --blob-quota-mb.');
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
      backupDir: backupDir,
      backupInterval: backupHours == 0 ? null : Duration(hours: backupHours),
      backupKeep: backupKeep,
      ratePerMinute: rate,
      blobDir: args.option('blob-dir'),
      blobMaxBytes: blobMaxMb == 0 ? null : blobMaxMb * 1024 * 1024,
      blobQuotaBytes: blobQuotaMb == 0 ? null : blobQuotaMb * 1024 * 1024,
      backupBlobs: args.flag('backup-blobs'),
    ),
    log: out,
  );
  await (stop ?? _signals());
  out('Wird beendet …');
  await server.close();
  return 0;
}

/// `eversync-server backup`: eine Sicherung sofort, auch neben einem
/// laufenden Server (eigene Verbindung, WAL).
Future<int> _backupNow(
    String dataDir, String backupDir, void Function(String) out,
    {String? blobDir}) async {
  useSystemSqlite();
  if (!File('$dataDir/$relayDbFile').existsSync()) {
    out('Keine Relay-Datenbank in $dataDir.');
    return 1;
  }
  final store = SqliteRelayStore.open('$dataDir/$relayDbFile');
  try {
    final path = await writeBackup(
        store: store, dataDir: dataDir, backupDir: backupDir, blobDir: blobDir);
    out('Sicherung geschrieben: $path');
    return 0;
  } catch (e) {
    out('Sicherung fehlgeschlagen: $e');
    return 1;
  } finally {
    await store.close();
  }
}

/// `eversync-server invite`: Einladung vom laufenden Server holen und als
/// QR-Code im Terminal ausgeben (für den Pi ohne Bildschirm, im Container
/// mit `docker exec -it eversync-server eversync-server invite`).
Future<int> _invite(String dataDir, void Function(String) out) async {
  if (!controlSocketSupported) {
    out('Unter Windows bitte die Weboberfläche nutzen.');
    return 1;
  }
  try {
    final inv = await requestInvitation(dataDir);
    final minutes = ((inv['expiresAt']! as int) -
            DateTime.now().millisecondsSinceEpoch +
            30000) ~/
        60000;
    out(qrTerminal(inv['uri']! as String,
        ansi: stdout.hasTerminal && stdout.supportsAnsiEscapes));
    out('In der App „Mit Gerät oder Relay verbinden“ wählen und den QR-Code '
        'scannen, oder den Code eintippen:');
    out('');
    out('    ${inv['code']}');
    out('');
    out('Adressen: ${(inv['addresses']! as List).join(', ')}');
    out('Gültig für ein Gerät und etwa $minutes min.');
    return 0;
  } on StateError catch (e) {
    out(e.message);
    return 1;
  }
}

/// `eversync-server restore <dir>`: nur bei gestopptem Server.
int _restore(String from, String dataDir, void Function(String) out,
    {String? blobDir}) {
  useSystemSqlite();
  final DataLock lock;
  try {
    lock = DataLock.acquire(dataDir);
  } on StateError catch (e) {
    out(e.message);
    return 1;
  }
  try {
    final serverId =
        restoreBackup(from: from, dataDir: dataDir, blobDir: blobDir);
    out('Sicherung $from zurückgespielt (neue Server-Kennung $serverId).');
    out('Die Geräte laden beim nächsten Sync alles hoch, was dem Relay seit '
        'der Sicherung fehlt. Alte Dateien liegen mit der Endung '
        '".vor-wiederherstellung-…" daneben.');
    return 0;
  } catch (e) {
    out('Wiederherstellen fehlgeschlagen: $e');
    return 1;
  } finally {
    lock.release();
  }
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
    '  reset-admin-password   Neues Admin-Passwort erzeugen und ausgeben\n'
    '  invite                 Einladung als QR-Code und Code (Server läuft)\n'
    '  backup                 Sofort eine Sicherung schreiben\n'
    '  restore <Verzeichnis>  Sicherung zurückspielen (Server gestoppt)\n\n'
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
