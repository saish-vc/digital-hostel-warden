import 'package:flutter_test/flutter_test.dart';
import 'package:student_app/models/leave.dart';
import 'package:student_app/models/leave_draft.dart';

void main() {
  group('LeaveDraft', () {
    test('parses a complete draft and converts times to local', () {
      final draft = LeaveDraft.fromJson({
        'type': 'MEDICAL',
        'reason': 'fever',
        'destination': 'Pune',
        'emergencyContact': '9876543210',
        'departureTime': '2027-01-03T09:00:00+05:30',
        'expectedReturn': '2027-01-04T18:00:00+05:30',
        'missingFields': <String>[],
        'clarification': null,
      });

      expect(draft.type, 'MEDICAL');
      expect(draft.reason, 'fever');
      expect(draft.destination, 'Pune');
      expect(draft.emergencyContact, '9876543210');
      expect(draft.departureTime, isNotNull);
      expect(draft.expectedReturn, isNotNull);
      expect(draft.departureTime!.isUtc, isFalse);
      expect(draft.expectedReturn!.isUtc, isFalse);
      expect(
        draft.expectedReturn!.difference(draft.departureTime!),
        const Duration(hours: 33),
      );
      expect(draft.missingFields, isEmpty);
      expect(draft.clarification, isNull);
      expect(draft.hasAnyField, isTrue);
    });

    test('keeps missing fields and rejects unknown type/missing names', () {
      final draft = LeaveDraft.fromJson({
        'type': 'SOMETHING_ELSE',
        'reason': '   ',
        'destination': null,
        'emergencyContact': null,
        'departureTime': null,
        'expectedReturn': 'not-a-date',
        'missingFields': ['type', 'reason', 'bogusField', 42],
        'clarification': 'What type of leave is this?',
      });

      expect(draft.type, isNull);
      expect(draft.reason, isNull);
      expect(draft.expectedReturn, isNull);
      expect(draft.missingFields, ['type', 'reason']);
      expect(draft.isMissing('type'), isTrue);
      expect(draft.isMissing('reason'), isTrue);
      expect(draft.isMissing('destination'), isFalse);
      expect(draft.hasAnyField, isFalse);
      expect(draft.clarification, 'What type of leave is this?');
    });

    test('tolerates an empty payload', () {
      final draft = LeaveDraft.fromJson(const {});
      expect(draft.type, isNull);
      expect(draft.reason, isNull);
      expect(draft.destination, isNull);
      expect(draft.emergencyContact, isNull);
      expect(draft.departureTime, isNull);
      expect(draft.expectedReturn, isNull);
      expect(draft.hasAnyField, isFalse);
      expect(draft.missingFields, isEmpty);
      expect(draft.clarification, isNull);
    });

    test('tolerant of wrong JSON types and trims strings', () {
      final draft = LeaveDraft.fromJson({
        'type': 123,
        'reason': '  fever  ',
        'destination': '  Home ',
        'emergencyContact': 9876543210,
        'departureTime': 12345,
        'expectedReturn': '',
        'missingFields': 'not-a-list',
        'clarification': '  ',
      });

      expect(draft.type, isNull);
      expect(draft.reason, 'fever');
      expect(draft.destination, 'Home');
      expect(draft.emergencyContact, isNull);
      expect(draft.departureTime, isNull);
      expect(draft.expectedReturn, isNull);
      expect(draft.missingFields, isEmpty);
      expect(draft.clarification, isNull);
      expect(draft.hasAnyField, isTrue);
    });

    test('accepts every valid backend leave type', () {
      for (final type in const [
        'DAY_OUTING',
        'NIGHT_OUT',
        'HOME_VISIT',
        'MEDICAL',
      ]) {
        expect(LeaveDraft.fromJson({'type': type}).type, type);
      }
    });

    test('hasAnyField is true for any single populated field', () {
      expect(LeaveDraft.fromJson({'reason': 'work'}).hasAnyField, isTrue);
      expect(LeaveDraft.fromJson({'destination': 'Pune'}).hasAnyField, isTrue);
      expect(
        LeaveDraft.fromJson({'emergencyContact': '9876543210'}).hasAnyField,
        isTrue,
      );
      expect(
        LeaveDraft.fromJson({'departureTime': '2027-01-03T09:00:00Z'}).hasAnyField,
        isTrue,
      );
      expect(
        LeaveDraft.fromJson({'expectedReturn': '2027-01-03T18:00:00Z'}).hasAnyField,
        isTrue,
      );
      expect(LeaveDraft.fromJson({'type': 'MEDICAL'}).hasAnyField, isTrue);
    });

    test('deduplicates nothing but preserves missing-field order', () {
      final draft = LeaveDraft.fromJson({
        'missingFields': [
          'departureTime',
          'reason',
          'expectedReturn',
          'destination',
          'type',
        ],
      });
      expect(draft.missingFields, [
        'departureTime',
        'reason',
        'expectedReturn',
        'destination',
        'type',
      ]);
      expect(draft.isMissing('departureTime'), isTrue);
      expect(draft.isMissing('unknown'), isFalse);
    });
  });

  group('LeaveRequest pass/cancel flags', () {
    LeaveRequest leave(
      String status, {
      String type = 'DAY_OUTING',
      String? gatePassQr,
    }) =>
        LeaveRequest(
          id: 'leave-1',
          type: type,
          reason: 'work',
          destination: 'Pune',
          status: status,
          departureTime: DateTime(2027, 1, 3, 9),
          expectedReturn: DateTime(2027, 1, 3, 18),
          gatePassQr: gatePassQr,
        );

    test('hasActivePass is true only for APPROVED, DEPARTED, OVERDUE', () {
      expect(leave('APPROVED').hasActivePass, isTrue);
      expect(leave('DEPARTED').hasActivePass, isTrue);
      expect(leave('OVERDUE').hasActivePass, isTrue);

      for (final status in const [
        'SUBMITTED',
        'RETURNED',
        'REJECTED',
        'CANCELLED',
      ]) {
        expect(leave(status).hasActivePass, isFalse, reason: status);
      }
      // A cached QR on a non-active request must never make it "active".
      expect(leave('RETURNED', gatePassQr: 'cached-qr').hasActivePass, isFalse);
    });

    test('canCancel is true only while SUBMITTED', () {
      expect(leave('SUBMITTED').canCancel, isTrue);
      for (final status in const [
        'APPROVED',
        'DEPARTED',
        'OVERDUE',
        'RETURNED',
        'REJECTED',
        'CANCELLED',
      ]) {
        expect(leave(status).canCancel, isFalse, reason: status);
      }
    });

    test('labels are stable for known and unknown backend values', () {
      expect(leave('SUBMITTED', type: 'DAY_OUTING').typeLabel, 'Day outing');
      expect(leave('SUBMITTED', type: 'NIGHT_OUT').typeLabel, 'Night out');
      expect(leave('SUBMITTED', type: 'HOME_VISIT').typeLabel, 'Home visit');
      expect(leave('SUBMITTED', type: 'MEDICAL').typeLabel, 'Medical');
      expect(leave('SUBMITTED', type: 'OTHER').typeLabel, 'OTHER');

      expect(leave('SUBMITTED').statusLabel, 'Pending approval');
      expect(leave('APPROVED').statusLabel, 'Approved');
      expect(leave('DEPARTED').statusLabel, 'Away');
      expect(leave('OVERDUE').statusLabel, 'Overdue');
      expect(leave('RETURNED').statusLabel, 'Returned');
      expect(leave('REJECTED').statusLabel, 'Rejected');
      expect(leave('CANCELLED').statusLabel, 'Cancelled');
      expect(leave('WEIRD').statusLabel, 'WEIRD');
    });

    test('fromJson tolerates missing fields and reviewer objects', () {
      final parsed = LeaveRequest.fromJson({
        'id': 'abc',
        'departureTime': 'bad-date',
        'expectedReturn': '2027-01-03T18:00:00+05:30',
        'reviewer': {'name': 'Warden Rao'},
      });
      expect(parsed.id, 'abc');
      expect(parsed.type, 'OTHER');
      expect(parsed.reason, '');
      expect(parsed.destination, '');
      expect(parsed.status, 'SUBMITTED');
      expect(parsed.reviewerName, 'Warden Rao');
      expect(parsed.departureTime, isNotNull);
      expect(parsed.expectedReturn, isNotNull);

      final noReviewer = LeaveRequest.fromJson({'id': 'abc', 'reviewer': 'x'});
      expect(noReviewer.reviewerName, isNull);
    });
  });
}
