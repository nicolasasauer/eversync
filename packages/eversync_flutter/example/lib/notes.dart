/// Notizen: Schema, Liste, Einstellungen und Info-Seite.
library;

import 'dart:async';

import 'package:eversync_flutter/eversync_flutter.dart';
// Ab Flutter 3.47 heißt das Paket `material_ui`; das gibt es unter der
// Mindestversion 3.38 nicht.
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:url_launcher/url_launcher.dart';

/// Eine Sammlung `notes` mit Text und Erledigt-Haken. Jedes Feld gewinnt
/// für sich (LWW): Ändert ein Gerät den Text und ein anderes zugleich den
/// Haken, bleiben beide Änderungen erhalten.
final notesSchema = SyncSchema(
  app: 'eversync-example',
  version: 1,
  collections: {
    'notes': Collection(
      fields: {'text': const Field.lww(), 'done': const Field.lww()},
    ),
  },
);

final _ids = IdGenerator();

void _openLink(Uri uri) =>
    unawaited(launchUrl(uri, mode: LaunchMode.externalApplication));

class NotesApp extends StatelessWidget {
  const NotesApp({super.key, required this.sync});

  final EverSync sync;

  @override
  Widget build(BuildContext context) => MaterialApp(
    title: 'eversync Notizen',
    theme: ThemeData(colorSchemeSeed: Colors.teal),
    darkTheme: ThemeData(
      colorSchemeSeed: Colors.teal,
      brightness: Brightness.dark,
    ),
    home: Builder(
      builder: (context) => NotesPage(
        replica: sync.replica,
        status: EverSyncStatusTile(
          sync: sync,
          onTap: () => _push(
            context,
            EverSyncDevicesPage(sync: sync, onOpenLink: _openLink),
          ),
        ),
        onOpenInfo: () => _push(context, const InfoPage()),
      ),
    ),
  );

  static void _push(BuildContext context, Widget page) => unawaited(
    Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => page)),
  );
}

/// Die Liste. Braucht nur die [Replica]; lädt neu, sobald sich etwas
/// ändert, ob auf diesem Gerät oder durch den Sync.
class NotesPage extends StatefulWidget {
  const NotesPage({
    super.key,
    required this.replica,
    this.status,
    this.onOpenInfo,
  });

  final Replica replica;

  /// Statuszeile über der Liste, z. B. `EverSyncStatusTile`.
  final Widget? status;
  final VoidCallback? onOpenInfo;

  @override
  State<NotesPage> createState() => _NotesPageState();
}

class _NotesPageState extends State<NotesPage> {
  List<EntityState> _notes = const [];
  StreamSubscription<ReplicaUpdate>? _updates;

  @override
  void initState() {
    super.initState();
    _updates = widget.replica.updates.listen((update) {
      if (update.rebuilt || update.entities.containsKey('notes')) {
        unawaited(_load());
      }
    });
    unawaited(_load());
  }

  @override
  void dispose() {
    unawaited(_updates?.cancel());
    super.dispose();
  }

  Future<void> _load() async {
    // IDs aus `IdGenerator` sind nach Zeit sortiert, `list` nach ID: die
    // Liste steht also in der Reihenfolge des Anlegens.
    final notes = await widget.replica.list('notes');
    if (mounted) setState(() => _notes = notes);
  }

  Future<void> _add() async {
    final text = await _askText(context);
    if (text == null || text.trim().isEmpty) return;
    await widget.replica.set('notes', _ids.next(), {
      'text': text.trim(),
      'done': false,
    });
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(
      title: const Text('Notizen'),
      actions: [
        if (widget.onOpenInfo != null)
          IconButton(
            tooltip: 'Info',
            icon: const Icon(Icons.info_outline),
            onPressed: widget.onOpenInfo,
          ),
      ],
    ),
    body: Column(
      children: [
        ?widget.status,
        Expanded(
          child: _notes.isEmpty
              ? const Center(child: Text('Noch keine Notizen'))
              : ListView(children: [for (final note in _notes) _tile(note)]),
        ),
      ],
    ),
    floatingActionButton: FloatingActionButton(
      tooltip: 'Notiz hinzufügen',
      onPressed: _add,
      child: const Icon(Icons.add),
    ),
  );

  Widget _tile(EntityState note) {
    final values = note.values;
    final text = values['text'] is String ? values['text']! as String : '';
    final done = values['done'] == true;
    return Dismissible(
      key: ValueKey(note.entity),
      onDismissed: (_) {
        // Sofort aus der Liste nehmen; Dismissible verlangt das.
        setState(() => _notes = [..._notes]..remove(note));
        unawaited(widget.replica.delete('notes', note.entity));
      },
      background: Container(
        color: Theme.of(context).colorScheme.errorContainer,
      ),
      child: CheckboxListTile(
        value: done,
        title: Text(text),
        onChanged: (value) => unawaited(
          widget.replica.set('notes', note.entity, {'done': value ?? false}),
        ),
      ),
    );
  }
}

Future<String?> _askText(BuildContext context) => showDialog<String>(
  context: context,
  builder: (_) => const _NewNoteDialog(),
);

class _NewNoteDialog extends StatefulWidget {
  const _NewNoteDialog();

  @override
  State<_NewNoteDialog> createState() => _NewNoteDialogState();
}

class _NewNoteDialogState extends State<_NewNoteDialog> {
  final _controller = TextEditingController();

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: const Text('Neue Notiz'),
    content: TextField(
      controller: _controller,
      autofocus: true,
      onSubmitted: (text) => Navigator.pop(context, text),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('Abbrechen'),
      ),
      FilledButton(
        onPressed: () => Navigator.pop(context, _controller.text),
        child: const Text('Hinzufügen'),
      ),
    ],
  );
}

/// Info-Seite mit „Powered by EverSync“.
class InfoPage extends StatelessWidget {
  const InfoPage({super.key});

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('Info')),
    body: ListView(
      padding: const EdgeInsets.all(16),
      children: const [
        Text('eversync Notizen'),
        SizedBox(height: 8),
        Text(
          'Ein Beispiel für eversync: Notizen funktionieren offline und '
          'gleichen sich mit gekoppelten Geräten und dem Relay ab.',
        ),
        SizedBox(height: 24),
        PoweredByEverSync(onOpenLink: _openLink),
      ],
    ),
  );
}
