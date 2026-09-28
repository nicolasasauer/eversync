import 'dart:convert';

import 'package:eversync/eversync.dart';
import 'package:test/test.dart';

import 'support/harness.dart';

Change sample({Map<String, Object?> extra = const {}}) => Change(
      id: '01J8Z0000000000000000000AB',
      app: 'focus-flow',
      collection: 'sessions',
      entity: 's1',
      op: Ops.set,
      fields: {
        'note': 'Hallo',
        'nested': {
          'list': [1, 2.5, null, true],
        },
      },
      hlc: Hlc(baseMillis, 3, 'a1b2'),
      device: 'a1b2',
      schema: 3,
      extra: extra,
    );

void main() {
  test('Wirklichkeitsnahes Beispiel aus dem Konzept wird gelesen', () {
    final change = Change.fromJson(jsonDecode('''
      {"id": "01J8Z0000000000000000000AB", "app": "focus-flow",
       "collection": "sessions", "entity": "3f2c", "op": "set",
       "fields": {"note": "…"}, "hlc": "2026-09-28T09:15:02.123Z-0003-a1b2",
       "device": "a1b2", "schema": 3}
    ''') as Map<String, Object?>);
    expect(change.fields, {'note': '…'});
    expect(change.hlc.counter, 3);
    expect(change.extra, isEmpty);
  });

  test('JSON hin und zurück, unbekannte Schlüssel bleiben erhalten', () {
    final original = sample(extra: {
      'futureThing': {'x': 1},
      'signature': 'abc',
    });
    final wire = jsonEncode(original.toJson());
    final back = Change.fromJson(jsonDecode(wire) as Map<String, Object?>);
    expect(back.identicalTo(original), isTrue);
    expect(back.extra['futureThing'], {'x': 1});
    expect(jsonDecode(jsonEncode(back.toJson())), jsonDecode(wire));
  });

  test('Serverstempel: Textform, Inhaltsgleichheit, nie überschrieben', () {
    final json = sample().toJson()
      ..['receivedAt'] = '2026-09-28T09:15:03.000Z'
      ..['maxDrift'] = 300000
      ..['seq'] = 42;
    final stamped = Change.fromJson(json);
    expect(stamped.server!.receivedAt,
        DateTime.utc(2026, 9, 28, 9, 15, 3).millisecondsSinceEpoch);
    expect(stamped.server!.maxDrift, 300000);
    // seq gehört zum Server, nicht zur Änderung.
    expect(stamped.extra, isEmpty);
    expect(stamped.toJson(), isNot(contains('seq')));
    expect(stamped.toJson()['receivedAt'], '2026-09-28T09:15:03.000Z');
    // Gleicher Inhalt mit und ohne Stempel.
    expect(stamped.sameContentAs(sample()), isTrue);
    expect(stamped.identicalTo(sample()), isFalse);
    // Ein vorhandener Stempel bleibt.
    final again =
        stamped.withServerStamp(ServerStamp(receivedAt: 1, maxDrift: 1));
    expect(again.server, stamped.server);
    expect(
        sample().withServerStamp(stamped.server!).identicalTo(stamped), isTrue);
  });

  test('zukunftsdatiert heißt hlc > receivedAt + maxDrift', () {
    Change at(int receivedAt) => sample()
        .withServerStamp(ServerStamp(receivedAt: receivedAt, maxDrift: 1000));
    expect(sample().isFutureDated, isFalse);
    expect(at(baseMillis - 1000).isFutureDated, isFalse);
    expect(at(baseMillis - 1001).isFutureDated, isTrue);
  });

  test('receivedAt und maxDrift nur gemeinsam', () {
    expect(
        () => Change.fromJson(
            sample().toJson()..['receivedAt'] = '2026-09-28T09:15:03.000Z'),
        throwsFormatException);
    expect(() => Change.fromJson(sample().toJson()..['maxDrift'] = 1),
        throwsFormatException);
  });

  test('unbekannte Operation wird aufbewahrt', () {
    final json = sample().toJson()..['op'] = 'inc';
    expect(Change.fromJson(json).op, 'inc');
  });

  test('Felder sind tief unveränderlich und entkoppelt', () {
    final fields = <String, Object?>{
      'list': [1, 2],
    };
    final change = Change(
      id: 'x',
      app: 'a',
      collection: 'c',
      entity: 'e',
      op: Ops.set,
      fields: fields,
      hlc: Hlc(0, 0, 'd'),
      device: 'd',
      schema: 1,
    );
    (fields['list']! as List).add(3);
    expect(change.fields['list'], [1, 2]);
    expect(
        () => (change.fields['list']! as List).add(4), throwsUnsupportedError);
    expect(() => change.fields['new'] = 1, throwsUnsupportedError);
  });

  test('fehlerhafte Form wird mit FormatException abgelehnt', () {
    final good = sample().toJson();
    for (final broken in <Map<String, Object?>>[
      {...good}..remove('id'),
      {...good, 'id': ''},
      {...good, 'hlc': 'gestern'},
      {...good, 'schema': '3'},
      {...good, 'fields': []},
      {...good, 'device': 7},
    ]) {
      expect(() => Change.fromJson(broken), throwsFormatException,
          reason: jsonEncode(broken));
    }
  });

  test('Nicht-JSON-Werte werden abgelehnt', () {
    Change withFields(Map<String, Object?> f) => Change(
          id: 'x',
          app: 'a',
          collection: 'c',
          entity: 'e',
          op: Ops.set,
          fields: f,
          hlc: Hlc(0, 0, 'd'),
          device: 'd',
          schema: 1,
        );
    expect(() => withFields({'t': DateTime(2026)}), throwsArgumentError);
    expect(() => withFields({'n': double.nan}), throwsArgumentError);
    expect(
        () => withFields({
              'm': {1: 'a'}
            }),
        throwsArgumentError);
  });

  test('reservierte Schlüssel sind in extra verboten', () {
    for (final key in ['hlc', 'seq', 'receivedAt', 'maxDrift']) {
      expect(() => sample(extra: {key: 'x'}), throwsArgumentError);
    }
  });

  test('Stamp ordnet über HLC, dann Änderungs-ID', () {
    final h = Hlc(1, 0, 'a');
    expect(Stamp(h, 'a') < Stamp(h, 'b'), isTrue);
    expect(Stamp(h, 'z') < Stamp(Hlc(1, 1, 'a'), 'a'), isTrue);
  });
}
