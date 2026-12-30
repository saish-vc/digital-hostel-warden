import 'package:flutter_test/flutter_test.dart';
import 'package:warden_app/services/api.dart';
import 'package:warden_app/state/leaves_controller.dart';

Map<String, dynamic> queuedEvent(String id) => {
  'leaveId': 'leave-$id',
  'direction': 'EXIT',
  'reason': 'Phone screen cracked; ID checked',
  'identityVerified': true,
  'occurredAt': '2026-12-27T10:00:00.000Z',
  'clientEventId': id,
};

List<String?> idsOf(List<Map<String, dynamic>> rows) =>
    rows.map((row) => row['clientEventId']?.toString()).toList();

void main() {
  group('mergeOverrideQueueAfterFlush', () {
    test('keeps unprocessed snapshot events and events queued mid-flush', () {
      final snapshot = [queuedEvent('a'), queuedEvent('b'), queuedEvent('c')];
      final current = [
        queuedEvent('a'),
        queuedEvent('b'),
        queuedEvent('c'),
        queuedEvent('new-1'),
        queuedEvent('new-2'),
      ];

      final merged = mergeOverrideQueueAfterFlush(snapshot, current, {'a'});
      expect(idsOf(merged), ['b', 'c', 'new-1', 'new-2']);
    });

    test('removes permanently rejected events without reviving them', () {
      final snapshot = [queuedEvent('a'), queuedEvent('b'), queuedEvent('c')];
      final current = [...snapshot, queuedEvent('d')];

      final merged = mergeOverrideQueueAfterFlush(snapshot, current, {
        'a',
        'b',
      });
      expect(idsOf(merged), ['c', 'd']);
    });

    test('deduplicates repeated ids and id-less identical rows', () {
      final noId = {
        'leaveId': 'leave-x',
        'direction': 'RETURN',
        'reason': 'Offline return',
        'identityVerified': true,
        'occurredAt': '2026-12-27T10:00:00.000Z',
      };
      final snapshot = [queuedEvent('a'), queuedEvent('a'), noId];
      final current = [...snapshot, queuedEvent('b')];

      final merged = mergeOverrideQueueAfterFlush(
        snapshot,
        current,
        <String>{},
      );
      expect(idsOf(merged), ['a', null, 'b']);
      expect(merged, hasLength(3));
    });
  });

  group('ApiException transient classification', () {
    test('network and timeout failures are transient outages', () {
      for (final error in [
        ApiException('timed out'),
        ApiException('no network'),
        ApiException('network error'),
        ApiException('upstream', statusCode: 502),
        ApiException('unavailable', statusCode: 503),
        ApiException('rate limited', statusCode: 429),
        ApiException('request timeout', statusCode: 408),
      ]) {
        expect(error.isTransientOutage, isTrue, reason: error.message);
        expect(error.isTransientGateway, isTrue, reason: error.message);
      }
    });

    test('401 is retryable for queued events but not a fresh outage', () {
      final expired = ApiException('session expired', statusCode: 401);
      expect(expired.isTransientOutage, isFalse);
      expect(expired.isTransientGateway, isTrue);
    });

    test('permanent 4xx rejections are not transient', () {
      for (final status in [400, 403, 404, 409]) {
        final error = ApiException('rejected', statusCode: status);
        expect(error.isTransientOutage, isFalse, reason: '$status');
        expect(error.isTransientGateway, isFalse, reason: '$status');
      }
    });
  });
}
