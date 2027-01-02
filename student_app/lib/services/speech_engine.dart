import 'package:speech_to_text/speech_recognition_error.dart';
import 'package:speech_to_text/speech_recognition_result.dart';
import 'package:speech_to_text/speech_to_text.dart';

/// A speech-to-text backend used by [VoiceInput].
///
/// The production app prefers [TinyAsrEngine] (on-device, bundled models) and
/// keeps [OsSpeechEngine] as the fallback when TinyASR cannot run.
abstract class SpeechEngine {
  Future<bool> initialize();

  Future<String?> chooseLocaleId(String preferredLocaleId);

  /// Starts one dictation session.
  ///
  /// Implementations throw [SpeechEngineStartException] when the session could
  /// not be started. Errors after a successful start are delivered through
  /// [onError] with a normalized error code.
  Future<bool> start({
    required void Function(String transcript) onResult,
    required void Function(String errorCode) onError,
    required void Function(bool listening) onListeningChanged,
    String? localeId,
    String? fallbackLanguageCode,
  });

  Future<void> stop();

  Future<void> cancel();

  /// Releases any loaded model or session resources held between captures.
  Future<void> release();

  bool get isListening;
}

class SpeechEngineStartException implements Exception {
  const SpeechEngineStartException(this.code);

  final String code;

  @override
  String toString() => 'SpeechEngineStartException($code)';
}

/// Android OS speech recognizer (`speech_to_text`) used as the fallback path.
class OsSpeechEngine implements SpeechEngine {
  OsSpeechEngine(this._speech);

  final SpeechToText _speech;

  bool _initialized = false;
  void Function(String transcript)? _onResult;
  void Function(String errorCode)? _onError;
  void Function(bool listening)? _onListeningChanged;

  @override
  bool get isListening => _speech.isListening;

  @override
  Future<bool> initialize() async {
    if (_initialized) return true;
    final available = await _speech.initialize(
      onError: _handleError,
      onStatus: _handleStatus,
    );
    _initialized = available;
    return available;
  }

  @override
  Future<String?> chooseLocaleId(String preferredLocaleId) async {
    try {
      final locales = await _speech.locales();
      for (final locale in locales) {
        if (locale.localeId == preferredLocaleId) return locale.localeId;
      }
      final language =
          preferredLocaleId.split(RegExp('[-_]')).first.toLowerCase();
      if (language.isEmpty) return null;
      for (final locale in locales) {
        final id = locale.localeId.toLowerCase();
        if (id == language ||
            id.startsWith('${language}_') ||
            id.startsWith('$language-')) {
          return locale.localeId;
        }
      }
    } catch (_) {
      // Locale discovery is best effort; the OS default still works.
    }
    return null;
  }

  @override
  Future<bool> start({
    required void Function(String transcript) onResult,
    required void Function(String errorCode) onError,
    required void Function(bool listening) onListeningChanged,
    String? localeId,
    String? fallbackLanguageCode,
  }) async {
    _onResult = onResult;
    _onError = onError;
    _onListeningChanged = onListeningChanged;
    await _speech.listen(
      onResult: _handleResult,
      listenOptions: SpeechListenOptions(
        localeId: localeId,
        partialResults: true,
        cancelOnError: true,
        listenMode: ListenMode.dictation,
        pauseFor: const Duration(seconds: 4),
        listenFor: const Duration(seconds: 45),
      ),
    );
    return true;
  }

  @override
  Future<void> stop() async {
    if (_speech.isListening) await _speech.stop();
  }

  @override
  Future<void> cancel() async {
    if (_speech.isListening) await _speech.cancel();
  }

  @override
  Future<void> release() async {
    // The OS recognizer owns no app model to unload.
  }

  void _handleResult(SpeechRecognitionResult result) {
    final words = result.recognizedWords.trim();
    if (words.isEmpty) return;
    _onResult?.call(words);
  }

  void _handleError(SpeechRecognitionError error) {
    _onError?.call(error.errorMsg);
  }

  void _handleStatus(String status) {
    if (status == SpeechToText.listeningStatus) {
      _onListeningChanged?.call(true);
    } else if (status == SpeechToText.doneStatus ||
        status == SpeechToText.notListeningStatus) {
      _onListeningChanged?.call(false);
    }
  }
}
