import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:warden_app/models/alert.dart';
import 'package:warden_app/screens/alert_detail_screen.dart';
import 'package:warden_app/services/api.dart';
import 'package:warden_app/state/alerts_controller.dart';
import 'package:warden_app/state/app_scope.dart';
import 'package:warden_app/state/app_state.dart';

Alert acknowledgedAlert() {
  return Alert(
    id: 'a1',
    studentId: 's1',
    type: 'MEDICAL',
    status: 'ACKNOWLEDGED',
    latitude: null,
    longitude: null,
    locationAccuracy: null,
    createdAt: DateTime(2026, 11, 30, 9, 15),
    acknowledgedAt: DateTime(2026, 11, 30, 9, 16),
    acknowledgedBy: 'Warden',
    resolvedAt: null,
    resolutionNote: null,
    escalatedAt: null,
    student: const StudentInfo(
      id: 's1',
      name: 'Aarav Menon',
      roomNumber: 'B-204',
      emergencyContact: '+91 90000 00000',
      medicalConditions: null,
    ),
  );
}

class _FakeApi extends ApiClient {
  _FakeApi() : super(tokenProvider: () => null);

  List<Alert> rows = [acknowledgedAlert()];
  String? resolvedNote;

  @override
  Future<List<Alert>> fetchAlerts({String? status, int limit = 500}) async {
    return List<Alert>.of(rows);
  }

  @override
  Future<Alert> resolveAlert(String id, String note) async {
    resolvedNote = note;
    final current = rows.firstWhere((alert) => alert.id == id);
    final updated = current.copyWith(status: 'RESOLVED');
    rows = [for (final alert in rows) alert.id == id ? updated : alert];
    return updated;
  }
}

/// The real AppState builds its controllers from storage and push services;
/// the detail screen only needs the alert board, so stand that part in.
class _TestAppState extends AppState {
  _TestAppState(this._alerts);

  final AlertsController _alerts;

  @override
  AlertsController get alerts => _alerts;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets(
    'resolving from the detail screen leaves no framework exception',
    (tester) async {
      final api = _FakeApi();
      final alerts = AlertsController(api);
      await alerts.load();
      final app = _TestAppState(alerts);

      await tester.pumpWidget(
        AppScope(
          state: app,
          child: const MaterialApp(home: AlertDetailScreen(alertId: 'a1')),
        ),
      );

      // Open the note dialog from the acknowledged alert.
      await tester.tap(find.widgetWithText(FilledButton, 'Resolve'));
      await tester.pumpAndSettle();
      expect(find.byType(TextField), findsOneWidget);

      await tester.enterText(find.byType(TextField), 'Sent to campus clinic');
      await tester.pump();

      // Submit the note; the dialog route now plays its reverse transition.
      await tester.tap(find.widgetWithText(FilledButton, 'Resolve').last);
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);
      expect(api.resolvedNote, 'Sent to campus clinic');
      expect(alerts.byId('a1')!.isResolved, isTrue);
    },
  );
}
