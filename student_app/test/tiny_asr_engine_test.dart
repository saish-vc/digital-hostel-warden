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
}
