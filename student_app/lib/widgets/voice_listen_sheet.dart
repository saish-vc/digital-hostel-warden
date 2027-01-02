import 'dart:async';

import 'package:flutter/material.dart';

import '../services/voice_input.dart';

/// Modal sheet that captures one spoken utterance using the on-device TinyASR
/// engine (with Android OS speech recognition as fallback) and returns the
/// transcript string (or null when cancelled).
///
/// Audio is processed only on the phone. The transcript stays on this screen
/// until the caller sends it to the backend draft endpoint. Nothing is saved or
/// submitted from here.
class VoiceListenSheet extends StatefulWidget {
  const VoiceListenSheet({super.key, required this.voice});

  final VoiceInput voice;

  @override
  State<VoiceListenSheet> createState() => _VoiceListenSheetState();
}

class _VoiceListenSheetState extends State<VoiceListenSheet> {
  String _transcript = '';
  String? _error;
  bool _starting = true;
  bool _listening = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _start();
    });
  }

  @override
  void dispose() {
    final voice = widget.voice;
    unawaited(_closeVoice(voice));
    super.dispose();
  }

  Future<void> _closeVoice(VoiceInput voice) async {
    await voice.cancel();
    await voice.release();
  }

  Future<void> _start() async {
    setState(() {
      _starting = true;
      _error = null;
      _transcript = '';
      _listening = false;
    });

    final deviceLocale = WidgetsBinding.instance.platformDispatcher.locale;
    final preferred = deviceLocale.languageCode == 'hi' ? 'hi_IN' : 'en_IN';
    final ready = await widget.voice.initialize();
    if (!mounted) return;
    if (!ready) {
      setState(() {
        _starting = false;
        _listening = false;
        _error = 'Speech recognition is not available on this phone. '
            'Please fill the form manually.';
      });
      return;
    }
    final speechLocale = await widget.voice.chooseLocaleId(preferred);
    if (!mounted) return;

    final started = await widget.voice.start(
      onResult: (text) {
        if (!mounted) return;
        setState(() {
          _transcript = text;
          _error = null;
        });
      },
      onError: (message) {
        if (!mounted) return;
        setState(() {
          _starting = false;
          _listening = false;
          if (_transcript.trim().isEmpty) {
            _error = message;
          }
        });
      },
      onListeningChanged: (listening) {
        if (!mounted) return;
        setState(() {
          _starting = false;
          _listening = listening;
        });
      },
      localeId: speechLocale,
      fallbackLanguageCode: deviceLocale.languageCode,
    );

    if (!mounted) return;
    setState(() {
      _starting = false;
      if (started) _listening = true;
    });
  }

  Future<void> _finishSpeaking() async {
    await widget.voice.stop();
    if (!mounted) return;
    setState(() {
      _listening = false;
      if (_transcript.trim().isEmpty) {
        _error = "Didn't catch anything. Tap Try again, or cancel and type the form.";
      }
    });
  }

  void _useDraft() {
    final text = _transcript.trim();
    if (text.isEmpty) return;
    Navigator.of(context).pop(text);
  }

  @override
  Widget build(BuildContext context) {
    final bottomInset = MediaQuery.of(context).viewInsets.bottom;
    final hasTranscript = _transcript.trim().isNotEmpty;
    final busy = _starting || _listening;

    return SafeArea(
      top: false,
      child: Padding(
        padding: EdgeInsets.fromLTRB(20, 12, 20, 20 + bottomInset),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Center(
              child: Container(
                width: 40,
                height: 4,
                decoration: BoxDecoration(
                  color: Colors.white24,
                  borderRadius: BorderRadius.circular(999),
                ),
              ),
            ),
            const SizedBox(height: 18),
            Row(
              children: [
                Icon(
                  busy ? Icons.mic : Icons.graphic_eq,
                  color: busy ? Colors.redAccent : Colors.white54,
                ),
                const SizedBox(width: 10),
                const Expanded(
                  child: Text(
                    'Speak your leave',
                    style: TextStyle(
                      color: Colors.white,
                      fontSize: 18,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
            const Text(
              'Try: “Medical leave tomorrow from 9 am to 6 pm, '
              'going home to Pune, fever.”',
              style: TextStyle(color: Colors.white54, fontSize: 12),
            ),
            const SizedBox(height: 16),
            Container(
              constraints: const BoxConstraints(minHeight: 110),
              padding: const EdgeInsets.all(14),
              decoration: BoxDecoration(
                color: const Color(0xFF0B1120),
                borderRadius: BorderRadius.circular(14),
                border: Border.all(
                  color: busy
                      ? Colors.redAccent.withValues(alpha: 0.6)
                      : const Color(0xFF1F2937),
                ),
              ),
              child: Align(
                alignment: Alignment.topLeft,
                child: Text(
                  hasTranscript ? _transcript : 'Your words will appear here…',
                  style: TextStyle(
                    color: hasTranscript ? Colors.white : Colors.white38,
                    fontSize: 15,
                    height: 1.4,
                  ),
                ),
              ),
            ),
            if (_error != null) ...[
              const SizedBox(height: 12),
              Text(
                _error!,
                style: const TextStyle(color: Colors.amber, fontSize: 13),
              ),
            ],
            const SizedBox(height: 16),
            Row(
              children: [
                TextButton(
                  onPressed: () => Navigator.of(context).pop(),
                  style: TextButton.styleFrom(foregroundColor: Colors.white70),
                  child: const Text('Cancel'),
                ),
                const Spacer(),
                if (!busy && hasTranscript)
                  TextButton(
                    onPressed: _start,
                    style: TextButton.styleFrom(foregroundColor: Colors.white70),
                    child: const Text('Try again'),
                  ),
                if (busy)
                  FilledButton.icon(
                    onPressed: _starting ? null : _finishSpeaking,
                    style: FilledButton.styleFrom(
                      backgroundColor: Colors.red.shade700,
                      foregroundColor: Colors.white,
                    ),
                    icon: const Icon(Icons.stop),
                    label: Text(_starting ? 'Starting…' : 'Done'),
                  )
                else if (hasTranscript)
                  FilledButton.icon(
                    onPressed: _useDraft,
                    style: FilledButton.styleFrom(
                      backgroundColor: Colors.teal.shade700,
                      foregroundColor: Colors.white,
                    ),
                    icon: const Icon(Icons.check),
                    label: const Text('Use this draft'),
                  )
                else
                  FilledButton.icon(
                    onPressed: _start,
                    style: FilledButton.styleFrom(
                      backgroundColor: Colors.red.shade700,
                      foregroundColor: Colors.white,
                    ),
                    icon: const Icon(Icons.mic),
                    label: const Text('Try again'),
                  ),
              ],
            ),
            const SizedBox(height: 10),
            const Text(
              'Audio stays on this phone. Only your words are sent to fill the '
              'form. Nothing is submitted until you review it and tap Submit.',
              style: TextStyle(color: Colors.white38, fontSize: 11),
            ),
          ],
        ),
      ),
    );
  }
}
