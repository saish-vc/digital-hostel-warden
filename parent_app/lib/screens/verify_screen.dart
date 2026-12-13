import 'package:flutter/material.dart';

import '../services/api.dart';
import 'home_screen.dart';

class VerifyScreen extends StatefulWidget {
  const VerifyScreen({super.key, required this.email, this.devCode});

  final String email;
  final String? devCode;

  @override
  State<VerifyScreen> createState() => _VerifyScreenState();
}

class _VerifyScreenState extends State<VerifyScreen> {
  final _codeController = TextEditingController();
  late String? _devCode = widget.devCode;

  bool _loading = false;
  bool _resending = false;
  String? _error;
  String? _notice;

  @override
  void initState() {
    super.initState();
    if (_devCode != null) {
      _codeController.text = _devCode!;
    }
  }

  @override
  void dispose() {
    _codeController.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    final code = _codeController.text.trim();
    if (!RegExp(r'^\d{6}$').hasMatch(code)) {
      setState(() => _error = 'Enter the 6-digit code');
      return;
    }

    setState(() {
      _loading = true;
      _error = null;
      _notice = null;
    });

    try {
      await ApiService.verify(widget.email, code);
      if (!mounted) return;
      Navigator.of(context).pushAndRemoveUntil(
        MaterialPageRoute(builder: (_) => const HomeScreen()),
        (_) => false,
      );
    } on ApiException catch (error) {
      if (mounted) setState(() => _error = error.message);
    } catch (error) {
      if (mounted) setState(() => _error = 'Network error: $error');
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _resend() async {
    setState(() {
      _resending = true;
      _error = null;
      _notice = null;
    });

    try {
      final response = await ApiService.resend(widget.email);
      final verification =
          Map<String, dynamic>.from(response['verification'] as Map? ?? {});
      final fresh = verification['devCode']?.toString();
      if (!mounted) return;
      setState(() {
        _notice = fresh == null
            ? 'A new code was sent to your phone.'
            : 'A new code was sent. Dev code: $fresh';
        if (fresh != null) {
          _devCode = fresh;
          _codeController.text = fresh;
        }
      });
    } on ApiException catch (error) {
      if (mounted) setState(() => _error = error.message);
    } catch (error) {
      if (mounted) setState(() => _error = 'Network error: $error');
    } finally {
      if (mounted) setState(() => _resending = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Verify your phone')),
      body: SafeArea(
        child: Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(24),
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 420),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  const Icon(
                    Icons.mark_email_read_outlined,
                    size: 56,
                    color: Color(0xFF2DD4BF),
                  ),
                  const SizedBox(height: 18),
                  Text(
                    'Enter the 6-digit code sent to ${widget.email}.',
                    textAlign: TextAlign.center,
                    style: const TextStyle(color: Colors.white70, height: 1.45),
                  ),
                  if (_devCode != null) ...[
                    const SizedBox(height: 10),
                    Text(
                      'Development build: the code is prefilled.',
                      textAlign: TextAlign.center,
                      style: TextStyle(color: Colors.amber.shade300, fontSize: 12),
                    ),
                  ],
                  const SizedBox(height: 24),
                  TextField(
                    controller: _codeController,
                    keyboardType: TextInputType.number,
                    maxLength: 6,
                    textAlign: TextAlign.center,
                    style: const TextStyle(
                      color: Colors.white,
                      fontSize: 26,
                      letterSpacing: 10,
                    ),
                    decoration: const InputDecoration(
                      labelText: 'Verification code',
                      counterText: '',
                    ),
                    onSubmitted: (_) => _submit(),
                  ),
                  if (_error != null) ...[
                    const SizedBox(height: 12),
                    Text(
                      _error!,
                      textAlign: TextAlign.center,
                      style: const TextStyle(color: Color(0xFFF87171)),
                    ),
                  ],
                  if (_notice != null) ...[
                    const SizedBox(height: 12),
                    Text(
                      _notice!,
                      textAlign: TextAlign.center,
                      style: const TextStyle(color: Color(0xFF34D399)),
                    ),
                  ],
                  const SizedBox(height: 20),
                  FilledButton(
                    onPressed: _loading ? null : _submit,
                    style: FilledButton.styleFrom(
                      backgroundColor: const Color(0xFF0F766E),
                      padding: const EdgeInsets.symmetric(vertical: 16),
                    ),
                    child: _loading
                        ? const SizedBox(
                            height: 20,
                            width: 20,
                            child: CircularProgressIndicator(
                              strokeWidth: 2,
                              color: Colors.white,
                            ),
                          )
                        : const Text('Verify and continue'),
                  ),
                  TextButton(
                    onPressed: _resending ? null : _resend,
                    child: _resending
                        ? const Text('Sending…')
                        : const Text('Didn’t get a code? Resend'),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
