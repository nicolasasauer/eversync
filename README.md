# eversync

Robuste, offline-first Synchronisierung für eigene Flutter/Dart-Apps – über Tailscale, mit einem Raspberry Pi als Relay oder direkt zwischen Geräten.

- **Nie Daten verlieren:** Outbox, idempotente Übertragung, transaktionale Speicherung
- **Generisch:** Apps beschreiben ihre Daten per Schema, eversync übernimmt Transport und Zusammenführung
- **Konfliktfrei:** Last-Write-Wins pro Feld mit Hybrid Logical Clock, Grabsteine, reine Anhänge-Sammlungen, Blobs
- **Einfacher Server:** kennt keine App-Logik, läuft als kleiner Dienst auf dem Pi

Status: Meilensteine 1–3: Kern, Protokoll mit Relay und Mesh ([`packages/eversync`](packages/eversync)) und dauerhafter SQLite-Speicher ([`packages/eversync_sqlite`](packages/eversync_sqlite)). Konzept und nächste Schritte: [docs/KONZEPT.md](docs/KONZEPT.md).

Lizenz: [MIT](LICENSE).

Geplante Nutzer: [streitkarte](https://github.com/nicolasasauer/streitkarte), focus-flow, studiplan.
