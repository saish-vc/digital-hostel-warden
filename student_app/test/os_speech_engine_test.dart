import 'package:flutter_test/flutter_test.dart';
import 'package:speech_to_text/speech_recognition_result.dart';
import 'package:speech_to_text/speech_to_text.dart';
import 'package:student_app/services/speech_engine.dart';

import 'support/fakes.dart';

void main() {
  group('OsSpeechEngine', () {
    late FakeSpeechToText speech;
    late OsSpeechEngine engine;

    setUp(() {
      speech = FakeSpeechToText();
      engine = OsSpeechEngine(speech);
    });

    test('initializes once and retries after an unavailable result', () async {
      expect(await engine.initialize(), isTrue);
      expect(await engine.initialize(), isTrue);
      expect(speech.initializeCalls, 1);

      final retrySpeech = FakeSpeechToText()..available = false;
      final retry = OsSpeechEngine(retrySpeech);
      expect(await retry.initialize(), isFalse);
      expect(await retry.initialize(), isFalse);
      expect(retrySpeech.initializeCalls, 2);

      retrySpeech.available = true;
      expect(await retry.initialize(), isTrue);
      expect(retrySpeech.initializeCalls, 3);
    });

    test('initialize propagates plugin errors without caching success',
        () async {
      speech.initializeError = StateError('plugin missing');
      await expectLater(engine.initialize(), throwsStateError);
      speech.initializeError = null;
      expect(await engine.initialize(), isTrue);
    });

    test('chooseLocaleId picks exact, language-region, then null', () async {
      expect(await engine.chooseLocaleId('hi_IN'), 'hi_IN');
      expect(await engine.chooseLocaleId('en-IN'), 'en_IN');
      expect(await engine.chooseLocaleId('HI_IN'), 'hi_IN');

      speech.localeList = <LocaleName>[
        LocaleName('en_GB', 'English (UK)'),
        LocaleName('mr_IN', 'Marathi'),
      ];
      expect(await engine.chooseLocaleId('en_IN'), 'en_GB');
      expect(await engine.chooseLocaleId('mr_IN'), 'mr_IN');
      expect(await engine.chooseLocaleId('ta_IN'), isNull);
      expect(await engine.chooseLocaleId(''), isNull);
      expect(await engine.chooseLocaleId('  HI  '), isNull);

      speech.localesError = StateError('locales failed');
      expect(await engine.chooseLocaleId('en_IN'), isNull);
    });

    test('start configures dictation options and forwards results', () async {
      await engine.initialize();
      final results = <String>[];
      final errors = <String>[];
      final listening = <bool>[];

      expect(
        await engine.start(
          onResult: results.add,
          onError: errors.add,
          onListeningChanged: listening.add,
          localeId: 'hi_IN',
          fallbackLanguageCode: 'en',
        ),
        isTrue,
      );
      expect(engine.isListening, isTrue);
      expect(speech.lastListenOptions!.localeId, 'hi_IN');
      expect(speech.lastListenOptions!.partialResults, isTrue);
      expect(speech.lastListenOptions!.cancelOnError, isTrue);
      expect(speech.lastListenOptions!.listenMode, ListenMode.dictation);
      expect(speech.lastListenOptions!.pauseFor, const Duration(seconds: 4));
      expect(speech.lastListenOptions!.listenFor, const Duration(seconds: 45));

      speech.emitWords('  medical leave  ', type: ResultType.partial);
      speech.emitWords('medical leave', type: ResultType.finalResult);
      speech.emitWords('   ');
      expect(results, ['medical leave', 'medical leave']);

      speech.emitError('error_permission');
      expect(errors, ['error_permission']);

      speech.emitStatus(SpeechToText.listeningStatus);
      speech.emitStatus(SpeechToText.doneStatus);
      speech.emitStatus(SpeechToText.notListeningStatus);
      speech.emitStatus('ready');
      expect(listening, [true, false, false]);
    });

    test('start propagates listen failures', () async {
      await engine.initialize();
      speech.listenError = StateError('listen failed');
      await expectLater(
        engine.start(
          onResult: (_) {},
          onError: (_) {},
          onListeningChanged: (_) {},
          localeId: 'en_IN',
        ),
        throwsStateError,
      );
      expect(engine.isListening, isFalse);
    });

    test('stop and cancel only call the plugin while listening', () async {
      await engine.initialize();
      await engine.stop();
      await engine.cancel();
      expect(speech.stopCalls, 0);
      expect(speech.cancelCalls, 0);

      await engine.start(
        onResult: (_) {},
        onError: (_) {},
        onListeningChanged: (_) {},
        localeId: 'en_IN',
      );
      expect(engine.isListening, isTrue);
      await engine.stop();
      expect(speech.stopCalls, 1);
      expect(engine.isListening, isFalse);
      await engine.stop();
      expect(speech.stopCalls, 1);

      await engine.start(
        onResult: (_) {},
        onError: (_) {},
        onListeningChanged: (_) {},
        localeId: 'en_IN',
      );
      await engine.cancel();
      expect(speech.cancelCalls, 1);
      expect(engine.isListening, isFalse);
      await engine.release();
    });
  });
}
