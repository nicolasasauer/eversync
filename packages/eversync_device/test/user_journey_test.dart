/// Abläufe aus Sicht eines Nutzers, Schritt für Schritt: zwei Geräte
/// verbinden (direkt oder über das Relay) und von direkt zu Relay wechseln.
/// Echtes TLS zwischen den Geräten (Loopback), Relay über den
/// In-Memory-Transport (der HTTP-Server für den Pi folgt mit Meilenstein 4).
@TestOn('vm')
library;

import 'dart:io';
import 'dart:math';

import 'package:eversync/eversync.dart';
import 'package:eversync_device/eversync_device.dart';
import 'package:test/test.dart';

import 'support/nodes.dart' show identityFor, schema;

/// Ein Gerät mit dauerhaftem Speicher (bleibt über Neustarts der App).
final class Phone {
  Phone(this.name) : store = MemoryStore();

  final String name;
  final MemoryStore store;
  late Replica replica;
  DeviceMesh? mesh;
  SyncClient? relayClient;

  /// App-Start: Replica öffnen und (wenn gewünscht) den Geräte-Sync starten.
  Future<void> launch({bool p2p = true}) async {
    replica = await Replica.open(
      schema: schema,
      deviceId: name,
      store: store,
      random: Random(name.hashCode ^ DateTime.now().microsecond),
    );
    if (p2p) {
      mesh = await DeviceMesh.start(
        replica: replica,
        identity: identityFor(name),
        name: name,
        bindAddress: InternetAddress.loopbackIPv4,
        addresses: (port) async => ['127.0.0.1:$port'],
      );
    }
  }

  /// App beenden (oder Gerät offline).
  Future<void> quit() async {
    await mesh?.close();
    mesh = null;
    await relayClient?.close();
    relayClient = null;
  }

  /// Nutzer trägt das Relay ein (heute: ohne Anmeldung, siehe Lücken).
  void connectRelay(Relay relay) => relayClient =
      SyncClient(replica: replica, transport: InMemoryTransport.relay(relay));

  /// Was die App bei einem Sync-Anlass tut: alle Gegenstellen.
  Future<void> syncNow() async {
    await mesh?.syncAll();
    await relayClient?.sync();
  }

  Future<Map<String, Object?>?> lecture(String id) async =>
      (await replica.get('lectures', id))?.values;

  Future<Set<String>> lectureNames() async => {
        for (final l in await replica.list('lectures'))
          l.values['name'] as String,
      };
}

void main() {
  final phones = <Phone>[];
  Phone phone(String name) => Phone(name)..also(phones.add);
  tearDown(() async {
    for (final p in phones) {
      await p.quit();
    }
    phones.clear();
  });

  test('Ablauf 1: zwei Geräte direkt verbinden (P2P)', () async {
    // 1. Beide Geräte werden erst allein benutzt (lokaler Modus).
    final laptop = phone('laptop');
    final handy = phone('handy');
    await laptop.launch();
    await handy.launch();
    await laptop.replica.set('lectures', 'l1', {'name': 'Analysis', 'ects': 9});
    await handy.replica.set('lectures', 'l2', {'name': 'Physik', 'ects': 6});

    // 2. Laptop: „Gerät hinzufügen“ zeigt QR-Code und Code.
    final invitation = await laptop.mesh!.invite();

    // 3. Handy scannt den QR-Code. Die Kopplung synchronisiert sofort.
    await handy.mesh!.pair(PairingTarget.fromUri(invitation.uri));
    expect(await handy.lectureNames(), {'Analysis', 'Physik'});

    // 4. Laptop sieht das Handy ohne eigenen Schritt und bekommt dessen Daten
    //    beim nächsten Sync-Anlass (z. B. App-Start oder Timer).
    expect(await laptop.lectureNames(), {'Analysis', 'Physik'});
    await laptop.syncNow();
    expect(await laptop.lectureNames(), {'Analysis', 'Physik'});

    // 5. Handy offline, beide ändern weiter; danach führt ein Sync alles
    //    zusammen, pro Feld.
    await handy.quit();
    await laptop.replica.set('lectures', 'l1', {'ects': 10});
    await handy.launch(); // App-Neustart, Speicher bleibt
    await handy.replica.set('lectures', 'l1', {'name': 'Analysis I'});
    await handy.syncNow();
    await laptop.syncNow();
    expect(await laptop.lecture('l1'), {'name': 'Analysis I', 'ects': 10});
    expect(await handy.lecture('l1'), {'name': 'Analysis I', 'ects': 10});
    expect(await laptop.replica.snapshot(), await handy.replica.snapshot());
  });

  test('Ablauf 2: zwei Geräte über das Relay verbinden', () async {
    final relay = Relay();
    final laptop = phone('laptop');
    final handy = phone('handy');
    await laptop.launch(p2p: false);
    await handy.launch(p2p: false);
    await laptop.replica.set('lectures', 'l1', {'name': 'Analysis'});
    await handy.replica.set('lectures', 'l2', {'name': 'Physik'});

    // Nutzer trägt auf beiden Geräten das Relay ein.
    laptop.connectRelay(relay);
    handy.connectRelay(relay);
    await laptop.syncNow();
    await handy.syncNow();
    await laptop.syncNow();
    expect(await laptop.lectureNames(), {'Analysis', 'Physik'});
    expect(await handy.lectureNames(), {'Analysis', 'Physik'});
    expect(await laptop.replica.pending(), isEmpty);
    expect(await handy.replica.pending(), isEmpty);
  });

  test('Ablauf 3: von direkt (P2P) zum Relay wechseln, ohne Verlust', () async {
    final laptop = phone('laptop');
    final handy = phone('handy');
    await laptop.launch();
    await handy.launch();
    await laptop.replica.set('lectures', 'l1', {'name': 'Analysis'});
    await handy.mesh!
        .pair(PairingTarget.fromUri((await laptop.mesh!.invite()).uri));
    await handy.replica.set('lectures', 'l2', {'name': 'Physik'});
    await handy.syncNow();
    // Ohne Relay ist noch nichts gestempelt: alles liegt in der Outbox
    // (Vorlesungen und Geräteliste), auch die Änderung des Handys.
    expect(
        [
          for (final c in await laptop.replica.pending())
            if (c.collection == 'lectures') c.entity
        ]..sort(),
        ['l1', 'l2']);
    // Zwei Geräte in der Liste. Jede Seite trägt beim Koppeln die andere
    // sofort selbst ein (damit die Kopplung auch hält, wenn der erste Sync
    // abbricht), also höchstens zwei Änderungen pro Gerät, keine weiteren.
    final deviceChanges = [
      for (final c in await laptop.replica.changes())
        if (c.collection == devicesCollection) c.entity
    ];
    expect(deviceChanges.toSet(), hasLength(2));
    expect(deviceChanges.length, lessThanOrEqualTo(4));

    // Das Relay kommt dazu. Zuerst nur am Laptop eingetragen: Er lädt alles
    // hoch, auch die Änderungen des Handys.
    final storage = RelayStorage();
    final relay = Relay(storage: storage);
    laptop.connectRelay(relay);
    await laptop.syncNow();
    expect(storage.lastSeq, greaterThanOrEqualTo(2));
    expect(await laptop.replica.pending(), isEmpty);

    // Das Handy bekommt die Stempel über den direkten Weg, seine Outbox
    // leert sich, ohne dass es das Relay kennt.
    await handy.syncNow();
    expect(await handy.replica.pending(), isEmpty);

    // Jetzt auch am Handy eingetragen; direkter Sync wird abgeschaltet.
    handy.connectRelay(relay);
    await laptop.mesh!.close();
    laptop.mesh = null;
    await handy.mesh!.close();
    handy.mesh = null;
    await handy.replica.set('lectures', 'l2', {'ects': 6});
    await laptop.replica.set('lectures', 'l3', {'name': 'Numerik'});
    await handy.syncNow();
    await laptop.syncNow();
    await handy.syncNow();
    expect(await laptop.lecture('l2'), {'name': 'Physik', 'ects': 6});
    expect(await handy.lectureNames(), {'Analysis', 'Physik', 'Numerik'});
    expect(await laptop.replica.snapshot(), await handy.replica.snapshot());
    expect(await laptop.replica.pending(), isEmpty);
    expect(await handy.replica.pending(), isEmpty);
    expect(await laptop.replica.quarantine(), isEmpty);

    // Gemischt weiter (direkt, wenn erreichbar, sonst Relay): keine
    // Duplikate, gleicher Stand.
    await laptop.quit();
    await handy.quit();
    await laptop.launch();
    await handy.launch();
    laptop.connectRelay(relay);
    handy.connectRelay(relay);
    await laptop.replica.set('lectures', 'l1', {'ects': 9});
    await laptop.syncNow();
    await handy.syncNow();
    expect(await handy.lecture('l1'), {'name': 'Analysis', 'ects': 9});
    final count = storage.lastSeq;
    await laptop.syncNow();
    await handy.syncNow();
    expect(storage.lastSeq, count, reason: 'nichts doppelt hochgeladen');
  });
}

extension<T> on T {
  T also(void Function(T) f) {
    f(this);
    return this;
  }
}
