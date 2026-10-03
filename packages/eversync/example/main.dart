import 'package:eversync/eversync.dart';

Future<void> main() async {
  final schema = SyncSchema(app: 'focus-flow', version: 3, collections: {
    'sessions': Collection(fields: {
      'subject': const Field.lww(),
      'note': const Field.lww(),
    }),
  });

  // Relay ohne Netzwerk. Über HTTP: HttpTransport aus
  // package:eversync/http.dart statt InMemoryTransport.
  final relay = Relay();

  Future<(Replica, SyncClient)> device(String id) async {
    final replica =
        await Replica.open(schema: schema, deviceId: id, store: MemoryStore());
    return (
      replica,
      SyncClient(replica: replica, transport: InMemoryTransport.relay(relay)),
    );
  }

  final (phone, phoneSync) = await device('phone');
  final (laptop, laptopSync) = await device('laptop');

  await phone.set('sessions', 's1', {'subject': 'Mathe'});
  await laptop.set('sessions', 's1', {'note': 'Kapitel 3'});

  await phoneSync.sync();
  await laptopSync.sync();
  await phoneSync.sync();

  print((await phone.get('sessions', 's1'))!.values);
  print(phoneSync.status);
}
