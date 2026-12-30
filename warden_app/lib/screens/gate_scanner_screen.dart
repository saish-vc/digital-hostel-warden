import 'dart:async';

import 'package:flutter/material.dart';
import 'package:mobile_scanner/mobile_scanner.dart';

import '../services/api.dart';
import '../services/gate_device_store.dart';
import '../state/app_scope.dart';
import '../state/leaves_controller.dart';
import '../theme.dart';

/// Gate desk scanner: scans the student's rotating `hgpass://v1/...` QR,
/// requires a physical ID/photo check, then asks the server to atomically
/// consume the single-use token + challenge via the enrolled campus device.
/// Manual entry is kept as a fallback when the camera cannot read a cracked
/// screen; it never bypasses the same server checks.
class GateScannerScreen extends StatefulWidget {
  const GateScannerScreen({super.key});

  @override
  State<GateScannerScreen> createState() => _GateScannerScreenState();
}

class _GateScannerScreenState extends State<GateScannerScreen> {
  static const _gatePrefix = 'hgpass://v1/';

  final TextEditingController _manualController = TextEditingController();
  final TextEditingController _labelController =
      TextEditingController(text: 'Gate phone');
  late final MobileScannerController _scanController;

  bool _loadingDevice = true;
  GateDeviceCredentials? _credentials;
  String? _deviceError;
  bool _enrolling = false;
  bool _busy = false;
  bool _showManual = false;
  bool _identityVerified = false;
  String? _token;
  String? _message;
  GateOutcome? _outcome;

  @override
  void initState() {
    super.initState();
    _scanController = MobileScannerController(
      formats: const [BarcodeFormat.qrCode],
      autoTorch: true,
    );
    _loadDevice();
  }

  @override
  void dispose() {
    _manualController.dispose();
    _labelController.dispose();
    unawaited(_scanController.dispose());
    super.dispose();
  }

  Future<void> _loadDevice() async {
    final controller = AppScope.read(context).leaves;
    final credentials = await controller.currentGateDevice();
    if (!mounted) return;
    setState(() {
      _credentials = credentials;
      _loadingDevice = false;
    });
    // MobileScanner auto-starts once it is mounted in the enrolled state.
  }

  Future<void> _enroll() async {
    if (_enrolling) return;
    final app = AppScope.read(context);
    final label = _labelController.text.trim().isEmpty
        ? 'Gate phone'
        : _labelController.text.trim();
    setState(() {
      _enrolling = true;
      _deviceError = null;
    });
    try {
      final credentials = await app.leaves.enrollGateDevice(label);
      if (!mounted) return;
      setState(() {
        _credentials = credentials;
        _enrolling = false;
      });
      // MobileScanner auto-starts once it is mounted in the enrolled state.
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text(
            'This phone is enrolled as a gate device for your campus. The device key stays in secure storage.',
          ),
        ),
      );
    } on ApiException catch (error) {
      if (!mounted) return;
      setState(() {
        _deviceError = error.message;
        _enrolling = false;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _deviceError = 'Could not enroll this phone. Check the connection and try again.';
        _enrolling = false;
      });
    }
  }

  void _onDetect(BarcodeCapture capture) {
    if (_busy || _token != null || _outcome != null) return;
    for (final barcode in capture.barcodes) {
      final raw = barcode.rawValue?.trim() ?? '';
      if (raw.isEmpty) continue;
      if (!raw.startsWith(_gatePrefix)) {
        setState(() {
          _message =
              'Not a valid rotating gate pass. Static HG-XXXXXX codes are no longer accepted.';
        });
        return;
      }
      unawaited(_acceptToken(raw));
      return;
    }
  }

  Future<void> _acceptToken(String raw) async {
    final token = raw.trim();
    if (!token.startsWith(_gatePrefix)) {
      setState(() {
        _message =
            'Not a valid rotating gate pass. Ask the student to open their Gate pass screen.';
      });
      return;
    }
    setState(() {
      _token = token;
      _message = null;
      _outcome = null;
      _identityVerified = false;
    });
    try {
      await _scanController.stop();
    } catch (_) {
      // The camera may already be stopped; the captured token is what matters.
    }
  }

  void _useManualInput() {
    final raw = _manualController.text.trim();
    if (raw.isEmpty) {
      setState(() => _message = 'Paste the student\'s rotating gate pass payload.');
      return;
    }
    unawaited(_acceptToken(raw));
  }

  Future<void> _rescan() async {
    setState(() {
      _token = null;
      _identityVerified = false;
      _message = null;
      _outcome = null;
    });
    try {
      await _scanController.start();
    } catch (_) {
      // Camera permission or hardware error is surfaced by the preview.
    }
  }

  Future<void> _submit() async {
    final token = _token;
    if (token == null || _busy) return;
    if (!_identityVerified) {
      setState(() {
        _message = 'Check the student\'s physical ID or photo before recording a movement.';
      });
      return;
    }
    final app = AppScope.read(context);
    setState(() {
      _busy = true;
      _message = null;
    });
    final outcome = await app.leaves.gateCheck(
      token,
      identityVerified: true,
    );
    if (!mounted) return;
    setState(() {
      _busy = false;
      _outcome = outcome;
    });
    if (outcome.kind == GateOutcomeKind.enrollmentRequired) {
      await _loadDevice();
    }
    if (!outcome.isSuccess) {
      setState(() {
        _token = null;
        _identityVerified = false;
      });
      try {
        await _scanController.start();
      } catch (_) {
        // Ignore: the error banner already explains what went wrong.
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text(
          'Gate check',
          style: TextStyle(fontWeight: FontWeight.w700),
        ),
        actions: [
          if (_credentials != null && _token == null && _outcome == null)
            IconButton(
              tooltip: 'Torch',
              onPressed: () => unawaited(_scanController.toggleTorch()),
              icon: const Icon(Icons.flashlight_on_outlined),
            ),
        ],
      ),
      body: SafeArea(child: _body()),
    );
  }

  Widget _body() {
    if (_loadingDevice) {
      return const Center(child: CircularProgressIndicator());
    }
    if (_credentials == null) {
      return _enrollmentGate();
    }
    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 32),
      children: [
        _deviceBanner(_credentials!),
        const SizedBox(height: 12),
        _scannerPanel(),
        const SizedBox(height: 12),
        if (_token != null && _outcome == null) ...[
          _capturedPanel(),
          const SizedBox(height: 12),
        ],
        if (_message != null) ...[
          _messageBanner(_message!),
          const SizedBox(height: 12),
        ],
        if (_outcome != null) ...[
          _OutcomeCard(outcome: _outcome!, onNext: _rescan),
          const SizedBox(height: 12),
        ],
        _manualEntry(),
      ],
    );
  }

  Widget _enrollmentGate() {
    return ListView(
      padding: const EdgeInsets.fromLTRB(20, 24, 20, 32),
      children: [
        const Icon(Icons.verified_user_outlined, size: 48, color: AppColors.info),
        const SizedBox(height: 12),
        const Text(
          'Enroll this phone as a gate device',
          textAlign: TextAlign.center,
          style: TextStyle(fontSize: 18, fontWeight: FontWeight.w700),
        ),
        const SizedBox(height: 8),
        const Text(
          'Gate movements are only accepted from an enrolled device bound to '
          'your campus. The server returns the signing key once; this phone '
          'stores it in Android secure storage and signs every single-use '
          'challenge with it.',
          textAlign: TextAlign.center,
          style: TextStyle(color: AppColors.muted, fontSize: 13),
        ),
        const SizedBox(height: 18),
        TextField(
          controller: _labelController,
          maxLength: 80,
          decoration: const InputDecoration(
            labelText: 'Device label',
            hintText: 'Main gate phone 1',
            prefixIcon: Icon(Icons.phone_android),
          ),
        ),
        if (_deviceError != null) ...[
          const SizedBox(height: 8),
          _messageBanner(_deviceError!),
        ],
        const SizedBox(height: 12),
        FilledButton.icon(
          onPressed: _enrolling ? null : _enroll,
          icon: _enrolling
              ? const SizedBox(
                  width: 16,
                  height: 16,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : const Icon(Icons.verified_user_outlined, size: 18),
          label: Text(_enrolling ? 'Enrolling…' : 'Enroll this phone'),
        ),
        const SizedBox(height: 12),
        const Text(
          'You can reset or replace this enrollment later in Settings → Gate device.',
          textAlign: TextAlign.center,
          style: TextStyle(color: AppColors.faint, fontSize: 11),
        ),
      ],
    );
  }

  Widget _deviceBanner(GateDeviceCredentials credentials) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
      decoration: BoxDecoration(
        color: AppColors.surface,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: AppColors.border),
      ),
      child: Row(
        children: [
          const Icon(Icons.verified_user, size: 16, color: AppColors.resolved),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              'Gate device: ${credentials.label} · campus ${_shortId(credentials.campusId)}',
              style: const TextStyle(color: AppColors.muted, fontSize: 12),
              overflow: TextOverflow.ellipsis,
            ),
          ),
          Text(
            _shortId(credentials.deviceId),
            style: const TextStyle(
              color: AppColors.faint,
              fontSize: 11,
              fontFamily: 'monospace',
            ),
          ),
        ],
      ),
    );
  }

  Widget _scannerPanel() {
    return AspectRatio(
      aspectRatio: 1.15,
      child: ClipRRect(
        borderRadius: BorderRadius.circular(16),
        child: Stack(
          fit: StackFit.expand,
          children: [
            MobileScanner(
              controller: _scanController,
              onDetect: _onDetect,
              errorBuilder: (context, error) => Container(
                color: AppColors.surface,
                alignment: Alignment.center,
                padding: const EdgeInsets.all(20),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const Icon(Icons.no_photography_outlined,
                        size: 36, color: AppColors.muted),
                    const SizedBox(height: 10),
                    const Text(
                      'Camera unavailable',
                      style: TextStyle(fontWeight: FontWeight.w600),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      'Allow camera access for HostelGuard Warden, or paste the '
                      'QR payload below.',
                      textAlign: TextAlign.center,
                      style: const TextStyle(color: AppColors.muted, fontSize: 12),
                    ),
                  ],
                ),
              ),
            ),
            if (_token == null && _outcome == null)
              IgnorePointer(
                child: Container(
                  decoration: BoxDecoration(
                    border: Border.all(
                      color: AppColors.accent.withValues(alpha: 0.65),
                      width: 2,
                    ),
                    borderRadius: BorderRadius.circular(16),
                  ),
                  alignment: Alignment.bottomCenter,
                  padding: const EdgeInsets.only(bottom: 14),
                  child: Container(
                    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                    decoration: BoxDecoration(
                      color: Colors.black.withValues(alpha: 0.6),
                      borderRadius: BorderRadius.circular(999),
                    ),
                    child: const Text(
                      'Point at the student\'s rotating QR',
                      style: TextStyle(color: Colors.white, fontSize: 12),
                    ),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }

  Widget _capturedPanel() {
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: AppColors.surface,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: AppColors.info.withValues(alpha: 0.5)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Icon(Icons.qr_code_2, size: 18, color: AppColors.info),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  'QR captured · ${_shortToken(_token!)}',
                  style: const TextStyle(
                    fontWeight: FontWeight.w600,
                    fontSize: 13,
                  ),
                ),
              ),
              TextButton(
                onPressed: _busy ? null : _rescan,
                child: const Text('Scan again'),
              ),
            ],
          ),
          const SizedBox(height: 4),
          CheckboxListTile(
            contentPadding: EdgeInsets.zero,
            dense: true,
            controlAffinity: ListTileControlAffinity.leading,
            value: _identityVerified,
            onChanged: _busy
                ? null
                : (value) =>
                    setState(() => _identityVerified = value == true),
            title: const Text(
              'I checked the student\'s physical ID or photo',
              style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
            ),
            subtitle: const Text(
              'Mandatory for every exit and return. A shared screenshot or QR '
              'does not prove identity.',
              style: TextStyle(fontSize: 11, color: AppColors.faint),
            ),
          ),
          const SizedBox(height: 8),
          SizedBox(
            width: double.infinity,
            child: FilledButton.icon(
              onPressed: _busy || !_identityVerified ? null : _submit,
              style: FilledButton.styleFrom(backgroundColor: AppColors.resolved),
              icon: _busy
                  ? const SizedBox(
                      width: 16,
                      height: 16,
                      child: CircularProgressIndicator(
                        strokeWidth: 2,
                        color: Colors.white,
                      ),
                    )
                  : const Icon(Icons.verified_outlined, size: 18),
              label: Text(_busy ? 'Verifying…' : 'Verify QR & record movement'),
            ),
          ),
          const SizedBox(height: 6),
          const Text(
            'The scan must stay fresh: the server rejects expired, reused or '
            'superseded codes and records every attempt in the audit trail.',
            style: TextStyle(color: AppColors.faint, fontSize: 11),
          ),
        ],
      ),
    );
  }

  Widget _manualEntry() {
    if (!_showManual) {
      return Center(
        child: TextButton.icon(
          onPressed: () => setState(() => _showManual = true),
          icon: const Icon(Icons.keyboard_alt_outlined, size: 18),
          label: const Text('Paste QR payload manually'),
        ),
      );
    }
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: AppColors.surface,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: AppColors.border),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text(
            'Paste payload',
            style: TextStyle(fontSize: 12, fontWeight: FontWeight.w700),
          ),
          const SizedBox(height: 6),
          TextField(
            controller: _manualController,
            maxLines: 2,
            minLines: 1,
            autocorrect: false,
            enableSuggestions: false,
            style: const TextStyle(fontFamily: 'monospace', fontSize: 12),
            decoration: const InputDecoration(
              hintText: 'hgpass://v1/…',
            ),
          ),
          const SizedBox(height: 8),
          Row(
            mainAxisAlignment: MainAxisAlignment.end,
            children: [
              TextButton(
                onPressed: () => setState(() => _showManual = false),
                child: const Text('Hide'),
              ),
              const SizedBox(width: 6),
              FilledButton(
                onPressed: _busy || _outcome != null ? null : _useManualInput,
                child: const Text('Use payload'),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _messageBanner(String message) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: AppColors.pending.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: AppColors.pending.withValues(alpha: 0.4)),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Icon(Icons.error_outline, color: AppColors.pending, size: 18),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              message,
              style: const TextStyle(color: AppColors.text, fontSize: 13),
            ),
          ),
        ],
      ),
    );
  }

  static String _shortId(String value) {
    if (value.length <= 8) return value;
    return '${value.substring(0, 8)}…';
  }

  static String _shortToken(String token) {
    if (token.length <= 20) return token;
    return '${token.substring(0, 14)}…${token.substring(token.length - 4)}';
  }
}

class _OutcomeCard extends StatelessWidget {
  const _OutcomeCard({required this.outcome, required this.onNext});

  final GateOutcome outcome;
  final Future<void> Function() onNext;

  @override
  Widget build(BuildContext context) {
    final leave = outcome.leave;
    final (Color color, IconData icon, String title) = switch (outcome.kind) {
      GateOutcomeKind.departed => (
          AppColors.resolved,
          Icons.logout,
          'Departure recorded',
        ),
      GateOutcomeKind.returned => (
          AppColors.resolved,
          Icons.login,
          outcome.lateReturn ? 'Late return recorded' : 'Return recorded',
        ),
      GateOutcomeKind.queuedOffline => (
          AppColors.acknowledged,
          Icons.cloud_upload_outlined,
          'Saved offline — queued for sync',
        ),
      GateOutcomeKind.enrollmentRequired => (
          AppColors.acknowledged,
          Icons.verified_user_outlined,
          'Device enrollment required',
        ),
      GateOutcomeKind.notFound => (
          AppColors.pending,
          Icons.search_off,
          'Pass not found',
        ),
      GateOutcomeKind.error => (
          AppColors.pending,
          Icons.error_outline,
          'Gate check failed',
        ),
    };

    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: color.withValues(alpha: 0.5)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(icon, color: color, size: 20),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  title,
                  style: TextStyle(
                    color: color,
                    fontSize: 14,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),
          if (leave != null)
            Text(
              '${leave.student.name} · Room ${leave.student.roomNumber}',
              style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
            ),
          if (outcome.lateReturn)
            const Padding(
              padding: EdgeInsets.only(top: 4),
              child: Text(
                'Returned after the expected time — flagged as a late return for the record.',
                style: TextStyle(color: AppColors.pending, fontSize: 12),
              ),
            ),
          if (outcome.message != null && outcome.message!.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 4),
              child: Text(
                outcome.message!,
                style: const TextStyle(color: AppColors.muted, fontSize: 12),
              ),
            ),
          const SizedBox(height: 10),
          SizedBox(
            width: double.infinity,
            child: OutlinedButton.icon(
              onPressed: () => unawaited(onNext()),
              icon: const Icon(Icons.qr_code_scanner, size: 18),
              label: Text(
                outcome.isSuccess ? 'Scan next student' : 'Scan again',
              ),
            ),
          ),
        ],
      ),
    );
  }
}
