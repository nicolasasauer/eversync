import 'package:eversync/eversync.dart';
import 'package:test/test.dart';

import 'support/harness.dart';

void main() {
  group('Hlc', () {
    test('Textform wie im Konzept und zurück', () {
      final hlc = Hlc.parse('2026-09-28T09:15:02.123Z-0003-a1b2');
      expect(hlc.counter, 3);
      expect(hlc.node, 'a1b2');
      expect(hlc.millis,
          DateTime.utc(2026, 9, 28, 9, 15, 2, 123).millisecondsSinceEpoch);
      expect(hlc.toString(), '2026-09-28T09:15:02.123Z-0003-a1b2');
    });

    test('Gerätekennung darf Bindestriche enthalten', () {
      final hlc = Hlc(baseMillis, 0xabc, 'phone-1-x');
      expect(Hlc.parse(hlc.toString()), hlc);
    });

    test('Ordnung: Zeit, dann Zähler, dann Gerät', () {
      final a = Hlc(1000, 5, 'z');
      final b = Hlc(1001, 0, 'a');
      final c = Hlc(1001, 1, 'a');
      final d = Hlc(1001, 1, 'b');
      expect([d, c, b, a]..sort(), [a, b, c, d]);
      expect(a < b && b < c && c < d, isTrue);
      expect(Hlc(1, 2, 'x'), Hlc(1, 2, 'x'));
    });

    test('Textform sortiert wie compareTo', () {
      final values = [
        Hlc(0, 0, 'a'),
        Hlc(baseMillis, 0, 'a'),
        Hlc(baseMillis, 0, 'b'),
        Hlc(baseMillis, 0xf, 'a'),
        Hlc(baseMillis, 0x10, 'a'),
        Hlc(baseMillis + 1, 0, 'a'),
        Hlc(253402300799999, 0xffff, 'z'),
      ];
      final byText = [...values]
        ..sort((x, y) => x.toString().compareTo(y.toString()));
      expect(byText, values);
    });

    test('ungültige Eingaben werden abgelehnt', () {
      for (final text in [
        '',
        '2026-09-28T09:15:02.123Z',
        '2026-09-28T09:15:02.123Z-0003-',
        '2026-09-28T09:15:02.123Z-003-a',
        '2026-09-28T09:15:02.123Z-000g-a',
        '2026-09-28T09:15:02.123Z-000A-a',
        '2026-09-28 09:15:02.123Z-0003-a',
        '2026-02-30T09:15:02.123Z-0003-a',
        '2026-09-28T09:15:02Z-0003-a',
      ]) {
        expect(() => Hlc.parse(text), throwsFormatException, reason: text);
      }
      expect(() => Hlc(-1, 0, 'a'), throwsArgumentError);
      expect(() => Hlc(0, 0x10000, 'a'), throwsArgumentError);
      expect(() => Hlc(0, 0, ''), throwsArgumentError);
    });
  });

  group('HlcClock', () {
    test('folgt der Wanduhr', () {
      final wall = ManualClock();
      final clock = HlcClock('a', wallClock: wall.call);
      expect(clock.now(), Hlc(baseMillis, 0, 'a'));
      wall.advance(const Duration(milliseconds: 5));
      expect(clock.now(), Hlc(baseMillis + 5, 0, 'a'));
    });

    test('bleibt monoton bei stehender und rückwärts laufender Uhr', () {
      final wall = ManualClock();
      final clock = HlcClock('a', wallClock: wall.call);
      var previous = clock.now();
      for (var i = 0; i < 100; i++) {
        if (i.isEven) wall.advance(const Duration(seconds: -3));
        final next = clock.now();
        expect(next > previous, isTrue);
        previous = next;
      }
    });

    test('nach observe liegt jeder Zeitstempel hinter dem empfangenen', () {
      final wall = ManualClock();
      final clock = HlcClock('a', wallClock: wall.call);
      clock.now();
      final remote = Hlc(baseMillis + 3600000, 7, 'b');
      clock.observe(remote);
      expect(clock.now() > remote, isTrue);
      // Auch bei gleicher Zeit und Zähler, aber größerer Gerätekennung.
      final same = Hlc(clock.last.millis, clock.last.counter, 'zzz');
      clock.observe(same);
      expect(clock.now() > same, isTrue);
    });

    test('Überlauf des Zählers rückt logisch eine Millisekunde weiter', () {
      final wall = ManualClock();
      final clock = HlcClock('a', wallClock: wall.call);
      clock.observe(Hlc(baseMillis, maxHlcCounter - 1, 'b'));
      expect(clock.now(), Hlc(baseMillis, maxHlcCounter, 'a'));
      expect(clock.now(), Hlc(baseMillis + 1, 0, 'a'));
    });
  });

  group('HlcClock: Begrenzung, Versatz, Zurücksetzen', () {
    const drift = Duration(minutes: 5);

    test('observe zieht höchstens bis jetzt + maxDrift nach', () {
      final wall = ManualClock();
      final clock = HlcClock('a', wallClock: wall.call, maxDrift: drift);
      clock.observe(
          Hlc(baseMillis + const Duration(days: 1).inMilliseconds, 9, 'b'));
      expect(clock.last, Hlc(baseMillis + drift.inMilliseconds, 0, 'a'));
      // Innerhalb der Grenze wie gewohnt.
      clock.observe(Hlc(baseMillis + 1000, 3, 'b'));
      expect(clock.last, Hlc(baseMillis + drift.inMilliseconds, 0, 'a'));
      final inside = HlcClock('a', wallClock: wall.call, maxDrift: drift)
        ..observe(Hlc(baseMillis + 1000, 3, 'b'));
      expect(inside.last, Hlc(baseMillis + 1000, 3, 'a'));
    });

    test('die Grenze wandert mit der Wanduhr', () {
      final wall = ManualClock();
      final clock = HlcClock('a', wallClock: wall.call, maxDrift: drift);
      final far =
          Hlc(baseMillis + const Duration(hours: 1).inMilliseconds, 0, 'b');
      clock.observe(far);
      wall.advance(const Duration(minutes: 30));
      clock.observe(far);
      expect(clock.last.millis,
          baseMillis + const Duration(minutes: 35).inMilliseconds);
    });

    test('restore übernimmt gespeicherte Stände ohne Grenze', () {
      final wall = ManualClock();
      final saved =
          Hlc(baseMillis + const Duration(days: 1).inMilliseconds, 2, 'a');
      final clock = HlcClock('a', wallClock: wall.call, maxDrift: drift)
        ..restore(saved);
      expect(clock.now() > saved, isTrue);
    });

    test('Versatz korrigiert die Wanduhr', () {
      final wall = ManualClock();
      final clock = HlcClock('a', wallClock: wall.call, maxDrift: drift)
        ..offsetMillis = -60000;
      expect(clock.now().millis, baseMillis - 60000);
      expect(clock.nowMillis(), baseMillis - 60000);
    });

    test('resetIfAhead setzt nur zurück, wenn mehr als maxDrift voraus', () {
      final wall =
          ManualClock(baseMillis + const Duration(days: 1).inMilliseconds);
      final clock = HlcClock('a', wallClock: wall.call);
      clock.now();
      clock.offsetMillis = -const Duration(days: 1).inMilliseconds;
      expect(clock.resetIfAhead(drift), isTrue);
      expect(clock.last, Hlc(baseMillis, 0, 'a'));
      expect(clock.now(), Hlc(baseMillis, 1, 'a'));
      expect(clock.resetIfAhead(drift), isFalse);
    });

    test('negative Grenze wird abgelehnt', () {
      expect(() => HlcClock('a', maxDrift: const Duration(seconds: -1)),
          throwsArgumentError);
    });
  });

  group('IdGenerator', () {
    test('26 Zeichen Crockford-Base32, eindeutig, zeitlich sortierbar', () {
      final wall = ManualClock();
      final ids = IdGenerator(wallClock: wall.call);
      final seen = <String>{};
      String? previous;
      for (var i = 0; i < 1000; i++) {
        wall.advance(const Duration(milliseconds: 1));
        final id = ids.next();
        expect(id, matches(RegExp(r'^[0-9A-HJKMNP-TV-Z]{26}$')));
        expect(seen.add(id), isTrue);
        if (previous != null) expect(id.compareTo(previous), greaterThan(0));
        previous = id;
      }
    });
  });
}
