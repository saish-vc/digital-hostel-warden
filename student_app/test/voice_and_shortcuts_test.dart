import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:speech_to_text/speech_to_text.dart';
import 'package:student_app/services/app_shortcuts.dart';
import 'package:student_app/services/voice_input.dart';

import 'support/fakes.dart';

void main() {
  group('AppShortcuts', () {
    test('shortcut types map to actions and unknown types are ignored', () {
      expect(
        AppShortcuts.actionForType(AppShortcuts.newLeaveType),
        ShortcutAction.newLeave,
      );
      expect(
        AppShortcuts.actionForType(AppShortcuts.showGatePassType),
        ShortcutAction.showGatePass,
      );
      expect(AppShortcuts.actionForType('unknown'), isNull);
      expect(AppShortcuts.actionForType(''), isNull);
      expect(AppShortcuts.actionForType('NEW_LEAVE'), isNull);
    });

    testWidgets('shortcut tapped while signed out is queued until signed in', (tester) async {
      final shortcuts = AppShortcuts.instance;
      shortcuts.debugReset();
      addTearDown(shortcuts.debugReset);
      shortcuts.debugHandleType('not-a-shortcut');
      expect(shortcuts.debugHasPendingAction, isFalse);

      shortcuts.debugHandleType(AppShortcuts.showGatePassType);
      expect(shortcuts.debugHasPendingAction, isTrue);

      final received = <ShortcutAction>[];
      Future<void> handler(ShortcutAction action) async {
        received.add(action);
      }

      shortcuts.attachHandler(handler);
      // HomeScreen's first frame delivers the queued cold-start action.
      await tester.pumpWidget(const SizedBox());
      await tester.pump();
      expect(received, [ShortcutAction.showGatePass]);
      expect(shortcuts.debugHasPendingAction, isFalse);

      // Warm tap while the handler is attached dispatches immediately.
      shortcuts.debugHandleType(AppShortcuts.newLeaveType);
      await tester.pump();
      expect(received, [ShortcutAction.showGatePass, ShortcutAction.newLeave]);
    });

    testWidgets('latest queued shortcut wins and is delivered exactly once', (tester) async {
      final shortcuts = AppShortcuts.instance;
      shortcuts.debugReset();
      addTearDown(shortcuts.debugReset);

      shortcuts.debugHandleType(AppShortcuts.newLeaveType);
      shortcuts.debugHandleType(AppShortcuts.showGatePassType);
      expect(shortcuts.debugHasPendingAction, isTrue);

      final received = <ShortcutAction>[];
      shortcuts.attachHandler((action) async => received.add(action));
      await tester.pumpWidget(const SizedBox());
      await tester.pump();
      expect(received, [ShortcutAction.showGatePass]);
      expect(shortcuts.debugHasPendingAction, isFalse);

      // Re-attaching a new handler must not replay the consumed action.
      shortcuts.attachHandler((action) async => received.add(action));
      await tester.pump();
      expect(received, [ShortcutAction.showGatePass]);
    });

    testWidgets('logout clears a pending shortcut', (tester) async {
      final shortcuts = AppShortcuts.instance;
      shortcuts.debugReset();
      addTearDown(shortcuts.debugReset);

      shortcuts.debugHandleType(AppShortcuts.newLeaveType);
      expect(shortcuts.debugHasPendingAction, isTrue);
      // clearSignedOut clears memory immediately, then best-effort clears the
      // platform shortcut items with a timeout; drive the fake clock past it.
      unawaited(shortcuts.clearSignedOut());
      await tester.pump();
      expect(shortcuts.debugHasPendingAction, isFalse);
      await tester.pump(const Duration(seconds: 4));

      final received = <ShortcutAction>[];
      shortcuts.attachHandler((action) async => received.add(action));
      await tester.pumpWidget(const SizedBox());
      await tester.pump();
      expect(received, isEmpty);
    });

    testWidgets('detaching a stale handler leaves the current handler active', (tester) async {
      final shortcuts = AppShortcuts.instance;
      shortcuts.debugReset();
      addTearDown(shortcuts.debugReset);

      final first = <ShortcutAction>[];
      final second = <ShortcutAction>[];
      Future<void> firstHandler(ShortcutAction action) async => first.add(action);
      Future<void> secondHandler(ShortcutAction action) async => second.add(action);

      shortcuts.attachHandler(firstHandler);
      shortcuts.attachHandler(secondHandler);
      shortcuts.detachHandler(firstHandler);

      shortcuts.debugHandleType(AppShortcuts.newLeaveType);
      await tester.pump();
      expect(first, isEmpty);
      expect(second, [ShortcutAction.newLeave]);

      // Detaching the active handler queues the next tap instead of dropping it.
      shortcuts.detachHandler(secondHandler);
      shortcuts.debugHandleType(AppShortcuts.showGatePassType);
      expect(shortcuts.debugHasPendingAction, isTrue);

      final third = <ShortcutAction>[];
      shortcuts.attachHandler((action) async => third.add(action));
      await tester.pumpWidget(const SizedBox());
      await tester.pump();
      expect(third, [ShortcutAction.showGatePass]);
    });

    test('shortcut support is Android-only', () {
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      expect(AppShortcuts.isSupported, isTrue);
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      expect(AppShortcuts.isSupported, isFalse);
      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      expect(AppShortcuts.isSupported, isFalse);
    });
  });

  group('VoiceInput availability and locale', () {
    setUp(() {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
    });
    tearDown(() {
      debugDefaultTargetPlatformOverride = null;
    });

    test('voice locale mapping targets backend en-IN/hi-IN', () {
      expect(VoiceInput.backendLocaleFor('hi_IN'), 'hi-IN');
      expect(VoiceInput.backendLocaleFor('hi-IN'), 'hi-IN');
      expect(VoiceInput.backendLocaleFor('HI_in'), 'hi-IN');
      expect(VoiceInput.backendLocaleFor('hi'), 'hi-IN');
      expect(VoiceInput.backendLocaleFor('en_IN'), 'en-IN');
      expect(VoiceInput.backendLocaleFor('en-US'), 'en-IN');
      expect(VoiceInput.backendLocaleFor('mr_IN'), 'en-IN');
      expect(VoiceInput.backendLocaleFor(''), 'en-IN');
      expect(VoiceInput.backendLocaleFor(null), 'en-IN');
    });

    test('voice errors are mapped to manual-form fallback messages', () {
      expect(
        VoiceInput.messageForError('error_permission'),
        contains('permission'),
      );
      expect(
        VoiceInput.messageForError('error_no_match'),
        contains('type the form'),
      );
      expect(
        VoiceInput.messageForError('error_speech_timeout'),
        contains('Didn\'t catch that'),
      );
      for (final networkError in const [
        'error_network',
        'error_network_timeout',
        'error_server',
        'error_server_disconnected',
      ]) {
        expect(
          VoiceInput.messageForError(networkError),
          contains('could not reach its service'),
          reason: networkError,
        );
      }
      for (final localeError in const [
        'error_language_not_supported',
        'error_language_unavailable',
      ]) {
        expect(
          VoiceInput.messageForError(localeError),
          contains('language is not installed'),
          reason: localeError,
        );
      }
      expect(VoiceInput.messageForError('error_busy'), contains('busy'));
      expect(
        VoiceInput.messageForError('error_too_many_requests'),
        contains('Please type the form'),
      );
      expect(
        VoiceInput.messageForError('something_else'),
        contains('fill the form manually'),
      );
    });

    test('isSupported follows the platform and skips initialization elsewhere', () async {
      expect(VoiceInput.isSupported, isTrue);
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      expect(VoiceInput.isSupported, isFalse);
      final speech = FakeSpeechToText();
      final voice = VoiceInput(speech: speech);
      expect(await voice.initialize(), isFalse);
      expect(speech.initializeCalls, 0);

      var errors = <String>[];
      expect(
        await voice.start(
          onResult: (_) {},
          onError: errors.add,
          onListeningChanged: (_) {},
        ),
        isFalse,
      );
      expect(errors.single, contains('Android only'));
      expect(speech.listenCalls, 0);
    });

    test('successful initialization is cached', () async {
      final speech = FakeSpeechToText();
      final voice = VoiceInput(speech: speech);
      expect(voice.backendLocale, 'en-IN');
      expect(await voice.initialize(), isTrue);
      expect(await voice.initialize(), isTrue);
      expect(speech.initializeCalls, 1);
    });

    test('failed initialization is retried and can succeed later', () async {
      final speech = FakeSpeechToText()..available = false;
      final voice = VoiceInput(speech: speech);
      expect(await voice.initialize(), isFalse);
      expect(await voice.initialize(), isFalse);
      expect(speech.initializeCalls, 2);

      speech.available = true;
      expect(await voice.initialize(), isTrue);
      expect(await voice.initialize(), isTrue);
      expect(speech.initializeCalls, 3);
    });

    test('initialization exceptions are retried and can succeed later', () async {
      final speech = FakeSpeechToText()
        ..initializeError = StateError('recognizer unavailable');
      final voice = VoiceInput(speech: speech);
      expect(await voice.initialize(), isFalse);
      expect(speech.initializeCalls, 1);

      speech.initializeError = null;
      expect(await voice.initialize(), isTrue);
      expect(speech.initializeCalls, 2);
    });

    test('chooseLocaleId prefers exact match, then language, then gives up', () async {
      final speech = FakeSpeechToText()
        ..localeList = <LocaleName>[
          LocaleName('en_IN', 'English (India)'),
          LocaleName('hi-IN', 'Hindi (India)'),
          LocaleName('hi', 'Hindi'),
        ];
      final voice = VoiceInput(speech: speech);
      expect(await voice.chooseLocaleId('en_IN'), 'en_IN');
      expect(await voice.chooseLocaleId('hi_IN'), 'hi-IN');
      expect(await voice.chooseLocaleId('hi'), 'hi');
      expect(await voice.chooseLocaleId('ta_IN'), isNull);
      expect(await voice.chooseLocaleId(''), isNull);

      speech.localesError = StateError('no locale provider');
      expect(await voice.chooseLocaleId('en_IN'), isNull);
    });

    test('start configures dictation options and maps callbacks', () async {
      final speech = FakeSpeechToText();
      final voice = VoiceInput(speech: speech);
      final results = <String>[];
      final errors = <String>[];
      final listening = <bool>[];

      final started = await voice.start(
        onResult: results.add,
        onError: errors.add,
        onListeningChanged: listening.add,
        localeId: 'hi_IN',
        fallbackLanguageCode: 'en',
      );

      expect(started, isTrue);
      expect(voice.backendLocale, 'hi-IN');
      expect(voice.isListening, isTrue);
      expect(speech.listenCalls, 1);
      final options = speech.lastListenOptions!;
      expect(options.localeId, 'hi_IN');
      expect(options.partialResults, isTrue);
      expect(options.cancelOnError, isTrue);
      expect(options.listenMode, ListenMode.dictation);
      expect(options.pauseFor, const Duration(seconds: 4));
      expect(options.listenFor, const Duration(seconds: 45));

      speech.emitWords('  fever tomorrow  ');
      expect(results, ['fever tomorrow']);
      expect(voice.transcript, 'fever tomorrow');

      // Blank results never overwrite the last good transcript.
      speech.emitWords('   ');
      expect(results, ['fever tomorrow']);
      expect(voice.transcript, 'fever tomorrow');

      speech.emitStatus(SpeechToText.listeningStatus);
      expect(listening.last, isTrue);
      speech.emitStatus(SpeechToText.doneStatus);
      expect(listening.last, isFalse);
      speech.emitStatus(SpeechToText.notListeningStatus);
      expect(listening.length, 3);
      speech.emitStatus('unknown_status');
      expect(listening.length, 3);

      speech.emitError('error_permission');
      expect(errors.single, contains('permission'));
      expect(listening.last, isFalse);
    });

    test('language-only fallback sets Hindi backend locale', () async {
      final speech = FakeSpeechToText();
      final voice = VoiceInput(speech: speech);
      final started = await voice.start(
        onResult: (_) {},
        onError: (_) {},
        onListeningChanged: (_) {},
        fallbackLanguageCode: 'hi',
      );
      expect(started, isTrue);
      expect(voice.backendLocale, 'hi-IN');
      expect(speech.lastListenOptions!.localeId, isNull);
    });

    test('start reports unavailable, listen failures, and cancels a prior session', () async {
      final speech = FakeSpeechToText()..available = false;
      final voice = VoiceInput(speech: speech);
      final errors = <String>[];
      expect(
        await voice.start(
          onResult: (_) {},
          onError: errors.add,
          onListeningChanged: (_) {},
        ),
        isFalse,
      );
      expect(errors.single, contains('not available'));
      expect(speech.listenCalls, 0);

      speech.available = true;
      expect(
        await voice.start(
          onResult: (_) {},
          onError: errors.add,
          onListeningChanged: (_) {},
        ),
        isTrue,
      );
      // Starting again while listening cancels the previous capture first.
      expect(
        await voice.start(
          onResult: (_) {},
          onError: errors.add,
          onListeningChanged: (_) {},
        ),
        isTrue,
      );
      expect(speech.cancelCalls, 1);
      expect(speech.listenCalls, 2);

      speech.listenError = StateError('recognizer crashed');
      expect(
        await voice.start(
          onResult: (_) {},
          onError: errors.add,
          onListeningChanged: (_) {},
        ),
        isFalse,
      );
      expect(errors.last, contains('Could not start voice input'));

      speech.stopError = StateError('stop failed');
      speech.cancelError = StateError('cancel failed');
      speech.setListening(true);
      await expectLater(voice.stop(), completes);
      speech.setListening(true);
      await expectLater(voice.cancel(), completes);
      expect(speech.stopCalls, 1);
      expect(speech.cancelCalls, 3);
    });

    test('stop and cancel are no-ops before successful initialization', () async {
      final speech = FakeSpeechToText()..available = false;
      final voice = VoiceInput(speech: speech);
      await voice.stop();
      await voice.cancel();
      expect(speech.stopCalls, 0);
      expect(speech.cancelCalls, 0);
    });
  });
}
