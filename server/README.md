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
    volumes:
      - eversync-data:/data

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

`--address` braucht man nur, wenn die automatisch erkannten Adressen nicht
stimmen (z. B. ohne Host-Netz im Container oder hinter einer
Portweiterleitung).

Passwort vergessen:

```sh
docker exec eversync-server eversync-server reset-admin-password
docker restart eversync-server
```

## Daten und Sicherung

Im Datenverzeichnis:

| Datei | Inhalt |
|---|---|
| `relay.db` | alle Änderungen aller Namensräume (SQLite, WAL) |
| `identity.json` | Schlüssel und Zertifikat des Relays (nur für den Besitzer lesbar) |
| `admin.json` | Hash des Admin-Passworts (PBKDF2-SHA-256) |

Geht `relay.db` verloren, ist nichts verloren: Jedes Gerät hat seine Daten
vollständig und befüllt ein neues Relay von selbst. Geht `identity.json`
verloren, hat das Relay einen neuen Fingerabdruck und muss neu gekoppelt
werden. Eine Sicherung der beiden Dateien (z. B. nächtlich auf ein anderes
Gerät) spart also nur Arbeit. Für eine konsistente Kopie von `relay.db`
im laufenden Betrieb `sqlite3 relay.db ".backup kopie.db"` verwenden.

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
