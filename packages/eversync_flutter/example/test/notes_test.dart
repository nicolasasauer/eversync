/// Beispiel-App: Notizen anlegen, abhaken, löschen; zwei Geräte über ein
/// Relay im Speicher.
library;

import 'package:eversync_example/notes.dart';
import 'package:eversync_flutter/eversync_flutter.dart';
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late Replica a;
  late Replica b;
  late SyncClient clientA;
  late SyncClient clientB;

  // Alles bleibt in der Fake-Zeit von testWidgets: Der Speicher reiht
  // Transaktionen über eine Future-Kette auf; ein Teil davon in `runAsync`
  // würde auf Microtasks der Fake-Zone warten, die dort nie laufen.
  Future<T> drive<T>(WidgetTester tester, Future<T> future) async {
    var done = false;
    late T value;
    Object? error;
    future
        .then(
          (v) {
            value = v;
            done = true;
          },
          onError: (Object e) {
            error = e;
            done = true;
          },
        )
        .ignore();
    for (var i = 0; i < 1000 && !done; i++) {
      await tester.pump(const Duration(milliseconds: 10));
    }
    if (!done) fail('nicht fertig geworden');
    if (error != null) throw error!;
    return value;
  }

  Future<void> syncBoth(WidgetTester tester) async {
    await drive(tester, clientA.sync());
    await drive(tester, clientB.sync());
    await drive(tester, clientA.sync());
    await tester.pumpAndSettle();
  }

  Finder on(String device, Finder finder) =>
      find.descendant(of: find.byKey(ValueKey(device)), matching: finder);

  Future<void> add(WidgetTester tester, String device, String text) async {
    await tester.tap(on(device, find.byTooltip('Notiz hinzufügen')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), text);
    await tester.tap(find.text('Hinzufügen'));
    await tester.pumpAndSettle();
  }

  testWidgets('anlegen, abhaken, löschen und auf dem anderen Gerät sehen', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1600, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    // In der Fake-Zone anlegen, in der auch die Oberfläche läuft.
    a = await drive(
      tester,
      Replica.open(schema: notesSchema, deviceId: 'a', store: MemoryStore()),
    );
    b = await drive(
      tester,
      Replica.open(schema: notesSchema, deviceId: 'b', store: MemoryStore()),
    );
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox());
      await drive(tester, a.close());
      await drive(tester, b.close());
    });
    final transport = InMemoryTransport(SyncApi(Relay()));
    clientA = SyncClient(replica: a, transport: transport);
    clientB = SyncClient(replica: b, transport: transport);
    await tester.pumpWidget(
      MaterialApp(
        home: Row(
          children: [
            Expanded(
              child: NotesPage(key: const ValueKey('a'), replica: a),
            ),
            Expanded(
              child: NotesPage(key: const ValueKey('b'), replica: b),
            ),
          ],
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Noch keine Notizen'), findsNWidgets(2));

    // Leerer Text legt nichts an.
    await add(tester, 'a', '   ');
    expect(await drive(tester, a.list('notes')), isEmpty);

    await add(tester, 'a', 'Milch');
    await add(tester, 'a', 'Brot');
    expect(on('a', find.text('Milch')), findsOneWidget);
    expect(on('b', find.text('Milch')), findsNothing);

    await syncBoth(tester);
    expect(on('b', find.text('Milch')), findsOneWidget);
    // Reihenfolge des Anlegens.
    expect(
      tester.getTopLeft(on('b', find.text('Milch'))).dy,
      lessThan(tester.getTopLeft(on('b', find.text('Brot'))).dy),
    );

    // Gleichzeitig: a hakt „Milch“ ab, b löscht „Brot“.
    await tester.tap(on('a', find.text('Milch')));
    await tester.drag(on('b', find.text('Brot')), const Offset(500, 0));
    await tester.pumpAndSettle();
    expect(on('b', find.text('Brot')), findsNothing);

    await syncBoth(tester);
    for (final device in ['a', 'b']) {
      expect(on(device, find.text('Brot')), findsNothing);
      final milk = tester.widget<CheckboxListTile>(
        on(device, find.widgetWithText(CheckboxListTile, 'Milch')),
      );
      expect(milk.value, isTrue, reason: device);
    }
    expect(
      await drive(tester, a.snapshot()),
      await drive(tester, b.snapshot()),
    );
  });

  testWidgets('Info-Seite zeigt „Powered by EverSync“', (tester) async {
    await tester.pumpWidget(const MaterialApp(home: InfoPage()));
    expect(find.text(poweredByEverSync), findsOneWidget);
  });
}
