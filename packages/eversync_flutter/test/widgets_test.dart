/// Widgets: „Powered by EverSync“, Status, QR-Code, Geräteseite.
library;

import 'dart:io';

import 'package:eversync_flutter/eversync_flutter.dart';
// Ab Flutter 3.47 heißt das Paket `material_ui`; das gibt es unter der
// Mindestversion 3.38 nicht. Umstellen, wenn die Mindestversion steigt.
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

final schema = SyncSchema(
  app: 'studiplan/test',
  version: 1,
  collections: {
    'lectures': Collection(fields: {'name': const Field.lww()}),
  },
);

final _identities = <String, DeviceIdentity>{};

DeviceRecord record(String name, {String role = deviceRole}) {
  final id = _identities.putIfAbsent(
    name,
    () => DeviceIdentity.generate(name: name),
  );
  return DeviceRecord(
    fingerprint: id.fingerprint,
    certificatePem: id.certificatePem,
    deviceId: name,
    name: name,
    addresses: const [],
    role: role,
  );
}

void main() {
  testWidgets('Powered by EverSync, mit und ohne Link', (tester) async {
    Uri? opened;
    await tester.pumpWidget(
      MaterialApp(
        home: Column(
          children: [
            const PoweredByEverSync(),
            PoweredByEverSync(onOpenLink: (u) => opened = u),
          ],
        ),
      ),
    );
    expect(find.text(poweredByEverSync), findsNWidgets(2));
    await tester.tap(find.text(poweredByEverSync).last);
    expect(opened, Uri.parse(everSyncUrl));
  });

  test('describeSyncState', () {
    const now = 10 * 60 * 1000;
    final ok = SyncRun(
      reason: SyncReason.interval,
      startedAt: DateTime(2026),
      finishedAt: DateTime(2026),
      ok: true,
    );
    final partial = SyncRun(
      reason: SyncReason.interval,
      startedAt: DateTime(2026),
      finishedAt: DateTime(2026),
      ok: true,
      partial: true,
    );
    final failed = SyncRun(
      reason: SyncReason.retry,
      startedAt: DateTime(2026),
      finishedAt: DateTime(2026),
      ok: false,
    );
    final pi = record('Pi', role: relayRole);
    final handy = record('Handy');
    final synced = SyncStatus(
      state: SyncState.synced,
      lastSyncAt: now - 3 * 60 * 1000,
    );

    expect(
      describeSyncState(const EverSyncState(), now: now).title,
      'Nur auf diesem Gerät',
    );
    expect(
      describeSyncState(
        EverSyncState(devices: [handy], running: true),
        now: now,
      ).title,
      'Wird synchronisiert …',
    );
    final viaRelay = describeSyncState(
      EverSyncState(
        devices: [pi, handy],
        lastRun: ok,
        route: MeshRoute.relay,
        peers: {pi.fingerprint: synced},
      ),
      now: now,
    );
    expect(viaRelay.title, 'Synchronisiert über Pi');
    expect(viaRelay.subtitle, 'Zuletzt vor 3 min');
    expect(
      describeSyncState(
        EverSyncState(devices: [handy], lastRun: partial, route: MeshRoute.p2p),
        now: now,
      ).subtitle,
      'Nicht alle Geräte erreicht',
    );
    expect(
      describeSyncState(
        EverSyncState(devices: [handy], lastRun: failed),
        now: now,
      ).title,
      'Offline',
    );
  });

  test('pairingErrorText', () {
    expect(pairingErrorText(const RelayAlreadyPaired('Pi')), contains('Pi'));
    expect(
      pairingErrorText(const PeerUnreachable('x')),
      contains('nicht erreichbar'),
    );
    expect(
      pairingErrorText(const ProtocolException(403, 'Einladung abgelaufen')),
      'Abgelehnt: Einladung abgelaufen',
    );
  });

  testWidgets('QR-Code wird gezeichnet', (tester) async {
    await tester.pumpWidget(
      const MaterialApp(
        home: Center(child: QrCodeView(data: 'eversync://pair?v=1')),
      ),
    );
    expect(find.byType(QrCodeView), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  group('Geräteseite', () {
    late Directory dir;
    late EverSync sync;

    setUp(() async {
      dir = Directory.systemTemp.createTempSync('eversync_flutter_w_');
    });

    Future<void> open(WidgetTester tester) async {
      await tester.runAsync(() async {
        sync = await EverSync.open(
          schema: schema,
          deviceName: 'laptop',
          directory: dir.path,
          observeLifecycle: false,
          startScheduler: false,
          bindAddress: InternetAddress.loopbackIPv4,
          addresses: (port) async => ['127.0.0.1:$port'],
        );
        // Ein zweites Relay, damit der Hinweis erscheint.
        await writeDeviceIfChanged(sync.replica, record('Pi', role: relayRole));
        await writeDeviceIfChanged(
          sync.replica,
          record('NAS', role: relayRole),
        );
        await writeDeviceIfChanged(sync.replica, record('Handy'));
        await sync.syncRound();
      });
    }

    Future<void> close(WidgetTester tester) async {
      // Eine von der Oberfläche ausgelöste Runde (z. B. nach dem Entfernen)
      // läuft in der Testzeit: erst zu Ende pumpen, dann schließen. Sonst
      // wartet close() auf eine Runde, die niemand mehr weiterführt.
      for (var i = 0; i < 200 && sync.scheduler.isRunning; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump();
      }
      await tester.pumpWidget(const SizedBox());
      await tester.runAsync(() async {
        await sync.close();
        dir.deleteSync(recursive: true);
      });
    }

    testWidgets('Geräte, übergangenes Relay, Einladung, Verbinden', (
      tester,
    ) async {
      await open(tester);
      // Hoch genug, dass die ganze Liste sichtbar ist.
      tester.view.physicalSize = const Size(800, 1800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      String? scanned;
      await tester.pumpWidget(
        MaterialApp(
          home: EverSyncDevicesPage(
            sync: sync,
            scanQrCode: (_) async {
              scanned = 'gescannt';
              return 'kein-qr-code';
            },
          ),
        ),
      );
      await tester.pump();

      expect(find.text('Handy'), findsOneWidget);
      expect(find.text('Pi'), findsOneWidget);
      expect(find.text('NAS'), findsOneWidget);
      // Nur eines der beiden Relays gilt.
      expect(find.textContaining('wird nicht genutzt'), findsOneWidget);
      expect(find.text(poweredByEverSync), findsOneWidget);

      // Einladung: QR-Code und Code.
      await tester.runAsync(() async {
        await tester.tap(find.text('Gerät hinzufügen'));
        await Future<void>.delayed(const Duration(milliseconds: 200));
      });
      await tester.pump();
      expect(find.byType(QrCodeView), findsOneWidget);
      expect(
        find.textContaining(RegExp(r'^\w{4}-\w{4}-\w{4}-\w{4}$')),
        findsOneWidget,
      );
      await tester.tap(find.text('Fertig'));
      await tester.pumpAndSettle();

      // Verbinden: kaputter Code, dann ein Scan, der kein QR-Code ist.
      await tester.tap(find.text('Mit Gerät oder Relay verbinden'));
      await tester.pumpAndSettle();
      await tester.enterText(find.widgetWithText(TextField, 'Code'), 'ABC');
      await tester.tap(find.text('Verbinden'));
      await tester.pump();
      expect(find.textContaining('Der Code hat'), findsOneWidget);
      await tester.tap(find.text('QR-Code scannen'));
      await tester.pump();
      expect(scanned, 'gescannt');
      expect(find.text('Das ist kein eversync-QR-Code.'), findsOneWidget);
      await tester.tap(find.text('Abbrechen'));
      await tester.pumpAndSettle();

      // Entfernen mit Rückfrage.
      await tester.tap(
        find.descendant(
          of: find.widgetWithText(ListTile, 'Handy'),
          matching: find.byIcon(Icons.delete_outline),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('„Handy“ entfernen?'), findsOneWidget);
      await tester.tap(find.widgetWithText(FilledButton, 'Entfernen'));
      // Speicher und Netz laufen außerhalb der Testzeit: kurz echt warten.
      for (var i = 0; i < 50 && find.text('Handy').evaluate().isNotEmpty; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump();
      }
      expect(find.text('Handy'), findsNothing);

      await close(tester);
    });
  });
}
