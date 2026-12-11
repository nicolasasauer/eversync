# eversync-server

Das Relay für eversync, gedacht für einen Raspberry Pi daheim. Es speichert
die Änderungen aller Apps, vergibt `seq`, stempelt die Serverzeit und
verteilt alles weiter. App-Logik kennt es nicht.

- **Gekoppelt wie ein Gerät.** Das Relay steht danach mit Rolle `relay` in
  der synchronisierten Geräteliste. Trägt man es auf einem Gerät ein, gilt
  es für alle Geräte des Namensraums. Wer aus der Liste entfernt wird,
  verliert auch beim Relay sofort den Zugang.
- **Eigenes TLS.** Das Relay hat ein eigenes Schlüsselpaar, die Geräte
  prüfen es am Fingerabdruck aus der Kopplung. Es läuft deshalb nicht hinter
  `tailscale serve`, sondern lauscht selbst auf allen Schnittstellen
  (Tailscale und Heimnetz).
- **Weboberfläche** auf einem eigenen Port: Einladung als QR-Code und Code,
  Geräte je Namensraum, Entfernen, Passwort ändern. Nur über HTTPS, mit
  Admin-Passwort.
- **Mehrere Apps und Konten.** Jeder Namensraum (z. B. `studiplan/bachelor`)
  hat seine eigene Geräteliste. Ein Gerät sieht und schreibt nur seinen
  Namensraum. Ein neuer Namensraum entsteht mit der ersten Kopplung.
- **SQLite** mit WAL und `synchronous = FULL`: Was das Relay bestätigt hat,
  übersteht auch einen Stromausfall.

## Betrieb mit Docker

```yaml
# docker-compose.yml
services:
  eversync:
    image: ghcr.io/nicolasasauer/eversync-server:latest
    container_name: eversync-server
    # Host-Netz: Das Relay sieht seine echten Adressen (Tailscale und
    # Heimnetz) und schreibt sie in die Einladung.
    network_mode: host
    restart: unless-stopped
    environment:
      EVERSYNC_NAME: Raspberry Pi
      # Sicherung auf einen anderen Datenträger (siehe „Sicherung“).
      EVERSYNC_BACKUP_DIR: /backups
    volumes:
      - eversync-data:/data
      # z. B. USB-Stick oder Netzlaufwerk; muss für UID 10001 beschreibbar
      # sein: sudo chown 10001 /mnt/usb/eversync-backups
      - /mnt/usb/eversync-backups:/backups

volumes:
  eversync-data:
```

```sh
docker compose up -d
docker logs eversync-server   # Admin-Passwort und Fingerabdruck
```

Das Image gibt es für `linux/arm64` (Pi 4/5 mit 64-Bit-System) und
`linux/amd64`. Es läuft als unprivilegierter Nutzer (UID 10001); alle Daten
liegen im Volume `/data`.

Beim ersten Start steht im Log:

```
Neues Admin-Passwort für die Weboberfläche: K7Q2-9MXA-3HDP-R8TV (bitte notieren; …)
Adressen: <Tailscale-IP>:8443, <IP im Heimnetz>:8443
Fingerabdruck (im Browser zu vergleichen): K7Q2…
```

Ports:

| Port | Zweck |
|---|---|
| 8443 | Sync-API für die Geräte (TLS, Anmeldung per Geräteschlüssel) |
| 8444 | Weboberfläche (HTTPS, Admin-Passwort) |

Die Weboberfläche nutzt dasselbe selbst signierte Zertifikat wie das Relay.
Der Browser warnt deshalb beim ersten Besuch. Der Fingerabdruck in den
Zertifikatsdetails (SHA-256) entspricht dem im Log, nur in anderer
Schreibweise; im Zweifel nur aus dem eigenen Netz oder dem Tailnet öffnen.

## Gerät verbinden

1. Weboberfläche öffnen (`https://<pi>:8444`), mit dem Admin-Passwort
   anmelden, „Gerät hinzufügen“.
2. In der App „Mit Relay verbinden“ und den QR-Code scannen. Ohne Kamera den
   Code und eine der angezeigten Adressen eintippen.
3. Fertig. Die App synchronisiert sofort. Alle anderen Geräte, die mit
   diesem Gerät gekoppelt sind, nutzen das Relay nach ihrem nächsten Sync
   ebenfalls.

Ohne Browser, direkt auf dem Pi (oder per SSH):

```sh
docker exec -it eversync-server eversync-server invite
```

Das gibt den QR-Code im Terminal aus (schwarz auf weiß, auch in hellen
Terminals richtig herum), dazu den Code zum Abtippen und die Adressen.
`invite` spricht den laufenden Server über `run/control.sock` im
Datenverzeichnis an (Verzeichnis 0700, nur für den Besitzer); unter Windows
gibt es das nicht, dort die Weboberfläche nutzen.

Eine Einladung gilt für ein Gerät und 5 Minuten. Den Namensraum bringt das
Gerät mit.

Vorerst gibt es höchstens ein Relay je Verbund. Ist schon eines gekoppelt,
lehnt die App ein zweites ab; erst das alte entfernen, dann das neue
koppeln.

## Wenn das Relay ausfällt

Die Geräte arbeiten weiter und synchronisieren dann direkt miteinander
(Relay zuerst, sonst p2p). Sie prüfen vor jeder Runde kurz (3 s), ob das
Relay antwortet, und wechseln selbständig zurück, sobald es wieder da ist.
Was in der Zwischenzeit nur direkt weitergereicht wurde, laden sie dann
hoch; es geht nichts verloren. Ein neu aufgesetztes Relay (leere Datei)
kennt die Geräte nicht mehr und muss neu gekoppelt werden; danach laden die
Geräte ihr ganzes Protokoll hoch.

## Kommandozeile

```
eversync-server [serve] [Optionen]
eversync-server reset-admin-password [--data DIR]
eversync-server invite [--data DIR]
eversync-server backup [--data DIR] [--backup-dir DIR]
eversync-server restore <Sicherungsverzeichnis> [--data DIR]
```

| Option | Umgebungsvariable | Standard |
|---|---|---|
| `--data` | `EVERSYNC_DATA` | `data` (im Image `/data`) |
| `--port` | `EVERSYNC_PORT` | `8443` |
| `--admin-port` | `EVERSYNC_ADMIN_PORT` | `8444` |
| `--bind` | `EVERSYNC_BIND` | `0.0.0.0` |
| `--name` | `EVERSYNC_NAME` | Rechnername |
| `--address host:port` (mehrfach) | `EVERSYNC_ADDRESSES` (Komma) | automatisch: alle eigenen IPs, Tailscale zuerst |
| `--max-drift-minutes` | `EVERSYNC_MAX_DRIFT_MINUTES` | `5` |
| `--backup-dir` | `EVERSYNC_BACKUP_DIR` | `<data>/backups` |
| `--backup-hours` | `EVERSYNC_BACKUP_HOURS` | `24` (`0` schaltet ab) |
| `--backup-keep` | `EVERSYNC_BACKUP_KEEP` | `7` |
| `--backup-blobs` | `EVERSYNC_BACKUP_BLOBS=1` | aus |
| `--rate-per-minute` | `EVERSYNC_RATE_PER_MINUTE` | `600` Anfragen je Gerät (Spitzen bis zur Hälfte sofort) |
| `--blob-dir` | `EVERSYNC_BLOB_DIR` | `<data>/blobs` |
| `--blob-max-mb` | `EVERSYNC_BLOB_MAX_MB` | `1024` (`0` = bis 4 GiB) |
| `--blob-quota-mb` | `EVERSYNC_BLOB_QUOTA_MB` | `10240` je Namensraum (`0` = unbegrenzt) |

`--address` braucht man nur, wenn die automatisch erkannten Adressen nicht
stimmen (z. B. ohne Host-Netz im Container oder hinter einer
Portweiterleitung).

Passwort vergessen:

```sh
docker exec eversync-server eversync-server reset-admin-password
docker restart eversync-server
```

## Begrenzung der Anfragen

Das Relay begrenzt Anfragen nach dem Token-Bucket-Verfahren, mit monotoner
Uhr (eine verstellte Wanduhr ändert nichts):

- **je Gerät** (angemeldet): `--rate-per-minute`, Standard 600 je Minute,
  Spitzen bis 300 sofort. Das reicht auch für Blobs (ein Block je Anfrage).
- **Anmeldung und Kopplung je IP-Adresse** (`/v1/challenge`,
  `/v1/session`, `/v1/pair`, Anfragen mit ungültigem Token): 30 je Minute,
  Spitzen bis 20.

Darüber antwortet das Relay mit `429` und `Retry-After`. Die Geräte werten
das wie jeden anderen Fehler: Die Runde scheitert, die Outbox bleibt, der
Planer versucht es mit wachsender Pause erneut. Im Log steht höchstens eine
Meldung je Gerät oder Adresse und Minute.

## Blobs (Bilder, Dateien)

Geräte laden Blobs, auf die ihre Daten verweisen, zum Relay hoch; andere
Geräte holen sie dort ab (`docs/PROTOKOLL.md`, Abschnitt 2a). Je Namensraum
gibt es ein eigenes Verzeichnis unter `<data>/blobs` (Name = gekürzter
SHA-256 des Namensraums). Ein Gerät sieht nur die Blobs seines
Namensraums; gleicher Inhalt in zwei Apps liegt deshalb zweimal da. Das
Kontingent gilt je Namensraum; ist es erschöpft, lehnt das Relay weitere
Blobs ab (507), Änderungen kommen weiter an.

Einmal am Tag räumt der Server auf: Blobs, auf die **keine** Änderung im
Protokoll verweist (abgebrochene oder nie genutzte Uploads), und liegen
gebliebene Teilübertragungen, jeweils erst nach 7 Tagen. Das Relay kennt den
aktuellen Zustand der Apps nicht (keine App-Logik); ein ersetztes Foto
bleibt deshalb, solange eine alte Änderung darauf verweist. Auf den Geräten
räumt `DeviceMesh.collectBlobGarbage` ersetzte Fotos auf.

**Sicherung der Blobs:** standardmäßig aus (sie können groß sein). Mit
`--backup-blobs` (`EVERSYNC_BACKUP_BLOBS=1`) nimmt die laufende Sicherung
die fertigen Blobs mit (`blobs/` in der Sicherung, keine
Teilübertragungen). Blobs sind unveränderlich und nach ihrem Inhalt
benannt; was schon in der vorigen Sicherung liegt, wird hart verlinkt statt
kopiert. Sieben Sicherungen belegen so kaum mehr Platz als eine, sofern das
Ziel ein Dateisystem mit harten Links ist. Neu kopierte Blobs werden gegen
ihren Hash geprüft; passt einer nicht, scheitert die Sicherung (im Log),
eine halbe entsteht nie. `restore` spielt die Blobs zurück; vorhandene
bleiben. Ohne den Schalter: `<data>/blobs` selbst sichern, z. B. mit
`rsync`.

## Daten und Sicherung

Im Datenverzeichnis:

| Datei | Inhalt |
|---|---|
| `relay.db` | alle Änderungen aller Namensräume (SQLite, WAL) |
| `identity.json` | Schlüssel und Zertifikat des Relays (nur für den Besitzer lesbar) |
| `admin.json` | Hash des Admin-Passworts (PBKDF2-SHA-256) |

Dazu `relay.lock`: Solange ein Server läuft, hält er diese Sperre. Ein
zweiter Server auf demselben Verzeichnis und `restore` werden abgelehnt.

Geht `relay.db` verloren, befüllen die Geräte ein neues Relay von selbst,
aber nur mit dem, was sie noch haben. Ist ein Gerät verloren gegangen (Handy
weg, App gelöscht), hat oft nur noch das Relay seine Änderungen. Geht
`identity.json` verloren, hat das Relay einen neuen Fingerabdruck und alle
Geräte müssen neu gekoppelt werden. Deshalb sichert der Server laufend.

### Sicherung

Der Server schreibt alle 24 Stunden eine Sicherung (beim Start sofort, wenn
die letzte älter ist) und behält die neuesten 7:

```
<backup-dir>/eversync-20261011T031500123Z/
  relay.db        konsistente Kopie im laufenden Betrieb (VACUUM INTO), geprüft
  identity.json   Schlüssel des Relays
  admin.json      Hash des Admin-Passworts
```

- Eine Sicherung entsteht erst in einem verborgenen Verzeichnis und wird
  nach der Prüfung (`PRAGMA integrity_check`) umbenannt. Was `eversync-…`
  heißt, ist vollständig.
- Sie enthält den privaten Schlüssel und ist nur für den Besitzer lesbar
  (Verzeichnis 0700, Dateien 0600). Wer sie anderswo ablegt, sollte das
  beibehalten.
- **Auf einen anderen Datenträger legen** (`--backup-dir`, im Container
  `EVERSYNC_BACKUP_DIR` mit eigenem Volume, siehe oben). Liegt sie auf
  derselben SD-Karte, hilft sie nur gegen eine kaputte Datei, nicht gegen
  eine kaputte Karte.
- Fehlschläge stehen im Log (`Sicherung fehlgeschlagen: …`), der Server
  läuft weiter.
- Sofort sichern, auch neben dem laufenden Server:
  `docker exec eversync-server eversync-server backup`

### Wiederherstellen

```sh
docker stop eversync-server
docker run --rm -v eversync-data:/data -v /mnt/usb/eversync-backups:/backups \
  ghcr.io/nicolasasauer/eversync-server restore /backups/eversync-20261011T031500123Z
docker start eversync-server
```

`restore` spielt `relay.db`, Schlüssel und Passwort zurück und legt
vorhandene Dateien mit der Endung `.vor-wiederherstellung-…` daneben. Die
Geräte erkennen das Relay am Schlüssel wieder, eine neue Kopplung ist nicht
nötig.

Wichtig: `relay.db` bekommt dabei eine **neue Server-Kennung**. Die Geräte
laden daraufhin alles hoch, was der Sicherung fehlt, und holen alles neu ab.
Eine Kopie, die man von Hand zurückkopiert (etwa mit `sqlite3 .backup`),
behielte die alte Kennung. Die Geräte hielten das Relay dann für
unverändert, und Änderungen nach dem Zeitpunkt der Kopie gingen verloren.
Deshalb immer `restore` verwenden.

Bekannte Grenze (bis nach 1.0): Wer zum Relay gehört, steht in `relay.db`.
Nach `restore` gilt deshalb die Geräteliste vom Zeitpunkt der Sicherung,
bis das erste Gerät das Relay neu befüllt hat. Ein Gerät, das **nach** der
Sicherung entfernt wurde, ist bis dahin wieder zugelassen; eines, das nach
der Sicherung gekoppelt wurde, wird bis dahin abgewiesen und muss, wenn es
das einzige ist, neu gekoppelt werden. Deshalb nach `restore` zuerst ein
anderes, länger gekoppeltes Gerät synchronisieren lassen und ein verlorenes
Gerät danach in der Weboberfläche erneut entfernen.

## Ohne Docker

```sh
cd server
dart compile exe bin/eversync_server.dart -o eversync-server
./eversync-server --data /var/lib/eversync
```

Braucht `libsqlite3` (`apt install libsqlite3-0`).

## Tests

```sh
dart test
```

- `test/relay_server_test.dart`: über echtes TLS mit SQLite-Datei: Kopplung
  per QR-Code und Code, Relay in der Geräteliste gilt für alle Geräte,
  Einladung nur einmal, ungekoppelte Geräte, Trennung der Namensräume,
  Entfernen (vom Gerät und in der Weboberfläche), Neustart
- `test/admin_test.dart`: Weboberfläche: Anmeldung, Sperre nach
  Fehlversuchen, Einladung mit QR-Code bis zur Kopplung, CSRF und Ursprung,
  Maskierung von Gerätenamen, Entfernen mit Rückfrage, Passwort ändern,
  Abmelden und Ablauf
- `test/cli_test.dart`: erster Start (Passwort im Log, Identität), Neustart
  mit derselben Identität, `reset-admin-password`, Dateirechte, Optionen
- `test/blob_e2e_test.dart`: Foto über das Relay von einem Gerät zum
  anderen, Namensräume getrennt, Geräte liefern aus und nehmen nichts an,
  Kontingent, Optionen
- `test/invite_test.dart`: `invite` neben dem laufenden Server, Kopplung
  mit dem ausgegebenen Code, Code nur einmal gültig, Rechte und Aufräumen
  des Steuer-Sockets, liegen gebliebener Socket, ohne Server, Terminal-QR
  enthält genau die Module des QR-Codes
- `test/rate_limit_test.dart`: Token-Bucket, Anmeldung je IP, falsche
  Tokens, Sync je Gerät gebremst ohne Verlust, Option
- `test/blob_gc_test.dart`: Aufräumen nur ohne Verweis und nach der
  Wartefrist, Teilübertragungen, nachgehende Uhr
- `test/backup_blobs_test.dart`: Sicherung mit und ohne Blobs, harte
  Links zwischen Sicherungen, verfälschter Blob, `restore`, CLI
- `test/backup_test.dart`: Sicherung vollständig und nur für den Besitzer
  lesbar, Aufräumen, Zeitplan, Fehler nur im Log (auch bei unlesbarem
  Ziel), vor- und nachgehende Uhr; Ende zu Ende mit echten
  Geräten: Sicherung im Betrieb, Ausfall, `restore`, weiter ohne neue
  Kopplung, nichts verloren; `restore` neben laufendem Server abgelehnt
