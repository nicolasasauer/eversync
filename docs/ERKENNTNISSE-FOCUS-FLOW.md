# Erkenntnisse aus focus-flow (Oktober 2026)

In focus-flow sind Anfang Oktober drei Sync-Funktionen entstanden, die langfristig nach eversync gehören. Dazu kamen zwei Wünsche, die jede App betreffen. Diese Datei sammelt die Anforderungen und Erfahrungen, damit sie beim Konzept und bei der Anbindung von focus-flow nicht verloren gehen. Entscheidungen sind hier keine getroffen. Was zu klären ist, steht unter **Offen:**.

## 1. Laufende Session auf allen Geräten (focus-flow PR #11)

**Was umgesetzt ist:** Eine laufende Stoppuhr erscheint auf allen Geräten. Jedes Gerät kann sie pausieren, fortsetzen, speichern oder verwerfen. Jede Änderung wird sofort an die erreichbaren Geräte geschickt, der normale Sync-Lauf gleicht zusätzlich ab.

**Datenmodell in focus-flow:** ein einziger Zustand `ActiveTimer` mit diesen Feldern:
- `id`: wird zur ID der gespeicherten Session
- `subject`, `state` (running/paused/stopped)
- `accumulated`: Zeit bis zur letzten Pause
- `resumedAt`: letzter Start
- `updatedAt`, `deviceId`

Jedes Gerät rechnet die laufende Zeit aus `resumedAt` und seiner eigenen Uhr. So reicht eine Nachricht pro Änderung.

**Regeln, die nötig wurden:**
- Bei derselben Stoppuhr gewinnt die letzte Änderung.
- Eine gestoppte Stoppuhr wird nie wieder lebendig. Ein Gerät, das sie noch laufen hat, bekommt als Antwort einen Stopp. Dafür merkt sich jedes Gerät die IDs beendeter Stoppuhren.
- Ein Stopp beendet nie eine andere Stoppuhr.
- Haben zwei Geräte getrennt je eine eigene Stoppuhr gestartet, gewinnt die neuere. Die ältere wird als Session gespeichert, es geht keine Zeit verloren.
- Stoppen zwei Geräte gleichzeitig, bleibt es eine Session, weil sie die ID der Stoppuhr trägt.

**Für eversync:** Mit einer Sammlung `timers`, in der jede Stoppuhr ein eigener Datensatz ist, ergeben sich die meisten Regeln von selbst:
- „Gestoppt bleibt gestoppt“ ist Feld-LWW auf `state`.
- „Ein Stopp beendet keine andere Stoppuhr“ gilt automatisch, weil es verschiedene Datensätze sind.
- Die Liste beendeter IDs entfällt.

Übrig bleibt App-Logik beim Lesen: Laufen mehrere Stoppuhren, zeigt die App die neueste und speichert ältere als Session. Die HLC löst außerdem das Problem, dass die Uhren der Geräte voneinander abweichen. focus-flow behilft sich mit „lokaler Stempel immer nach dem zuletzt gesehenen“.

**Offen:** Zustand, der nur für kurze Zeit wichtig ist (eine laufende Stoppuhr), braucht schnelle Zustellung. Mit `/v1/live` (Abschnitt 6) ist das abgedeckt, im Mesh-Modus ohne Server fehlt es noch.

## 2. Fächer synchronisieren (focus-flow PR #12)

Fächer werden wie Sessions synchronisiert:
- Der Name ist der Schlüssel und lässt sich nicht bearbeiten.
- Die neueste Änderung gewinnt, bei Gleichstand die Geräte-ID.
- Gelöschte Fächer werden zu Grabsteinen.
- Die mitgelieferten Standardfächer gelten als „nie geändert“ (`updatedAt = 0`), damit jede echte Änderung sie schlägt.

Das entspricht dem Konzept (`subjects` als Sammlung mit Feld-LWW). Beim Import nach eversync gilt: Standardfächer mit `updatedAt = 0` dürfen nicht über bearbeitete Stände anderer Geräte gewinnen.

## 3. Geräte per QR-Code koppeln (Wunsch)

Der Ablauf, wie Nicolas ihn sich wünscht:
- **Gerät A zeigt einen QR-Code.** Darin stehen Gerätename, Port, **alle** eigenen Adressen und ein Einmal-Kopplungscode. Die Tailscale-Adresse steht vorn, weitere Adressen (z. B. WLAN) als Ausweichmöglichkeit.
- **Gerät B scannt und speichert alle Adressen.** Bei jedem Sync probiert es sie der Reihe nach, bis eine antwortet. Die zuletzt erfolgreiche wird zur primären und beim nächsten Mal zuerst probiert. Antwortet keine, wird es beim nächsten Versuch wieder mit allen probiert.
- **Die Kopplung gilt in beide Richtungen:** B meldet sich mit dem Kopplungscode bei A, und A trägt B ebenfalls ein. Ohne gültigen Code nimmt A niemanden auf.
- **Manuelle Eingabe bleibt immer möglich.**
- **Scannen nur auf Mobilgeräten.** Desktop-Geräte zeigen den Code nur an.

**Für eversync:** Das ist der offene Punkt „Geräte finden“ aus dem Mesh-Modus. Die Adressliste mit Priorität nach letztem Erfolg gehört in die Gegenstellen-Verwaltung, Anzeigen und Scannen in `eversync_flutter`.

## 4. Sicherheit (focus-flow PR #1, nicht gemergt)

Der heutige Sync-Server in focus-flow lauscht auf allen Schnittstellen, sendet `Access-Control-Allow-Origin: *` und prüft niemanden. PR #1 würde Folgendes ändern:
- nur an die Tailscale-Schnittstelle binden
- Absender prüfen
- CORS entfernen
- einen gemeinsamen Kopplungscode als Header verlangen

Nicolas hat entschieden (03.10.2026), das **nicht in focus-flow zu mergen**, sondern mit eversync umzusetzen (Abschnitt 8). Der Kopplungscode aus Punkt 3 sollte derselbe Mechanismus sein wie die Tokens pro Gerät.

## 5. Sync im Hintergrund (Frage)

Heute synchronisiert focus-flow nur, solange die App offen ist. Gewünscht ist ein Abgleich auch im Hintergrund. Erkenntnisse dazu:
- **Android:** Regelmäßiger Abgleich über WorkManager, höchstens alle 15 Minuten, unter Doze seltener. Die Akkulast ist gering, weil ein Lauf nur wenige HTTP-Anfragen braucht.
- **Gerät als Server im Hintergrund:** Damit ein Handy dauerhaft als Mesh-Server erreichbar bleibt, bräuchte es einen Vordergrunddienst mit dauerhafter Benachrichtigung. Das ist spürbar teurer und für Nutzer lästig.
- **Mit Relay auf dem Pi** muss kein Handy erreichbar sein. Regelmäßiges Push/Pull im Hintergrund genügt. Das spricht dafür, Hintergrund-Sync erst mit dem Relay anzubieten.
- **iOS:** `BGAppRefreshTask` läuft unvorhersehbar, wenige Male am Tag.
- **Technisch:** Der Hintergrundlauf startet in einem eigenen Isolate. Speicher und Sync-Client müssen ohne UI starten können, und SQLite darf nicht gleichzeitig vom UI-Isolate und vom Hintergrund geschrieben werden. Die Auslöser gehören laut Konzept ohnehin zu `eversync_flutter`.

**Offen:** Ob Hintergrund-Sync auch im reinen Mesh-Modus angeboten wird oder nur mit Relay.
