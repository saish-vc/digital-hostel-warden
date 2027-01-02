import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:student_app/services/speech_engine.dart';
import 'package:student_app/services/tiny_asr_engine.dart';

const _channelName = TinyAsrEngine.channelName;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final binding =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  const codec = StandardMethodCodec();

  late MethodChannel channel;
  late List<MethodCall> calls;
  Future<Object?> Function(MethodCall call) handler = (_) async => null;
  late TinyAsrEngine engine;

  setUp(() {
    channel = const MethodChannel(_channelName);
    calls = <MethodCall>[];
    handler = (call) async {
      calls.add(call);
      switch (call.method) {
        case 'isAvailable':
          return true;
        case 'start':
        case 'stop':
        case 'cancel':
        case 'release':
          return null;
        default:
          return null;
      }
    };
    binding.setMockMethodCallHandler(channel, (call) => handler(call));
    engine = TinyAsrEngine(channel: channel);
  });

  tearDown(() {
    binding.setMockMethodCallHandler(channel, null);
  });

  Future<void> nativeCall(String method, [Object? arguments]) async {
    final data = codec.encodeMethodCall(MethodCall(method, arguments));
    await binding.handlePlatformMessage(_channelName, data, (_) {});
  }

  test('missing platform implementation reports unavailable and cleans up',
      () async {
    final isolated = TinyAsrEngine(
      channel: const MethodChannel('hostelguard/tiny_asr_missing'),
    );
    expect(await isolated.initialize(), isFalse);
    expect(isolated.isListening, isFalse);
  });

  test('maps locales to the two bundled packs', () async {
    expect(await engine.chooseLocaleId('hi_IN'), 'hi_IN');
    expect(await engine.chooseLocaleId('HI'), 'hi_IN');
    expect(await engine.chooseLocaleId('en_IN'), 'en_IN');
    expect(await engine.chooseLocaleId('mr_IN'), 'en_IN');
  });

  test('starts the selected language, streams partials, and finalizes on done',
      () async {
    expect(await engine.initialize(), isTrue);
    expect(calls.single.method, 'isAvailable');

    final results = <String>[];
    final errors = <String>[];
    final listening = <bool>[];
    final started = await engine.start(
      onResult: results.add,
      onError: errors.add,
      onListeningChanged: listening.add,
      localeId: 'hi_IN',
      fallbackLanguageCode: 'en',
    );
    expect(started, isTrue);
    expect(engine.isListening, isTrue);
    expect(listening, [true]);
    expect(calls.last.method, 'start');
    expect(calls.last.arguments, {'language': 'hi'});

    await nativeCall('onPartial', ' कल मेडिकल ');
    expect(results, ['कल मेडिकल']);
    expect(engine.isListening, isTrue);

    await nativeCall('onPartial', '   ');
    expect(results, ['कल मेडिकल']);

    final stopFuture = engine.stop();
    await Future<void>.delayed(Duration.zero);
    expect(calls.last.method, 'stop');

    await nativeCall('onDone', ' कल मेडिकल छुट्टी ');
    await stopFuture;
    expect(results, ['कल मेडिकल', 'कल मेडिकल छुट्टी']);
    expect(listening, [true, false]);
    expect(engine.isListening, isFalse);
    expect(errors, isEmpty);

    // Late events from a closed session are ignored.
    await nativeCall('onPartial', 'late');
    expect(results, ['कल मेडिकल', 'कल मेडिकल छुट्टी']);
  });

  test('stop resolves when done arrives with empty text', () async {
    await engine.initialize();
    final results = <String>[];
    final listening = <bool>[];
    await engine.start(
      onResult: results.add,
      onError: (_) {},
      onListeningChanged: listening.add,
      localeId: 'en_IN',
    );
    final stopFuture = engine.stop();
    await Future<void>.delayed(Duration.zero);
    await nativeCall('onDone', '   ');
    await stopFuture;
    expect(results, isEmpty);
    expect(listening, [true, false]);
    expect(engine.isListening, isFalse);
  });

  test('normalizes native error codes', () async {
    expect(
        TinyAsrEngine.normalizeError('permission_denied'), 'error_permission');
    expect(TinyAsrEngine.normalizeError('audio_error'), 'error_audio');
    expect(TinyAsrEngine.normalizeError('model_unavailable'), 'error_engine');
    expect(TinyAsrEngine.normalizeError('engine_error'), 'error_engine');
    expect(TinyAsrEngine.normalizeError('busy'), 'error_busy');
    expect(TinyAsrEngine.normalizeError('error_other'), 'error_other');

    await engine.initialize();
    final errors = <String>[];
    await engine.start(
      onResult: (_) {},
      onError: errors.add,
      onListeningChanged: (_) {},
      fallbackLanguageCode: 'en',
    );
    await nativeCall('onError', 'permission_denied');
    expect(errors, ['error_permission']);
    expect(engine.isListening, isFalse);
  });

  test('start failures surface as typed start exceptions', () async {
    handler = (call) async {
      calls.add(call);
      if (call.method == 'isAvailable') return true;
      if (call.method == 'start') {
        throw PlatformException(code: 'permission_denied');
      }
      return null;
    };
    await engine.initialize();
    await expectLater(
      engine.start(
        onResult: (_) {},
        onError: (_) {},
        onListeningChanged: (_) {},
        localeId: 'en_IN',
      ),
      throwsA(
        isA<SpeechEngineStartException>()
            .having((error) => error.code, 'code', 'permission_denied'),
      ),
    );
    expect(engine.isListening, isFalse);
  });

  test('cancelling a pending start is reported as cancelled', () async {
    Completer<Object?>? pendingStart;
    handler = (call) async {
      calls.add(call);
      if (call.method == 'isAvailable') return true;
      if (call.method == 'start') {
        pendingStart = Completer<Object?>();
        return pendingStart!.future;
      }
      if (call.method == 'cancel') {
        final pending = pendingStart;
        if (pending != null && !pending.isCompleted) {
          pending.completeError(PlatformException(code: 'cancelled'));
        }
        return null;
      }
      return null;
    };
    await engine.initialize();
    final startFuture = engine.start(
      onResult: (_) {},
      onError: (_) {},
      onListeningChanged: (_) {},
      localeId: 'en_IN',
    );
    await Future<void>.delayed(Duration.zero);
    final cancelFuture = engine.cancel();
    await expectLater(
      startFuture,
      throwsA(
        isA<SpeechEngineStartException>()
            .having((error) => error.code, 'code', 'cancelled'),
      ),
    );
    await cancelFuture;
    expect(calls.map((call) => call.method),
        containsAll(<String>['start', 'cancel']));
    expect(engine.isListening, isFalse);
  });

  test('cancel and release notify the native engine and ignore late events',
      () async {
    await engine.initialize();
    final results = <String>[];
    await engine.start(
      onResult: results.add,
      onError: (_) {},
      onListeningChanged: (_) {},
      localeId: 'en_IN',
    );
    await engine.cancel();
    expect(calls.last.method, 'cancel');
    expect(engine.isListening, isFalse);
    await nativeCall('onPartial', 'late');
    expect(results, isEmpty);

    final resultsAgain = <String>[];
    await engine.start(
      onResult: resultsAgain.add,
      onError: (_) {},
      onListeningChanged: (_) {},
      localeId: 'en_IN',
    );
    await engine.release();
    expect(calls.last.method, 'release');
    expect(engine.isListening, isFalse);
    await nativeCall('onDone', 'late final');
    expect(resultsAgain, isEmpty);

    // A released engine can load again on the next capture.
    await engine.start(
      onResult: resultsAgain.add,
      onError: (_) {},
      onListeningChanged: (_) {},
      localeId: 'en_IN',
    );
    expect(engine.isListening, isTrue);
  });

  test('availability timeout and platform failure report unavailable',
      () async {
    final timedOut = TinyAsrEngine(
      channel: channel,
      availabilityTimeout: const Duration(milliseconds: 30),
    );
    handler = (call) {
      calls.add(call);
      if (call.method == 'isAvailable') return Completer<Object?>().future;
      return Future<Object?>.value();
    };
    expect(await timedOut.initialize(), isFalse);
    expect(timedOut.isListening, isFalse);

    handler = (call) {
      calls.add(call);
      if (call.method == 'isAvailable') {
        throw PlatformException(code: 'unavailable');
      }
      return Future<Object?>.value();
    };
    expect(await timedOut.initialize(), isFalse);

    handler = (call) {
      calls.add(call);
      if (call.method == 'isAvailable') return Future<Object?>.value(false);
      return Future<Object?>.value();
    };
    expect(await timedOut.initialize(), isFalse);
  });

  test('chooses the right TinyASR language pack for every locale input',
      () async {
    await engine.initialize();
    final cases = <({String? localeId, String? fallback, String expected})>[
      (localeId: 'hi_IN', fallback: 'en', expected: 'hi'),
      (localeId: null, fallback: 'hi', expected: 'hi'),
      (localeId: 'HI-in', fallback: null, expected: 'hi'),
      (localeId: 'en_IN', fallback: 'hi', expected: 'en'),
      (localeId: 'mr_IN', fallback: null, expected: 'en'),
      (localeId: null, fallback: null, expected: 'en'),
    ];
    for (final item in cases) {
      final started = await engine.start(
        onResult: (_) {},
        onError: (_) {},
        onListeningChanged: (_) {},
        localeId: item.localeId,
        fallbackLanguageCode: item.fallback,
      );
      expect(started, isTrue);
      final startCall =
          calls.lastWhere((call) => call.method == 'start').arguments;
      expect(startCall, {'language': item.expected});
      await engine.cancel();
    }
  });

  test('maps every native start failure to a typed start exception', () async {
    PlatformException? startPlatformError;
    handler = (call) async {
      calls.add(call);
      if (call.method == 'isAvailable') return true;
      if (call.method == 'start' && startPlatformError != null) {
        throw startPlatformError;
      }
      return null;
    };
    await engine.initialize();
    final cases = <String, String>{
      'permission_denied': 'permission_denied',
      'audio_error': 'audio_error',
      'model_unavailable': 'model_unavailable',
      'engine_error': 'engine_error',
      'busy': 'busy',
      'cancelled': 'cancelled',
      '': 'engine_error',
    };
    for (final entry in cases.entries) {
      startPlatformError = PlatformException(code: entry.key);
      await expectLater(
        engine.start(
          onResult: (_) {},
          onError: (_) {},
          onListeningChanged: (_) {},
          localeId: 'en_IN',
        ),
        throwsA(
          isA<SpeechEngineStartException>()
              .having((error) => error.code, 'code', entry.value),
        ),
      );
      expect(engine.isListening, isFalse);
    }
  });

  test('start timeout cancels native work and allows a clean retry', () async {
    final fast = TinyAsrEngine(
      channel: channel,
      startTimeout: const Duration(milliseconds: 40),
    );
    var blockStart = true;
    handler = (call) async {
      calls.add(call);
      if (call.method == 'isAvailable') return true;
      if (call.method == 'start' && blockStart) {
        return Completer<Object?>().future;
      }
      return null;
    };
    await fast.initialize();
    await expectLater(
      fast.start(
        onResult: (_) {},
        onError: (_) {},
        onListeningChanged: (_) {},
        localeId: 'en_IN',
      ),
      throwsA(
        isA<SpeechEngineStartException>()
            .having((error) => error.code, 'code', 'engine_error'),
      ),
    );
    expect(fast.isListening, isFalse);
    expect(calls.map((call) => call.method), contains('cancel'));

    blockStart = false;
    final listening = <bool>[];
    final results = <String>[];
    expect(
      await fast.start(
        onResult: results.add,
        onError: (_) {},
        onListeningChanged: listening.add,
        localeId: 'en_IN',
      ),
      isTrue,
    );
    expect(fast.isListening, isTrue);
    expect(listening, [true]);
    await nativeCall('onPartial', 'recovered');
    expect(results, ['recovered']);
  });

  test('stop timeout aborts the capture and reports not listening', () async {
    final fast = TinyAsrEngine(
      channel: channel,
      stopTimeout: const Duration(milliseconds: 40),
    );
    await fast.initialize();
    final listening = <bool>[];
    await fast.start(
      onResult: (_) {},
      onError: (_) {},
      onListeningChanged: listening.add,
      localeId: 'en_IN',
    );
    await fast.stop();
    expect(fast.isListening, isFalse);
    expect(listening, [true, false]);
    expect(calls.map((call) => call.method), contains('cancel'));
    await nativeCall('onDone', 'too late');
    expect(fast.isListening, isFalse);
  });

  test('stop RPC failure cancels the native session instead of hanging',
      () async {
    handler = (call) async {
      calls.add(call);
      if (call.method == 'isAvailable') return true;
      if (call.method == 'stop') {
        throw PlatformException(code: 'stop_failed');
      }
      return null;
    };
    await engine.initialize();
    final listening = <bool>[];
    final errors = <String>[];
    await engine.start(
      onResult: (_) {},
      onError: errors.add,
      onListeningChanged: listening.add,
      localeId: 'en_IN',
    );
    await engine.stop();
    expect(engine.isListening, isFalse);
    expect(listening, [true, false]);
    expect(errors, isEmpty);
    expect(calls.map((call) => call.method), contains('cancel'));
  });

  test('starting again while active cancels the old session first', () async {
    await engine.initialize();
    final firstResults = <String>[];
    final secondResults = <String>[];
    final listening = <bool>[];

    await engine.start(
      onResult: firstResults.add,
      onError: (_) {},
      onListeningChanged: listening.add,
      localeId: 'en_IN',
    );
    await engine.start(
      onResult: secondResults.add,
      onError: (_) {},
      onListeningChanged: listening.add,
      localeId: 'hi_IN',
    );
    expect(listening, [true, true]);
    final methodSequence = calls.map((call) => call.method).toList();
    final lastCancel = methodSequence.lastIndexOf('cancel');
    final lastStart = methodSequence.lastIndexOf('start');
    expect(lastCancel, isNot(-1));
    expect(lastCancel, lessThan(lastStart));
    expect(calls[lastStart].arguments, {'language': 'hi'});

    // Native events have no session id, so any event still in flight is
    // delivered only to the new callbacks; the cancelled session's callbacks
    // are never called again.
    await nativeCall('onPartial', 'new words');
    expect(firstResults, isEmpty);
    expect(secondResults, ['new words']);
  });

  test('a new start cancels a start still waiting for permission', () async {
    Completer<Object?>? pendingStart;
    handler = (call) async {
      calls.add(call);
      if (call.method == 'isAvailable') return true;
      if (call.method == 'start') {
        if (pendingStart == null) {
          pendingStart = Completer<Object?>();
          return pendingStart!.future;
        }
        return null;
      }
      if (call.method == 'cancel') {
        if (pendingStart != null && !pendingStart!.isCompleted) {
          pendingStart!.completeError(PlatformException(code: 'cancelled'));
        }
        return null;
      }
      return null;
    };
    await engine.initialize();
    final first = engine.start(
      onResult: (_) {},
      onError: (_) {},
      onListeningChanged: (_) {},
      localeId: 'en_IN',
    );
    await Future<void>.delayed(Duration.zero);
    final second = engine.start(
      onResult: (_) {},
      onError: (_) {},
      onListeningChanged: (_) {},
      localeId: 'hi_IN',
    );
    await expectLater(
      first,
      throwsA(
        isA<SpeechEngineStartException>()
            .having((error) => error.code, 'code', 'cancelled'),
      ),
    );
    expect(await second, isTrue);
    expect(engine.isListening, isTrue);
    expect(calls.map((call) => call.method), contains('cancel'));
  });

  test('missing plugin during start reports model_unavailable and retries',
      () async {
    await engine.initialize();
    binding.setMockMethodCallHandler(channel, null);
    await expectLater(
      engine.start(
        onResult: (_) {},
        onError: (_) {},
        onListeningChanged: (_) {},
        localeId: 'en_IN',
      ),
      throwsA(
        isA<SpeechEngineStartException>()
            .having((error) => error.code, 'code', 'model_unavailable'),
      ),
    );
    expect(engine.isListening, isFalse);

    binding.setMockMethodCallHandler(channel, (call) => handler(call));
    expect(await engine.initialize(), isTrue);
    expect(
      await engine.start(
        onResult: (_) {},
        onError: (_) {},
        onListeningChanged: (_) {},
        localeId: 'en_IN',
      ),
      isTrue,
    );
  });

  test('handles empty and cancelled native events safely', () async {
    await engine.initialize();
    final results = <String>[];
    final errors = <String>[];
    final listening = <bool>[];

    // Events before a session has started are ignored.
    await nativeCall('onPartial', 'early');
    await nativeCall('onDone', 'early');
    await nativeCall('onError', 'audio_error');
    expect(results, isEmpty);
    expect(errors, isEmpty);
    expect(listening, isEmpty);

    await engine.start(
      onResult: results.add,
      onError: errors.add,
      onListeningChanged: listening.add,
      localeId: 'en_IN',
    );
    await nativeCall('onDone');
    expect(results, isEmpty);
    expect(listening, [true, false]);
    expect(engine.isListening, isFalse);

    await engine.start(
      onResult: results.add,
      onError: errors.add,
      onListeningChanged: listening.add,
      localeId: 'en_IN',
    );
    await nativeCall('onError', 'cancelled');
    expect(errors, isEmpty);
    expect(engine.isListening, isFalse);
    await nativeCall('onPartial', 'after cancel');
    expect(results, isEmpty);

    await engine.start(
      onResult: results.add,
      onError: errors.add,
      onListeningChanged: listening.add,
      localeId: 'en_IN',
    );
    await nativeCall('onError');
    expect(errors, ['error_engine']);
    expect(engine.isListening, isFalse);
  });

  test('idle cancel is a no-op and release is idempotent', () async {
    await engine.initialize();
    calls.clear();
    await engine.cancel();
    expect(calls, isEmpty);

    await engine.release();
    expect(calls.map((call) => call.method), ['release']);
    await engine.release();
    expect(calls.map((call) => call.method), ['release']);

    // Releasing an engine that never initialized does not touch the channel.
    final fresh = TinyAsrEngine(channel: channel);
    calls.clear();
    await fresh.release();
    expect(calls, isEmpty);
  });

  test('release failure or timeout still detaches and allows re-use', () async {
    var failRelease = true;
    handler = (call) async {
      calls.add(call);
      if (call.method == 'isAvailable') return true;
      if (call.method == 'release' && failRelease) {
        throw PlatformException(code: 'release_failed');
      }
      return null;
    };
    await engine.initialize();
    final results = <String>[];
    await engine.start(
      onResult: results.add,
      onError: (_) {},
      onListeningChanged: (_) {},
      localeId: 'en_IN',
    );
    await engine.release();
    expect(engine.isListening, isFalse);
    expect(calls.last.method, 'release');
    await nativeCall('onPartial', 'late after release');
    expect(results, isEmpty);

    failRelease = false;
    await engine.start(
      onResult: results.add,
      onError: (_) {},
      onListeningChanged: (_) {},
      localeId: 'en_IN',
    );
    expect(engine.isListening, isTrue);

    final hanging = TinyAsrEngine(
      channel: channel,
      availabilityTimeout: const Duration(milliseconds: 40),
    );
    handler = (call) async {
      calls.add(call);
      if (call.method == 'isAvailable') return true;
      if (call.method == 'release') return Completer<Object?>().future;
      return null;
    };
    await hanging.initialize();
    await hanging.start(
      onResult: (_) {},
      onError: (_) {},
      onListeningChanged: (_) {},
      localeId: 'en_IN',
    );
    await hanging.release();
    expect(hanging.isListening, isFalse);
  });

  test('cancel timeout still detaches and reports not listening', () async {
    final fast = TinyAsrEngine(
      channel: channel,
      availabilityTimeout: const Duration(milliseconds: 40),
    );
    handler = (call) async {
      calls.add(call);
      if (call.method == 'isAvailable') return true;
      if (call.method == 'cancel') return Completer<Object?>().future;
      return null;
    };
    await fast.initialize();
    await fast.start(
      onResult: (_) {},
      onError: (_) {},
      onListeningChanged: (_) {},
      localeId: 'en_IN',
    );
    await fast.cancel();
    expect(fast.isListening, isFalse);
    // A late native event after the timed-out cancel must be ignored.
    await nativeCall('onPartial', 'late');
    expect(
      await fast.start(
        onResult: (_) {},
        onError: (_) {},
        onListeningChanged: (_) {},
        localeId: 'en_IN',
      ),
      isTrue,
    );
  });
}
