# eversync Notizen (Beispiel)

Kleine Notiz-App mit `eversync_flutter`: Notizen anlegen, abhaken (Haken
antippen) und löschen (zur Seite wischen). Alles funktioniert offline und
gleicht sich mit gekoppelten Geräten und einem Relay ab.

| Datei | Inhalt |
|---|---|
| `lib/main.dart` | `EverSync.open` und `runApp` |
| `lib/notes.dart` | Schema, Notizliste, Statuszeile mit Geräteseite, Info-Seite mit „Powered by EverSync“ |
| `test/notes_test.dart` | Zwei Geräte über ein Relay im Speicher: anlegen, gleichzeitig abhaken und löschen, beide landen im selben Zustand |

## Starten

Die Plattform-Ordner sind nicht eingecheckt. Einmal anlegen, dann starten:

```sh
cd packages/eversync_flutter/example
flutter create --platforms=android,linux,macos,windows,ios .
flutter run
```

- **Android:** In `android/app/src/main/AndroidManifest.xml`
  `<uses-permission android:name="android.permission.INTERNET"/>`
  eintragen (Release-Builds setzen sie nicht von selbst).
- **macOS:** In `macos/Runner/DebugProfile.entitlements` und
  `Release.entitlements` `com.apple.security.network.server` und
  `com.apple.security.network.client` auf `true` setzen.

## Ausprobieren

1. App auf zwei Geräten im selben Netz starten (oder zweimal auf dem
   Desktop mit verschiedenen Benutzern).
2. Auf dem einen: Statuszeile antippen → „Gerät hinzufügen“.
3. Auf dem anderen: Statuszeile → „Mit Gerät oder Relay verbinden“, Code
   und Adresse eintippen (oder QR-Code scannen, siehe
   `eversync_flutter_scanner`).
4. Notizen auf beiden Seiten ändern, auch im Flugmodus. Nach dem
   Wiederverbinden stimmen beide überein.

Mit einem Relay genauso: `eversync-server invite` zeigt Code und QR-Code
(siehe [`server/`](../../../server)).

## Tests

```sh
flutter test
```
