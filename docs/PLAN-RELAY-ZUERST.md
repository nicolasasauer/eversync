# Plan: Relay zuerst, sonst p2p

Stand: 10.10.2026. Status: umgesetzt am 10.10.2026 (`DeviceMesh.syncRound`). Abweichungen vom Plan stehen am Ende.

## Ziel und Entscheidungen

Ein Gerät synchronisiert mit dem Relay, solange es erreichbar ist, und nur sonst direkt mit den anderen Geräten (streng). Ohne Relay im Verbund läuft reines p2p wie heute.

| Entscheidung | Festlegung |
| --- | --- |
| Variante | Streng: p2p-Runden nur, wenn kein Relay erreicht wurde (entschieden 10.10.2026) |
| Erreichbar | Relay beantwortet innerhalb von 3 s eine Anfrage ohne Anmeldung; danach läuft die normale Runde |
| Mehrere Relays | ~~Gleichrangig~~ Ersetzt am 11.10.2026: höchstens ein Relay je Verbund (Konzept, Abschnitt 6), weil die Outbox für alle Relays zusammen gilt |
| Rückkehr nach Ausfall | Jede Runde versucht zuerst wieder das Relay, kein eigener Zustand nötig |
| Uhren im p2p-Betrieb | Unverändert; die beiden **Offen**-Punkte aus Abschnitt 7 des Konzepts bleiben offen |

Nicht Teil dieses Plans: Zeitabgleich zwischen Geräten ohne Relay, Gerätesuche per mDNS, Hintergrund-Sync.

## Ausgangslage im Code

Die Grundlagen sind da, es fehlt nur die Auswahl, mit wem eine Runde läuft.

- Das Relay steht als `DeviceRecord` mit `role: relay` in der synchronisierten Geräteliste. `DeviceMesh.peers()` liefert es deshalb schon zusammen mit den Geräten.
- `SyncClient` liest die Rolle aus `hello`. Gegen ein Relay pusht er die Outbox und korrigiert die Uhr, gegen ein Gerät pusht er das Protokoll ab dem Push-Cursor. Jede Gegenstelle hat eigene Cursor (`peer:<name>:cursor`, `peer:<name>:pushed`).
- Die Outbox enthält auch Geräte-Änderungen ohne Serverstempel. Damit erreicht jede p2p empfangene Änderung später das Relay.
- `DeviceMesh.syncAll()` (`packages/eversync_device/lib/src/mesh.dart`) geht nacheinander durch **alle** Einträge. Es gibt weder Vorrang noch Rückfall.
- `DeviceMesh.job` hängt an `syncAll()` und ist der Auftrag für den `SyncScheduler`.
- `DeviceTransport` probiert pro Adresse bis zu 5 s Verbindungsaufbau und 15 s je Anfrage (`client.dart`). Ein totes Relay mit zwei Adressen kostet so bis zu 10 s, bevor die Runde scheitert.
- Die bestehenden Relay-Tests (`server/test/relay_server_test.dart`) nutzen `syncAll()` und den Fingerabdruck des Relays als Schlüssel der Berichte. Dieses Verhalten bleibt unverändert.

## Design

Eine neue Methode `DeviceMesh.syncRound()` wählt die Gegenstellen und liefert einen Bericht mit dem gewählten Weg. `job` ruft sie auf. `syncAll()` bleibt unverändert als „alle ohne Strategie“.

1. **Relays bestimmen:** Einträge der Geräteliste mit `isRelay`.
2. **Erreichbarkeit prüfen:** Pro Relay eine Anfrage `GET /v1/challenge` (ohne Anmeldung) mit 3 s Gesamtzeit über alle Adressen. Ohne Antwort gilt das Relay als nicht erreichbar, die Runde dauert dann höchstens 3 s länger.
3. **Relay-Runde:** Für jedes erreichbare Relay `syncWith(fingerprint)`. Ist mindestens eine Runde `ok`, ist der Weg `relay`, und p2p wird in dieser Runde nur für Geräte ohne Relay-Zugang (siehe nächster Abschnitt) fortgesetzt.
4. **Rückfall:** Ist kein Relay vorhanden, nicht erreichbar oder jede Relay-Runde gescheitert, läuft `syncWith` mit allen Geräten ohne Relay-Rolle. Der Weg ist `p2p`, ohne Geräte `none`.
5. **Aufräumen:** Entfernte Geräte schließt die Methode wie `syncAll()` (`_clients`).

Warum das ohne Sonderlogik sicher ist:

- Auf dem Weg `relay` bekommt jedes Gerät alles vom Relay, weil jedes Gerät seine Outbox dorthin schiebt, auch weitergereichte Änderungen anderer Geräte.
- Beim Rückfall auf p2p pusht der Client das Protokoll ab dem Push-Cursor dieser Gegenstelle. Er holt also alles nach, was während der Relay-Zeit übersprungen wurde.
- Kommt das Relay zurück, wird es wieder zuerst versucht. Die Outbox lädt hoch, was nur direkt weitergereicht wurde. Doppelte erkennt das Relay an der Änderungs-ID.
- Tauscht jemand das Relay aus, erkennt `SyncClient` die neue Server-ID und befüllt es neu. Das ist der bestehende Mechanismus.

**Ergebnis für den Planer:** `job` gibt `true` zurück, wenn der gewählte Weg erfolgreich war: Relay ok, oder (Rückfall) jede p2p-Runde ok, oder gar keine Gegenstelle. Ein Relay-Ausfall mit funktionierendem p2p ist damit kein Fehler, die Daten fließen weiter. Der Bericht nennt den Weg, damit die Oberfläche „über Relay“, „direkt“ oder „offline“ anzeigen kann.

**Zeitverhalten:** Der Planer startet jede Runde mit dem Relay-Versuch (höchstens 3 s). Nach einem Fehlschlag gilt sein Backoff wie bisher. Eine zusätzliche Zustandsmaschine gibt es nicht: Jeder Wechsel folgt allein aus dem Ergebnis der Prüfung.

## Gemischte Lage: nicht jedes Gerät erreicht das Relay

Als Beispiel: A erreicht das Relay, B nicht (anderes WLAN, Relay für B gesperrt). „Streng“ gilt deshalb pro Gerät und dynamisch, nicht für den ganzen Verbund.

- **B fällt zurück** und verbindet sich mit allen erreichbaren Geräten, auch mit A. Eine p2p-Runde ist beidseitig: B schickt sein Protokoll an A und holt A’s Protokoll ab.
- **A gibt B’s Änderungen weiter:** Sie liegen bei A ohne Serverstempel in der Outbox und gehen bei A’s nächster Relay-Runde zum Relay. Von dort erreichen sie alle anderen Geräte, auch C (A als Brücke). Das ist der Mechanismus aus Ablauf 3 und braucht nichts Neues.
- **Schnell in Gegenrichtung:** Ohne weitere Regel würde B A’s neue Änderungen erst bei B’s nächster Runde holen (bis zum Intervall, Standard 5 min). Deshalb merkt sich A, welche Geräte zuletzt selbst per p2p angefragt haben. Im Strengmodus tut ein Gerät das nur, wenn es kein Relay erreicht. Ein solcher Eingang sagt A also: *B ist gerade ohne Relay.*
- **Regel:** Ein Gerät, das in den letzten 2 Intervallen (Standard 10 min, einstellbar als `peerFallbackTtl`) eine authentifizierte Sync-Anfrage gestellt hat, bleibt in A’s p2p-Runden, auch wenn A das Relay erreicht. A’s Änderungen gehen dann nach der üblichen Verzögerung (2 s nach einer Eingabe) direkt an B und zusätzlich über das Relay.
- **Ende:** Kommt B wieder ans Relay, stellt es keine p2p-Anfragen mehr. Nach Ablauf der Frist lässt A es wieder aus. Es gibt nichts zu melden und nichts zu entfernen.
- **Technik:** `DeviceServer` meldet jede authentifizierte Sync-Anfrage mit Fingerabdruck an das `DeviceMesh` (Rückruf). Der Merker liegt nur im Speicher. Nach einem Neustart von A gilt B erst wieder als ohne Relay, wenn es sich meldet (höchstens ein Intervall). Das Protokoll bleibt unverändert.

Restfall: B kann A nicht anwählen, A aber B (B hinter NAT, A nicht). Dann bekommt A nie eine Anfrage von B und lässt B aus. Das ist im Strengmodus eine echte Lücke. Abhilfe, die in den Plan aufgenommen wird: A versucht bei jeder Relay-Runde zusätzlich Geräte, die es zuletzt nie erreicht hat oder die länger als die Frist still waren, einmal pro Frist. Das kostet höchstens eine Probe pro stillem Gerät und Intervall.

**Zusätzliche Tests:**

- A mit Relay, B ohne: B’s Änderung erreicht C über A und das Relay; A’s Änderung erreicht B in unter einer Runde nach Eingabe.
- B kommt ans Relay zurück: Nach Ablauf der Frist keine p2p-Runde von A zu B mehr.
- A startet neu: Verhalten wie oben beschrieben, kein Verlust.
- Eigenschaftsbasiert: je Gerät zufällig mit oder ohne Relay-Zugang, zufällige Ausfälle; am Ende gleicher Zustand auf allen Geräten, sobald jedes Gerät mindestens einmal mit irgendeinem anderen verbunden war.

## Änderungen pro Datei

| Datei | Änderung |
| --- | --- |
| `packages/eversync_device/lib/src/client.dart` | `DeviceTransport.isReachable({Duration timeout})`: `GET /v1/challenge` über alle bekannten Adressen, Gesamtzeit begrenzt, wirft nie. Dazu überschreibbare Zeiten in `_PinnedHttp` (heute fest 5 s und 15 s), damit Tests ohne lange Wartezeit laufen |
| `packages/eversync_device/lib/src/mesh.dart` | `MeshRoute` (`relay`, `p2p`, `none`), `MeshRound` (Weg, Berichte je Fingerabdruck, `ok`), `syncRound()`, Konstruktorwerte `probeTimeout` (Standard 3 s), `peerFallbackTtl` und `transportFor` (nur für Tests) sowie Getter `lastRoute` samt Stream `routes` für die Oberfläche. `job` nutzt `syncRound()` |
| `packages/eversync_device/lib/src/server.dart` | Rückruf bei jeder authentifizierten Sync-Anfrage (Fingerabdruck des Anfragenden) |
| `packages/eversync_device/lib/eversync_device.dart` | Neue Typen exportieren |
| `docs/KONZEPT.md` | Abschnitt 6 (Mesh-Modus): Regel „Relay zuerst, sonst p2p“; Abschnitt 10: Stand. Offene Punkte (Uhren) mit Verweis |
| `server/README.md` | Kurzer Hinweis, wie sich Geräte bei Relay-Ausfall verhalten |

Keine Änderung an `packages/eversync` (Kern), am Protokoll oder am Speicher. Der Server (Relay) bleibt unverändert.

## Tests

Echte Relay-Tests liegen in `server/test/` (dort gibt es Relay mit TLS und `DeviceMesh`). Die Strategie selbst lässt sich schon in `packages/eversync_device/test/` prüfen; dafür bekommt `DeviceMesh` eine überschreibbare Transport-Erzeugung (`transportFor`, nur für Tests), damit ein Relay ohne TLS und Netz ein- und ausgeschaltet werden kann.

| Test | Ort | Prüft |
| --- | --- | --- |
| Ohne Relay: nur p2p | eversync_device | Weg `p2p`, Verhalten wie `syncAll()`, Geräte konvergieren |
| Relay erreichbar: p2p wird übersprungen | server | Weg `relay`; die Berichte enthalten keine Geräte; Gerät B erhält A’s Änderung nur über das Relay |
| Relay fällt aus: Rückfall auf p2p | server | Relay stoppen, A ändert, Runde bei A und B: Weg `p2p`, B hat die Änderung, Gesamtdauer unter Probe-Zeit plus Rundenzeit |
| Relay kommt zurück: Hochladen und Stempel | server | Relay neu starten (gleiche Daten): A’s p2p empfangene Änderungen von B erreichen das Relay über die Outbox, Weg wieder `relay`, kein Duplikat im Protokoll |
| Neues, leeres Relay | server | Neue Server-ID: Neubefüllung vollständig, nichts verloren |
| Relay hängt (nimmt an, antwortet nicht) | eversync_device | Probe läuft ins Timeout, p2p-Rückfall, Runde endet |
| Relay entfernt aus Geräteliste | server | Danach nur p2p, kein Versuch mehr |
| Zwei Relays, eines tot | server | Weg `relay` über das lebende, p2p übersprungen |
| Eigenschaftsbasiert | eversync_device | n Geräte, zufällige Änderungen, pro Runde zufällig Relay an oder aus, zufällige Zustellreihenfolge. Am Ende ein Lauf mit Relay: identischer Zustand auf allen Geräten und im Relay-Protokoll, keine verlorene Änderung |
| `job`-Ergebnis | eversync_device | `true` bei Rückfall mit erfolgreichem p2p, `false`, wenn weder Relay noch ein Gerät erreicht wurde |

Bestehende Tests (`syncAll()`, Ablauf 1–3, Relay-Tests) laufen unverändert weiter und müssen grün bleiben. Dazu `dart analyze` und `dart format` für jedes berührte Paket.

## Risiken, offene Punkte, Reihenfolge

**Risiken**

- **Großer Nachholpush beim Rückfall:** Nach langer Relay-Zeit hat der p2p-Push-Cursor weit zurückgelegen und schickt viel auf einmal. Das ist korrekt (idempotent, in Stapeln), aber langsam bei großem Protokoll. Vorerst hingenommen.
- **Relay erreichbar, lehnt aber ab:** Ein Relay, das antwortet, aber Anfragen ablehnt (z. B. Gerät entfernt), liefert eine gescheiterte Runde. Der Rückfall greift dann trotzdem; die Sitzung wird beim nächsten Mal neu aufgebaut.
- **Falsch gehende Uhr im p2p-Betrieb:** Bleibt wie im Konzept offen. Beim Zurückkehren zum Relay messen `hello` und die Quarantäne den Versatz und behandeln Zukunftsdaten wie bisher.
- **Sync-Status in der Oberfläche:** Statuswerte je Gegenstelle bleiben getrennt. Der Weg kommt aus `MeshRound`, nicht aus `SyncStatus`.

**Offen**

- Soll die Oberfläche den Weg dauerhaft anzeigen („über Relay“, „direkt“)? Der Plan stellt nur die Daten bereit.
- Später prüfen: zusätzliche p2p-Runden im selben WLAN (die Variante „zusätzlich“). Sie passt als weitere `MeshPolicy`, ohne die strenge zu ändern.

**Reihenfolge der Umsetzung**

1. `DeviceTransport.isReachable` mit Zeiten und Test.
2. `syncRound`, `MeshRound`, `transportFor` und die Tests in `eversync_device`.
3. `job` umstellen, Tests für das Ergebnis.
4. Rückruf im `DeviceServer`, Regel für Geräte ohne Relay, Tests der gemischten Lage.
5. Relay-Tests in `server/test/`.
6. Eigenschaftsbasierter Test.
7. Konzept und README nachziehen, `analyze` und `format` laufen lassen.

## Abweichungen bei der Umsetzung

- **`transportFor` entfällt.** Die Strategie hängt nur an der Rolle im Geräteeintrag und am Ergebnis der Runde. Die Tests in `packages/eversync_device/test/mesh_route_test.dart` lassen deshalb ein gewöhnliches Gerät als „Relay“ eintragen; gegen ein echtes Relay laufen sie in `server/test/mesh_route_test.dart`.
- **Hinweis „ohne Relay“ als Kopfzeile `x-eversync-fallback`.** Nur Runden im Rückfall senden sie, Proben und Runden mit Relay nicht. Sonst würden sich zwei Geräte mit Relay gegenseitig in ihre Runden ziehen.
- **Probe für stille Geräte alle 30 Minuten** (`silentPeerProbe`), getrennt von den 10 Minuten für Geräte, die sich gemeldet haben (`peerFallbackTtl`). Nach dem Start wird jedes Gerät einmal direkt versucht.
- **Neues, leeres Relay:** Es kennt die Geräte nicht mehr, die Runde scheitert (Gerät behält alle Daten). Nach neuer Kopplung lädt das Gerät sein ganzes Protokoll hoch.
- **Prüfung parallel, Geräte vorab geprüft (10.10.2026, auf Anmerkung in der PR).** Relays werden gleichzeitig angefragt, ebenso die Geräte vor ihrer Runde (`probeTimeout`, früher `relayProbeTimeout`). Nach einer Relay-Runde fällt die erste Runde ohne Relay um bis zu zwei Fristen länger aus; danach prüft jede Runde Relays und Geräte gleichzeitig. Die Runden selbst laufen weiter nacheinander, weil die `Replica` keine gleichzeitigen Schreibvorgänge serialisiert.
- **Auftrag im p2p-Weg erfolgreich, sobald mindestens ein Gerät erreicht wurde** (vorher: jedes). So bleibt A in der Kette A – B – C nicht dauerhaft im Fehlerstatus. Ein einzelnes ausgeschaltetes Gerät holt später über seinen Cursor nach.
- **Testhaken `canReach`** in `DeviceMesh.start` simuliert fehlende Verbindungen zu einzelnen Gegenstellen (nur für Tests).
