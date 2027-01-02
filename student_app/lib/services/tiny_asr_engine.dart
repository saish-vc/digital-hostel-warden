import 'dart:async';

import 'package:flutter/services.dart';

import 'speech_engine.dart';

/// On-device TinyASR speech recognizer backed by the Android method channel.
///
/// Audio is captured and decoded only on the phone. Transcript partials and
/// the final text arrive as method calls on the same channel; nothing is sent
/// over the network by this class.
class TinyAsrEngine implements SpeechEngine {
  TinyAsrEngine({
    MethodChannel? channel,
    Duration startTimeout = const Duration(seconds: 20),
    Duration stopTimeout = const Duration(seconds: 12),
    Duration availabilityTimeout = const Duration(seconds: 5),
  })  : _channel = channel ?? const MethodChannel(channelName),
        _startTimeout = startTimeout,
        _stopTimeout = stopTimeout,
        _availabilityTimeout = availabilityTimeout;

  static const String channelName = 'hostelguard/tiny_asr';

  final MethodChannel _channel;
  final Duration _startTimeout;
  final Duration _stopTimeout;
  final Duration _availabilityTimeout;

  bool _handlerInstalled = false;
  bool _active = false;
  bool _listening = false;
  bool _cancelRequested = false;
  int _generation = 0;
  Completer<void>? _stopCompleter;

  void Function(String transcript)? _onResult;
  void Function(String errorCode)? _onError;
  void Function(bool listening)? _onListeningChanged;

  @override
  bool get isListening => _listening;

  @override
  Future<bool> initialize() async {
    _ensureHandler();
    try {
      final available = await _channel
              .invokeMethod<bool>('isAvailable')
              .timeout(_availabilityTimeout) ??
          false;
      if (!available) {
        _detachHandler();
      }
      return available;
    } on MissingPluginException {
      _detachHandler();
      return false;
    } catch (_) {
      _detachHandler();
      return false;
    }
  }

  @override
  Future<String?> chooseLocaleId(String preferredLocaleId) async {
    final normalized = preferredLocaleId.trim().toLowerCase();
    return normalized.startsWith('hi') ? 'hi_IN' : 'en_IN';
  }

  @override
  Future<bool> start({
    required void Function(String transcript) onResult,
    required void Function(String errorCode) onError,
    required void Function(bool listening) onListeningChanged,
    String? localeId,
    String? fallbackLanguageCode,
  }) async {
    final gen = ++_generation;

    // Starting a new capture replaces any previous one, including a start that
    // is still waiting for the microphone permission result. Tell the native
    // side to cancel it and drop its callbacks before attaching the new ones.
    if (_active) {
      _completeStop();
      _stopCompleter = null;
      _clearCallbacks();
      _active = false;
      _listening = false;
      try {
        await _channel.invokeMethod<void>('cancel');
      } catch (_) {
        // Native start below will replace/cancel the old session as well.
      }
    }
    if (gen != _generation) {
      throw const SpeechEngineStartException('cancelled');
    }

    _ensureHandler();
    _cancelRequested = false;
    _active = true;
    _listening = false;
    _completeStop();
    _stopCompleter = null;
    _onResult = onResult;
    _onError = onError;
    _onListeningChanged = onListeningChanged;

    final language = _languageFor(localeId, fallbackLanguageCode);
    try {
      await _channel.invokeMethod<void>('start', <String, Object>{
        'language': language,
      }).timeout(_startTimeout);
    } on TimeoutException {
      if (gen == _generation) {
        _generation++;
        _resetSession();
        try {
          await _channel.invokeMethod<void>('cancel');
        } catch (_) {
          // The fallback engine will take over; native cleanup is best effort.
        }
      }
      throw const SpeechEngineStartException('engine_error');
    } on PlatformException catch (error) {
      if (gen != _generation) {
        throw const SpeechEngineStartException('cancelled');
      }
      _resetSession();
      final code = error.code.isEmpty ? 'engine_error' : error.code;
      if (code == 'cancelled' || _cancelRequested) {
        throw const SpeechEngineStartException('cancelled');
      }
      throw SpeechEngineStartException(code);
    } on MissingPluginException {
      if (gen == _generation) {
        _resetSession();
        _detachHandler();
      }
      throw const SpeechEngineStartException('model_unavailable');
    } catch (_) {
      if (gen == _generation) _resetSession();
      throw const SpeechEngineStartException('engine_error');
    }

    if (gen != _generation || !_active || _cancelRequested) {
      throw const SpeechEngineStartException('cancelled');
    }
    _listening = true;
    _onListeningChanged?.call(true);
    return true;
  }

  @override
  Future<void> stop() async {
    if (!_active || !_listening) return;
    final completer = _stopCompleter ??= Completer<void>();
    try {
      await _channel.invokeMethod<void>('stop').timeout(_availabilityTimeout);
    } catch (_) {
      await _abortStop();
      return;
    }
    if (!_active || completer.isCompleted) return;
    try {
      // Wait for the final text so the sheet can offer the final transcript,
      // not just the last partial. Never hang if the event is lost.
      await completer.future.timeout(_stopTimeout);
    } on TimeoutException {
      // Stop waiting and make sure the native capture is released; the sheet
      // keeps any partial text it already showed.
      await _abortStop();
    }
  }

  Future<void> _abortStop() async {
    final onListeningChanged = _onListeningChanged;
    await cancel();
    onListeningChanged?.call(false);
  }

  @override
  Future<void> cancel() async {
    final wasActive = _active;
    _cancelRequested = true;
    _generation++;
    _active = false;
    _listening = false;
    _completeStop();
    _stopCompleter = null;
    _clearCallbacks();
    if (!wasActive || !_handlerInstalled) return;
    try {
      await _channel.invokeMethod<void>('cancel').timeout(_availabilityTimeout);
    } catch (_) {
      // Best effort; the session is already ignored on the Dart side and the
      // timeout guarantees closing the sheet can never hang.
    }
  }

  @override
  Future<void> release() async {
    _cancelRequested = true;
    _generation++;
    _active = false;
    _listening = false;
    _completeStop();
    _stopCompleter = null;
    _clearCallbacks();
    if (!_handlerInstalled) return;
    try {
      await _channel
          .invokeMethod<void>('release')
          .timeout(_availabilityTimeout);
    } catch (_) {
      // Best effort; unloading the model must never block closing the sheet.
    } finally {
      _detachHandler();
    }
  }

  Future<dynamic> _handleNativeCall(MethodCall call) async {
    if (!_active) return null;
    switch (call.method) {
      case 'onPartial':
        final text = ((call.arguments as String?) ?? '').trim();
        if (text.isNotEmpty) {
          _onResult?.call(text);
        }
        break;
      case 'onDone':
        final text = ((call.arguments as String?) ?? '').trim();
        final onResult = _onResult;
        final onListeningChanged = _onListeningChanged;
        _active = false;
        _listening = false;
        _completeStop();
        if (text.isNotEmpty) {
          onResult?.call(text);
        }
        onListeningChanged?.call(false);
        _clearCallbacks();
        break;
      case 'onError':
        final raw = (call.arguments as String?) ?? 'engine_error';
        if (raw == 'cancelled') {
          _active = false;
          _listening = false;
          _completeStop();
          _clearCallbacks();
          break;
        }
        final onError = _onError;
        _active = false;
        _listening = false;
        _completeStop();
        onError?.call(normalizeError(raw));
        _clearCallbacks();
        break;
    }
    return null;
  }

  void _resetSession() {
    _active = false;
    _listening = false;
    _completeStop();
    _stopCompleter = null;
    _clearCallbacks();
  }

  void _completeStop() {
    final completer = _stopCompleter;
    if (completer != null && !completer.isCompleted) {
      completer.complete();
    }
  }

  void _clearCallbacks() {
    _onResult = null;
    _onError = null;
    _onListeningChanged = null;
  }

  void _ensureHandler() {
    if (_handlerInstalled) return;
    _channel.setMethodCallHandler(_handleNativeCall);
    _handlerInstalled = true;
  }

  void _detachHandler() {
    if (!_handlerInstalled) return;
    _channel.setMethodCallHandler(null);
    _handlerInstalled = false;
  }

  static String _languageFor(
    String? localeId,
    String? fallbackLanguageCode,
  ) {
    final tag = (localeId ?? fallbackLanguageCode ?? 'en').toLowerCase();
    return tag.startsWith('hi') ? 'hi' : 'en';
  }

  static String normalizeError(String code) {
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
}
