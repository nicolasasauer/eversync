import 'package:eversync/eversync.dart';
// Ab Flutter 3.47 heißt das Paket `material_ui`; das gibt es unter der
// Mindestversion 3.38 nicht. Umstellen, wenn die Mindestversion steigt.
// ignore: deprecated_member_use
import 'package:flutter/material.dart';

/// „Powered by EverSync“, wie es jede App mit eversync zeigt (Info-Seite und
/// Sync-Einstellungen). Mit [onOpenLink] wird der Text zum Link auf
/// [everSyncUrl], etwa mit `url_launcher`:
///
/// ```dart
/// PoweredByEverSync(onOpenLink: (uri) => launchUrl(uri))
/// ```
class PoweredByEverSync extends StatelessWidget {
  const PoweredByEverSync({super.key, this.onOpenLink, this.style});

  final void Function(Uri uri)? onOpenLink;
  final TextStyle? style;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final base = style ?? theme.textTheme.bodySmall;
    final open = onOpenLink;
    final text = Text(
      poweredByEverSync,
      style: open == null
          ? base
          : base?.copyWith(
              color: theme.colorScheme.primary,
              decoration: TextDecoration.underline,
            ),
    );
    if (open == null) return text;
    // Ohne InkWell, damit es auch ohne Material-Vorfahren funktioniert.
    return Semantics(
      link: true,
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        child: GestureDetector(
          onTap: () => open(Uri.parse(everSyncUrl)),
          behavior: HitTestBehavior.opaque,
          child: Padding(padding: const EdgeInsets.all(4), child: text),
        ),
      ),
    );
  }
}
