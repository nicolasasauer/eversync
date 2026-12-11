# eversync_device

Eigene Geräte direkt miteinander synchronisieren, im Tailnet oder im lokalen
WLAN ohne Tailscale. Reines Dart (`dart:io`), läuft auf Android, iOS,
Windows, macOS und Linux.

- **Identität:** Jedes Gerät hat ein eigenes Schlüsselpaar (ECDSA P-256)
  mit selbst signiertem Zertifikat (`DeviceIdentity`). Der Fingerabdruck des
  Zertifikats ist die Geräteidentität. Der private Schlüssel verlässt das
  Gerät nie; die App legt `identity.toJson()` im sicheren Speicher ab.
- **Server auf dem Gerät** (`DeviceServer`): dieselbe Sync-API wie das Relay,
  immer über TLS. Nur gekoppelte Geräte kommen durch: Sie melden sich mit
  einer signierten Challenge an (ohne Uhrzeit, verstellte Uhren stören also
  nicht) und bekommen ein kurzlebiges Sitzungs-Token.
- **Client** (`DeviceTransport`): prüft die Gegenstelle am Fingerabdruck
  (keine Zertifizierungsstelle) und probiert ihre Adressen der Reihe nach,
  die zuletzt erfolgreiche zuerst.
- **Kopplung:** Ein gekoppeltes Gerät erzeugt eine Einladung, die genau
  einmal und 5 Minuten gilt, als QR-Code (`invitation.uri`, mit allen
  Adressen) oder als Code zum Abtippen (`invitation.code`, 16 Zeichen, z. B.
  `K7Q2-9MXA-3HDP-R8TV`). Der Code enthält den Anfang des Fingerabdrucks,
  ein Angreifer im selben Netz kann sich also nicht dazwischenschalten. Nach
  5 Fehlversuchen ist die Einladung verbraucht.
- **Geräteliste:** Sie wird selbst synchronisiert (reservierte Sammlung
  `_devices`). Wer ein Gerät mit irgendeinem gekoppelten Gerät koppelt, ist
  nach dem nächsten Sync mit allen gekoppelt; der Sync läuft in beide
  Richtungen, ohne dass auf dem anderen Gerät etwas eingerichtet werden
  muss. `remove()` entzieht einem Gerät überall den Zugang.
- **Relay als Gerät:** Das Relay (`eversync-server`) wird genauso gekoppelt
  und steht mit Rolle `relay` in der Liste (`DeviceRecord.isRelay`).
  `DeviceMesh.syncAll()` synchronisiert dann auch mit ihm; der `SyncClient`
  erkennt am `hello`, dass es ein Relay ist (Outbox, Uhrkorrektur). Seine
  Einladung enthält keinen Namensraum, das Gerät bringt seinen mit.
- **`PeerGate`:** Anmeldung (signierte Challenge, Sitzung je Namensraum)
  und Kopplung, gemeinsam für den Server auf dem Gerät und das Relay. Wer
  dazugehört, entscheidet eine `Membership`.

```dart
final mesh = await DeviceMesh.start(
  replica: replica,          // z. B. auf SqliteStore
  identity: identity,        // DeviceIdentity.generate() beim ersten Start
  name: 'Laptop',
  port: 47811,
);

// Gerät A: Einladung anzeigen
final invitation = await mesh.invite();
showQr(invitation.uri.toString());
showText(invitation.code);

// Gerät B: QR-Code scannen oder Code abtippen
await mesh.pair(PairingTarget.fromUri(Uri.parse(scanned)));
await mesh.pair(PairingTarget.fromCode(typed, addresses: discovered));

// danach auf allen Geräten: automatisch über den Sync-Planer …
final scheduler = SyncScheduler(replica: replica, jobs: [mesh.job])..start();
// … oder von Hand
await mesh.syncAll();
```

## Blobs (Bilder, Dateien)

Mit `DeviceMesh.start(blobs: FileBlobStore.open(...))`:

- `uploadBlobsToRelay()`: lädt Blobs, auf die der aktuelle Zustand verweist,
  zum Relay hoch (nach jeder Runde aufrufen; Bestätigtes wird gemerkt).
- `fetchBlob(ref)`: bei Bedarf holen, lokal, sonst vom Relay, sonst direkt
  von einem gekoppelten Gerät. Jede Quelle wird geprüft.
- `prefetchBlobs(maxBlobBytes:, include:, allowed:)`: vorab laden, etwa nur
  Vorschaubilder (`include`) und nur im WLAN (`allowed` fragt die App).
- `collectBlobGarbage(grace:)`: entfernt lokale Blobs ohne Verweis (auch
  ersetzte Fotos) nach einer Wartefrist (Standard 7 Tage).
- Der Server auf dem Gerät liefert eigene Blobs aus, nimmt aber keine an.

Vorschaubilder sind Sache der App: ein zweites Feld mit einem kleinen Blob
(z. B. `thumb`), das `include` beim Vorabladen auswählt.

## Grenzen (Stand Oktober 2026)

- Geräte im WLAN *ankündigen* (mDNS/Bonjour) geht in reinem Dart nicht; das
  kommt mit `eversync_flutter`. Bis dahin liefert der QR-Code die Adressen,
  beim Code gibt die App sie mit (z. B. Tailscale-Name).
- Eine Geräteliste pro Namensraum: Ein Gerät mit zwei Konten koppelt sich
  für jedes Konto einmal.
- Ohne Relay gibt es keine Quarantäne für Änderungen mit vorgehender Uhr
  (siehe Konzept, Abschnitt 7).
- Ende-zu-Ende-Verschlüsselung der Daten folgt später (zunächst optional).

## Tests

```sh
dart test
```

- `test/identity_test.dart`: Schlüssel, Signaturen, Fingerabdruck, Codes und
  QR-Inhalt
- `test/user_journey_test.dart`: Abläufe aus Nutzersicht: zwei Geräte direkt verbinden, über das Relay verbinden, von direkt zum Relay wechseln (ohne Verlust, ohne doppeltes Hochladen)
- `test/mesh_test.dart`: über echtes TLS (Loopback): Kopplung per QR-Code und
  Code, beide Richtungen, drittes Gerät über ein anderes, Einladung nur
  einmal, Ablauf, Fehlversuche, falscher Namensraum, Angreifer dazwischen,
  ungekoppelte und gefälschte Geräte, Entfernen, Sitzungsablauf,
  Adress-Rangfolge, Offline, geänderte Adressen, Sync-Planer mit
  `mesh.job`
