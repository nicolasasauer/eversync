# eversync_flutter

eversync in einer Flutter-App: Speicher, Geräteidentität, Server auf dem
Gerät, Sync-Planer am Lebenszyklus der App, dazu fertige Widgets für Status,
Geräte koppeln und „Powered by EverSync“.

```dart
final schema = SyncSchema(app: 'studiplan', version: 1, collections: {
  'plans': Collection(fields: {'name': const Field.lww()}),
});

final sync = await EverSync.open(schema: schema, deviceName: 'Pixel 8');

// Daten lesen und schreiben wie mit jeder Replica.
await sync.replica.set('plans', id, {'name': 'Bachelor'});
sync.replica.updates.listen((u) => /* Oberfläche neu laden */);

// Einstellungen: Status, Geräte, Koppeln.
EverSyncStatusTile(
  sync: sync,
  onTap: () => Navigator.push(context, MaterialPageRoute(
    builder: (_) => EverSyncDevicesPage(
      sync: sync,
      scanQrCode: scanWithCamera,      // optional, siehe unten
      onOpenLink: (uri) => launchUrl(uri),
    ),
  )),
);

// Info-Seite
PoweredByEverSync(onOpenLink: (uri) => launchUrl(uri));

// Beim Beenden
await sync.close();
```

## Was `EverSync.open` macht

- **Verzeichnis:** `<Application Support>/eversync/<app>` mit `eversync.db`
  (SQLite, `SqliteStore`) und `identity.json` (Schlüssel des Geräts). Auf
  Desktop-Systemen ist die Datei nur für den Besitzer lesbar (0600), auf
  Android und iOS liegt sie im privaten App-Verzeichnis.
- **Gerätekennung** für die HLC aus dem Fingerabdruck abgeleitet
  (`deviceIdFor`), bleibt also mit der Identität gleich.
- **Server auf dem Gerät** mit festem Port: Beim ersten Start wählt das
  System einen, danach wird er wiederverwendet, damit gekoppelte Geräte das
  Gerät unter der bekannten Adresse finden. Ist er belegt, nimmt das Gerät
  einen neuen und verteilt die Adresse über die Geräteliste.
- **Planer** (`SyncScheduler`) mit `mesh.outcomeJob` und dem Hinweis
  „es gibt Neues“ (`mesh.pokes`), Standardwerte aus `SyncSchedule`.
- **Lebenszyklus:** Geht die App in den Hintergrund
  (`AppLifecycleState.paused`), hält der Planer an. Kommt sie zurück, läuft
  sofort eine Runde. Auf dem Desktop läuft der Sync, solange die App offen
  ist.
- **Netzwechsel:** Die App reicht ein Ereignis je Wechsel als
  `networkChanges` herein; danach folgt (entprellt, nur im Vordergrund) eine
  Runde. Das Paket bringt dafür keine Abhängigkeit mit, z. B. mit
  `connectivity_plus`:

  ```dart
  final sync = await EverSync.open(
    schema: schema,
    deviceName: 'Pixel 8',
    networkChanges: Connectivity().onConnectivityChanged,
  );
  ```

`sync.state` (`ValueListenable<EverSyncState>`) fasst für die Oberfläche
zusammen: läuft gerade, letzte Runde, Weg (Relay oder direkt), gekoppelte
Geräte, das genutzte Relay und übergangene Relays (vorerst gilt nur eines).

## Widgets

| Widget | Zweck |
|---|---|
| `EverSyncStatusTile` | Statuszeile: „Synchronisiert über Pi · Zuletzt vor 3 min“, „Offline“, „Nur auf diesem Gerät“, mit „Jetzt synchronisieren“ |
| `EverSyncDevicesPage` | Status, gekoppelte Geräte und Relay, Entfernen mit Rückfrage, „Gerät hinzufügen“ (QR-Code und Code), „Mit Gerät oder Relay verbinden“ (scannen oder Code und Adresse eintippen), Hinweis auf ein übergangenes zweites Relay, „Powered by EverSync“ |
| `PoweredByEverSync` | Text aus `poweredByEverSync`, mit `onOpenLink` als Link auf `everSyncUrl` |
| `QrCodeView` | QR-Code (schwarz auf weiß, auch im dunklen Design lesbar) |

Texte sind deutsch. `describeSyncState` und `pairingErrorText` liefern die
Texte auch ohne Widget.

### QR-Code scannen

Das Paket bringt keine Kamera mit, weil die üblichen Scanner nicht auf
allen Plattformen laufen (z. B. `mobile_scanner` nicht unter Windows und
Linux). Die App übergibt `scanQrCode`; ohne ihn bleibt das Abtippen des
Codes. Fertig dafür: [`eversync_flutter_scanner`](../eversync_flutter_scanner)
(`scanQrCode: scanEverSyncQrCode`). Oder selbst, z. B. mit `mobile_scanner`:

```dart
Future<String?> scanWithCamera(BuildContext context) =>
    Navigator.push<String>(context, MaterialPageRoute(
      builder: (context) => Scaffold(
        appBar: AppBar(title: const Text('QR-Code scannen')),
        body: MobileScanner(onDetect: (capture) {
          final value = capture.barcodes.firstOrNull?.rawValue;
          if (value != null) Navigator.pop(context, value);
        }),
      ),
    ));
```

## Plattformen

- **Android, iOS:** SQLite kommt über `sqlite3_flutter_libs` mit. Android
  braucht die Berechtigung `INTERNET` (in Release-Builds nicht automatisch
  gesetzt).
- **macOS:** In den Entitlements `com.apple.security.network.server` und
  `com.apple.security.network.client`.
- **Windows, Linux:** SQLite über `sqlite3_flutter_libs`; unter Linux
  notfalls das des Systems (`libsqlite3-0` genügt, `useSystemSqliteOnLinux`).

### Achtung: Datensicherung des Systems

Android (Auto Backup) und iOS (iCloud-Backup) sichern das Verzeichnis von
`EverSync.open` standardmäßig mit. Wird so eine Sicherung auf ein **zweites**
Gerät zurückgespielt, während das alte weiterläuft, gibt es zwei Geräte mit
demselben Schlüssel, derselben Gerätekennung und derselben Speicher-Kennung.
Für die anderen Geräte sind sie eins; deren Cursor passen dann nur zu einem
der beiden, Änderungen des anderen können unbemerkt übersprungen werden.
Bis das geklärt ist (siehe `docs/KONZEPT.md`, „Ablage des
Geräteschlüssels“), in der App ausschließen, unter Android z. B. mit
`android:dataExtractionRules`/`android:fullBackupContent` und einer Regel
`<exclude domain="file" path="eversync/" />`.

## Noch nicht

Hintergrund-Sync des Betriebssystems (WorkManager, `BGAppRefreshTask`),
Gerätesuche im WLAN (mDNS). Siehe `docs/KONZEPT.md`,
Abschnitt 8.

## Tests

```sh
flutter test
```

- `test/ever_sync_test.dart`: Identität, Gerätekennung, Port und Daten über
  Neustarts, belegter Port, Koppeln per QR-Code und Code mit echtem TLS auf
  Loopback, Zustand für die Oberfläche, zwei Relays, Lebenszyklus,
  Netzwechsel, Aufrufe nach `close`
- `test/widgets_test.dart`: „Powered by EverSync“, Statustexte, QR-Code,
  Geräteseite (Geräte, übergangenes Relay, Einladung, Verbinden mit Fehlern,
  Entfernen)
