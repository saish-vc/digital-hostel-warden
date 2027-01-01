import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:speech_to_text/speech_to_text.dart';
import 'package:student_app/models/leave_draft.dart';
import 'package:student_app/screens/leave_apply_screen.dart';
import 'package:student_app/services/api.dart';
import 'package:student_app/services/voice_input.dart';

import 'support/fakes.dart';

DateTime atFuture(int daysFromToday, int hour, [int minute = 0]) {
  final now = DateTime.now();
  return DateTime(now.year, now.month, now.day + daysFromToday, hour, minute);
}

Future<void> tapVisible(WidgetTester tester, Finder finder) async {
  await tester.ensureVisible(finder);
  await tester.pumpAndSettle();
  await tester.tap(finder);
}

Future<void> openApply(
  WidgetTester tester, {
  required VoiceInput voice,
  CapabilityLoader? loadCapability,
  LeaveDraftLoader? loadDraft,
  LeaveSubmitter? submitLeave,
}) async {
  await tester.pumpWidget(
    MaterialApp(
      key: UniqueKey(),
      home: Builder(
        builder: (context) => Scaffold(
          body: Center(
            child: ElevatedButton(
              onPressed: () {
                Navigator.of(context).push(
                  MaterialPageRoute<void>(
                    builder: (_) => LeaveApplyScreen(
                      voice: voice,
                      loadCapability: loadCapability ?? () async => false,
                      loadDraft: loadDraft,
                      submitLeave: submitLeave,
                    ),
                  ),
                );
              },
              child: const Text('OPEN_APPLY'),
            ),
          ),
        ),
      ),
    ),
  );
  await tester.tap(find.text('OPEN_APPLY'));
  await tester.pumpAndSettle();
}

Future<void> speakAndUseTranscript(
  WidgetTester tester,
  FakeSpeechToText speech,
  String transcript, {
  bool settle = true,
}) async {
  await tapVisible(tester, find.text('Speak to fill (optional)'));
  await tester.pumpAndSettle();
  speech.emitWords(transcript);
  await tester.pump();
  speech.emitStatus(SpeechToText.doneStatus);
  await tester.pump();
  await tester.tap(find.text('Use this draft'));
  if (settle) {
    await tester.pumpAndSettle();
  } else {
    // Finish the sheet closing transition without waiting for the loading
    // spinner (which never settles).
    await tester.pump(const Duration(milliseconds: 500));
  }
}

Future<void> drainSnackBars(WidgetTester tester) async {
  await tester.pump(const Duration(seconds: 5));
  await tester.pumpAndSettle();
}

String fieldText(WidgetTester tester, int index) {
  return tester
      .widget<TextFormField>(find.byType(TextFormField).at(index))
      .controller!
      .text;
}

/// Widget tests must restore debugDefaultTargetPlatformOverride before the
/// test body returns; the binding asserts foundation debug invariants first.
void testAndroidWidget(
  String description,
  Future<void> Function(WidgetTester tester) body,
) {
  testWidgets(description, (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    // A tall viewport keeps the whole ListView built so Submit and both date
    // tiles are present without scrolling.
    tester.view.physicalSize = const Size(900, 2200);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    try {
      await body(tester);
    } finally {
      debugDefaultTargetPlatformOverride = null;
    }
  });
}

void main() {
  testAndroidWidget('hides the mic when capability is off, on error, or off-platform', (tester) async {
    final speech = FakeSpeechToText();
    final voice = VoiceInput(speech: speech);

    await openApply(
      tester,
      voice: voice,
      loadCapability: () async => false,
    );
    expect(find.text('Speak to fill (optional)'), findsNothing);
    expect(fieldText(tester, 0), '');

    await openApply(
      tester,
      voice: VoiceInput(speech: FakeSpeechToText()),
      loadCapability: () async => throw StateError('offline'),
    );
    expect(find.text('Speak to fill (optional)'), findsNothing);

    var capabilityCalls = 0;
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    await openApply(
      tester,
      voice: VoiceInput(speech: FakeSpeechToText()),
      loadCapability: () async {
        capabilityCalls++;
        return true;
      },
    );
    expect(capabilityCalls, 0);
    expect(find.text('Speak to fill (optional)'), findsNothing);
  });

  testAndroidWidget('shows the optional mic when capability is enabled', (tester) async {
    await openApply(
      tester,
      voice: VoiceInput(speech: FakeSpeechToText()),
      loadCapability: () async => true,
    );
    expect(find.text('Speak to fill (optional)'), findsOneWidget);
    expect(
      find.text(
        'Voice only fills the form. Check every field and tap Submit yourself.',
      ),
      findsOneWidget,
    );
  });

  testAndroidWidget('manual form remains fully usable and validates required fields', (tester) async {
    final submitted = <Map<String, dynamic>>[];
    await openApply(
      tester,
      voice: VoiceInput(speech: FakeSpeechToText()),
      submitLeave: ({
        required type,
        required reason,
        required destination,
        emergencyContact,
        required departureTime,
        required expectedReturn,
      }) async {
        submitted.add({
          'type': type,
          'reason': reason,
          'destination': destination,
          'emergencyContact': emergencyContact,
          'departureTime': departureTime,
          'expectedReturn': expectedReturn,
        });
        return <String, dynamic>{'id': 'leave-1'};
      },
    );

    await tapVisible(tester, find.text('Submit request'));
    await tester.pumpAndSettle();
    expect(find.text('Destination is required'), findsOneWidget);
    expect(find.text('Reason is required'), findsOneWidget);
    expect(submitted, isEmpty);

    await tester.enterText(find.byType(TextFormField).at(0), 'Pune');
    await tester.enterText(find.byType(TextFormField).at(1), 'fever');
    await tester.enterText(find.byType(TextFormField).at(2), '9876543210');
    await tester.pump();

    await tapVisible(tester, find.text('Submit request'));
    await tester.pumpAndSettle();

    expect(submitted, hasLength(1));
    expect(submitted.single['type'], 'DAY_OUTING');
    expect(submitted.single['destination'], 'Pune');
    expect(submitted.single['reason'], 'fever');
    expect(submitted.single['emergencyContact'], '9876543210');
    expect(
      (submitted.single['expectedReturn'] as DateTime)
          .isAfter(submitted.single['departureTime'] as DateTime),
      isTrue,
    );
    expect(find.text('OPEN_APPLY'), findsOneWidget);
    await drainSnackBars(tester);
  });

  testAndroidWidget('voice draft prefills only, highlights fields, and requires manual Submit',
      (tester) async {
    final speech = FakeSpeechToText();
    final voice = VoiceInput(speech: speech);
    final departure = atFuture(1, 9);
    final expectedReturn = atFuture(1, 18);
    var draftCalls = 0;
    final submitted = <Map<String, dynamic>>[];

    await openApply(
      tester,
      voice: voice,
      loadCapability: () async => true,
      loadDraft: ({
        required transcript,
        required locale,
        required referenceNow,
        required timezoneOffsetMinutes,
      }) async {
        draftCalls++;
        expect(transcript, startsWith('Medical leave tomorrow'));
        expect(locale, 'en-IN');
        expect(referenceNow.isUtc, isFalse);
        expect(timezoneOffsetMinutes, DateTime.now().timeZoneOffset.inMinutes);
        return LeaveDraft(
          type: 'MEDICAL',
          reason: 'fever',
          destination: 'Pune',
          emergencyContact: '9876543210',
          departureTime: departure,
          expectedReturn: expectedReturn,
          missingFields: const [],
          clarification: null,
        );
      },
      submitLeave: ({
        required type,
        required reason,
        required destination,
        emergencyContact,
        required departureTime,
        required expectedReturn,
      }) async {
        submitted.add({
          'type': type,
          'reason': reason,
          'destination': destination,
          'emergencyContact': emergencyContact,
          'departureTime': departureTime,
          'expectedReturn': expectedReturn,
        });
        return <String, dynamic>{'id': 'leave-1'};
      },
    );

    await speakAndUseTranscript(
      tester,
      speech,
      '  Medical leave tomorrow 9 am to 6 pm going to Pune for fever  ',
    );

    expect(draftCalls, 1);
    // Draft prefill never submits by itself.
    expect(submitted, isEmpty);

    expect(fieldText(tester, 0), 'Pune');
    expect(fieldText(tester, 1), 'fever');
    expect(fieldText(tester, 2), '9876543210');
    expect(find.text('Voice draft — review before submitting'), findsOneWidget);
    expect(
      find.text('Please check the highlighted fields, then tap Submit yourself.'),
      findsOneWidget,
    );
    expect(find.text('Filled from voice — please check'), findsWidgets);
    expect(find.text('Filled from voice — please confirm'), findsNWidgets(2));
    // All fields were heard: type/reason/destination/contact are teal and both
    // dates are teal; nothing is amber.
    expect(find.text('Not heard — please pick a date and time'), findsNothing);
    expect(find.text('Not heard — please fill this in'), findsNothing);
    expect(
      tester.state<FormFieldState<String>>(find.byType(DropdownButtonFormField<String>)).value,
      'MEDICAL',
    );

    // Dropdown displays the voice-selected type, not the initial DAY_OUTING.
    expect(
      find.descendant(
        of: find.byType(DropdownButtonFormField<String>),
        matching: find.text('Medical'),
      ),
      findsOneWidget,
    );

    // Editing the destination manually clears its teal voice highlight.
    await tester.enterText(find.byType(TextFormField).at(0), 'Mumbai');
    await tester.pump();
    expect(fieldText(tester, 0), 'Mumbai');
    expect(
      find.text('Filled from voice — please check'),
      findsNWidgets(3), // type, reason, emergency contact remain teal
    );

    await tapVisible(tester, find.text('Submit request'));
    await tester.pumpAndSettle();

    expect(submitted, hasLength(1));
    expect(submitted.single['type'], 'MEDICAL');
    expect(submitted.single['destination'], 'Mumbai');
    expect(submitted.single['reason'], 'fever');
    expect(submitted.single['emergencyContact'], '9876543210');
    expect((submitted.single['departureTime'] as DateTime).isAtSameMomentAs(departure), isTrue);
    expect(
      (submitted.single['expectedReturn'] as DateTime).isAtSameMomentAs(expectedReturn),
      isTrue,
    );
    expect(find.text('OPEN_APPLY'), findsOneWidget);
    await drainSnackBars(tester);
  });

  testAndroidWidget('missing-field draft shows amber highlights and clears clarification after edits',
      (tester) async {
    final speech = FakeSpeechToText();
    final voice = VoiceInput(speech: speech);
    await openApply(
      tester,
      voice: voice,
      loadCapability: () async => true,
      loadDraft: ({
        required transcript,
        required locale,
        required referenceNow,
        required timezoneOffsetMinutes,
      }) async =>
          const LeaveDraft(
        type: 'DAY_OUTING',
        destination: 'Pune',
        missingFields: ['reason', 'departureTime', 'expectedReturn'],
        clarification: 'Please say why you need this leave.',
      ),
    );

    await speakAndUseTranscript(tester, speech, 'Day outing tomorrow going to Pune');
    expect(find.text('Please say why you need this leave.'), findsOneWidget);
    expect(find.text('Filled from voice — please check'), findsNWidgets(2)); // type + destination
    expect(find.text('Not heard — please fill this in'), findsOneWidget); // reason
    expect(find.text('Not heard — please pick a date and time'), findsNWidgets(2));

    // Editing only reason leaves the date clarifications in place.
    await tester.enterText(find.byType(TextFormField).at(1), 'work');
    await tester.pump();
    expect(find.text('Not heard — please fill this in'), findsNothing);
    expect(find.text('Please say why you need this leave.'), findsOneWidget);
    expect(find.text('Not heard — please pick a date and time'), findsNWidgets(2));
    await drainSnackBars(tester);
  });

  testAndroidWidget('clarification disappears when the last missing field is filled', (tester) async {
    final speech = FakeSpeechToText();
    final voice = VoiceInput(speech: speech);
    await openApply(
      tester,
      voice: voice,
      loadCapability: () async => true,
      loadDraft: ({
        required transcript,
        required locale,
        required referenceNow,
        required timezoneOffsetMinutes,
      }) async =>
          const LeaveDraft(
        type: 'MEDICAL',
        destination: 'Pune',
        departureTime: null,
        expectedReturn: null,
        missingFields: ['reason'],
        clarification: 'Please say why you need this leave.',
      ),
    );

    await speakAndUseTranscript(tester, speech, 'Medical leave to Pune');
    expect(find.text('Please say why you need this leave.'), findsOneWidget);

    await tester.enterText(find.byType(TextFormField).at(1), 'fever');
    await tester.pump();
    expect(find.text('Please say why you need this leave.'), findsNothing);
    expect(
      find.text('Please check the highlighted fields, then tap Submit yourself.'),
      findsOneWidget,
    );
  });

  testAndroidWidget('a newer draft clears stale voice fields but keeps manual edits', (tester) async {
    final speech = FakeSpeechToText();
    final voice = VoiceInput(speech: speech);
    final firstDeparture = atFuture(1, 9);
    final firstReturn = atFuture(1, 18);
    var call = 0;

    await openApply(
      tester,
      voice: voice,
      loadCapability: () async => true,
      loadDraft: ({
        required transcript,
        required locale,
        required referenceNow,
        required timezoneOffsetMinutes,
      }) async {
        call++;
        if (call == 1) {
          return LeaveDraft(
            type: 'MEDICAL',
            reason: 'fever',
            destination: 'Pune',
            emergencyContact: '9876543210',
            departureTime: firstDeparture,
            expectedReturn: firstReturn,
            missingFields: const [],
            clarification: null,
          );
        }
        return const LeaveDraft(
          type: 'HOME_VISIT',
          missingFields: [
            'reason',
            'destination',
            'departureTime',
            'expectedReturn',
          ],
          clarification: 'Which place are you visiting?',
        );
      },
    );

    await speakAndUseTranscript(
      tester,
      speech,
      'Medical leave tomorrow 9 am to 6 pm going to Pune for fever',
    );
    expect(fieldText(tester, 0), 'Pune');
    expect(fieldText(tester, 1), 'fever');
    expect(fieldText(tester, 2), '9876543210');

    // Student corrects the reason manually: it is no longer voice-owned.
    await tester.enterText(find.byType(TextFormField).at(1), 'food poisoning');
    await tester.pump();

    await speakAndUseTranscript(tester, speech, 'Home visit tomorrow');
    expect(call, 2);

    // Voice-owned fields absent from the new draft are cleared/reset.
    expect(fieldText(tester, 0), '');
    expect(fieldText(tester, 2), '');
    // Manual edit is preserved even though the new draft did not hear it.
    expect(fieldText(tester, 1), 'food poisoning');
    expect(find.text('Which place are you visiting?'), findsOneWidget);
    expect(find.text('Filled from voice — please check'), findsNWidgets(1)); // type only
    expect(find.text('Not heard — please fill this in'), findsNWidgets(2)); // destination + reason
    expect(find.text('Not heard — please pick a date and time'), findsNWidgets(2));
    expect(
      tester.state<FormFieldState<String>>(find.byType(DropdownButtonFormField<String>)).value,
      'HOME_VISIT',
    );
    expect(
      find.descendant(
        of: find.byType(DropdownButtonFormField<String>),
        matching: find.text('Home visit'),
      ),
      findsOneWidget,
    );
  });

  for (final entry in <int?, String>{
    429: 'Voice is receiving a lot of requests.',
    503: 'Voice assist is not available right now.',
    403: 'Voice assist is not available right now.',
    404: 'Voice assist is not available right now.',
    400: 'Could not prepare a voice draft.',
    500: 'Could not prepare a voice draft.',
  }.entries) {
    testAndroidWidget('draft API error ${entry.key} shows fallback message and keeps form usable',
        (tester) async {
      final speech = FakeSpeechToText();
      final voice = VoiceInput(speech: speech);
      var submitCalls = 0;

      await openApply(
        tester,
        voice: voice,
        loadCapability: () async => true,
        loadDraft: ({
          required transcript,
          required locale,
          required referenceNow,
          required timezoneOffsetMinutes,
        }) async =>
            throw ApiException('server error', statusCode: entry.key),
        submitLeave: ({
          required type,
          required reason,
          required destination,
          emergencyContact,
          required departureTime,
          required expectedReturn,
        }) async {
          submitCalls++;
          return <String, dynamic>{'id': 'leave-1'};
        },
      );

      await speakAndUseTranscript(tester, speech, 'Medical leave tomorrow');
      expect(find.textContaining(entry.value), findsOneWidget);
      expect(find.text('Voice draft — review before submitting'), findsNothing);

      await tester.enterText(find.byType(TextFormField).at(0), 'Pune');
      await tester.enterText(find.byType(TextFormField).at(1), 'fever');
      await tester.pump();
      await tapVisible(tester, find.text('Submit request'));
      await tester.pumpAndSettle();
      expect(submitCalls, 1);
      expect(find.text('OPEN_APPLY'), findsOneWidget);
      await drainSnackBars(tester);
    });
  }

  testAndroidWidget('unexpected draft failure shows a generic fallback message', (tester) async {
    final speech = FakeSpeechToText();
    final voice = VoiceInput(speech: speech);
    await openApply(
      tester,
      voice: voice,
      loadCapability: () async => true,
      loadDraft: ({
        required transcript,
        required locale,
        required referenceNow,
        required timezoneOffsetMinutes,
      }) async =>
          throw StateError('offline'),
    );

    await speakAndUseTranscript(tester, speech, 'Medical leave tomorrow');
    expect(
      find.text(
        'Could not prepare a voice draft. Please fill the form manually or try again.',
      ),
      findsOneWidget,
    );
    await drainSnackBars(tester);
  });

  testAndroidWidget('completely empty draft response is rejected as an error', (tester) async {
    final speech = FakeSpeechToText();
    final voice = VoiceInput(speech: speech);
    await openApply(
      tester,
      voice: voice,
      loadCapability: () async => true,
      loadDraft: ({
        required transcript,
        required locale,
        required referenceNow,
        required timezoneOffsetMinutes,
      }) async =>
          const LeaveDraft(),
    );

    await speakAndUseTranscript(tester, speech, 'hello');
    expect(
      find.text(
        'Could not prepare a voice draft. Please fill the form manually or try again.',
      ),
      findsOneWidget,
    );
    expect(find.text('Voice draft — review before submitting'), findsNothing);
    await drainSnackBars(tester);
  });

  testAndroidWidget('draft loading disables double-submit and voice taps', (tester) async {
    final speech = FakeSpeechToText();
    final voice = VoiceInput(speech: speech);
    final completer = Completer<LeaveDraft>();
    await openApply(
      tester,
      voice: voice,
      loadCapability: () async => true,
      loadDraft: ({
        required transcript,
        required locale,
        required referenceNow,
        required timezoneOffsetMinutes,
      }) {
        return completer.future;
      },
    );

    await speakAndUseTranscript(tester, speech, 'Medical leave tomorrow', settle: false);
    expect(find.text('Preparing draft…'), findsOneWidget);
    expect(
      tester.widget<FilledButton>(find.widgetWithText(FilledButton, 'Submit request')).onPressed,
      isNull,
    );
    expect(
      tester
          .widget<OutlinedButton>(find.widgetWithText(OutlinedButton, 'Preparing draft…'))
          .onPressed,
      isNull,
    );

    completer.complete(
      LeaveDraft(
        type: 'MEDICAL',
        reason: 'fever',
        destination: 'Pune',
        departureTime: atFuture(1, 9),
        expectedReturn: atFuture(1, 18),
        missingFields: const [],
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Speak to fill (optional)'), findsOneWidget);
    expect(fieldText(tester, 0), 'Pune');
    expect(
      tester.widget<FilledButton>(find.widgetWithText(FilledButton, 'Submit request')).onPressed,
      isNotNull,
    );
  });

  testAndroidWidget('invalid voice draft times are flagged and blocked from submission',
      (tester) async {
    final speech = FakeSpeechToText();
    final voice = VoiceInput(speech: speech);
    var submitCalls = 0;
    await openApply(
      tester,
      voice: voice,
      loadCapability: () async => true,
      loadDraft: ({
        required transcript,
        required locale,
        required referenceNow,
        required timezoneOffsetMinutes,
      }) async =>
          LeaveDraft(
        type: 'MEDICAL',
        reason: 'fever',
        destination: 'Pune',
        departureTime: atFuture(1, 18),
        expectedReturn: atFuture(1, 9),
        missingFields: const [],
      ),
      submitLeave: ({
        required type,
        required reason,
        required destination,
        emergencyContact,
        required departureTime,
        required expectedReturn,
      }) async {
        submitCalls++;
        return <String, dynamic>{};
      },
    );

    await speakAndUseTranscript(tester, speech, 'Medical leave tomorrow Pune fever');
    expect(find.text('Return must be after departure.'), findsOneWidget);

    await tapVisible(tester, find.text('Submit request'));
    await tester.pumpAndSettle();
    expect(submitCalls, 0);
    expect(find.text('Expected return must be after departure.'), findsOneWidget);
    expect(find.text('OPEN_APPLY'), findsNothing);
    await drainSnackBars(tester);
  });

  testAndroidWidget('past departure in a voice draft is flagged and blocked', (tester) async {
    final speech = FakeSpeechToText();
    final voice = VoiceInput(speech: speech);
    var submitCalls = 0;
    final pastDeparture = DateTime.now().subtract(const Duration(days: 1));
    await openApply(
      tester,
      voice: voice,
      loadCapability: () async => true,
      loadDraft: ({
        required transcript,
        required locale,
        required referenceNow,
        required timezoneOffsetMinutes,
      }) async =>
          LeaveDraft(
        type: 'MEDICAL',
        reason: 'fever',
        destination: 'Pune',
        departureTime: pastDeparture,
        expectedReturn: pastDeparture.add(const Duration(hours: 4)),
        missingFields: const [],
      ),
      submitLeave: ({
        required type,
        required reason,
        required destination,
        emergencyContact,
        required departureTime,
        required expectedReturn,
      }) async {
        submitCalls++;
        return <String, dynamic>{};
      },
    );

    await speakAndUseTranscript(tester, speech, 'Medical leave yesterday Pune fever');
    expect(find.text('Departure cannot be in the past.'), findsOneWidget);

    await tapVisible(tester, find.text('Submit request'));
    await tester.pumpAndSettle();
    expect(submitCalls, 0);
    expect(find.text('Departure cannot be in the past.'), findsWidgets);
    expect(find.text('OPEN_APPLY'), findsNothing);
    await drainSnackBars(tester);
  });

  testAndroidWidget('far-future voice dates open the date picker without range errors',
      (tester) async {
    final speech = FakeSpeechToText();
    final voice = VoiceInput(speech: speech);
    final farDeparture = atFuture(400, 9);
    final farReturn = atFuture(400, 18);
    await openApply(
      tester,
      voice: voice,
      loadCapability: () async => true,
      loadDraft: ({
        required transcript,
        required locale,
        required referenceNow,
        required timezoneOffsetMinutes,
      }) async =>
          LeaveDraft(
        type: 'HOME_VISIT',
        reason: 'family function',
        destination: 'Delhi',
        departureTime: farDeparture,
        expectedReturn: farReturn,
        missingFields: const [],
      ),
    );

    await speakAndUseTranscript(
      tester,
      speech,
      'Home visit in 400 days 9 am to 6 pm going to Delhi for family function',
    );
    expect(find.text('Filled from voice — please confirm'), findsNWidgets(2));

    await tapVisible(tester, find.text('Departure'));
    await tester.pumpAndSettle();
    expect(find.byType(DatePickerDialog), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(find.byType(DatePickerDialog), findsNothing);

    // Pick the voice-provided future date: both dialogs must accept it and
    // the teal highlight clears because the student confirmed the field.
    await tapVisible(tester, find.text('Departure'));
    await tester.pumpAndSettle();
    expect(find.byType(DatePickerDialog), findsOneWidget);
    await tester.tap(find.text('OK'));
    await tester.pumpAndSettle();
    expect(find.byType(TimePickerDialog), findsOneWidget);
    await tester.tap(find.text('OK'));
    await tester.pumpAndSettle();
    expect(find.byType(TimePickerDialog), findsNothing);
    expect(find.text('Filled from voice — please confirm'), findsNWidgets(1));
    await drainSnackBars(tester);
  });

  testAndroidWidget('submit API failure keeps the form open and re-enables Submit', (tester) async {
    final speech = FakeSpeechToText();
    final voice = VoiceInput(speech: speech);
    var attempts = 0;
    await openApply(
      tester,
      voice: voice,
      loadCapability: () async => false,
      submitLeave: ({
        required type,
        required reason,
        required destination,
        emergencyContact,
        required departureTime,
        required expectedReturn,
      }) async {
        attempts++;
        if (attempts == 1) {
          throw ApiException('Leave overlaps another request', statusCode: 400);
        }
        return <String, dynamic>{'id': 'leave-1'};
      },
    );

    await tester.enterText(find.byType(TextFormField).at(0), 'Pune');
    await tester.enterText(find.byType(TextFormField).at(1), 'fever');
    await tester.pump();

    await tapVisible(tester, find.text('Submit request'));
    await tester.pumpAndSettle();
    expect(attempts, 1);
    expect(find.text('Leave overlaps another request'), findsOneWidget);
    expect(find.text('OPEN_APPLY'), findsNothing);
    expect(find.text('Submit request'), findsOneWidget);
    await drainSnackBars(tester);

    await tapVisible(tester, find.text('Submit request'));
    await tester.pumpAndSettle();
    expect(attempts, 2);
    expect(find.text('OPEN_APPLY'), findsOneWidget);
    await drainSnackBars(tester);
  });

  testAndroidWidget('submit network failure shows generic message and stays on the form',
      (tester) async {
    final speech = FakeSpeechToText();
    final voice = VoiceInput(speech: speech);
    await openApply(
      tester,
      voice: voice,
      loadCapability: () async => false,
      submitLeave: ({
        required type,
        required reason,
        required destination,
        emergencyContact,
        required departureTime,
        required expectedReturn,
      }) async =>
          throw StateError('network down'),
    );

    await tester.enterText(find.byType(TextFormField).at(0), 'Pune');
    await tester.enterText(find.byType(TextFormField).at(1), 'fever');
    await tester.pump();
    await tapVisible(tester, find.text('Submit request'));
    await tester.pumpAndSettle();
    expect(find.text('Could not reach the hostel server. Try again.'), findsOneWidget);
    expect(find.text('OPEN_APPLY'), findsNothing);
    await drainSnackBars(tester);
  });
}
