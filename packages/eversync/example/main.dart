import 'package:eversync/eversync.dart';

Future<void> main() async {
  final schema = SyncSchema(app: 'focus-flow', version: 3, collections: {
    'sessions': Collection(fields: {
      'subject': const Field.lww(),
      'note': const Field.lww(),
    }),
  });

  final phone = await Replica.open(
      schema: schema, deviceId: 'phone', store: MemoryStore());
  final laptop = await Replica.open(
      schema: schema, deviceId: 'laptop', store: MemoryStore());

  await phone.set('sessions', 's1', {'subject': 'Mathe'});
  await laptop.set('sessions', 's1', {'note': 'Kapitel 3'});

  // Ohne Netzwerk: Änderungen austauschen (Transport folgt in Meilenstein 2).
  await laptop.receive(await phone.changes());
  await phone.receive(await laptop.changes());

  print((await phone.get('sessions', 's1'))!.values);
}
