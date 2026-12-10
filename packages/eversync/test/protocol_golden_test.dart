/// Protokoll v1 festgeschrieben (`docs/PROTOKOLL.md`): Die Goldendateien in
/// `test/golden/` sind die Leitungsform. Schlägt hier etwas fehl, hat sich
/// das Protokoll geändert; dann `docs/PROTOKOLL.md` und gegebenenfalls
/// `protocolVersion` anpassen, nicht einfach die Datei.
@TestOn('vm')
library;

import 'dart:convert';
import 'dart:io';

import 'package:eversync/eversync.dart';
import 'package:test/test.dart';

Map<String, Object?> golden(String name) =>
    jsonDecode(File('test/golden/$name').readAsStringSync())
        as Map<String, Object?>;

/// JSON einmal hin und zurück, damit Zahlen- und Listentypen vergleichbar
/// sind.
Object? wire(Object? value) => jsonDecode(jsonEncode(value));

Map<String, Object?> without(Map<String, Object?> json, String key) =>
    {...json}..remove(key);

void main() {
  test('Protokollversion ist 1', () {
    expect(protocolVersion, 1);
    expect(maxBatchSize, 500);
  });

  group('Change', () {
    for (final name in const [
      'change_set.json',
      'change_delete.json',
      'change_stamped_unknown.json',
    ]) {
      test('$name: lesen und unverändert wieder schreiben', () {
        final json = golden(name);
        expect(wire(Change.fromJson(json).toJson()), json);
      });
    }

    test('Bedeutung der Felder', () {
      final c = Change.fromJson(golden('change_set.json'));
      expect(c.hlc.millis,
          DateTime.utc(2026, 10, 4, 8, 15, 30, 123).millisecondsSinceEpoch);
      expect(c.hlc.counter, 1);
      expect(c.hlc.node, 'laptop');
      expect(c.server, isNull);
      expect(c.extra, isEmpty);

      final s = Change.fromJson(golden('change_stamped_unknown.json'));
      expect(s.op, 'inc');
      expect(s.hlc.counter, 0xff);
      expect(s.server!.receivedAt,
          DateTime.utc(2026, 10, 4, 8, 15, 31).millisecondsSinceEpoch);
      expect(s.server!.maxDrift, 300000);
      expect(s.extra, {
        'enc': {'keyId': 17, 'alg': 'future'},
        'signature': 'abc',
      });
    });

    test('HLC-Ordnung: Zeit, Zähler, Gerät; bei Gleichstand die ID', () {
      Hlc h(String s) => Hlc.parse(s);
      expect(
          h('2026-10-04T08:15:30.123Z-0001-b')
              .compareTo(h('2026-10-04T08:15:30.124Z-0000-a')),
          lessThan(0));
      expect(
          h('2026-10-04T08:15:30.123Z-0002-a')
              .compareTo(h('2026-10-04T08:15:30.123Z-0001-b')),
          greaterThan(0));
      expect(
          h('2026-10-04T08:15:30.123Z-0001-a')
              .compareTo(h('2026-10-04T08:15:30.123Z-0001-b')),
          lessThan(0));
      final hlc = h('2026-10-04T08:15:30.123Z-0001-a');
      expect(Stamp(hlc, 'x') < Stamp(hlc, 'y'), isTrue);
    });

    test('Zeitpunkt und HLC nur in genau einer Form', () {
      for (final bad in const [
        '2026-10-04T08:15:30Z-0001-a', // ohne Millisekunden
        '2026-10-04T08:15:30.123+00:00-0001-a', // Versatz statt Z
        '2026-02-30T08:15:30.123Z-0001-a', // ungültiges Datum
      ]) {
        expect(() => Hlc.parse(bad), throwsFormatException, reason: bad);
      }
      final json = golden('change_stamped_unknown.json')
        ..['receivedAt'] = '2026-10-04T08:15:31Z';
      expect(() => Change.fromJson(json), throwsFormatException);
    });

    test('enc ist reserviert: bleibt erhalten, fields wird angewandt',
        () async {
      final json = golden('change_stamped_unknown.json');
      final c = Change.fromJson(json);
      expect(c.extra['enc'], {'keyId': 17, 'alg': 'future'});
      // Durch Relay und zurück: unverändert.
      final relay = Relay();
      await relay.push([c]);
      final back = (await relay.pull(app: c.app)).changes.single;
      expect(back.extra['enc'], c.extra['enc']);
      expect(back.fields, {'minutes': 5});
    });

    test('seq gehört nicht zur Änderung', () {
      final json = {...golden('change_set.json'), 'seq': 99};
      final c = Change.fromJson(json);
      expect(c.extra, isEmpty);
      expect(c.toJson().containsKey('seq'), isFalse);
    });
  });

  group('Antworten', () {
    test('hello: Relay und Gerät', () {
      for (final name in const ['hello_relay.json', 'hello_device.json']) {
        final json = golden(name);
        expect(wire(Hello.fromJson(json).toJson()), json, reason: name);
      }
      final device = Hello.fromJson(golden('hello_device.json'));
      expect(device.role, PeerRole.device);
      expect(device.stamps, isFalse);
      expect(device.device, 'd-abc');
    });

    test('hello ohne role und capabilities (ältere Gegenstelle): Relay', () {
      final h = Hello.fromJson(golden('hello_legacy_relay.json'));
      expect(h.role, PeerRole.relay);
      expect(h.capabilities, {capabilityStamps, capabilityTimeSource});
    });

    test('hello: unbekannte Fähigkeiten bleiben erhalten', () {
      final json = golden('hello_future.json');
      final h = Hello.fromJson(json);
      expect(h.capabilities, contains('blobs'));
      expect(wire(h.toJson()), json);
    });

    test('Push-Antwort', () {
      final json = golden('push_result.json');
      final r = PushResult.fromJson(json);
      expect(r.rejected.last.id, isNull);
      expect(wire(r.toJson()), json);
    });

    test('Pull-Antwort: seq je Änderung nur zur Information', () {
      final json = golden('pull_result.json');
      final r = PullResult.fromJson(json);
      expect(r.lastSeq, 2);
      expect(r.more, isFalse);
      final changes = json['changes']! as List<Object?>;
      expect(
          wire(PullResult(
              changes: r.changes,
              lastSeq: r.lastSeq,
              more: r.more,
              seqs: [
                for (final c in changes) (c! as Map)['seq'] as int,
              ]).toJson()),
          json);
    });
  });

  test(
      'über die Leitung (SyncApi, JSON): unbekannte Schlüssel und der '
      'erste Serverstempel bleiben', () async {
    final api = SyncApi(Relay(
        clock: () =>
            DateTime.utc(2026, 12, 1).millisecondsSinceEpoch)); // spätere Zeit
    final stamped = golden('change_stamped_unknown.json');
    final plain = golden('change_set.json');
    final push = await api.handle(ApiRequest('POST', '/v1/changes',
        body: jsonEncode({
          'changes': [stamped, plain, 'kaputt'],
        })));
    expect(push.status, 200);
    expect(wire(push.body), {
      'accepted': [stamped['id'], plain['id']],
      'duplicate': <Object?>[],
      'rejected': [
        {'id': null, 'reason': 'ungültig: kein Objekt'},
      ],
    });

    final pull = await api.handle(ApiRequest('GET', '/v1/changes',
        query: {'app': 'focus-flow', 'after': '0'}));
    expect(pull.status, 200);
    final body = wire(pull.body)! as Map<String, Object?>;
    final changes = body['changes']! as List<Object?>;
    // Der vorhandene Stempel bleibt, unbekannte Schlüssel ebenso.
    expect(without(changes[0]! as Map<String, Object?>, 'seq'), stamped);
    // Die neue Änderung bekommt genau receivedAt und maxDrift dazu.
    expect(without(changes[1]! as Map<String, Object?>, 'seq'), {
      ...plain,
      'receivedAt': '2026-12-01T00:00:00.000Z',
      'maxDrift': 300000,
    });
    expect(body['lastSeq'], 2);

    final again = await api.handle(ApiRequest('POST', '/v1/changes',
        body: jsonEncode({
          'changes': [plain],
        })));
    expect(wire(again.body), {
      'accepted': <Object?>[],
      'duplicate': [plain['id']],
      'rejected': <Object?>[],
    });
  });

  test('Fehler: Status und {"error": …}', () async {
    final api = SyncApi(Relay());
    final cases = {
      const ApiRequest('GET', '/v1/unbekannt'): 404,
      const ApiRequest('DELETE', '/v1/changes'): 405,
      const ApiRequest('GET', '/v1/changes'): 400,
      const ApiRequest('POST', '/v1/changes', body: '{}'): 400,
      ApiRequest('POST', '/v1/changes',
          body: jsonEncode({
            'changes': List.filled(maxBatchSize + 1, <String, Object?>{}),
          })): 413,
    };
    for (final MapEntry(key: request, value: status) in cases.entries) {
      final r = await api.handle(request);
      expect(r.status, status, reason: '${request.method} ${request.path}');
      expect(r.body['error'], isA<String>());
    }
  });
}
