import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:parent_app/main.dart';

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
  });

  testWidgets('guardian app boots to the sign-in screen', (tester) async {
    await tester.pumpWidget(const ParentApp());
    await tester.pump();

    // AuthGate resolves the stored session asynchronously; the login form is
    // the correct end state for a device with no token.
    await tester.pump(const Duration(milliseconds: 50));

    expect(find.text('HostelGuard Parent'), findsOneWidget);
    expect(find.widgetWithText(FilledButton, 'Sign in'), findsOneWidget);
  });
}
