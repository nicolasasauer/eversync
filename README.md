# eversync

Robuste, offline-first Synchronisierung für eigene Flutter/Dart-Apps – über Tailscale, mit einem Raspberry Pi als Relay oder direkt zwischen Geräten.

- **Nie Daten verlieren:** Outbox, idempotente Übertragung, transaktionale Speicherung
- **Generisch:** Apps beschreiben ihre Daten per Schema, eversync übernimmt Transport und Zusammenführung
- **Konfliktfrei:** Last-Write-Wins pro Feld mit Hybrid Logical Clock, Grabsteine, reine Anhänge-Sammlungen
- **Robust gegen falsche Uhren:** Versatzkorrektur, begrenzte HLC, Quarantäne für Änderungen aus der Zukunft
- **Einfacher Server:** kennt keine App-Logik, läuft als kleiner Dienst auf dem Pi
- **Direkt zwischen Geräten:** Kopplung per QR-Code oder Code, immer TLS, nur gekoppelte Geräte

## Pakete

| Paket | Inhalt | Stand |
|---|---|---|
| [`packages/eversync`](packages/eversync) | Kern (reines Dart, ohne Netzwerkzwang): Datenmodell, HLC, Zusammenführung, Quarantäne, Protokoll, Relay-Logik, Sync-Client, Geräte als Gegenstelle, Sync-Planer, Änderungs-Stream | Meilensteine 1–2 |
| [`packages/eversync_sqlite`](packages/eversync_sqlite) | dauerhafter Speicher auf SQLite (Android, iOS, Windows, macOS, Linux, Server) | Meilenstein 3 |
| [`packages/eversync_drift`](packages/eversync_drift) | bestehende Drift-Datenbank einer App anbinden: Import vorhandener Daten, Rückschreiben in die Tabellen (`DriftProjectionTarget`) | umgesetzt |
| [`packages/eversync_device`](packages/eversync_device) | Server auf dem Gerät, Kopplung per QR-Code/Code, synchronisierte Geräteliste | umgesetzt |
| [`packages/eversync_flutter`](packages/eversync_flutter) | `EverSync.open` für Apps (SQLite, Identität, Server, Planer), Lebenszyklus, Status- und Geräteseite, „Powered by EverSync“ | Grundlage umgesetzt; Hintergrund-Sync und Gerätesuche im WLAN geplant |
| [`packages/eversync_flutter_scanner`](packages/eversync_flutter_scanner) | optionaler Kamera-Scanner für die Kopplung (`scanEverSyncQrCode`) | umgesetzt |
| [`server/`](server) | Relay auf dem Pi (`eversync-server`): gekoppelt wie ein Gerät, Weboberfläche mit Admin-Passwort, SQLite, laufende Sicherung, Docker-Image für arm64/amd64 | Meilenstein 4 |

## Einbinden

eversync ist öffentlich; Apps binden die Pakete als Git-Abhängigkeit ein, ohne Token:

```yaml
dependencies:
  eversync_flutter:   # Flutter-Apps (Flutter ≥ 3.38); bringt eversync und eversync_device mit
    git:
      url: https://github.com/nicolasasauer/eversync
      ref: <Commit oder Tag>
      path: packages/eversync_flutter
```

Reine Dart-Programme nehmen `packages/eversync` (und je nach Bedarf `eversync_sqlite`, `eversync_device`) auf dieselbe Weise. Schritt für Schritt für eine bestehende App: [docs/INTEGRATION.md](docs/INTEGRATION.md).

## Schnellstart

```dart
import 'package:eversync/eversync.dart';
import 'package:eversync_sqlite/eversync_sqlite.dart';
import 'package:eversync_device/eversync_device.dart';

final schema = SyncSchema(app: 'studiplan/bachelor', version: 1, collections: {
  'lectures': Collection(fields: {'name': const Field.lww(), 'ects': const Field.lww()}),
});

final replica = await Replica.open(
  schema: schema,
  deviceId: deviceId,
  store: SqliteStore.open('${dir.path}/studiplan-bachelor.db'),
);
await replica.set('lectures', 'l1', {'name': 'Analysis', 'ects': 9});

// Direkt zwischen eigenen Geräten
final mesh = await DeviceMesh.start(replica: replica, identity: identity, name: 'Laptop');
final invitation = await mesh.invite();   // als QR-Code oder Code anzeigen
// auf dem anderen Gerät: await mesh.pair(PairingTarget.fromUri(gescannt));

// Automatisch synchronisieren: beim Start, kurz nach Änderungen, alle 5 min
final scheduler = SyncScheduler(replica: replica, jobs: [mesh.job])..start();
// Anzeige aktualisieren, wenn sich etwas geändert hat
replica.updates.where((u) => u.affects('lectures')).listen((_) => reload());
```

Mit Relay auf dem Pi: `eversync-server` per Docker starten, in seiner Weboberfläche „Gerät hinzufügen“ und den QR-Code genauso mit `mesh.pair(...)` koppeln. Danach steht das Relay in der Geräteliste und gilt für alle Geräte (siehe [server/README.md](server/README.md)).

Die READMEs der Pakete beschreiben die Einzelheiten und Tests.

## In der App erwähnen

Jede App mit eversync zeigt „Powered by EverSync“, mindestens auf der Info-Seite und bei den Sync-Einstellungen, möglichst mit Link:

```dart
import 'package:eversync/eversync.dart' show everSyncUrl, poweredByEverSync;

ListTile(
  title: const Text(poweredByEverSync),
  onTap: () => launchUrl(Uri.parse(everSyncUrl)),
);
```

## Entwicklung

```sh
cd packages/eversync && dart test          # ebenso eversync_sqlite, eversync_device, server
cd packages/eversync_flutter && flutter test
```

Die CI prüft jedes Paket mit Dart 3.5.0 (Mindestversion) und der aktuellen stabilen Version, SQLite und Geräte-Sync zusätzlich unter Windows. Sie baut außerdem das Docker-Image für `linux/amd64` und `linux/arm64` und startet es einmal; nach einem Merge auf `main` wird es als `ghcr.io/nicolasasauer/eversync-server` veröffentlicht.

Konzept, Entscheidungen und offene Punkte: [docs/KONZEPT.md](docs/KONZEPT.md). Erkenntnisse aus focus-flow: [docs/ERKENNTNISSE-FOCUS-FLOW.md](docs/ERKENNTNISSE-FOCUS-FLOW.md).

Lizenz: [MIT](LICENSE). Geplante Nutzer: [streitkarte](https://github.com/nicolasasauer/streitkarte), focus-flow, studiplan.
