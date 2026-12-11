/// Beispiel-App: Notizen mit eversync.
///
/// Zwei Geräte koppeln: auf dem einen „Einstellungen“ → „Gerät hinzufügen“,
/// auf dem anderen „Mit Gerät oder Relay verbinden“ und den Code eingeben.
/// Mit einem Relay genauso: `eversync-server invite` zeigt den Code.
library;

import 'dart:io';

import 'package:eversync_flutter/eversync_flutter.dart';
// ignore: deprecated_member_use
import 'package:flutter/material.dart';

import 'notes.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  final sync = await EverSync.open(
    schema: notesSchema,
    deviceName: _deviceName(),
  );
  runApp(NotesApp(sync: sync));
}

/// Name, unter dem das Gerät bei den anderen erscheint. Eine echte App
/// fragt besser nach (oder nimmt `device_info_plus`).
String _deviceName() {
  if (Platform.isAndroid) return 'Android';
  if (Platform.isIOS) return 'iPhone';
  return Platform.localHostname;
}
