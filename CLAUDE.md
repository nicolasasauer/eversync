# eversync – Hinweise für Claude

Generische, offline-first Sync-Engine für alle Apps von Nicolas (Flutter/Dart), Relay auf einem Raspberry Pi im Tailnet, optional Mesh zwischen Geräten.

**Zuerst `docs/KONZEPT.md` lesen.** Es enthält Ziele, die Analyse der bestehenden Sync-Lösungen (focus-flow, studiplan), Datenmodell, Protokoll, Robustheitsanforderungen und die ersten Meilensteine. Offene Entscheidungen sind dort mit **Offen:** markiert. Sie werden mit Nicolas geklärt, nicht stillschweigend getroffen.

## Grundsätze

- **Robustheit vor Features.** Keine Änderung darf verloren gehen. Jede neue Logik bekommt Tests, Merge-Logik zusätzlich eigenschaftsbasierte Tests (zufällige Reihenfolge, Duplikate, n Geräte → identischer Zustand).
- Merge-Regeln müssen kommutativ, assoziativ und idempotent sein.
- Der Server kennt keine App-Logik. Er speichert Änderungen, vergibt `seq` und verteilt sie.
- `packages/eversync` bleibt reines Dart ohne Flutter-Abhängigkeit und ohne Netzwerkzwang (In-Memory-Transport für Tests).
- Uhren sind nicht vertrauenswürdig: Reihenfolge über HLC und Server-`seq`, nie über die Wanduhr allein.
- Unbekannte Felder/Operationen aufbewahren und weiterreichen, nie verwerfen.

## Konventionen

- Doku und Kommentare auf Deutsch, Bezeichner im Code auf Englisch.
- Commits nur mit der GitHub-noreply-Adresse `241658994+nicolasasauer@users.noreply.github.com` (das Repo soll später öffentlich werden).
- Keine Tokens, Schlüssel, Tailnet-Namen oder IP-Adressen committen.
- Jede App mit eversync zeigt „Powered by EverSync“ (Info-Seite und Sync-Einstellungen), Text und Link aus `poweredByEverSync` und `everSyncUrl`.

## Referenzen

- `nicolasasauer/focus-flow`: bestehender Mesh-Sync. Besonders `test/services/sync_conflict_test.dart` als Vorlage für die Konformitätstests, `lib/services/sync_api.dart` für testbares Routing ohne Socket.
- `nicolasasauer/studiplan`: Client-Server mit ganzem Dokument. Zeigt, was bei Offline-Änderungen schiefgeht.
- `nicolasasauer/streitkarte`: erster Nutzer. `lib/core/event_log.dart` ist bereits ein Ereignisprotokoll mit IDs und Merge.

Die wichtigsten Erkenntnisse aus diesen Repos stehen im Konzept. Sie müssen für den Start nicht gelesen werden.
