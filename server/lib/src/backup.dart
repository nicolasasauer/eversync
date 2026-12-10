import 'dart:async';
import 'dart:io';

import 'package:eversync_sqlite/eversync_sqlite.dart';

import 'admin_password.dart';

/// Dateien im Datenverzeichnis, die eine Sicherung enthält.
const String relayDbFile = 'relay.db';
const String identityFile = 'identity.json';
const String adminFile = 'admin.json';

/// Präfix der Sicherungsverzeichnisse (`eversync-20261011T131500123Z`).
const String backupPrefix = 'eversync-';

/// Einstellungen der laufenden Sicherung.
final class BackupConfig {
  const BackupConfig({
    required this.dir,
    this.interval = const Duration(hours: 24),
    this.keep = 7,
  });

  /// Zielverzeichnis. Liegt es auf demselben Datenträger wie die Daten,
  /// schützt die Sicherung nur vor Fehlbedienung und kaputter Datei, nicht
  /// vor einer defekten SD-Karte.
  final String dir;

  /// Abstand der Sicherungen; `null` schaltet sie ab.
  final Duration? interval;

  /// Wie viele Sicherungen bleiben (die neuesten).
  final int keep;
}

/// Schreibt eine Sicherung von [store] und den Schlüsseldateien aus
/// [dataDir] nach [backupDir] und gibt ihr Verzeichnis zurück.
///
/// Die Sicherung entsteht in einem verborgenen Verzeichnis und wird erst
/// nach erfolgreicher Prüfung umbenannt; was mit [backupPrefix] beginnt,
/// ist also immer vollständig. Sie enthält den privaten Schlüssel des
/// Relays und ist deshalb nur für den Besitzer lesbar.
Future<String> writeBackup({
  required SqliteRelayStore store,
  required String dataDir,
  required String backupDir,
  DateTime? now,
}) async {
  final root = Directory(backupDir)..createSync(recursive: true);
  _restrict(root.path);
  final stamp = (now ?? DateTime.now())
      .toUtc()
      .toIso8601String()
      .replaceAll(RegExp(r'[-:.]'), '');
  var name = '$backupPrefix$stamp';
  for (var i = 2; Directory('${root.path}/$name').existsSync(); i++) {
    name = '$backupPrefix$stamp-$i';
  }
  final tmp = Directory('${root.path}/.tmp-$name');
  if (tmp.existsSync()) tmp.deleteSync(recursive: true);
  tmp.createSync();
  _restrict(tmp.path);
  try {
    await store.backupTo('${tmp.path}/$relayDbFile');
    for (final f in const [identityFile, adminFile]) {
      final source = File('$dataDir/$f');
      if (source.existsSync()) {
        writePrivateFile(File('${tmp.path}/$f'), source.readAsStringSync());
      }
    }
    _restrictFile('${tmp.path}/$relayDbFile');
    SqliteRelayStore.verifyBackup('${tmp.path}/$relayDbFile');
    return tmp.renameSync('${root.path}/$name').path;
  } catch (_) {
    if (tmp.existsSync()) tmp.deleteSync(recursive: true);
    rethrow;
  }
}

/// Vollständige Sicherungen in [backupDir], die älteste zuerst.
List<Directory> listBackups(String backupDir) {
  final root = Directory(backupDir);
  if (!root.existsSync()) return [];
  return [
    for (final e in root.listSync())
      if (e is Directory && _name(e).startsWith(backupPrefix)) e,
  ]..sort((a, b) => _name(a).compareTo(_name(b)));
}

/// Wie weit eine Sicherung in der Zukunft liegen darf, bevor sie als
/// vordatiert gilt (Uhr lief beim Schreiben vor oder läuft jetzt nach).
const Duration backupClockTolerance = Duration(hours: 1);

/// Ob [backup] nach seinem Namen später als [now] (plus
/// [backupClockTolerance]) entstanden ist. Das geht nur mit einer falschen
/// Uhr; in Wahrheit ist so eine Sicherung älter als jede, die jetzt
/// entsteht.
bool isPostdated(Directory backup, DateTime now) {
  final t = backupTime(backup);
  return t != null && t.isAfter(now.add(backupClockTolerance));
}

/// Löscht alle bis auf die [keep] neuesten Sicherungen und liegen
/// gebliebene halbe (nach einem Absturz). Gibt die gelöschten zurück.
///
/// Vordatierte Sicherungen ([isPostdated]) gelten als die ältesten und
/// gehen zuerst. Sonst bliebe eine einmal mit vorgehender Uhr geschriebene
/// Sicherung für immer „die neueste“ und verdrängte die echten.
List<String> pruneBackups(String backupDir,
    {required int keep, DateTime? now}) {
  final removed = <String>[];
  final root = Directory(backupDir);
  if (!root.existsSync()) return removed;
  for (final e in root.listSync()) {
    if (e is Directory && _name(e).startsWith('.tmp-$backupPrefix')) {
      e.deleteSync(recursive: true);
    }
  }
  final at = now ?? DateTime.now();
  final all = listBackups(backupDir);
  final ordered = [
    ...all.where((d) => isPostdated(d, at)),
    ...all.where((d) => !isPostdated(d, at)),
  ];
  final excess = ordered.length - (keep < 1 ? 1 : keep);
  for (final d in ordered.take(excess < 0 ? 0 : excess)) {
    d.deleteSync(recursive: true);
    removed.add(d.path);
  }
  return removed;
}

/// Spielt die Sicherung [from] in [dataDir] zurück. Das Relay darf dabei
/// nicht laufen (siehe [DataLock]).
///
/// `relay.db` bekommt eine neue Server-Kennung
/// ([SqliteRelayStore.restore]); die Geräte befüllen das Relay danach neu
/// und holen alles ab. Schlüssel und Admin-Passwort kommen aus der
/// Sicherung, damit die Geräte das Relay am Fingerabdruck wiedererkennen.
/// Vorhandene Dateien werden beiseite gelegt, nicht gelöscht.
String restoreBackup({required String from, required String dataDir}) {
  final source = Directory(from);
  if (!File('${source.path}/$relayDbFile').existsSync()) {
    throw StateError('Keine Sicherung: ${source.path}/$relayDbFile fehlt');
  }
  Directory(dataDir).createSync(recursive: true);
  final serverId = SqliteRelayStore.restore(
      from: '${source.path}/$relayDbFile', to: '$dataDir/$relayDbFile');
  final stamp =
      DateTime.now().toUtc().toIso8601String().replaceAll(RegExp(r'[:.]'), '-');
  for (final f in const [identityFile, adminFile]) {
    final backup = File('${source.path}/$f');
    if (!backup.existsSync()) continue;
    final target = File('$dataDir/$f');
    if (target.existsSync()) {
      if (target.readAsStringSync() == backup.readAsStringSync()) continue;
      target.renameSync('${target.path}.vor-wiederherstellung-$stamp');
    }
    writePrivateFile(target, backup.readAsStringSync());
  }
  return serverId;
}

/// Sicherung in festem Abstand, solange der Server läuft. Prüft regelmäßig
/// (alle [checkEvery]), ob die neueste Sicherung älter als
/// [BackupConfig.interval] ist; so holt ein neu gestarteter Server eine
/// fällige Sicherung sofort nach, ohne bei jedem Neustart eine zu schreiben.
final class BackupSchedule {
  BackupSchedule({
    required this.config,
    required this.store,
    required this.dataDir,
    required void Function(String message) log,
    this.checkEvery = const Duration(hours: 1),
    DateTime Function()? now,
    // Nur für Tests: Auflistung der Sicherungen ersetzen.
    List<Directory> Function(String dir) list = listBackups,
  })  : _log = log,
        _now = now ?? DateTime.now,
        _list = list;

  final BackupConfig config;
  final SqliteRelayStore store;
  final String dataDir;
  final Duration checkEvery;
  final void Function(String message) _log;
  final DateTime Function() _now;
  final List<Directory> Function(String dir) _list;
  Timer? _timer;
  Future<void>? _running;

  /// Prüft sofort und danach alle [checkEvery].
  void start() {
    if (config.interval == null) return;
    unawaited(check());
    _timer = Timer.periodic(checkEvery, (_) => unawaited(check()));
  }

  /// Schreibt eine Sicherung, wenn sie fällig ist. Fehler gehen ins Log,
  /// der Server läuft weiter.
  Future<void> check() => _running ??= _check().whenComplete(() {
        _running = null;
      });

  Future<void> _check() async {
    final interval = config.interval;
    if (interval == null) return;
    // Alles im try: start() ruft check() ohne await auf, ein Fehler hier
    // (z. B. Ziel nicht lesbar) beendete sonst den ganzen Server.
    try {
      final now = _now();
      // Vordatierte zählen nicht: Mit ihnen fiele die Sicherung aus, bis
      // die Uhr deren Zeitpunkt erreicht hat.
      final recent = _list(config.dir).where((d) {
        final t = backupTime(d);
        return t != null &&
            !isPostdated(d, now) &&
            now.difference(t) < interval;
      });
      if (recent.isNotEmpty) return;
      final path = await writeBackup(
          store: store, dataDir: dataDir, backupDir: config.dir, now: now);
      final removed = pruneBackups(config.dir, keep: config.keep, now: now);
      _log('Sicherung geschrieben: $path'
          '${removed.isEmpty ? '' : ' (${removed.length} alte entfernt)'}');
    } catch (e) {
      _log('Sicherung fehlgeschlagen: $e');
    }
  }

  /// Hält an und wartet eine laufende Sicherung ab.
  Future<void> stop() async {
    _timer?.cancel();
    await _running;
  }
}

/// Sperre auf das Datenverzeichnis: Es läuft höchstens ein Server darauf,
/// und `restore` läuft nicht neben einem Server.
final class DataLock {
  DataLock._(this._file);

  /// Wirft [StateError], wenn ein anderer Prozess die Sperre hält.
  static DataLock acquire(String dataDir) {
    Directory(dataDir).createSync(recursive: true);
    final file = File('$dataDir/relay.lock').openSync(mode: FileMode.append);
    try {
      file.lockSync(FileLock.exclusive);
    } on FileSystemException {
      file.closeSync();
      throw StateError('Im Datenverzeichnis $dataDir läuft bereits ein '
          'eversync-server. Erst beenden.');
    }
    return DataLock._(file);
  }

  final RandomAccessFile _file;

  void release() {
    _file.unlockSync();
    _file.closeSync();
  }
}

/// Zeitpunkt einer Sicherung aus ihrem Namen (UTC), `null` bei fremden
/// Namen.
DateTime? backupTime(Directory backup) {
  final m = RegExp(r'^' + backupPrefix + r'(\d{8})T(\d{6})(\d*)Z')
      .firstMatch(_name(backup));
  if (m == null) return null;
  final fraction = m[3]!.isEmpty ? '' : '.${m[3]}';
  return DateTime.tryParse('${m[1]}T${m[2]}${fraction}Z');
}

String _name(FileSystemEntity e) =>
    e.uri.pathSegments.lastWhere((s) => s.isNotEmpty, orElse: () => e.path);

void _restrict(String dir) {
  if (!Platform.isWindows) Process.runSync('chmod', ['700', dir]);
}

void _restrictFile(String path) {
  if (!Platform.isWindows) Process.runSync('chmod', ['600', path]);
}
