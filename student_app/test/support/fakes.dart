import 'package:speech_to_text/speech_recognition_error.dart';
import 'package:speech_to_text/speech_recognition_result.dart';
import 'package:speech_to_text/speech_to_text.dart';

/// Controllable stand-in for the Android OS speech recognizer.
///
/// `SpeechToText` has a factory constructor, so this fake implements its
/// interface instead of extending it. Only the members [VoiceInput] uses are
/// implemented; [noSuchMethod] satisfies the rest of the plugin surface.
class FakeSpeechToText implements SpeechToText {
  bool available = true;
  Object? initializeError;
  Object? listenError;
  Object? stopError;
  Object? cancelError;
  Object? localesError;
  List<LocaleName> localeList = <LocaleName>[
    LocaleName('en_IN', 'English (India)'),
    LocaleName('hi_IN', 'Hindi (India)'),
  ];

  int initializeCalls = 0;
  int listenCalls = 0;
  int stopCalls = 0;
  int cancelCalls = 0;
  SpeechListenOptions? lastListenOptions;

  SpeechResultListener? resultListener;
  @override
  SpeechErrorListener? errorListener;
  @override
  SpeechStatusListener? statusListener;

  bool _listening = false;

  @override
  bool get isListening => _listening;

  @override
  Future<bool> initialize({
    SpeechErrorListener? onError,
    SpeechStatusListener? onStatus,
    dynamic debugLogging = false,
    Duration finalTimeout = SpeechToText.defaultFinalTimeout,
    List<SpeechConfigOption>? options,
  }) async {
    initializeCalls++;
    errorListener = onError;
    statusListener = onStatus;
    if (initializeError != null) throw initializeError!;
    return available;
  }

  @override
  Future<List<LocaleName>> locales() async {
    if (localesError != null) throw localesError!;
    return localeList;
  }

  @override
  Future<dynamic> listen({
    SpeechResultListener? onResult,
    Duration? listenFor,
    Duration? pauseFor,
    String? localeId,
    SpeechSoundLevelChange? onSoundLevelChange,
    dynamic cancelOnError = false,
    dynamic partialResults = true,
    dynamic onDevice = false,
    ListenMode listenMode = ListenMode.confirmation,
    dynamic sampleRate = 0,
    SpeechListenOptions? listenOptions,
  }) async {
    listenCalls++;
    if (listenError != null) throw listenError!;
    resultListener = onResult;
    lastListenOptions = listenOptions;
    _listening = true;
  }

  @override
  Future<void> stop() async {
    stopCalls++;
    _listening = false;
    if (stopError != null) throw stopError!;
  }

  @override
  Future<void> cancel() async {
    cancelCalls++;
    _listening = false;
    if (cancelError != null) throw cancelError!;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) {
    throw UnimplementedError('FakeSpeechToText.${invocation.memberName}');
  }

  void setListening(bool value) {
    _listening = value;
  }

  void emitWords(String words, {ResultType type = ResultType.finalResult}) {
    resultListener?.call(
      SpeechRecognitionResult.init(
        <SpeechRecognitionWords>[SpeechRecognitionWords(words, null, 0.9)],
        type,
      ),
    );
  }

  void emitError(String errorMsg, {bool permanent = false}) {
    errorListener?.call(SpeechRecognitionError(errorMsg, permanent));
  }

  void emitStatus(String status) {
    statusListener?.call(status);
  }
}
