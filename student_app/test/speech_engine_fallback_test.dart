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

    test('primary initialize failure falls back and stays disabled', () async {
      final primary = FakeSpeechEngine()..initializeError = StateError('boom');
      final fallback = FakeSpeechEngine()..localeToReturn = 'en_IN';
      final voice = VoiceInput(primary: primary, fallback: fallback);

      expect(await voice.initialize(), isTrue);
      expect(primary.initializeCalls, 1);
      expect(fallback.initializeCalls, 1);
      expect(await voice.initialize(), isTrue);
      expect(primary.initializeCalls, 1);
      expect(fallback.initializeCalls, 1);

      expect(
        await voice.start(
          onResult: (_) {},
          onError: (_) {},
          onListeningChanged: (_) {},
          localeId: 'en_IN',
        ),
        isTrue,
      );
      expect(primary.startCalls, 0);
      expect(fallback.startCalls, 1);
    });

    test('failed fallback initialization is retried without re-probing primary',
        () async {
      final primary = FakeSpeechEngine()..available = false;
      final fallback = FakeSpeechEngine()..initializeError = StateError('nope');
      final voice = VoiceInput(primary: primary, fallback: fallback);

      expect(await voice.initialize(), isFalse);
      expect(primary.initializeCalls, 1);
      expect(fallback.initializeCalls, 1);

      expect(await voice.initialize(), isFalse);
      expect(primary.initializeCalls, 1);
      expect(fallback.initializeCalls, 2);

      fallback.initializeError = null;
      expect(await voice.initialize(), isTrue);
      expect(primary.initializeCalls, 1);
      expect(fallback.initializeCalls, 3);
    });

    test('unsupported platform reports Android-only without initializing',
        () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      final primary = FakeSpeechEngine();
      final fallback = FakeSpeechEngine();
      final voice = VoiceInput(primary: primary, fallback: fallback);

      expect(VoiceInput.isSupported, isFalse);
      final errors = <String>[];
      final started = await voice.start(
        onResult: (_) {},
        onError: errors.add,
        onListeningChanged: (_) {},
        localeId: 'en_IN',
      );
      expect(started, isFalse);
      expect(errors.single, contains('Android only'));
      expect(primary.initializeCalls, 0);
      expect(fallback.initializeCalls, 0);
      await voice.stop();
      await voice.cancel();
      expect(primary.stopCalls, 0);
      expect(fallback.stopCalls, 0);
      expect(primary.cancelCalls, 0);
      expect(fallback.cancelCalls, 0);
    });

    test('locale helpers cover English, Hindi, and missing tags', () async {
      expect(VoiceInput.isSupported, isTrue);
      expect(VoiceInput.backendLocaleFor(null), 'en-IN');
      expect(VoiceInput.backendLocaleFor(''), 'en-IN');
      expect(VoiceInput.backendLocaleFor('en-IN'), 'en-IN');
      expect(VoiceInput.backendLocaleFor('mr_IN'), 'en-IN');
      expect(VoiceInput.backendLocaleFor('hi'), 'hi-IN');
      expect(VoiceInput.backendLocaleFor('hi_IN'), 'hi-IN');
      expect(VoiceInput.backendLocaleFor('HI-in'), 'hi-IN');

      final primary = FakeSpeechEngine()..localeToReturn = 'hi_IN';
      final voice = VoiceInput(
        primary: primary,
        fallback: FakeSpeechEngine(),
      );
      expect(voice.backendLocale, 'en-IN');
      expect(await voice.initialize(), isTrue);
      expect(await voice.chooseLocaleId('hi_IN'), 'hi_IN');
      expect(
        await voice.start(
          onResult: (_) {},
          onError: (_) {},
          onListeningChanged: (_) {},
          localeId: 'HI_in',
          fallbackLanguageCode: 'en',
        ),
        isTrue,
      );
      expect(primary.lastLocaleId, 'HI_in');
      expect(voice.backendLocale, 'hi-IN');
    });

    test('every recoverable TinyASR start error falls back to the OS engine',
        () async {
      for (final code in <String>[
        'model_unavailable',
        'engine_error',
        'audio_error',
        'start_failed',
      ]) {
        final primary = FakeSpeechEngine()
          ..localeToReturn = 'en_IN'
          ..startErrorCode = code
          ..releaseError = StateError('release failed');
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
        expect(started, isTrue, reason: code);
        expect(primary.startCalls, 1, reason: code);
        expect(primary.releaseCalls, 1, reason: code);
        expect(fallback.initializeCalls, 1, reason: code);
        expect(fallback.startCalls, 1, reason: code);
        expect(errors, isEmpty, reason: code);
        fallback.emitResult('English draft');
        expect(results, ['English draft'], reason: code);

        await voice.stop();
        await voice.cancel();
        expect(fallback.stopCalls, 1, reason: code);
        expect(fallback.cancelCalls, 1, reason: code);
        expect(primary.stopCalls, 0, reason: code);
        expect(primary.cancelCalls, 0, reason: code);
      }
    });

    test('busy TinyASR start is reported without falling back', () async {
      final primary = FakeSpeechEngine()..startErrorCode = 'busy';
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
      expect(errors.single, contains('Speech recognition is busy'));
      expect(listening, [false]);
      expect(fallback.initializeCalls, 0);
      expect(fallback.startCalls, 0);
    });

    test('fallback start failures show errors and keep the form usable',
        () async {
      Future<({String? error, List<bool> listening})> startWithFallback(
        FakeSpeechEngine fallback,
      ) async {
        final primary = FakeSpeechEngine()
          ..startErrorCode = 'model_unavailable';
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
        expect(fallback.startCalls, 1);
        return (
          error: errors.isEmpty ? null : errors.single,
          listening: listening,
        );
      }

      final audio = await startWithFallback(
        FakeSpeechEngine()..startErrorCode = 'audio_error',
      );
      expect(audio.error, contains('Could not use the microphone'));
      expect(audio.listening.last, isFalse);

      final permission = await startWithFallback(
        FakeSpeechEngine()..startErrorCode = 'permission_denied',
      );
      expect(permission.error, contains('Microphone permission is needed'));
      expect(permission.listening.last, isFalse);

      final busy = await startWithFallback(
        FakeSpeechEngine()..startErrorCode = 'busy',
      );
      expect(busy.error, contains('Speech recognition is busy'));
      expect(busy.listening.last, isFalse);

      final generic = await startWithFallback(
        FakeSpeechEngine()..startError = StateError('bridge leaked'),
      );
      expect(generic.error, contains('Could not start voice input'));
      expect(generic.listening.last, isFalse);

      final cancelled = await startWithFallback(
        FakeSpeechEngine()..startErrorCode = 'cancelled',
      );
      expect(cancelled.error, isNull, reason: 'cancelled is silent');
      expect(cancelled.listening, isEmpty);

      // A failed fallback start can be retried without re-probing TinyASR.
      final retryFallback = FakeSpeechEngine()..startErrorCode = 'audio_error';
      final retryPrimary = FakeSpeechEngine()
        ..startErrorCode = 'model_unavailable';
      final retryVoice = VoiceInput(
        primary: retryPrimary,
        fallback: retryFallback,
      );
      await retryVoice.initialize();
      await retryVoice.start(
        onResult: (_) {},
        onError: (_) {},
        onListeningChanged: (_) {},
        localeId: 'en_IN',
      );
      retryFallback.startErrorCode = null;
      expect(
        await retryVoice.start(
          onResult: (_) {},
          onError: (_) {},
          onListeningChanged: (_) {},
          localeId: 'en_IN',
        ),
        isTrue,
      );
      expect(retryPrimary.startCalls, 1);
      expect(retryFallback.startCalls, 2);
    });

    test(
        'empty transcripts are ignored and trimmed results replace earlier text',
        () async {
      final primary = FakeSpeechEngine();
      final fallback = FakeSpeechEngine();
      final voice = VoiceInput(primary: primary, fallback: fallback);
      await voice.initialize();

      final results = <String>[];
      final errors = <String>[];
      await voice.start(
        onResult: results.add,
        onError: errors.add,
        onListeningChanged: (_) {},
        localeId: 'en_IN',
      );
      primary.emitResult('   ');
      primary.emitResult('\nfirst draft\t');
      primary.emitResult('');
      primary.emitResult('second draft');
      expect(results, ['first draft', 'second draft']);
      expect(voice.transcript, 'second draft');

      primary.emitDone('   ');
      expect(voice.transcript, 'second draft');
      expect(errors, isEmpty);
    });

    test('runtime errors do not disable TinyASR and the next retry uses it',
        () async {
      final primary = FakeSpeechEngine();
      final fallback = FakeSpeechEngine();
      final voice = VoiceInput(primary: primary, fallback: fallback);
      await voice.initialize();

      final errors = <String>[];
      await voice.start(
        onResult: (_) {},
        onError: errors.add,
        onListeningChanged: (_) {},
        localeId: 'en_IN',
      );
      primary.emitError('error_audio');
      expect(errors.single, contains('Could not use the microphone'));
      expect(voice.isListening, isFalse);

      expect(
        await voice.start(
          onResult: (_) {},
          onError: errors.add,
          onListeningChanged: (_) {},
          localeId: 'en_IN',
        ),
        isTrue,
      );
      expect(primary.startCalls, 2);
      expect(fallback.initializeCalls, 0);
      expect(fallback.startCalls, 0);
    });

    test('stop, cancel, and release errors are swallowed', () async {
      final primary = FakeSpeechEngine()
        ..stopError = StateError('stop failed')
        ..cancelError = StateError('cancel failed')
        ..releaseError = StateError('release failed');
      final fallback = FakeSpeechEngine();
      final voice = VoiceInput(primary: primary, fallback: fallback);
      await voice.initialize();
      await voice.start(
        onResult: (_) {},
        onError: (_) {},
        onListeningChanged: (_) {},
        localeId: 'en_IN',
      );

      await voice.stop();
      await voice.cancel();
      await voice.release();
      expect(primary.stopCalls, 1);
      expect(primary.cancelCalls, 1);
      expect(primary.releaseCalls, 1);
      expect(fallback.releaseCalls, 0);

      // Before initialization these are no-ops (release still best-effort).
      final freshPrimary = FakeSpeechEngine();
      final freshFallback = FakeSpeechEngine();
      final fresh = VoiceInput(
        primary: freshPrimary,
        fallback: freshFallback,
      );
      await fresh.stop();
      await fresh.cancel();
      expect(freshPrimary.stopCalls, 0);
      expect(freshPrimary.cancelCalls, 0);
    });

    test('chooseLocaleId swallows errors and follows the active engine',
        () async {
      final primary = FakeSpeechEngine()
        ..startErrorCode = 'model_unavailable'
        ..chooseLocaleError = StateError('locales failed');
      final fallback = FakeSpeechEngine()..localeToReturn = 'en_IN';
      final voice = VoiceInput(primary: primary, fallback: fallback);
      await voice.initialize();

      expect(await voice.chooseLocaleId('hi_IN'), isNull);
      expect(primary.lastPreferredLocale, 'hi_IN');

      await voice.start(
        onResult: (_) {},
        onError: (_) {},
        onListeningChanged: (_) {},
        localeId: 'en_IN',
      );
      expect(await voice.chooseLocaleId('hi_IN'), 'en_IN');
      expect(fallback.lastPreferredLocale, 'hi_IN');
    });

    test('messages cover all recognized error codes', () {
      final expected = <String, String>{
        'error_permission': 'Microphone permission is needed',
        'error_no_match': "Didn't catch that",
        'error_speech_timeout': "Didn't catch that",
        'error_network': 'could not reach its service',
        'error_network_timeout': 'could not reach its service',
        'error_server': 'could not reach its service',
        'error_server_disconnected': 'could not reach its service',
        'error_language_not_supported': 'speech language is not installed',
        'error_language_unavailable': 'speech language is not installed',
        'error_busy': 'Speech recognition is busy',
        'error_too_many_requests': 'busy right now',
        'error_audio': 'Could not use the microphone',
        'error_engine': 'On-device speech recognition did not work',
        'error_something_else': 'Voice input did not work',
      };
      expected.forEach((code, fragment) {
        expect(VoiceInput.messageForError(code), contains(fragment),
            reason: code);
      });
    });
  });
}
