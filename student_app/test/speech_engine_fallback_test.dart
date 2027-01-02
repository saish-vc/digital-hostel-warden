import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:student_app/services/voice_input.dart';

import 'support/fakes.dart';

void main() {
  group('VoiceInput on-device primary + OS fallback', () {
    setUp(() {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
    });
    tearDown(() {
      debugDefaultTargetPlatformOverride = null;
    });

    test('prefers TinyASR and releases it between sheets', () async {
      final primary = FakeSpeechEngine()..localeToReturn = 'hi_IN';
      final fallback = FakeSpeechEngine()..localeToReturn = 'en_IN';
      final voice = VoiceInput(primary: primary, fallback: fallback);

      expect(await voice.initialize(), isTrue);
      expect(primary.initializeCalls, 1);
      expect(fallback.initializeCalls, 0);
      expect(await voice.chooseLocaleId('hi_IN'), 'hi_IN');
      expect(fallback.lastPreferredLocale, isNull);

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
      expect(primary.startCalls, 1);
      expect(fallback.startCalls, 0);
      expect(primary.lastLocaleId, 'hi_IN');
      expect(voice.backendLocale, 'hi-IN');
      expect(voice.isListening, isTrue);

      primary.emitResult(' कल छुट्टी ');
      expect(results, ['कल छुट्टी']);
      expect(voice.transcript, 'कल छुट्टी');
      primary.emitDone('कल छुट्टी चाहिए');
      expect(results, ['कल छुट्टी', 'कल छुट्टी चाहिए']);
      expect(listening.last, isFalse);

      await voice.stop();
      expect(primary.stopCalls, 1);
      await voice.cancel();
      expect(primary.cancelCalls, 1);
      await voice.release();
      expect(primary.releaseCalls, 1);
      expect(fallback.releaseCalls, 0);
      expect(errors, isEmpty);
    });

    test('uses the OS fallback when TinyASR is unavailable', () async {
      final primary = FakeSpeechEngine()..available = false;
      final fallback = FakeSpeechEngine()..localeToReturn = 'en_IN';
      final voice = VoiceInput(primary: primary, fallback: fallback);

      expect(await voice.initialize(), isTrue);
      expect(primary.initializeCalls, 1);
      expect(fallback.initializeCalls, 1);
      expect(await voice.chooseLocaleId('en_IN'), 'en_IN');
      expect(primary.lastPreferredLocale, isNull);

      final results = <String>[];
      final started = await voice.start(
        onResult: results.add,
        onError: (_) {},
        onListeningChanged: (_) {},
        localeId: 'en_IN',
      );
      expect(started, isTrue);
      expect(primary.startCalls, 0);
      expect(fallback.startCalls, 1);
      fallback.emitResult('Medical leave');
      expect(results, ['Medical leave']);

      await voice.release();
      expect(fallback.releaseCalls, 1);
    });

    test('uses the OS fallback when TinyASR cannot load its model or mic',
        () async {
      final primary = FakeSpeechEngine()
        ..localeToReturn = 'en_IN'
        ..startErrorCode = 'model_unavailable';
      final fallback = FakeSpeechEngine()..localeToReturn = 'en_IN';
      final voice = VoiceInput(primary: primary, fallback: fallback);

      expect(await voice.initialize(), isTrue);
      final results = <String>[];
      final errors = <String>[];
      final started = await voice.start(
        onResult: results.add,
        onError: errors.add,
        onListeningChanged: (_) {},
        localeId: 'en_IN',
      );
      expect(started, isTrue);
      expect(primary.startCalls, 1);
      expect(primary.releaseCalls, 1);
      expect(fallback.initializeCalls, 1);
      expect(fallback.startCalls, 1);
      expect(voice.backendLocale, 'en-IN');
      expect(errors, isEmpty);

      fallback.emitResult('Home visit tomorrow');
      expect(results, ['Home visit tomorrow']);

      // The unavailable primary is not retried on the next capture.
      await voice.cancel();
      final restarted = await voice.start(
        onResult: results.add,
        onError: errors.add,
        onListeningChanged: (_) {},
        localeId: 'en_IN',
      );
      expect(restarted, isTrue);
      expect(primary.startCalls, 1);
      expect(fallback.startCalls, 2);
    });

    test('falls back on generic TinyASR start exceptions', () async {
      final primary = FakeSpeechEngine()
        ..startError = StateError('bridge failed');
      final fallback = FakeSpeechEngine();
      final voice = VoiceInput(primary: primary, fallback: fallback);

      expect(await voice.initialize(), isTrue);
      final started = await voice.start(
        onResult: (_) {},
        onError: (_) {},
        onListeningChanged: (_) {},
        localeId: 'en_IN',
      );
      expect(started, isTrue);
      expect(primary.startCalls, 1);
      expect(primary.releaseCalls, 1);
      expect(fallback.initializeCalls, 1);
      expect(fallback.startCalls, 1);
    });

    test('permission denial is shown and does not fall back', () async {
      final primary = FakeSpeechEngine()..startErrorCode = 'permission_denied';
      final fallback = FakeSpeechEngine();
      final voice = VoiceInput(primary: primary, fallback: fallback);
      await voice.initialize();

      final errors = <String>[];
      final listening = <bool>[];
      final started = await voice.start(
        onResult: (_) {},
        onError: errors.add,
        onListeningChanged: listening.add,
        localeId: 'en_IN',
      );
      expect(started, isFalse);
      expect(errors.single, contains('Microphone permission is needed'));
      expect(listening, [false]);
      expect(fallback.initializeCalls, 0);
      expect(fallback.startCalls, 0);
    });

    test('cancelled TinyASR start is silent and does not fall back', () async {
      final primary = FakeSpeechEngine()..startErrorCode = 'cancelled';
      final fallback = FakeSpeechEngine();
      final voice = VoiceInput(primary: primary, fallback: fallback);
      await voice.initialize();

      final errors = <String>[];
      final started = await voice.start(
        onResult: (_) {},
        onError: errors.add,
        onListeningChanged: (_) {},
        localeId: 'en_IN',
      );
      expect(started, isFalse);
      expect(errors, isEmpty);
      expect(fallback.startCalls, 0);
    });

    test('reports unavailable when both TinyASR and the OS recognizer fail',
        () async {
      final primary = FakeSpeechEngine()..available = false;
      final fallback = FakeSpeechEngine()..available = false;
      final voice = VoiceInput(primary: primary, fallback: fallback);

      expect(await voice.initialize(), isFalse);
      final errors = <String>[];
      final started = await voice.start(
        onResult: (_) {},
        onError: errors.add,
        onListeningChanged: (_) {},
        localeId: 'en_IN',
      );
      expect(started, isFalse);
      expect(errors.single, contains('not available on this phone'));
      expect(primary.startCalls, 0);
      expect(fallback.startCalls, 0);

      // Fallback availability is retried after a failure.
      fallback.available = true;
      expect(await voice.initialize(), isTrue);
      expect(primary.initializeCalls, 1);
      expect(fallback.initializeCalls, 3);
    });

    test('falls back when TinyASR start fails and fallback is unavailable',
        () async {
      final primary = FakeSpeechEngine()..startErrorCode = 'audio_error';
      final fallback = FakeSpeechEngine()..available = false;
      final voice = VoiceInput(primary: primary, fallback: fallback);
      await voice.initialize();

      final errors = <String>[];
      final started = await voice.start(
        onResult: (_) {},
        onError: errors.add,
        onListeningChanged: (_) {},
        localeId: 'en_IN',
      );
      expect(started, isFalse);
      expect(errors.single, contains('not available on this phone'));
      expect(fallback.initializeCalls, 1);
      expect(fallback.startCalls, 0);
    });

    test('maps engine runtime errors to manual-form fallback messages',
        () async {
      final primary = FakeSpeechEngine();
      final fallback = FakeSpeechEngine();
      final voice = VoiceInput(primary: primary, fallback: fallback);
      await voice.initialize();

      final errors = <String>[];
      final listening = <bool>[];
      await voice.start(
        onResult: (_) {},
        onError: errors.add,
        onListeningChanged: listening.add,
        localeId: 'en_IN',
      );

      primary.emitError('error_audio');
      expect(errors.last, contains('Could not use the microphone'));
      expect(listening.last, isFalse);

      await voice.start(
        onResult: (_) {},
        onError: errors.add,
        onListeningChanged: listening.add,
        localeId: 'en_IN',
      );
      primary.emitError('error_engine');
      expect(
          errors.last, contains('On-device speech recognition did not work'));
      expect(errors.last, contains('fill the form manually'));
    });

    test('new error messages fall back to manual typing', () {
      expect(
          VoiceInput.messageForError('error_audio'), contains('type the form'));
      expect(VoiceInput.messageForError('error_engine'),
          contains('fill the form manually'));
    });
  });
}
