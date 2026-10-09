# Integration von eversync in focus-flow

Stand: 09.10.2026. Planung, noch nichts umgesetzt. Ergänzt Abschnitt 9 des Konzepts (`KONZEPT.md`). Offene Entscheidungen sind mit **Offen:** markiert und werden mit Nicolas geklärt.

## Ausgangslage

- focus-flow hat einen eigenen Mesh-Sync: HTTP-Server und -Client auf dem Gerät (`sync_server`, `sync_client`, `sync_api`), Kopplung per Tailscale-IP (von Hand oder per QR-Code, seit 09.10.2026), Datensätze mit `updatedAt` und Grabsteinen, Konflikttests.
- Der **laufende Timer** wird getrennt synchronisiert (`timer_sync`, `ActiveTimer`): `accumulated` plus `resumedAt`, jedes Gerät rechnet die Anzeige selbst. Die Timer-ID ist zugleich die ID der Session, in die er beim Stoppen übergeht; zwei Geräte, die gleichzeitig stoppen, schreiben dieselbe Zeile.
- Der Sync-API von focus-flow hat keine Anmeldung. Das ist der Hauptgrund für die Migration: eversync koppelt Geräte mit Schlüsseln und TLS.
- Speicher: `sqflite` in der App, `package:sqlite3` in eversync (`eversync_sqlite`).

## Ziel

focus-flow nutzt `eversync` (Kern), `eversync_sqlite` und `eversync_device`. Geräte koppeln per QR-Code oder Code, optional mit Relay. Sessions, Fächer und der laufende Timer laufen über denselben Mechanismus. „Powered by EverSync“ steht als Link auf der Info-Seite und bei den Sync-Einstellungen (`poweredByEverSync`, `everSyncUrl`).

## Datenmodell

| Sammlung | Datensatz-ID | Felder |
|---|---|---|
| `sessions` | Session-ID (wie heute, gleich der Timer-ID bei Timer-Sessions) | je Feld `lww`: Fach, Start, Ende, Dauer, Notiz, Start-/Stoppgerät |
| `subjects` | Fach-ID | je Feld `lww`: Name, Farbe, Ziel |
| `timer` | Timer-ID | **ein** Feld `state` (siehe unten), `lww` |

Löschen (`isDeleted`) wird zum eversync-Grabstein. Wiederherstellen aus „Gelöschte Sessions“ ist ein `set` mit höherer HLC; dabei gilt die Regel aus Konzept Abschnitt 5 (nur Felder nach der Löschung sind sichtbar), die Oberfläche muss beim Wiederherstellen alle Felder neu setzen.

### Laufender Timer

- Ein Zustand wird **atomar** als ein Feld geschrieben (`state`, `subject`, `startedAt`, `accumulated`, `resumedAt`, `startedOn`, Gerätename). Würden diese Felder einzeln zusammengeführt, könnte ein gleichzeitiges „Pause“ auf A und „Fortsetzen“ auf B einen Zustand ergeben, den es nie gab (z. B. `running` mit altem `accumulated`).
- Stoppen: Der Timer wird gelöscht (Grabstein) und die Session mit derselben ID geschrieben. Zwei Geräte, die gleichzeitig stoppen, schreiben dieselbe Session-ID; der Feldvergleich lässt eine übrig, die Zeit wird nicht doppelt gezählt. Das Verhalten entspricht dem heutigen und wird mit denselben Szenarien getestet (`test/services/timer_sync_test.dart`).
- Nach dem Stopp darf ein Gerät, das den Stopp verpasst hat, den Timer nicht wiederbeleben. Das übernimmt der Grabstein; die Liste `finishedIds` aus der alten Lösung entfällt.
- **Zwei Timer parallel** (zwei Geräte starten offline je einen): Heute speichert die App den älteren als Session und lässt den neueren übernehmen. Das bleibt App-Logik oberhalb von eversync (eversync liefert beide Timer-Datensätze; die App entscheidet).
- **Offen:** `resumedAt` ist Wanduhrzeit. Das widerspricht dem Grundsatz „Uhren sind nicht vertrauenswürdig“. Optionen: (a) Wanduhr behalten, Versatz je Gegenstelle aus dem Sync korrigieren (eversync berechnet ihn schon), (b) nur `accumulated` im Datensatz, Fortsetzen über Gerätezeit. Empfehlung: (a), weil es das heutige Verhalten erhält, mit begrenzter Korrektur und Test mit verstellter Uhr.
- **Offen:** Timer im Hintergrund-Sync: Eine Verzögerung von 15–30 Minuten ist für Sessions in Ordnung, nicht für „Timer läuft auf dem Laptop, Handy zeigt ihn“. Der Timer braucht sofortige Sync-Anlässe (Start, Pause, Stopp lösen einen Sync aus, wie heute das Push-Verfahren). Im Relay-Betrieb kann ein WebSocket-Stream helfen; im reinen Mesh bleibt es ein sofortiger Push an erreichbare Geräte.

## Umstellung vom bisherigen Sync

Das ist der heikelste Teil. Das Risiko sind nicht die Daten auf einem Gerät, sondern **mehrere Geräte in verschiedenen Zuständen** (alte App, neue App, halb migriert).

### Kernidee: deterministischer Import

Jedes Gerät importiert seine bestehenden Daten selbst, aber so, dass **derselbe Datensatz auf jedem Gerät dieselbe Änderung ergibt**:

- Änderungs-ID aus Sammlung, Datensatz-ID, Feld und `updatedAt` abgeleitet (Hash), nicht zufällig.
- Fester Importgerät-Name im HLC (`import`), Zeit = `updatedAt` des alten Datensatzes.
- Geräte-ID des alten Datensatzes bleibt als Metadatum erhalten (für „gestartet auf …“).

Folgen: Importiert Gerät A und Gerät B dieselbe Session, entsteht dieselbe Änderung, der Merge ist idempotent (Konzept Abschnitt 5), es gibt **keine Duplikate und keinen Leiter**, der zuerst importieren müsste. Gerät, die zuvor nie gesynct haben, bringen ihre eigenen Datensätze ein; die Vereinigung ergibt sich aus dem Merge. Der Import ist beliebig oft wiederholbar.

Sonderfälle, die in Tests gehören: Datensatz auf A gelöscht und auf B geändert (alte Regel: höhere `updatedAt` gewinnt, der Import bildet das als Grabstein-Änderung mit derselben Zeit ab); gleiche `updatedAt` auf zwei Geräten mit verschiedenem Inhalt (Gleichstand wie heute über Geräte-ID, im Import über Änderungs-ID); Sessions ohne ID oder mit kaputter Zeit (aufbewahren, nicht verwerfen).

### Varianten für den Übergang

| | Beschreibung | Vorteil | Nachteil |
|---|---|---|---|
| **A: Harter Schnitt** (empfohlen für den Start) | Eine App-Version ersetzt den alten Sync durch eversync. Beim ersten Start: Sicherung der Datenbank, deterministischer Import, dann Kopplung neu. | Einfach, ein Sync-System, keine Doppelpflege | Geräte mit alter und neuer Version synchronisieren nicht miteinander, bis alle aktualisiert sind |
| **B: Brücke** | Neue Version behält den alten Sync-Server eine Version lang **nur zum Lesen** (liefert Daten an alte Geräte nicht mehr, holt aber von ihnen) | Ein spät aktualisiertes Gerät verliert nichts | Zusätzlicher Code, Sicherheitslücke des alten API bleibt solange offen |
| **C: Doppelt schreiben** | Beide Systeme parallel, jede Änderung in beide | Fließender Übergang | Zwei Wahrheiten, schwer zu testen; **nicht empfohlen** |

Empfehlung: **A**, ergänzt um eine **Einmal-Abholung**: Beim ersten Start der neuen Version kann die App einmalig die Daten alter Geräte per bisherigem Protokoll holen (nur Lesen, über die gespeicherten Mesh-Einträge) und durch denselben deterministischen Import schicken. Danach wird der alte Code entfernt. So geht auch bei spät aktualisierten Geräten nichts verloren, ohne dass zwei Sync-Systeme dauerhaft nebeneinander laufen. Bei zwei bis vier eigenen Geräten ist das überschaubar.

**Offen:** A, A mit Einmal-Abholung oder B? Hängt davon ab, wie viele Geräte mit welcher Version unterwegs sind und ob andere Personen focus-flow nutzen.

### Absicherung

- Vor dem Import: Kopie der Datenbankdatei (`focus_flow.db.pre-eversync`), erst nach erfolgreichem Import und Prüfung (Anzahl Sessions/Fächer gleich) als erledigt markiert; sonst beim nächsten Start Wiederholung, nie halb migriert.
- Der Import schreibt in eine **eigene** eversync-Datei; die alte Datenbank bleibt unverändert, bis eine spätere Version sie nicht mehr braucht. Rückfall auf die alte Version bleibt damit möglich.
- Anzeige in den Sync-Einstellungen: „Geräte mit alter Version können nicht verbinden“ (Erkennung über `/api/device-id` des alten Servers).

## Schritte

1. **Grundlage.** Git-Abhängigkeiten auf die drei Pakete (sie sind `publish_to: none`). Prüfen, dass `package:sqlite3` auf Android, iOS, Windows und Linux in der App läuft (native Bibliotheken, Bündelung) oder ob eine Flutter-Brücke nötig ist. CI-Mindestversion von Dart prüfen (focus-flow nutzt ^3.12, eversync ^3.5).
2. **Datenabbildung** der drei Sammlungen als Schema, Tests gegen die Vorlage `sync_conflict_test.dart` (zwei/drei Geräte, offline, Löschen, Reihenfolge).
3. **Deterministischer Import** mit eigenschaftsbasierten Tests: zufällig aufgeteilte Datenbestände auf n Geräten, Import in beliebiger Reihenfolge und mehrfach → identischer Zustand wie der Merge nach altem Verfahren.
4. **Timer** über eversync, Tests mit den bestehenden Timer-Szenarien und verstellter Uhr.
5. **Oberfläche.** „Gerät hinzufügen“ mit QR-Code und Code (alle Adressen, Tailscale zuerst), Geräteliste aus eversync, Entfernen **immer mit Bestätigungsdialog**, Relay als Gerät, „Powered by EverSync“ mit Link.
6. **Umstellung** nach gewählter Variante, Einmal-Abholung, Sicherung. Alten Sync-Code entfernen.
7. **Später:** `eversync_flutter` (WLAN-Suche per mDNS, Hintergrund-Sync, Lebenszyklus), Ende-zu-Ende-Verschlüsselung.

## Zu klären

1. Variante der Umstellung (A, A mit Einmal-Abholung, B).
2. Zeitbasis des Timers (`resumedAt` mit Versatzkorrektur oder anders).
3. Sofort-Sync für den Timer im reinen Mesh (Push beim Start/Pause/Stopp) und mit Relay.
4. Mindestversionen: iOS 15.5 (wegen des QR-Scanners, seit 09.10.2026) und Dart.
