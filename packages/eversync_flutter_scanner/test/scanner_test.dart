// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:eversync_flutter/eversync_flutter.dart';
import 'package:eversync_flutter_scanner/eversync_flutter_scanner.dart';
import 'package:flutter_test/flutter_test.dart';

const fp = 'G6V30J5B9TPCB4PMN7ZNTZM03GPCF209N2DDFV8DDV4VZV5XDY30';
final invitation = PairingInvitation(
  app: 'focus-flow',
  fingerprint: fp,
  secret: 'K7Q2X9',
  addresses: const ['127.0.0.1:4711'],
  name: 'Laptop',
  expiresAt: 0,
).uri.toString();

void main() {
  test('pickEverSyncCode: nur gültige Einladungen', () {
    expect(
      pickEverSyncCode([null, 'https://example.com', invitation]),
      invitation,
    );
    expect(pickEverSyncCode(['eversync://pair?v=2&fp=$fp&s=K7Q2X9']), isNull);
    expect(pickEverSyncCode(['eversync://pair?v=1&fp=KURZ&s=K7Q2X9']), isNull);
    expect(pickEverSyncCode([' $invitation\n']), invitation);
    expect(pickEverSyncCode(const []), isNull);
  });

  testWidgets('fremder Code: Hinweis, Seite bleibt; eversync-Code: zurück', (
    tester,
  ) async {
    late void Function(Iterable<String?>) detect;
    String? result = 'offen';
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => TextButton(
            onPressed: () async {
              result = await Navigator.push<String>(
                context,
                MaterialPageRoute(
                  builder: (_) => EverSyncScannerPage(
                    camera: (onValues) {
                      detect = onValues;
                      return const SizedBox.expand();
                    },
                  ),
                ),
              );
            },
            child: const Text('scannen'),
          ),
        ),
      ),
    );
    await tester.tap(find.text('scannen'));
    await tester.pumpAndSettle();

    detect(['https://example.com']);
    await tester.pump();
    expect(find.textContaining('kein eversync-QR-Code'), findsOneWidget);
    expect(result, 'offen');

    // Zweimal derselbe Code (Kamera liefert mehrfach): nur ein pop.
    detect([invitation]);
    detect([invitation]);
    await tester.pumpAndSettle();
    expect(result, invitation);
    expect(find.text('scannen'), findsOneWidget);
  });

  testWidgets('Abbrechen gibt null zurück', (tester) async {
    String? result = 'offen';
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => TextButton(
            onPressed: () async {
              result = await Navigator.push<String>(
                context,
                MaterialPageRoute(
                  builder: (_) => EverSyncScannerPage(
                    camera: (_) => const SizedBox.expand(),
                  ),
                ),
              );
            },
            child: const Text('scannen'),
          ),
        ),
      ),
    );
    await tester.tap(find.text('scannen'));
    await tester.pumpAndSettle();
    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(result, isNull);
  });
}
