# Prüfliste: eversync auf echten Geräten

Für Schritt 14 in `docs/PLAN.md`. Die CI prüft alles, was ohne echte Geräte geht (Linux, Windows, Docker-Image). Diese Liste deckt den Rest ab: Kamera, sicherer Speicher, Hintergrund, Netzwechsel, der Pi im Tailnet. Durchführen muss sie Nicolas; Logs und Auffälligkeiten bitte notieren (Spalte „Ergebnis“), dann behebt sie eine Session.

Geräte: mindestens ein Android-Handy, ein Windows- oder Linux-Laptop, der Pi mit Docker. Wenn vorhanden: iPhone/iPad, Mac.

## A. Relay auf dem Pi

| # | Schritt | Erwartet | Ergebnis |
|---|---|---|---|
| A1 | Container nach `server/README.md` starten (Host-Netz, Volume für `/data`, eigenes Volume für Sicherungen) | Log zeigt Admin-Passwort (einmal), Fingerabdruck, Adressen mit Tailscale-IP zuerst | |
| A2 | Weboberfläche `https://<pi>:8444` im Browser, Fingerabdruck vergleichen, anmelden | Zertifikatswarnung einmal, Fingerabdruck stimmt mit dem Log überein | |
| A3 | `docker exec -it eversync-server eversync-server invite` | QR-Code im Terminal (lesbar, schwarz auf weiß), Code, Adressen | |
| A4 | `docker restart eversync-server` | Startet wieder, gleicher Fingerabdruck, kein neues Passwort | |
| A5 | `docker exec eversync-server eversync-server backup` und `ls` auf dem Sicherungs-Volume | Verzeichnis `eversync-…` mit `relay.db`, `identity.json`, `admin.json`, Rechte 0700/0600 | |
| A6 | Strom am Pi kurz trennen, wieder an | Startet von selbst, Daten vollständig | |

## B. Koppeln

| # | Schritt | Erwartet | Ergebnis |
|---|---|---|---|
| B1 | Handy: „Mit Gerät oder Relay verbinden“, QR-Code aus A3 scannen | Kamera fragt nach Erlaubnis, nach dem Scan gekoppelt, Relay in der Geräteliste | |
| B2 | Laptop: denselben Weg per **Code** (abgetippt) und Adresse | Gekoppelt; auf dem Handy erscheint der Laptop nach dem nächsten Sync in der Liste | |
| B3 | Code absichtlich falsch tippen (5×), dann richtig | Nach 5 Fehlversuchen ist die Einladung verbraucht; neue Einladung nötig | |
| B4 | Einladung 6 Minuten liegen lassen, dann verwenden | Abgelehnt (abgelaufen) | |
| B5 | Gerät in der Weboberfläche entfernen | Das Gerät bekommt keine Daten mehr (Status: Fehler/abgelehnt), die anderen sehen es nach dem Sync nicht mehr | |

## C. Sync im Alltag

| # | Schritt | Erwartet | Ergebnis |
|---|---|---|---|
| C1 | Auf dem Handy etwas ändern | Laptop zeigt es nach wenigen Sekunden (Relay erreichbar) | |
| C2 | Handy in den Flugmodus, ändern; Laptop ändert dasselbe Feld eines anderen Datensatzes und ein anderes Feld desselben Datensatzes; Handy wieder online | Alles kommt zusammen, keine Änderung fehlt; bei demselben Feld gewinnt die spätere | |
| C3 | Pi aus (A6 ohne Neustart), Handy und Laptop im selben WLAN ändern | Sie synchronisieren direkt miteinander (Status „direkt“); nach dem Einschalten des Pi landet alles auch dort | |
| C4 | Uhr des Handys um eine Stunde vorstellen, ändern, Uhr zurück | Änderung kommt an; Status meldet Uhrabweichung bzw. Quarantäne wie in `docs/KONZEPT.md` Abschnitt 7 beschrieben | |
| C5 | App im Hintergrund (Handy), auf dem Laptop ändern, App wieder öffnen | Beim Öffnen sofort eine Runde, Änderung sichtbar | |
| C6 | WLAN wechseln bzw. mobiles Netz an/aus bei geöffneter App | Kurz danach eine Runde (Netzwechsel), kein Fehlerzustand, der bleibt | |
| C7 | Viele Änderungen schnell hintereinander (z. B. 50) | Alle kommen an; kein 429 im Status (bei 600/min je Gerät) | |

## D. Gerät verloren, neu, zurückgespielt

| # | Schritt | Erwartet | Ergebnis |
|---|---|---|---|
| D1 | App auf dem Handy löschen und neu installieren | Neues Gerät (neue Identität), einmal koppeln, danach alle Daten wieder da | |
| D2 | Android: Sicherung auf ein zweites Handy zurückspielen, altes weiter nutzen | Zweites Handy hat eine **eigene** Identität (Schlüssel kommt nicht mit), muss gekoppelt werden; danach beide korrekt | |
| D3 | iPhone (falls vorhanden): wie D2 mit iCloud-Backup | wie D2 | |
| D4 | Relay wiederherstellen: `restore` mit einer Sicherung aus A5 (Container gestoppt) | Geräte erkennen das Relay am Schlüssel, laden fehlende Änderungen hoch; nichts verloren (siehe bekannte Grenze zur Geräteliste in `server/README.md`) | |

## E. Blobs (sobald eine App Bilder nutzt)

| # | Schritt | Erwartet | Ergebnis |
|---|---|---|---|
| E1 | Foto auf dem Handy anhängen | Laptop zeigt es nach dem Laden bei Bedarf | |
| E2 | Großes Foto, Verbindung während des Hochladens trennen, wieder verbinden | Übertragung setzt fort (nicht von vorn), Foto vollständig | |
| E3 | Foto ersetzen, 8 Tage später | Altes Foto auf den Geräten aufgeräumt | |

## F. Plattformen

| # | Schritt | Erwartet | Ergebnis |
|---|---|---|---|
| F1 | Windows: Erststart, Firewall-Abfrage für den Server auf dem Gerät | Nach Erlauben erreichbar für andere Geräte; ohne Erlauben funktioniert der Sync über das Relay weiter | |
| F2 | macOS: Entitlements gesetzt (Netzwerk, Keychain, Kamera) | Start ohne Fehler, Schlüssel im Schlüsselbund | |
| F3 | Linux: `identity.json` mit Rechten 0600 im App-Verzeichnis | ja | |

Auffälligkeiten bitte mit Gerät, Uhrzeit, Schritt und, falls vorhanden, dem Log (Pi: `docker logs eversync-server`) festhalten.
