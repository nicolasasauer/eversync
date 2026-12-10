import 'package:eversync_device/eversync_device.dart';
// Ab Flutter 3.47 heißt das Paket `material_ui`; das gibt es unter der
// Mindestversion 3.24 nicht. Umstellen, wenn die Mindestversion steigt.
// ignore: deprecated_member_use
import 'package:flutter/material.dart';

import '../ever_sync.dart';

/// Was die Statusanzeige zeigt, aus [EverSyncState] abgeleitet.
@immutable
final class SyncStatusText {
  const SyncStatusText(this.icon, this.title, this.subtitle);

  final IconData icon;
  final String title;
  final String? subtitle;
}

/// Text und Symbol zum Zustand. [now] in ms seit Epoche (für „vor 3 min“).
SyncStatusText describeSyncState(EverSyncState state, {required int now}) {
  final last = state.lastSyncAt;
  final since = last == null ? null : 'Zuletzt ${_ago(now - last)}';
  if (state.devices.isEmpty) {
    return const SyncStatusText(Icons.phone_android, 'Nur auf diesem Gerät',
        'Noch kein Gerät und kein Relay verbunden');
  }
  if (state.running) {
    return SyncStatusText(Icons.sync, 'Wird synchronisiert …', since);
  }
  final run = state.lastRun;
  if (run == null) {
    return SyncStatusText(Icons.sync, 'Noch nicht synchronisiert', since);
  }
  if (!run.ok) {
    return SyncStatusText(
        Icons.cloud_off, 'Offline', since ?? 'Keine Gegenstelle erreichbar');
  }
  final route = switch (state.route) {
    MeshRoute.relay => 'über ${state.relay?.name ?? 'das Relay'}',
    MeshRoute.p2p => 'direkt mit den Geräten',
    _ => null,
  };
  final title = route == null ? 'Synchronisiert' : 'Synchronisiert $route';
  final partial = run.partial ? 'Nicht alle Geräte erreicht' : null;
  return SyncStatusText(run.partial ? Icons.cloud_queue : Icons.cloud_done,
      title, [partial, since].whereType<String>().join(' · '));
}

String _ago(int ms) {
  final d = Duration(milliseconds: ms < 0 ? 0 : ms);
  if (d.inMinutes < 1) return 'gerade eben';
  if (d.inHours < 1) return 'vor ${d.inMinutes} min';
  if (d.inDays < 1) return 'vor ${d.inHours} h';
  return 'vor ${d.inDays} Tagen';
}

/// Statuszeile mit „Jetzt synchronisieren“, z. B. in den Einstellungen.
class EverSyncStatusTile extends StatelessWidget {
  const EverSyncStatusTile({super.key, required this.sync, this.onTap});

  final EverSync sync;

  /// Z. B. zur Geräteseite (`EverSyncDevicesPage`).
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) => ValueListenableBuilder(
        valueListenable: sync.state,
        builder: (context, state, _) {
          final text = describeSyncState(state,
              now: DateTime.now().millisecondsSinceEpoch);
          return ListTile(
            leading: Icon(text.icon),
            title: Text(text.title),
            subtitle: text.subtitle == null || text.subtitle!.isEmpty
                ? null
                : Text(text.subtitle!),
            onTap: onTap,
            trailing: IconButton(
              tooltip: 'Jetzt synchronisieren',
              icon: const Icon(Icons.refresh),
              onPressed:
                  state.devices.isEmpty || state.running ? null : sync.syncNow,
            ),
          );
        },
      );
}
