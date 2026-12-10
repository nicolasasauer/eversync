import 'dart:async';

import 'package:eversync/eversync.dart';
import 'package:eversync_device/eversync_device.dart';
// Ab Flutter 3.47 heißt das Paket `material_ui`; das gibt es unter der
// Mindestversion 3.24 nicht. Umstellen, wenn die Mindestversion steigt.
// ignore: deprecated_member_use
import 'package:flutter/material.dart';

import '../ever_sync.dart';
import 'powered_by.dart';
import 'qr_view.dart';
import 'status.dart';

/// Scannt einen QR-Code und gibt seinen Inhalt zurück (`null` bei Abbruch).
/// Die App stellt das bereit, z. B. mit `mobile_scanner`; ohne Kamera
/// (Desktop) bleibt das Abtippen des Codes.
typedef ScanQrCode = Future<String?> Function(BuildContext context);

/// Geräte und Sync: Status, gekoppelte Geräte und Relay, Entfernen, „Gerät
/// hinzufügen“ (Einladung als QR-Code und Code) und „Verbinden“ (scannen
/// oder Code eingeben), dazu „Powered by EverSync“.
class EverSyncDevicesPage extends StatelessWidget {
  const EverSyncDevicesPage({
    super.key,
    required this.sync,
    this.scanQrCode,
    this.onOpenLink,
  });

  final EverSync sync;
  final ScanQrCode? scanQrCode;
  final void Function(Uri uri)? onOpenLink;

  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(title: const Text('Geräte und Sync')),
        body: ValueListenableBuilder(
          valueListenable: sync.state,
          builder: (context, state, _) => ListView(
            children: [
              EverSyncStatusTile(sync: sync),
              for (final relay in state.ignoredRelays)
                _IgnoredRelayCard(sync: sync, relay: relay),
              const Divider(),
              if (state.devices.isEmpty)
                const ListTile(
                  title: Text('Noch nichts verbunden'),
                  subtitle: Text('Füge ein weiteres Gerät hinzu oder verbinde '
                      'dich mit einem Gerät oder Relay.'),
                ),
              for (final d in state.devices)
                _DeviceTile(
                    sync: sync, device: d, status: state.peers[d.fingerprint]),
              const Divider(),
              ListTile(
                leading: const Icon(Icons.qr_code),
                title: const Text('Gerät hinzufügen'),
                subtitle: const Text('QR-Code oder Code für ein neues Gerät'),
                onTap: () => showInvitation(context, sync),
              ),
              ListTile(
                leading: const Icon(Icons.link),
                title: const Text('Mit Gerät oder Relay verbinden'),
                subtitle: const Text('QR-Code scannen oder Code eingeben'),
                onTap: () =>
                    connectDevice(context, sync, scanQrCode: scanQrCode),
              ),
              Padding(
                padding: const EdgeInsets.all(16),
                child: Center(child: PoweredByEverSync(onOpenLink: onOpenLink)),
              ),
            ],
          ),
        ),
      );
}

class _DeviceTile extends StatelessWidget {
  const _DeviceTile({required this.sync, required this.device, this.status});

  final EverSync sync;
  final DeviceRecord device;
  final SyncStatus? status;

  @override
  Widget build(BuildContext context) {
    final error = status?.state == SyncState.error ? status?.lastError : null;
    return ListTile(
      leading: Icon(device.isRelay ? Icons.dns : Icons.devices),
      title: Text(device.name),
      subtitle: Text([
        device.isRelay ? 'Relay' : 'Gerät',
        if (error != null) error,
      ].join(' · ')),
      trailing: IconButton(
        tooltip: 'Entfernen',
        icon: const Icon(Icons.delete_outline),
        onPressed: () => confirmRemove(context, sync, device),
      ),
    );
  }
}

class _IgnoredRelayCard extends StatelessWidget {
  const _IgnoredRelayCard({required this.sync, required this.relay});

  final EverSync sync;
  final DeviceRecord relay;

  @override
  Widget build(BuildContext context) => Card(
        margin: const EdgeInsets.all(12),
        child: ListTile(
          leading: const Icon(Icons.warning_amber),
          title: Text('Weiteres Relay „${relay.name}“ wird nicht genutzt'),
          subtitle: const Text('Es gilt nur ein Relay. Entferne das, das du '
              'nicht mehr brauchst.'),
          trailing: TextButton(
            onPressed: () => confirmRemove(context, sync, relay),
            child: const Text('Entfernen'),
          ),
        ),
      );
}

/// Fragt nach und entfernt [device] aus dem Verbund.
Future<void> confirmRemove(
    BuildContext context, EverSync sync, DeviceRecord device) async {
  final ok = await showDialog<bool>(
    context: context,
    builder: (context) => AlertDialog(
      title: Text('„${device.name}“ entfernen?'),
      content: Text(device.isRelay
          ? 'Die Geräte synchronisieren danach nicht mehr über dieses Relay. '
              'Auf dem Relay selbst bleiben die Daten, bis du sie dort löschst.'
          : 'Das Gerät verliert den Zugang und bekommt keine Änderungen mehr. '
              'Seine Daten bleiben auf ihm erhalten.'),
      actions: [
        TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Abbrechen')),
        FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Entfernen')),
      ],
    ),
  );
  if (ok == true) await sync.remove(device.fingerprint);
}

/// Zeigt eine Einladung für ein neues Gerät (QR-Code, Code, Adressen).
Future<void> showInvitation(BuildContext context, EverSync sync) async {
  final invitation = await sync.invite();
  if (!context.mounted) return;
  await showDialog<void>(
    context: context,
    builder: (context) => _InvitationDialog(invitation: invitation),
  );
}

class _InvitationDialog extends StatefulWidget {
  const _InvitationDialog({required this.invitation});

  final PairingInvitation invitation;

  @override
  State<_InvitationDialog> createState() => _InvitationDialogState();
}

class _InvitationDialogState extends State<_InvitationDialog> {
  late final Timer _tick;

  @override
  void initState() {
    super.initState();
    _tick = Timer.periodic(
        const Duration(seconds: 1), (_) => mounted ? setState(() {}) : null);
  }

  @override
  void dispose() {
    _tick.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final inv = widget.invitation;
    final left = Duration(
        milliseconds: inv.expiresAt - DateTime.now().millisecondsSinceEpoch);
    final expired = left.isNegative;
    return AlertDialog(
      title: const Text('Gerät hinzufügen'),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Text('Auf dem neuen Gerät „Mit Gerät oder Relay verbinden“ '
                'wählen und den QR-Code scannen.'),
            const SizedBox(height: 16),
            if (!expired) QrCodeView(data: inv.uri.toString()),
            const SizedBox(height: 16),
            const Text('Ohne Kamera: Code und eine Adresse eintippen'),
            SelectableText(inv.code,
                style: Theme.of(context).textTheme.headlineSmall),
            for (final a in inv.addresses) SelectableText(a),
            const SizedBox(height: 8),
            Text(expired
                ? 'Abgelaufen. Bitte neu öffnen.'
                : 'Gültig noch ${left.inMinutes}:'
                    '${(left.inSeconds % 60).toString().padLeft(2, '0')} '
                    'für ein Gerät'),
          ],
        ),
      ),
      actions: [
        TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Fertig')),
      ],
    );
  }
}

/// Verbindet mit einem Gerät oder Relay: QR-Code scannen ([scanQrCode])
/// oder Code und Adresse eintippen. Gibt den neuen Eintrag zurück oder
/// `null` bei Abbruch.
Future<DeviceRecord?> connectDevice(BuildContext context, EverSync sync,
        {ScanQrCode? scanQrCode}) =>
    showDialog<DeviceRecord>(
      context: context,
      builder: (context) => _ConnectDialog(sync: sync, scanQrCode: scanQrCode),
    );

class _ConnectDialog extends StatefulWidget {
  const _ConnectDialog({required this.sync, this.scanQrCode});

  final EverSync sync;
  final ScanQrCode? scanQrCode;

  @override
  State<_ConnectDialog> createState() => _ConnectDialogState();
}

class _ConnectDialogState extends State<_ConnectDialog> {
  final _code = TextEditingController();
  final _address = TextEditingController();
  bool _busy = false;
  String? _error;

  @override
  void dispose() {
    _code.dispose();
    _address.dispose();
    super.dispose();
  }

  Future<void> _scan() async {
    final data = await widget.scanQrCode!(context);
    if (data == null || !mounted) return;
    final PairingTarget target;
    try {
      target = PairingTarget.fromUri(Uri.parse(data));
    } on FormatException {
      setState(() => _error = 'Das ist kein eversync-QR-Code.');
      return;
    }
    await _pair(target);
  }

  Future<void> _enter() async {
    final address = _address.text.trim();
    final PairingTarget target;
    try {
      target = PairingTarget.fromCode(_code.text,
          addresses: [if (address.isNotEmpty) address]);
    } on FormatException catch (e) {
      setState(() => _error = e.message);
      return;
    }
    if (address.isEmpty) {
      setState(() => _error = 'Bitte eine Adresse eingeben (host:port).');
      return;
    }
    await _pair(target);
  }

  Future<void> _pair(PairingTarget target) async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final record = await widget.sync.pair(target);
      if (mounted) Navigator.pop(context, record);
    } catch (e) {
      if (mounted) {
        setState(() {
          _busy = false;
          _error = pairingErrorText(e);
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
        title: const Text('Mit Gerät oder Relay verbinden'),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (widget.scanQrCode != null) ...[
                FilledButton.icon(
                  onPressed: _busy ? null : _scan,
                  icon: const Icon(Icons.qr_code_scanner),
                  label: const Text('QR-Code scannen'),
                ),
                const SizedBox(height: 16),
                const Text('oder Code eingeben:'),
              ],
              TextField(
                controller: _code,
                enabled: !_busy,
                decoration: const InputDecoration(
                    labelText: 'Code', hintText: 'XXXX-XXXX-XXXX-XXXX'),
              ),
              TextField(
                controller: _address,
                enabled: !_busy,
                decoration: const InputDecoration(
                    labelText: 'Adresse', hintText: '192.168.1.20:8443'),
              ),
              if (_error != null)
                Padding(
                  padding: const EdgeInsets.only(top: 12),
                  child: Text(_error!,
                      style: TextStyle(
                          color: Theme.of(context).colorScheme.error)),
                ),
              if (_busy)
                const Padding(
                  padding: EdgeInsets.only(top: 12),
                  child: LinearProgressIndicator(),
                ),
            ],
          ),
        ),
        actions: [
          TextButton(
              onPressed: _busy ? null : () => Navigator.pop(context),
              child: const Text('Abbrechen')),
          FilledButton(
              onPressed: _busy ? null : _enter, child: const Text('Verbinden')),
        ],
      );
}

/// Verständlicher Text zu einem Fehler beim Koppeln.
String pairingErrorText(Object error) => switch (error) {
      RelayAlreadyPaired(:final existing) =>
        'Es ist schon ein Relay verbunden („$existing“). Entferne es zuerst.',
      PeerUnreachable() =>
        'Gerät nicht erreichbar. Gleiches Netz oder Tailscale an?',
      ProtocolException(:final message) => 'Abgelehnt: $message',
      ArgumentError(:final message) => '$message',
      _ => 'Verbinden fehlgeschlagen: $error',
    };
