# Plan: Schnelle Verteilung, früheres Wiederholen, Fähigkeiten statt Rollen

Stand: 10.10.2026. Status: umgesetzt am 10.10.2026. Aufbauend auf `docs/PLAN-RELAY-ZUERST.md` (umgesetzt in #11).

## Ziel

Peers und Relays versorgen so viele Geräte wie möglich so schnell wie möglich mit Änderungen, ohne die strenge Regel „Relay zuerst, sonst p2p“ aufzugeben (entschieden 10.10.2026: **streng + Hinweis**).

Heute wartet jeder Hop bis zur nächsten eigenen Runde (Standard 5 min), weil empfangene Änderungen keine Runde auslösen (das verhindert, dass sich zwei Geräte gegenseitig anstoßen).

## Bausteine

### 1. Weiterleiten neuer Änderungen

Ein Gerät, das **neue** Änderungen bekommen hat (Pull mit `pulled > 0` oder angenommener Push eines anderen Geräts), löst nach kurzer Entprellung eine eigene Runde aus. Sie leitet das Neue an die Gegenstellen weiter, die nach der Strategie dran sind (Relay, sonst Geräte).

Kein Ping-Pong: Eine Runde ohne neue Änderungen (Duplikate) löst nichts aus. Jede Änderung wird von jedem Gerät höchstens einmal „neu“ gesehen, die Kette endet damit nach höchstens einem Durchlauf.

Auslöser ist „neu im Protokoll“ und nicht „sichtbarer Zustand geändert“: Auch eine LWW-Änderung, die verliert, muss weitergereicht werden.

### 2. Hinweis mit Antwort

Nach einer Runde mit Neuem im Relay-Weg (`pushed > 0` oder `pulled > 0`) schickt das Gerät den erreichbaren Geräten `POST /v1/poke` (ohne Daten). Die Antwort sagt, wie das Gerät gerade steht:

```
POST /v1/poke  →  { "relay": true | false }
```

- `relay: true`: Das Gerät erreicht ein Relay (kurze Prüfung, höchstens `probeTimeout`) und holt selbst eine Runde vom Relay.
- `relay: false` (oder kein Relay bekannt): Der Absender synchronisiert das Gerät sofort direkt und nimmt es für `peerFallbackTtl` in seine Runden auf, wie bei der Kopfzeile `x-eversync-fallback`.

Damit wird auch der asymmetrische Fall abgedeckt, den die Kopfzeile nicht erreicht: A erreicht B, B aber nicht A.

Hinweise folgen nur auf Runden mit Neuem. Ein Gerät, das einen Hinweis bekommt, ohne dass es etwas Neues gibt, schickt keinen weiter. Im p2p-Weg entfallen Hinweise, weil der Push die Daten selbst trägt.

### 3. Früher wiederholen bei teilweisem Misserfolg

Ist im p2p-Weg ein Gerät nicht erreicht worden, aber mindestens ein anderes, zählt die Runde weiter als erfolgreich (kein Fehlerstatus). Der Planer wiederholt aber nach dem kurzen Backoff (`retryBase`, 15 s, wachsend bis zum Intervall) statt erst im Intervall. `MeshRound.complete` meldet, ob alle versuchten Gegenstellen erfolgreich waren; `SyncJob` bekommt dafür ein Ergebnis mit `ok` und `retry`.

### 4. Fähigkeiten statt Rollen

`hello` meldet zusätzlich `capabilities` (`stamps`, `timeSource`); fehlt das Feld, gilt es aus `role` abgeleitet (ältere Gegenstellen). `SyncClient` und `DeviceMesh` richten sich nach den Fähigkeiten statt nach dem Namen der Rolle. `isRelay` bleibt als Bequemlichkeit (`stamps && timeSource`). Die Strategie heißt dann „stempelnde Gegenstelle zuerst“. Keine Änderung am Ablauf.

## Nicht Teil dieses Plans

- Relay → Geräte per `/v1/live` (WebSocket/SSE). Das wäre der schnelle Weg, wenn sich Geräte nicht gegenseitig erreichen; der Hinweis zwischen Geräten ersetzt das nur dort, wo sie sich erreichen.
- Gleichzeitige Runden mit mehreren Gegenstellen (die `Replica` serialisiert keine gleichzeitigen Schreibvorgänge).
- Zeitabgleich ohne Relay (Konzept, Abschnitt 7, **Offen**).

## Reihenfolge

1. Fähigkeiten in `hello` (Kern), `SyncClient` und `DeviceMesh` darauf umstellen.
2. `MeshRound.complete`, Planer wiederholt früher.
3. Weiterleiten neuer Änderungen (Planer-Auslöser).
4. `POST /v1/poke` mit Antwort, Absender und Empfänger.
5. Tests je Schritt, Konzept nachziehen.

## Abweichungen bei der Umsetzung

- **Ergebnis mit Zwischenstufe** als `SyncOutcome` (`done`, `partial`, `failed`) mit eigenem Auftragstyp `SyncOutcomeJob` neben dem bisherigen `SyncJob` (bool); `SyncScheduler` nimmt beide (`jobs`, `outcomeJobs`). `DeviceMesh.outcomeJob` meldet `partial`, wenn ein Gerät fehlt, obwohl etwas durchkam. Ein Relay-Ausfall bei funktionierendem p2p ist `done`.
- **Weiterleiten über `Replica.arrivals`** (neue Änderungen im Protokoll, auch verlierende LWW- und Quarantäne-Änderungen) statt über `updates`; `SyncSchedule.afterArrival` (Standard 1 s). Nachgetragene Stempel und Duplikate melden nichts.
- **Hinweis nur nach Hochladen** (`pushed > 0` an ein Relay), nicht nach jedem Pull; Geräte, die in derselben Runde ohnehin direkt bedient wurden, bekommen keinen. Zeitrahmen für Hinweis und Antwort: `probeTimeout`.
- **Fähigkeiten im Geräteeintrag** (`DeviceRecord`) noch nicht: dort bleibt `role: relay`.
- **Antwort auf den Hinweis aus der letzten Runde (nach Review, 10.10.2026).** Zuerst prüfte das Gerät vor der Antwort das Relay (bis `probeTimeout`), der Absender wartete aber ebenso lange. Verschluckt das Relay Pakete (anderes Netz, Gegenstelle offline), kam das „nein“ zu spät, und das Gerät wurde nicht versorgt. Jetzt gilt der Weg der letzten Runde, solange sie höchstens `peerFallbackTtl` alt ist; sonst wird mit halber Frist geprüft. Im Zweifel „nein“ (dann kommt höchstens doppelt etwas an). Test mit einem Relay, das annimmt, aber nie antwortet.
- **Fähigkeiten an die Geräteliste gebunden (nach Review, 10.10.2026).** `SyncClient.trustedCapabilities`: wirksam ist nur, was die Gegenstelle meldet und die Geräteliste zugesteht (`DeviceRecord.capabilities` aus der Rolle). Sonst könnte ein Gerät, das Stempeln behauptet, die Outbox leeren, und Änderungen erreichten das Relay nur noch über Umwege. Ohne Angabe (eigenständiger Client zu einem Relay) gilt weiter `hello`.
