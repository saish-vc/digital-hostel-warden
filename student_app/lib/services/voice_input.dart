import 'package:flutter/foundation.dart';
import 'package:speech_to_text/speech_to_text.dart';

import 'speech_engine.dart';
import 'tiny_asr_engine.dart';

/// Voice capture for the leave form.
///
/// The primary engine is on-device TinyASR (bundled English/Hindi models and
/// Voice Activity Detection). If TinyASR cannot start, the wrapper falls back
/// to the Android OS recognizer (`speech_to_text`). The backend's deterministic
/// parser turns the resulting transcript into a draft; there is no paid
/// speech/AI service in this path. Every failure resolves to a user message
/// and the manual form always remains usable.
class VoiceInput {
  VoiceInput({
    SpeechToText? speech,
    SpeechEngine? primary,
    SpeechEngine? fallback,
  }) : this._(
          primary ?? (speech == null ? TinyAsrEngine() : null),
          fallback ?? OsSpeechEngine(speech ?? SpeechToText()),
        );

  VoiceInput._(this._primary, this._fallback) : _engine = _primary ?? _fallback;

  final SpeechEngine? _primary;
  final SpeechEngine _fallback;
  SpeechEngine _engine;

  bool _initialized = false;
  bool _available = false;
  bool _primaryDisabled = false;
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

  bool get isListening => _initialized && _engine.isListening;

  static String backendLocaleFor(String? languageTagOrLocaleId) {
    final normalized = (languageTagOrLocaleId ?? '').toLowerCase();
    return normalized.startsWith('hi') ? 'hi-IN' : 'en-IN';
  }

  Future<bool> initialize() async {
    if (_initialized) return _available;
    if (!isSupported) return false;

    final primary = _primary;
    if (primary != null && !_primaryDisabled) {
      final ready = await _initializeEngine(primary);
      if (ready) {
        _engine = primary;
        _available = true;
        _initialized = true;
        return true;
      }
      // A missing library/asset will not appear within this VoiceInput's
      // lifetime; stay on the OS recognizer fallback.
      _primaryDisabled = true;
    }

    final ready = await _initializeEngine(_fallback);
    if (ready) {
      _engine = _fallback;
    }
    // Only cache success: a denied permission or a recognizer that was
    // temporarily unavailable can be retried from the sheet's "Try again".
    _available = ready;
    _initialized = ready;
    return ready;
  }

  Future<bool> _initializeEngine(SpeechEngine engine) async {
    try {
      return await engine.initialize();
    } catch (_) {
      // MissingPluginException in tests/desktop, or no recognizer installed.
      return false;
    }
  }

  /// Picks the on-device speech locale matching [preferredLocaleId] (e.g.
  /// `hi_IN`), falling back to the same language in any region, then null
  /// (which lets the OS use its default locale).
  Future<String?> chooseLocaleId(String preferredLocaleId) async {
    try {
      return await _engine.chooseLocaleId(preferredLocaleId);
    } catch (_) {
      // Locale discovery is best effort; the OS default still works.
      return null;
    }
  }

  Future<bool> start({
    required void Function(String transcript) onResult,
    required void Function(String message) onError,
    required void Function(bool listening) onListeningChanged,
    String? localeId,
    String? fallbackLanguageCode,
  }) async {
    if (!isSupported) {
      onError(
          'Voice input is available on Android only. Please fill the form manually.');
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
        await _engine.cancel();
      } catch (_) {
        // Ignore: a fresh start below will report any real problem.
      }
    }

    _onResult = onResult;
    _onError = onError;
    _onListeningChanged = onListeningChanged;
    _transcript = '';
    _backendLocale = backendLocaleFor(localeId ?? fallbackLanguageCode ?? 'en');

    final engine = _engine;
    try {
      return await engine.start(
        onResult: _handleResult,
        onError: _handleErrorCode,
        onListeningChanged: _handleListeningChanged,
        localeId: localeId,
        fallbackLanguageCode: fallbackLanguageCode,
      );
    } on SpeechEngineStartException catch (error) {
      final code = error.code;
      if (code == 'cancelled') return false;
      if (code == 'permission_denied') {
        _handleErrorCode('error_permission');
        return false;
      }
      if (identical(engine, _primary) && _canFallbackFromStart(code)) {
        return _startWithFallback(
          localeId: localeId,
          fallbackLanguageCode: fallbackLanguageCode,
        );
      }
      _handleErrorCode(_normalizeStartError(code));
      return false;
    } catch (_) {
      if (identical(engine, _primary)) {
        return _startWithFallback(
          localeId: localeId,
          fallbackLanguageCode: fallbackLanguageCode,
        );
      }
      _onListeningChanged?.call(false);
      onError('Could not start voice input. Please fill the form manually.');
      return false;
    }
  }

  Future<bool> _startWithFallback({
    String? localeId,
    String? fallbackLanguageCode,
  }) async {
    _primaryDisabled = true;
    _initialized = false;
    _available = false;

    // Drop any model/session the primary engine may have loaded before it
    // failed (for example after the microphone failed to start).
    final primary = _primary;
    if (primary != null) {
      try {
        await primary.release();
      } catch (_) {
        // Best effort; the fallback path below decides availability.
      }
    }

    final fallback = _fallback;
    final ready = await _initializeEngine(fallback);
    if (!ready) {
      _engine = fallback;
      _onListeningChanged?.call(false);
      _onError?.call(
        'Speech recognition is not available on this phone. '
        'Please fill the form manually.',
      );
      return false;
    }
    _engine = fallback;
    _initialized = true;
    _available = true;

    try {
      return await fallback.start(
        onResult: _handleResult,
        onError: _handleErrorCode,
        onListeningChanged: _handleListeningChanged,
        localeId: localeId,
        fallbackLanguageCode: fallbackLanguageCode,
      );
    } on SpeechEngineStartException catch (error) {
      if (error.code == 'cancelled') return false;
      if (error.code == 'permission_denied') {
        _handleErrorCode('error_permission');
        return false;
      }
      _handleErrorCode(_normalizeStartError(error.code));
      return false;
    } catch (_) {
      _onListeningChanged?.call(false);
      _onError
          ?.call('Could not start voice input. Please fill the form manually.');
      return false;
    }
  }

  Future<void> stop() async {
    if (!_initialized || !_available) return;
    try {
      await _engine.stop();
    } catch (_) {
      // Best effort; the sheet can still be dismissed.
    }
  }

  Future<void> cancel() async {
    if (!_initialized || !_available) return;
    try {
      await _engine.cancel();
    } catch (_) {
      // Best effort; nothing was written anywhere yet.
    }
  }

  /// Releases any engine resources (notably the TinyASR model) between sheets.
  Future<void> release() async {
    try {
      await _engine.release();
    } catch (_) {
      // Best effort; closing the sheet must never be blocked.
    }
  }

  void _handleResult(String transcript) {
    final words = transcript.trim();
    if (words.isEmpty) return;
    _transcript = words;
    _onResult?.call(words);
  }

  void _handleErrorCode(String code) {
    _onListeningChanged?.call(false);
    _onError?.call(messageForError(code));
  }

  void _handleListeningChanged(bool listening) {
    _onListeningChanged?.call(listening);
  }

  static bool _canFallbackFromStart(String code) {
    switch (code) {
      case 'model_unavailable':
      case 'engine_error':
      case 'audio_error':
      case 'start_failed':
        return true;
      default:
        return false;
    }
  }

  static String _normalizeStartError(String code) {
    switch (code) {
      case 'permission_denied':
        return 'error_permission';
      case 'audio_error':
        return 'error_audio';
      case 'model_unavailable':
      case 'engine_error':
        return 'error_engine';
      case 'busy':
        return 'error_busy';
      default:
        return code;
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
      case 'error_audio':
        return 'Could not use the microphone. Close other voice apps and try again, '
            'or type the form manually.';
      case 'error_engine':
        return 'On-device speech recognition did not work. '
            'Please fill the form manually or try again.';
      default:
        return 'Voice input did not work. Please fill the form manually.';
    }
  }
}
