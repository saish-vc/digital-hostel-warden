import 'package:flutter/foundation.dart';
import 'package:speech_to_text/speech_recognition_error.dart';
import 'package:speech_to_text/speech_recognition_result.dart';
import 'package:speech_to_text/speech_to_text.dart';

/// Thin wrapper around the Android OS speech recognizer (`speech_to_text`).
///
/// The phone's system STT produces a transcript; the backend's deterministic
/// parser turns it into a draft. There is no paid speech/AI service here.
/// Every failure path (no service, missing permission, no speech, offline,
/// unsupported language) resolves to a user message; the manual form is
/// always left usable underneath.
class VoiceInput {
  VoiceInput({SpeechToText? speech}) : _speech = speech ?? SpeechToText();

  final SpeechToText _speech;

  bool _initialized = false;
  bool _available = false;
  String? _backendLocale;

  void Function(String transcript)? _onResult;
  void Function(String message)? _onError;
  void Function(bool listening)? _onListeningChanged;
  String _transcript = '';

  /// Voice capture is an Android-only feature in this release.
  static bool get isSupported =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.android;

  /// Locale sent to `POST /ai/leave-draft` (the transcript is not translated
  /// by the client; the backend parser accepts English + basic Hindi/Hinglish).
  String get backendLocale => _backendLocale ?? 'en-IN';

  String get transcript => _transcript;

  bool get isListening => _initialized && _speech.isListening;

  static String backendLocaleFor(String? languageTagOrLocaleId) {
    final normalized = (languageTagOrLocaleId ?? '').toLowerCase();
    return normalized.startsWith('hi') ? 'hi-IN' : 'en-IN';
  }

  Future<bool> initialize() async {
    if (_initialized) return _available;
    if (!isSupported) return false;

    try {
      _available = await _speech.initialize(
        onError: _handleError,
        onStatus: _handleStatus,
      );
      // Only cache success: a denied permission or a recognizer that was
      // temporarily unavailable can be retried from the sheet's "Try again".
      _initialized = _available;
    } catch (_) {
      // MissingPluginException in tests/desktop, or no recognizer installed.
      _available = false;
      _initialized = false;
    }
    return _available;
  }

  /// Picks the on-device speech locale matching [preferredLocaleId] (e.g.
  /// `hi_IN`), falling back to the same language in any region, then null
  /// (which lets the OS use its default locale).
  Future<String?> chooseLocaleId(String preferredLocaleId) async {
    try {
      final locales = await _speech.locales();
      for (final locale in locales) {
        if (locale.localeId == preferredLocaleId) return locale.localeId;
      }
      final language = preferredLocaleId.split(RegExp('[-_]')).first.toLowerCase();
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

  Future<bool> start({
    required void Function(String transcript) onResult,
    required void Function(String message) onError,
    required void Function(bool listening) onListeningChanged,
    String? localeId,
    String? fallbackLanguageCode,
  }) async {
    if (!isSupported) {
      onError('Voice input is available on Android only. Please fill the form manually.');
      return false;
    }

    final ready = await initialize();
    if (!ready) {
      onError(
        'Speech recognition is not available on this phone. '
        'Please fill the form manually.',
      );
      return false;
    }

    if (isListening) {
      try {
        await _speech.cancel();
      } catch (_) {
        // Ignore: a fresh listen() below will report any real problem.
      }
    }

    _onResult = onResult;
    _onError = onError;
    _onListeningChanged = onListeningChanged;
    _transcript = '';
    _backendLocale = backendLocaleFor(localeId ?? fallbackLanguageCode ?? 'en');

    try {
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
    } catch (_) {
      onError('Could not start voice input. Please fill the form manually.');
      return false;
    }
  }

  Future<void> stop() async {
    if (!_initialized || !_available) return;
    try {
      if (_speech.isListening) await _speech.stop();
    } catch (_) {
      // Best effort; the sheet can still be dismissed.
    }
  }

  Future<void> cancel() async {
    if (!_initialized || !_available) return;
    try {
      if (_speech.isListening) await _speech.cancel();
    } catch (_) {
      // Best effort; nothing was written anywhere yet.
    }
  }

  void _handleResult(SpeechRecognitionResult result) {
    final words = result.recognizedWords.trim();
    if (words.isEmpty) return;
    _transcript = words;
    _onResult?.call(words);
  }

  void _handleError(SpeechRecognitionError error) {
    _onListeningChanged?.call(false);
    _onError?.call(messageForError(error.errorMsg));
  }

  void _handleStatus(String status) {
    if (status == SpeechToText.listeningStatus) {
      _onListeningChanged?.call(true);
    } else if (status == SpeechToText.doneStatus ||
        status == SpeechToText.notListeningStatus) {
      _onListeningChanged?.call(false);
    }
  }

  static String messageForError(String errorMsg) {
    switch (errorMsg) {
      case 'error_permission':
        return 'Microphone permission is needed for voice input. '
            'You can still type the form below.';
      case 'error_no_match':
      case 'error_speech_timeout':
        return "Didn't catch that. Tap Try again, or type the form below.";
      case 'error_network':
      case 'error_network_timeout':
      case 'error_server':
      case 'error_server_disconnected':
        return 'Speech recognition could not reach its service. '
            'You can type the form manually.';
      case 'error_language_not_supported':
      case 'error_language_unavailable':
        return 'Your phone\'s speech language is not installed. '
            'Please type the form manually.';
      case 'error_busy':
        return 'Speech recognition is busy. Close other voice apps and try again.';
      case 'error_too_many_requests':
        return 'Speech recognition is busy right now. Please type the form.';
      default:
        return 'Voice input did not work. Please fill the form manually.';
    }
  }
}
