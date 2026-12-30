import 'package:flutter_test/flutter_test.dart';
import 'package:student_app/services/gate_pass_freshness.dart';

void main() {
  group('GatePassFreshness', () {
    test('counts down monotonically from server TTL with a safety margin', () {
      var elapsedMs = 0;
      final freshness = GatePassFreshness(elapsedMs: () => elapsedMs);

      freshness.armSeconds(60);
      expect(freshness.remainingSeconds, 59);
      expect(freshness.isFresh, isTrue);

      elapsedMs = 29 * 1000;
      expect(freshness.remainingSeconds, 30);

      elapsedMs = 59 * 1000 - 1;
      expect(freshness.remainingSeconds, 1);

      elapsedMs = 59 * 1000;
      expect(freshness.remainingSeconds, 0);
      expect(freshness.isFresh, isFalse);

      // A very short TTL is not reduced below its own duration.
      elapsedMs = 0;
      freshness.armSeconds(1);
      expect(freshness.remainingSeconds, 1);
    });

    test('clear hides a pass immediately', () {
      var elapsedMs = 0;
      final freshness = GatePassFreshness(elapsedMs: () => elapsedMs);
      freshness.armSeconds(60);
      freshness.clear();
      expect(freshness.remainingSeconds, 0);
      expect(freshness.isFresh, isFalse);
      elapsedMs = -5000;
      expect(freshness.remainingSeconds, 0);
    });

    test('derives TTL from response fields without using device time', () {
      expect(GatePassFreshness.ttlSecondsFromPass({'ttlSeconds': 45}), 45);
      expect(
        GatePassFreshness.ttlSecondsFromPass({
          'ttlSeconds': 999,
          'issuedAt': '2026-12-27T10:00:00Z',
          'expiresAt': '2026-12-27T10:01:00Z',
        }),
        300,
      );
      expect(
        GatePassFreshness.ttlSecondsFromPass({
          'issuedAt': '2026-12-27T10:00:00Z',
          'expiresAt': '2026-12-27T10:00:50Z',
        }),
        50,
      );
      expect(
        GatePassFreshness.ttlSecondsFromPass({
          'issuedAt': '2026-12-27T10:00:00+05:30',
          'expiresAt': '2026-12-27T04:30:55Z',
        }),
        55,
      );
      expect(GatePassFreshness.ttlSecondsFromPass({}), 60);
      expect(
        GatePassFreshness.ttlSecondsFromPass({
          'ttlSeconds': 0,
          'issuedAt': 'not-a-date',
          'expiresAt': 'also-bad',
        }),
        60,
      );
    });
  });
}
