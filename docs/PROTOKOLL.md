# eversync-Protokoll, Version 1

Stand: 10.12.2026. Diese Datei legt fest, was zwischen Geräten und Relay über die Leitung geht und was davon dauerhaft gespeichert wird. Was hier steht, ändert sich in Version 1 nur abwärtskompatibel (Abschnitt 6). Die Beispiele sind als Goldendateien in `packages/eversync/test/golden/` und `packages/eversync_device/test/golden/` hinterlegt und werden in der CI gegen den Code geprüft.

Hintergrund und Begründungen: `docs/KONZEPT.md`, Abschnitte 5–8.

## 1. Grundsätze

- Alles, was synchronisiert wird, ist eine **Änderung** (`Change`). Änderungen sind unveränderlich und weltweit eindeutig (`id`).
- Zusammenführung je Feld nach HLC, bei Gleichstand nach `id`. Sie ist kommutativ, assoziativ und idempotent; Reihenfolge und Duplikate spielen keine Rolle.
- Das Relay kennt keine App-Logik. Es speichert Änderungen, vergibt `seq` und verteilt sie.
- **Unbekanntes bleibt erhalten:** unbekannte Schlüssel einer Änderung, unbekannte Operationen und unbekannte Fähigkeiten werden aufbewahrt und unverändert weitergereicht, nie verworfen.
- Uhren sind nicht vertrauenswürdig. Reihenfolge über HLC und `seq`, nie über die Wanduhr allein.
- Transport: JSON (UTF-8) über HTTPS. Zwischen Geräten und zum Relay immer TLS mit dem Fingerabdruck aus der Kopplung (Abschnitt 4).

## 2. Änderung (`Change`)

```json
{
  "id": "01JABCDEF0123456789ABCDEFG",
  "app": "focus-flow",
  "collection": "sessions",
  "entity": "s-42",
  "op": "set",
  "fields": {"note": "Analysis", "minutes": 25},
  "hlc": "2026-10-04T08:15:30.123Z-0001-laptop",
  "device": "laptop",
  "schema": 3,
  "receivedAt": "2026-10-04T08:15:31.000Z",
  "maxDrift": 300000
}
```

| Schlüssel | Typ | Pflicht | Bedeutung |
|---|---|---|---|
| `id` | String, nicht leer | ja | weltweit eindeutige ID |
| `app` | String, nicht leer | ja | Namensraum (am Relay höchstens 200 Zeichen, ohne Steuerzeichen, ohne Leerraum am Rand) |
| `collection` | String, nicht leer | ja | Sammlung; mit `_` beginnende sind reserviert (`_eversync`, `_devices`) |
| `entity` | String, nicht leer | ja | ID des Datensatzes |
| `op` | String, nicht leer | ja | `set`, `delete`, `append`, `resolve`; **andere Werte sind erlaubt** und werden aufbewahrt |
| `fields` | Objekt | nein (Standard `{}`) | bei `set` die geänderten Felder, bei `append` der Inhalt; Werte beliebiges JSON |
| `hlc` | String | ja | Hybrid Logical Clock, siehe unten |
| `device` | String, nicht leer | ja | HLC-Kennung des erzeugenden Geräts |
| `schema` | Ganzzahl | ja | Schemaversion der App beim Erzeugen |
| `receivedAt` | Zeitpunkt | nur mit `maxDrift` | Serverzeit des **ersten** Empfangs; einmal gesetzt, nie überschrieben |
| `maxDrift` | Ganzzahl ≥ 0 (ms) | nur mit `receivedAt` | erlaubter Vorlauf der HLC gegenüber `receivedAt` |
| `seq` | Ganzzahl | nein | nur in Pull-Antworten zur Information; **beim Lesen ignoriert**, gehört nicht zur Änderung |
| alle anderen | beliebiges JSON | nein | bleiben erhalten (`Change.extra`) |

**Zeitpunkt:** genau `yyyy-MM-ddTHH:mm:ss.SSSZ` in UTC (immer drei Nachkommastellen, nur gültige Daten).

**HLC:** `<Zeitpunkt>-<Zähler>-<Gerät>`, der Zähler als vier oder mehr Hex-Ziffern in Kleinbuchstaben. Ordnung: Zeitpunkt, dann Zähler, dann Gerät; bei gleicher HLC entscheidet `id`.

**Zukunftsdatiert** ist eine Änderung mit `hlc.millis > receivedAt + maxDrift`. Sie geht in Quarantäne (Konzept, Abschnitt 7) statt ihren Wert durchzusetzen.

**Reserviert: `enc` (Ende-zu-Ende-Verschlüsselung, entschieden 10.12.2026).** Der Schlüssel `enc` ist für verschlüsselte Inhalte vorgesehen und wird in v1 von niemandem erzeugt. Geplante Form: ein Objekt mit mindestens `keyId` (Schlüssel des Namensraums) und dem Chiffrat; `fields` bleibt dann leer. Schon jetzt gilt: Eine Änderung mit `enc` wird wie jede andere gespeichert, gestempelt und weitergereicht, `enc` bleibt unverändert erhalten, und wer sie nicht entschlüsseln kann, wendet nur `fields` an. App-eigene Schlüssel dürfen nicht `enc` heißen.

Eine Änderung, die diese Form verletzt oder als JSON größer als 256 KiB ist (`Relay.maxChangeBytes`), wird mit Grund abgelehnt (`rejected`), der Rest des Stapels wird trotzdem angenommen. Große Inhalte gehören später in Blobs.

## 2a. Blobs (Meilenstein 5, Teil 1)

Große Inhalte (Bilder, Dateien) stehen nicht in der Änderung, sondern als **Verweis** in einem Feld:

```json
{"$blob": "sha256:<64 Hex-Ziffern, klein>", "size": 123456, "type": "image/jpeg"}
```

- Inhaltsadressiert und unveränderlich: Adresse = SHA-256 über den Inhalt (entschieden 10.12.2026: über den Klartext; mit Ende-zu-Ende-Verschlüsselung später `sha256-enc`). Ein geändertes Bild ist ein neuer Blob mit neuem Verweis.
- Für die Zusammenführung ist der Verweis ein gewöhnlicher Wert (Feld-LWW). Verweise mit unbekanntem Verfahren bleiben erhalten, werden aber nicht geladen.
- `type` ist nur Information. Ein Blob ist höchstens 4 GiB groß.
- **Manifest** für die Übertragung: `{"hash", "size", "blockSize": 262144, "blocks": [<SHA-256 je Block>]}`. Blöcke zu 256 KiB, der letzte kürzer, ein leerer Blob hat keine Blöcke. Jeder Block wird beim Empfang einzeln geprüft, das Ganze vor dem Sichtbarwerden noch einmal. Eine abgebrochene Übertragung wird mit den fehlenden Blöcken fortgesetzt.
- Endpunkte (Relay und Geräte, gleiche Anmeldung wie `/v1/changes`; nur wenn `hello` die Fähigkeit `blobs` meldet, sonst 404):

| Anfrage | Antwort |
|---|---|
| `GET /v1/blobs/<hash>` | Manifest, 404 wenn nicht (vollständig) vorhanden |
| `PUT /v1/blobs/<hash>` mit Manifest | `{"missing": [<Block>, …]}`: Übertragung beginnen oder fortsetzen. 413 zu groß, 507 Kontingent erschöpft |
| `GET /v1/blobs/<hash>/<Block>` | `{"data": "<Base64>"}` |
| `PUT /v1/blobs/<hash>/<Block>` mit `{"data": "<Base64>"}` | `{"missing": […], "complete": true/false}`. 409 ohne begonnene Übertragung, 422 Block passt nicht |

  Der Empfänger prüft jeden Block gegen das Manifest und das Ganze gegen den Hash. Fehlt nach `PUT /v1/blobs/<hash>` nichts mehr (leerer Blob, alle Blöcke schon da), ist der Blob danach vorhanden. Blöcke gehen als Base64 in JSON, damit alle Endpunkte dieselbe Form haben (etwa ein Drittel mehr Daten; im Tailnet hinnehmbar).

## 3. Sync-Endpunkte (Relay und Geräte)

Gleich für Relay und Gerät (`SyncApi`). Fehler: HTTP-Status ≠ 2xx mit Körper `{"error": "<Text>"}`.

### `GET /v1/hello`

```json
{"serverId": "…", "protocol": 1, "time": 1791101731000, "maxDrift": 300000,
 "role": "relay", "capabilities": ["stamps", "timeSource"]}
```

- `serverId`: Kennung des Speichers. Ändert sie sich, gilt die Gegenstelle als neu: Cursor zurücksetzen, alles hochladen (Neubefüllung).
- `protocol`: muss `1` sein, sonst bricht der Client die Runde ab.
- `time`: Serverzeit in ms seit Epoche; `maxDrift` in ms.
- `role`: `relay` oder `device`; fehlt sie, gilt `relay`.
- `capabilities`: `stamps` (vergibt `seq` und Serverstempel, bestätigt dauerhaft) und `timeSource` (Clients korrigieren ihre Uhr). Fehlt die Liste, gilt: Relay beide, Gerät keine. Unbekannte Fähigkeiten bleiben erhalten. Der Client nutzt nur Fähigkeiten, die ihm die Geräteliste zugesteht.
- `device`: bei `role: device` die Gerätekennung (Schutz vor Sync mit sich selbst).

### `POST /v1/changes`

Anfrage `{"changes": [<Change>, …]}`, höchstens 500 Änderungen und 16 MiB, sonst `413`.

```json
{"accepted": ["id1"], "duplicate": ["id2"], "rejected": [{"id": "id3", "reason": "…"}]}
```

`accepted` und `duplicate` gelten beide als bestätigt (Outbox leeren). `rejected[].id` ist `null`, wenn keine ID lesbar war.

### `GET /v1/changes?app=<app>&after=<seq>&limit=<n>`

```json
{"changes": [{…, "seq": 7}], "lastSeq": 7, "more": false}
```

`lastSeq` ist der Cursor für die nächste Anfrage, unabhängig davon, ob Änderungen gefiltert wurden. Der Client speichert empfangene Änderungen und den Cursor in **einer** Transaktion.

### Nur Geräte: `POST /v1/poke`

Körper `{}`. Antwort `{"relay": true|false}`: ob das Gerät selbst ein Relay erreicht. Wer die Antwort nicht versteht oder keine bekommt, behandelt sie wie fehlend (ältere Version).

Kopfzeile `x-eversync-fallback: 1` an jeder Anfrage: Der Absender erreicht gerade kein Relay und möchte direkt versorgt werden.

## 4. Anmeldung und Kopplung (`eversync_device`, Relay)

### Verbindung
TLS mit selbst signiertem Zertifikat je Gerät bzw. Relay. Der Client prüft den Fingerabdruck des Zertifikats gegen die Geräteliste; eine Zertifizierungsstelle gibt es nicht. **Fingerabdruck** = Crockford-Base32 (`0-9A-Z` ohne `I L O U`, Großbuchstaben, ohne Auffüllung, letzte Gruppe mit Nullbits aufgefüllt) des SHA-256 über das DER-Zertifikat, also 52 Zeichen. Alle Base32-Werte im Protokoll (Challenge, Geheimnis, Code) nutzen dieses Alphabet; beim Lesen von Geheimnis und Code werden Kleinbuchstaben, `I`/`L` als `1`, `O` als `0` toleriert und `-` sowie Leerzeichen ignoriert („normalisiert“).

### Sitzung
1. `GET /v1/challenge` (ohne Anmeldung) → `{"challenge": "<Base32>", "role": "device"|"relay"}`. Eine Challenge gilt 60 s und nur einmal.
2. `POST /v1/session` mit `{"device": "<Fingerabdruck>", "app": "<Namensraum>", "challenge": "…", "signature": "<Base64>"}`. Signiert wird der UTF-8-Text `eversync-session-v1|<Fingerabdruck der Gegenstelle>|<challenge>`.
3. Antwort `{"token": "…"}`, gültig 1 Stunde, für genau diesen Namensraum. Weitere Anfragen mit `Authorization: Bearer <token>`. Bei jeder Anfrage prüft die Gegenstelle, ob das Gerät noch in der Geräteliste steht; sonst `401`.

### Kopplung
- **Einladung** (QR-Code): `eversync://pair?v=1&app=<Namensraum>&fp=<Fingerabdruck>&s=<Geheimnis>&n=<Name>&a=<host:port>&a=…`. Beim Relay fehlt `app` (das neue Gerät bringt seinen Namensraum mit).
- **Code zum Abtippen:** 16 Zeichen Crockford-Base32 in Vierergruppen: die ersten 10 Zeichen des Fingerabdrucks und das 6-stellige Geheimnis. Keine Adresse; die Gegenstelle wird gesucht oder die Adresse eingegeben.
- Eine Einladung gilt standardmäßig 5 Minuten, für genau ein Gerät, und ist nach 5 Fehlversuchen verbraucht.
- `POST /v1/pair` mit `{"app": "…", "joiner": <Geräteeintrag>, "proof": "<Base64>", "signature": "<Base64>"}`. `proof` = HMAC-SHA-256 mit dem normalisierten Geheimnis als Schlüssel über `eversync-pair-v1|<Fingerabdruck Einladender>|<Fingerabdruck Neuer>|<app>`; `signature` ist die Signatur des Neuen über `proof`.
- Antwort `{"inviter": <Geräteeintrag>}`. Der Neue prüft, dass der Fingerabdruck zur Verbindung passt.

### Geräteliste
Reservierte Sammlung `_devices`, ein Datensatz je Gerät (Entity = Fingerabdruck), Felder `certificate`, `deviceId`, `name`, `addresses` und `role` (nur wenn nicht `device`). Sie wird wie jede andere Sammlung synchronisiert; Entfernen ist ein `delete`.

## 5. Speicher

`SqliteStore` (Geräte) und `SqliteRelayStore` (Relay) kennzeichnen ihre Dateien mit `PRAGMA application_id` und `PRAGMA user_version`. Eine neuere Schemaversion wird nicht geöffnet. Änderungen stehen im Speicher in derselben JSON-Form wie auf der Leitung, unbekannte Schlüssel eingeschlossen.

## 6. Kompatibilität

- **Erlaubt in Version 1** (ohne `protocol: 2`): neue optionale Schlüssel in Änderungen und Antworten, neue Operationen, neue Fähigkeiten, neue Endpunkte. Ältere Gegenstellen bewahren Unbekanntes auf und reichen es weiter; neue Gegenstellen müssen mit dem Fehlen des Neuen umgehen.
- **Nicht erlaubt in Version 1:** Bedeutung oder Typ vorhandener Schlüssel ändern, Pflichtfelder hinzufügen, Formate (Zeitpunkt, HLC, signierte Texte, Code) ändern, Merge-Regeln vorhandener Operationen ändern. Dafür braucht es `protocol: 2` und einen Übergang, in dem beide Versionen gesprochen werden.
- Die Goldendateien sind der Prüfstein: Ein Test schlägt fehl, wenn sich die Form ändert. Wer sie anpasst, ändert das Protokoll und muss diese Datei und gegebenenfalls `protocol` mit anpassen.
