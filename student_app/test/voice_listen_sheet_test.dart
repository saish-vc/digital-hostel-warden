import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:speech_to_text/speech_to_text.dart';
import 'package:student_app/services/voice_input.dart';
import 'package:student_app/widgets/voice_listen_sheet.dart';

import 'support/fakes.dart';

class SheetOutcome {
  String? result;
  bool closed = false;
}

/// Widget tests must restore debugDefaultTargetPlatformOverride before the
/// test body returns; the binding asserts foundation debug invariants first.
void testAndroidWidget(
  String description,
  Future<void> Function(WidgetTester tester) body,
) {
  testWidgets(description, (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    try {
      await body(tester);
    } finally {
      debugDefaultTargetPlatformOverride = null;
    }
  });
}

Future<SheetOutcome> openSheet(WidgetTester tester, VoiceInput voice) async {
  final outcome = SheetOutcome();
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: Builder(
          builder: (context) => Center(
            child: ElevatedButton(
              onPressed: () async {
                outcome.result = await showModalBottomSheet<String>(
                  context: context,
                  isScrollControlled: true,
                  builder: (_) => VoiceListenSheet(voice: voice),
                );
                outcome.closed = true;
              },
              child: const Text('OPEN_SHEET'),
            ),
          ),
        ),
      ),
    ),
  );
  await tester.tap(find.text('OPEN_SHEET'));
  await tester.pumpAndSettle();
  return outcome;
}

void main() {
  testAndroidWidget(
      'shows unavailable error and Try again succeeds after retry',
      (tester) async {
    final speech = FakeSpeechToText()..available = false;
    final voice = VoiceInput(speech: speech);
    final outcome = await openSheet(tester, voice);

    expect(find.textContaining('not available on this phone'), findsOneWidget);
    expect(find.text('Use this draft'), findsNothing);
    expect(speech.initializeCalls, 1);

    await tester.tap(find.text('Try again'));
    await tester.pumpAndSettle();
    expect(speech.initializeCalls, 2);
    expect(find.textContaining('not available on this phone'), findsOneWidget);

    speech.available = true;
    await tester.tap(find.text('Try again'));
    await tester.pumpAndSettle();
    expect(speech.initializeCalls, 3);
    expect(speech.listenCalls, 1);
    expect(find.text('Done'), findsOneWidget);
    expect(find.textContaining('not available on this phone'), findsNothing);

    // Cancel dismissal does not return a transcript.
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(outcome.closed, isTrue);
    expect(outcome.result, isNull);
    expect(speech.cancelCalls, greaterThanOrEqualTo(1));
  });

  testAndroidWidget(
      'captures transcript and returns it only after Use this draft',
      (tester) async {
    final speech = FakeSpeechToText();
    final voice = VoiceInput(speech: speech);
    final outcome = await openSheet(tester, voice);

    expect(speech.listenCalls, 1);
    expect(speech.lastListenOptions!.localeId, 'en_IN');
    expect(find.text('Starting…'), findsNothing);
    expect(find.text('Done'), findsOneWidget);
    expect(find.text('Use this draft'), findsNothing);

    speech.emitWords(
        'Medical leave tomorrow 9 am to 6 pm going to Pune for fever');
    await tester.pump();
    expect(
      find.text('Medical leave tomorrow 9 am to 6 pm going to Pune for fever'),
      findsOneWidget,
    );

    speech.emitStatus(SpeechToText.doneStatus);
    await tester.pump();
    expect(find.text('Done'), findsNothing);
    expect(find.text('Use this draft'), findsOneWidget);
    expect(outcome.closed, isFalse);

    await tester.tap(find.text('Use this draft'));
    await tester.pumpAndSettle();
    expect(outcome.closed, isTrue);
    expect(
      outcome.result,
      'Medical leave tomorrow 9 am to 6 pm going to Pune for fever',
    );
    expect(find.byType(VoiceListenSheet), findsNothing);
  });

  testAndroidWidget(
      'Done with no speech shows a helpful error and Try again restarts',
      (tester) async {
    final speech = FakeSpeechToText();
    final voice = VoiceInput(speech: speech);
    final outcome = await openSheet(tester, voice);

    await tester.tap(find.text('Done'));
    await tester.pumpAndSettle();
    expect(speech.stopCalls, 1);
    expect(find.textContaining("Didn't catch anything"), findsOneWidget);
    expect(find.text('Use this draft'), findsNothing);
    expect(find.text('Try again'), findsOneWidget);

    await tester.tap(find.text('Try again'));
    await tester.pumpAndSettle();
    expect(speech.listenCalls, 2);
    expect(find.text('Done'), findsOneWidget);
    expect(find.textContaining("Didn't catch anything"), findsNothing);

    speech.emitWords('  Home visit tomorrow  ');
    await tester.pump();
    await tester.tap(find.text('Done'));
    await tester.pumpAndSettle();
    expect(find.text('Home visit tomorrow'), findsOneWidget);
    expect(find.text('Use this draft'), findsOneWidget);

    await tester.tap(find.text('Use this draft'));
    await tester.pumpAndSettle();
    expect(outcome.result, 'Home visit tomorrow');
  });

  testAndroidWidget('speech error is shown when no transcript exists',
      (tester) async {
    final speech = FakeSpeechToText();
    final voice = VoiceInput(speech: speech);
    await openSheet(tester, voice);

    speech.emitError('error_permission');
    await tester.pumpAndSettle();
    expect(
        find.textContaining('Microphone permission is needed'), findsOneWidget);
    expect(find.text('Try again'), findsOneWidget);
    expect(find.text('Use this draft'), findsNothing);

    // Retry works after permission/recognizer errors.
    await tester.tap(find.text('Try again'));
    await tester.pumpAndSettle();
    expect(speech.listenCalls, 2);
    expect(find.text('Done'), findsOneWidget);
    expect(
        find.textContaining('Microphone permission is needed'), findsNothing);
  });

  testAndroidWidget(
      'partial transcript survives a later error and can still be used',
      (tester) async {
    final speech = FakeSpeechToText();
    final voice = VoiceInput(speech: speech);
    final outcome = await openSheet(tester, voice);

    speech.emitWords('Medical leave tomorrow');
    await tester.pump();
    speech.emitError('error_no_match');
    await tester.pumpAndSettle();

    expect(find.textContaining("Didn't catch that"), findsNothing);
    expect(find.text('Medical leave tomorrow'), findsOneWidget);
    expect(find.text('Use this draft'), findsOneWidget);

    await tester.tap(find.text('Use this draft'));
    await tester.pumpAndSettle();
    expect(outcome.result, 'Medical leave tomorrow');
  });

  testAndroidWidget('listen() failure shows fallback error and does not hang',
      (tester) async {
    final speech = FakeSpeechToText()..listenError = StateError('boom');
    final voice = VoiceInput(speech: speech);
    await openSheet(tester, voice);

    expect(find.textContaining('Could not start voice input'), findsOneWidget);
    expect(find.text('Try again'), findsOneWidget);
    expect(find.text('Done'), findsNothing);
    expect(find.text('Use this draft'), findsNothing);
  });

  testAndroidWidget('unsupported platform shows unavailable fallback',
      (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    final speech = FakeSpeechToText();
    final voice = VoiceInput(speech: speech);
    await openSheet(tester, voice);

    expect(find.textContaining('not available on this phone'), findsOneWidget);
    expect(speech.initializeCalls, 0);
    expect(speech.listenCalls, 0);
  });

  testAndroidWidget('uses Hindi speech locale when device language is Hindi',
      (tester) async {
    tester.binding.platformDispatcher.localeTestValue =
        const Locale('hi', 'IN');
    addTearDown(tester.binding.platformDispatcher.clearLocaleTestValue);

    final speech = FakeSpeechToText();
    final voice = VoiceInput(speech: speech);
    await openSheet(tester, voice);

    expect(speech.lastListenOptions!.localeId, 'hi_IN');
    expect(voice.backendLocale, 'hi-IN');
    speech.emitWords('कल मेडिकल छुट्टी');
    await tester.pump();
    speech.emitStatus(SpeechToText.doneStatus);
    await tester.pump();
    await tester.tap(find.text('Use this draft'));
    await tester.pumpAndSettle();
    expect(voice.transcript, 'कल मेडिकल छुट्टी');
  });

  testAndroidWidget('Cancel while listening cancels the recognizer',
      (tester) async {
    final speech = FakeSpeechToText();
    final voice = VoiceInput(speech: speech);
    final outcome = await openSheet(tester, voice);

    expect(speech.cancelCalls, 0);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(outcome.closed, isTrue);
    expect(outcome.result, isNull);
    expect(speech.cancelCalls, greaterThanOrEqualTo(1));
  });

  testAndroidWidget(
      'uses TinyASR primary, shows partials, and releases on close',
      (tester) async {
    final primary = FakeSpeechEngine()..localeToReturn = 'en_IN';
    final fallback = FakeSpeechEngine()..localeToReturn = 'en_IN';
    final voice = VoiceInput(primary: primary, fallback: fallback);
    final outcome = await openSheet(tester, voice);

    expect(primary.initializeCalls, 1);
    expect(fallback.initializeCalls, 0);
    expect(primary.startCalls, 1);
    expect(primary.lastLocaleId, 'en_IN');
    expect(find.text('Done'), findsOneWidget);
    expect(find.textContaining('Audio stays on this phone'), findsOneWidget);

    primary.emitResult('Medical leave tomorrow');
    await tester.pump();
    expect(find.text('Medical leave tomorrow'), findsOneWidget);

    primary.emitDone('Medical leave tomorrow to Pune');
    await tester.pumpAndSettle();
    expect(find.text('Medical leave tomorrow to Pune'), findsOneWidget);
    expect(find.text('Use this draft'), findsOneWidget);

    await tester.tap(find.text('Use this draft'));
    await tester.pumpAndSettle();
    expect(outcome.closed, isTrue);
    expect(outcome.result, 'Medical leave tomorrow to Pune');
    expect(primary.cancelCalls, greaterThanOrEqualTo(1));
    expect(primary.releaseCalls, 1);
  });

  testAndroidWidget('falls back to the OS recognizer when TinyASR cannot start',
      (tester) async {
    final primary = FakeSpeechEngine()
      ..localeToReturn = 'en_IN'
      ..startErrorCode = 'model_unavailable';
    final fallback = FakeSpeechEngine()..localeToReturn = 'en_IN';
    final voice = VoiceInput(primary: primary, fallback: fallback);
    await openSheet(tester, voice);

    expect(primary.startCalls, 1);
    expect(primary.releaseCalls, 1);
    expect(fallback.initializeCalls, 1);
    expect(fallback.startCalls, 1);
    expect(find.text('Done'), findsOneWidget);

    fallback.emitResult('Home visit tomorrow');
    await tester.pump();
    fallback.emitDone('Home visit tomorrow');
    await tester.pumpAndSettle();
    expect(find.text('Use this draft'), findsOneWidget);

    await tester.tap(find.text('Use this draft'));
    await tester.pumpAndSettle();
    expect(fallback.cancelCalls, greaterThanOrEqualTo(1));
    expect(fallback.releaseCalls, 1);
  });
}
