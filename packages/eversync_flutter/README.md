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

Ein vollständiges Beispiel (Notizen, Geräteseite, Info-Seite) liegt in
[`example/`](example).

## Was `EverSync.open` macht

- **Verzeichnis:** `<Application Support>/eversync/<app>` mit `eversync.db`
  (SQLite, `SqliteStore`). Der Schlüssel des Geräts liegt im sicheren
  Speicher des Systems, unter Linux als `identity.json` (0600); siehe
  „Geräteschlüssel und Datensicherung des Systems“.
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

## Bilder und Dateien (Blobs)

```dart
final ref = await sync.putBlob(fotoBytes, type: 'image/jpeg');
await sync.replica.set('notes', id, {'foto': ref.toJson()});

// Anzeigen: lokal sofort, sonst bei Bedarf vom Relay oder einem Gerät.
EverSyncBlobImage(sync: sync, ref: BlobRef.tryParse(values['foto'])!);
// oder roh:
final bytes = await sync.blob(ref);
```

- Abgelegt in `<Verzeichnis>/blobs`, gleicher Inhalt nur einmal.
- Nach jeder Runde lädt `EverSync` neue Blobs zum Relay hoch, lädt nach
  `BlobPolicy` vorab und räumt höchstens einmal am Tag auf (Blobs ohne
  Verweis nach `collectAfter`, Standard 7 Tage).
- `EverSync.open(blobPolicy: BlobPolicy(prefetchMaxBytes: 2 << 20,
  prefetch: (ref) => …, allowPrefetch: () => imWlan))`: Standard ist,
  nichts vorab zu laden. Vorschaubilder sind ein eigenes Feld mit einem
  kleinen Blob, das `prefetch` auswählt.
- `blobs: false` schaltet Blobs ab.

## Widgets

| Widget | Zweck |
|---|---|
| `EverSyncStatusTile` | Statuszeile: „Synchronisiert über Pi · Zuletzt vor 3 min“, „Offline“, „Nur auf diesem Gerät“, mit „Jetzt synchronisieren“ |
| `EverSyncDevicesPage` | Status, gekoppelte Geräte und Relay, Entfernen mit Rückfrage, „Gerät hinzufügen“ (QR-Code und Code), „Mit Gerät oder Relay verbinden“ (scannen oder Code und Adresse eintippen), Hinweis auf ein übergangenes zweites Relay, „Powered by EverSync“ |
| `PoweredByEverSync` | Text aus `poweredByEverSync`, mit `onOpenLink` als Link auf `everSyncUrl` |
| `EverSyncBlobImage` | Bild aus einem Blob-Verweis, mit Platzhalter und Fehlerzeichen |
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

**Mindestversion: Flutter 3.38 (Dart 3.10).** Grund: `sqlite3` 3.x, das
SQLite über Build-Hooks auf allen Plattformen selbst mitbringt
(entschieden 11.12.2026). Die reinen Dart-Pakete (`eversync`,
`eversync_device`, `eversync_sqlite`) laufen weiter ab Dart 3.5.

- **Alle Plattformen:** SQLite kommt mit `sqlite3` 3.x; weder
  `sqlite3_flutter_libs` noch ein System-SQLite ist nötig. Apps, die selbst
  `sqlite3` 3.x nutzen (z. B. über `sqflite_common_ffi` oder aktuelles Drift),
  teilen sich dieselbe Version.
- **Android:** Berechtigung `INTERNET` (in Release-Builds nicht automatisch
  gesetzt).
- **macOS:** In den Entitlements `com.apple.security.network.server` und
  `com.apple.security.network.client`.
### Geräteschlüssel und Datensicherung des Systems

Der private Schlüssel des Geräts liegt im **sicheren Speicher des Systems**
(entschieden 10.12.2026, `docs/PLAN.md` A1): Keychain auf iOS und macOS
(nach dem ersten Entsperren, **nur dieses Gerät**, keine
iCloud-Synchronisierung), Keystore auf Android, Anmeldeinformationen unter
Windows. Unter Linux bleibt es bei `identity.json` (0600), weil dort kein
Schlüsselbund-Dienst vorausgesetzt werden soll. Eine vorhandene
`identity.json` zieht beim ersten Start in den sicheren Speicher um
(schreiben, zurücklesen, dann löschen). Eigene Ablage: `identityVault`.

Folge für Android Auto Backup und iCloud-Backup (A2): Wird eine Sicherung auf
ein anderes Gerät zurückgespielt, kommt der Schlüssel nicht mit. Das neue
Gerät erzeugt eine **eigene** Identität und gilt für die anderen als neues
Gerät; es wird einmal gekoppelt. `eversync.db` darf mitgesichert werden: Die
Daten sind dann sofort da, und der Rest kommt beim nächsten Sync. Zwei Geräte
mit demselben Schlüssel entstehen so nicht mehr.

macOS: Für die Keychain braucht die App das Entitlement
`keychain-access-groups` (siehe `flutter_secure_storage`).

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
- `test/identity_vault_test.dart`: sicherer Speicher (Einstellungen „nur
  dieses Gerät“), Umzug aus `identity.json`, unterbrochener Umzug,
  verschlucktes Schreiben, neue Identität nach zurückgespielter Sicherung
- `test/widgets_test.dart`: „Powered by EverSync“, Statustexte, QR-Code,
  Geräteseite (Geräte, übergangenes Relay, Einladung, Verbinden mit Fehlern,
  Entfernen)
