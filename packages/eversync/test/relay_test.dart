import 'package:eversync/eversync.dart';
import 'package:test/test.dart';

import 'support/harness.dart';

Change change(String id, {String app = 'a', String note = 'x'}) => Change(
      id: id,
      app: app,
      schema: 1,
      device: 'd',
      hlc: Hlc(baseMillis, 0, 'd'),
      collection: 'c',
      entity: 'e',
      op: Ops.set,
      fields: {'note': note},
    );

void main() {
  test('Stapel wird ganz oder gar nicht gespeichert', () async {
    final storage = RelayStorage();
    final relay = Relay(storage: storage, clock: () => baseMillis);
    storage.failCommits = true;
    await expectLater(relay.push([change('1'), change('2')]), throwsStateError);
    expect(storage.lastSeq, 0);
    storage.failCommits = false;
    final r = await relay.push([change('1'), change('2')]);
    expect(r.accepted, ['1', '2']);
    expect(storage.lastSeq, 2);
  });

  test('dieselbe ID zweimal im Stapel', () async {
    final relay = Relay(clock: () => baseMillis);
    final r = await relay
        .push([change('1'), change('1'), change('1', note: 'anders')]);
    expect(r.accepted, ['1']);
    expect(r.duplicate, ['1']);
    expect(r.rejected.single.id, '1');
  });

  test('onAccepted bekommt nur Neues, mit Serverstempel', () async {
    final seen = <Change>[];
    final relay = Relay(clock: () => baseMillis, onAccepted: seen.addAll);
    await relay.push([change('1')]);
    await relay.push([change('1'), change('2')]);
    expect([for (final c in seen) c.id], ['1', '2']);
    expect(seen.every((c) => c.server?.receivedAt == baseMillis), isTrue);
  });

  test('Pull überspringt fremde Namensräume, Cursor läuft bis zum Ende',
      () async {
    final relay = Relay(clock: () => baseMillis);
    await relay.push([
      change('1'),
      change('2', app: 'b'),
      change('3'),
      change('4', app: 'b'),
      change('5', app: 'b'),
    ]);
    final first = await relay.pull(app: 'a', limit: 1);
    expect([for (final c in first.changes) c.id], ['1']);
    expect(first.lastSeq, 1);
    expect(first.more, isTrue);
    final rest = await relay.pull(app: 'a', after: 1);
    expect([for (final c in rest.changes) c.id], ['3']);
    expect(rest.seqs, [3]);
    expect(rest.lastSeq, 5);
    expect(rest.more, isFalse);
    final none = await relay.pull(app: 'c', after: 9);
    expect(none.changes, isEmpty);
    expect(none.lastSeq, 9);
    expect(none.more, isFalse);
    expect([for (final c in await relay.changesIn('c')) c.id],
        ['1', '2', '3', '4', '5']);
  });
}
