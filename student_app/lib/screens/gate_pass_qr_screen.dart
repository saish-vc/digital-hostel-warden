import 'dart:async';

import 'package:flutter/material.dart';
import 'package:qr_flutter/qr_flutter.dart';

import '../services/api.dart';
import '../services/gate_pass_freshness.dart';
import '../services/location.dart';

/// Rotating gate pass for the security desk, plus the off-campus SOS.
///
/// The phone keeps only the short-lived token the server just issued
/// (`hgpass://v1/...`). It asks for a new token every `rotateAfterSeconds`;
/// the server revokes the previous one in the same transaction, so a
/// screenshot stops working within seconds. Nothing usable is cached offline:
/// if the network drops, the gate records the movement with an audited manual
/// override (identity check + reason) and return is never blocked.
class GatePassScreen extends StatefulWidget {
  const GatePassScreen({super.key, required this.leaveId});

  final String leaveId;

  @override
  State<GatePassScreen> createState() => _GatePassScreenState();
}

class _GatePassScreenState extends State<GatePassScreen> {
  bool _loading = true;
  bool _fetching = false;
  bool _closed = false;
  bool _sendingSos = false;
  String? _error;
  String? _rotationError;
  Map<String, dynamic>? _pass;
  final GatePassFreshness _freshness = GatePassFreshness();
  int _secondsLeft = 0;
  int _rotateAfter = 15;
  Timer? _ticker;
  Timer? _rotateTimer;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _ticker?.cancel();
    _rotateTimer?.cancel();
    super.dispose();
  }

  Future<void> _load({bool userInitiated = false}) async {
    if (_fetching) return;
    _fetching = true;
    if (userInitiated || _pass == null) {
      setState(() {
        _loading = true;
        if (userInitiated) _error = null;
      });
    }

    try {
      final pass = await ApiService.leavePass(widget.leaveId);
      if (!mounted) return;
      final token = pass['passToken'] as String?;
      if (token == null || token.isEmpty) {
        throw ApiException('The server did not return a rotating gate pass.');
      }
      final rotate = (pass['rotateAfterSeconds'] as num?)?.toInt() ?? 15;
      final ttl = GatePassFreshness.ttlSecondsFromPass(pass);

      setState(() {
        _pass = pass;
        _freshness.armSeconds(ttl);
        _secondsLeft = _freshness.remainingSeconds;
        _rotateAfter = rotate.clamp(5, 60);
        _rotationError = null;
        _error = null;
        _closed = false;
        _loading = false;
      });
      _ensureTicker();
      _scheduleRotation();
    } on ApiException catch (error) {
      if (!mounted) return;
      if (error.code == 'pass_closed') {
        _rotateTimer?.cancel();
        _ticker?.cancel();
        setState(() {
          _closed = true;
          _pass = null;
          _freshness.clear();
          _secondsLeft = 0;
          _rotationError = null;
          _error = error.message;
          _loading = false;
        });
        return;
      }
      _handleLoadFailure(error.message);
    } catch (_) {
      if (!mounted) return;
      _handleLoadFailure('Could not reach the hostel server.');
    } finally {
      _fetching = false;
      if (mounted) {
        setState(() {
          if (_loading) _loading = false;
        });
        if (!_closed) _scheduleRotation();
      }
    }
  }

  void _handleLoadFailure(String message) {
    setState(() {
      if (_pass == null) {
        _error = message;
        _loading = false;
      } else {
        // Keep the details on screen, but never present the previous QR as if
        // it were still fresh: it may already be revoked on the server. Hide
        // it immediately and show the outage/retry state.
        _freshness.clear();
        _secondsLeft = 0;
        _rotationError = message;
      }
    });
  }

  void _ensureTicker() {
    _ticker ??= Timer.periodic(const Duration(seconds: 1), (_) {
      if (!mounted) return;
      final left = _freshness.remainingSeconds;
      if (left != _secondsLeft) {
        setState(() => _secondsLeft = left);
      }
      // Rotation/retry timers own all refetches; the ticker only counts down
      // so an outage does not cause a request per second.
    });
  }

  void _scheduleRotation() {
    _rotateTimer?.cancel();
    if (_closed) return;
    // Retry quickly after a network failure so a return pass recovers as soon
    // as the phone sees the network again.
    final delay = _rotationError != null ? 4 : _rotateAfter;
    _rotateTimer = Timer(Duration(seconds: delay), () {
      if (!mounted || _closed) return;
      unawaited(_load());
    });
  }

  Future<void> _refresh() => _load(userInitiated: true);

  Future<void> _sendOffCampusSos() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        backgroundColor: const Color(0xFF111827),
        title: const Text('Send off-campus SOS?',
            style: TextStyle(color: Colors.white)),
        content: const Text(
          'The warden will be alerted immediately with your last known location. '
          'If you do not get a response, the escalation to the head warden fires '
          'after 60 seconds — exactly like the SOS button on the home screen.',
          style: TextStyle(color: Colors.white70),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('Not now'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: Colors.red.shade700),
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text('Send SOS'),
          ),
        ],
      ),
    );

    if (confirmed != true || !mounted) return;

    setState(() => _sendingSos = true);

    // Same rule as the on-campus button: a GPS failure must never block it.
    final fix = await getCurrentLocationSafe();

    try {
      await ApiService.leaveEmergency(
        widget.leaveId,
        latitude: fix?.lat,
        longitude: fix?.lng,
        locationAccuracy: fix?.accuracy,
      );

      if (!mounted) return;
      await showDialog<void>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          backgroundColor: const Color(0xFF111827),
          title: const Text('Warden alerted',
              style: TextStyle(color: Colors.white)),
          content: Text(
            fix == null
                ? 'Your SOS was sent without GPS. Stay where you are and keep '
                    'your phone reachable.'
                : 'Your SOS was sent with your location. Stay where you are and '
                    'keep your phone reachable.',
            style: const TextStyle(color: Colors.white70),
          ),
          actions: [
            FilledButton(
              onPressed: () => Navigator.of(dialogContext).pop(),
              child: const Text('OK'),
            ),
          ],
        ),
      );
    } on ApiException catch (error) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
            content: Text(error.message), backgroundColor: Colors.red.shade800),
      );
    } catch (_) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Could not send the SOS. Call the warden desk.'),
          backgroundColor: Colors.red,
        ),
      );
    } finally {
      if (mounted) setState(() => _sendingSos = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: const Color(0xFF0B1120),
      appBar: AppBar(
        backgroundColor: Colors.transparent,
        elevation: 0,
        title: const Text('Gate pass'),
        actions: [
          IconButton(
            onPressed: _loading ? null : _refresh,
            icon: const Icon(Icons.refresh),
            tooltip: 'Refresh pass',
          ),
        ],
      ),
      body: SafeArea(child: _body()),
    );
  }

  Widget _body() {
    if (_loading && _pass == null) {
      return const Center(
          child: CircularProgressIndicator(color: Colors.redAccent));
    }

    if (_closed) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(Icons.verified_outlined,
                  size: 48, color: Colors.white38),
              const SizedBox(height: 12),
              const Text(
                'This gate pass is closed',
                style: TextStyle(
                  color: Colors.white,
                  fontSize: 18,
                  fontWeight: FontWeight.w700,
                ),
              ),
              const SizedBox(height: 8),
              Text(
                _error == null
                    ? 'Your leave was updated at the gate.'
                    : '${_error!} Check your leave status for the latest update.',
                textAlign: TextAlign.center,
                style: const TextStyle(color: Colors.white70),
              ),
              const SizedBox(height: 16),
              FilledButton(
                onPressed: () => Navigator.of(context).maybePop(),
                child: const Text('Back to my leaves'),
              ),
            ],
          ),
        ),
      );
    }

    if (_error != null || _pass == null) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(Icons.qr_code_2, size: 48, color: Colors.white38),
              const SizedBox(height: 12),
              Text(
                _error ?? 'Gate pass unavailable.',
                textAlign: TextAlign.center,
                style: const TextStyle(color: Colors.white70),
              ),
              const SizedBox(height: 8),
              const Text(
                'No pass is cached on this phone. At the gate, show your student '
                'ID and the warden can verify you with an audited manual override.',
                textAlign: TextAlign.center,
                style: TextStyle(color: Colors.white38, fontSize: 12),
              ),
              const SizedBox(height: 16),
              FilledButton(onPressed: _refresh, child: const Text('Try again')),
            ],
          ),
        ),
      );
    }

    final pass = _pass!;
    final token = pass['passToken'] as String? ?? '';
    final status = pass['status'] as String? ?? 'APPROVED';
    final purpose = pass['purpose'] as String? ??
        (status == 'APPROVED' ? 'EXIT' : 'RETURN');
    final fresh =
        token.isNotEmpty && _secondsLeft > 0 && _rotationError == null;
    final overdue = status == 'OVERDUE';

    return ListView(
      padding: const EdgeInsets.fromLTRB(20, 8, 20, 32),
      children: [
        Container(
          padding: const EdgeInsets.all(20),
          decoration: BoxDecoration(
            color: Colors.white,
            borderRadius: BorderRadius.circular(24),
          ),
          child: Column(
            children: [
              Text(
                'HOSTEL GATE PASS',
                style: TextStyle(
                  color: Colors.grey.shade800,
                  fontSize: 13,
                  fontWeight: FontWeight.w800,
                  letterSpacing: 2,
                ),
              ),
              const SizedBox(height: 12),
              // White background + black modules: the security desk scans this
              // from a phone screen in daylight, not in this app's dark theme.
              // Only a fresh server token is rendered as a QR; an expired or
              // revoked one is hidden so a screenshot never looks valid.
              if (fresh)
                QrImageView(
                  data: token,
                  version: QrVersions.auto,
                  size: 220,
                  backgroundColor: Colors.white,
                  eyeStyle: const QrEyeStyle(
                    eyeShape: QrEyeShape.square,
                    color: Colors.black,
                  ),
                  dataModuleStyle: const QrDataModuleStyle(
                    dataModuleShape: QrDataModuleShape.square,
                    color: Colors.black,
                  ),
                )
              else
                Container(
                  width: 220,
                  height: 220,
                  alignment: Alignment.center,
                  decoration: BoxDecoration(
                    color: Colors.grey.shade100,
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      if (_rotationError == null)
                        const CircularProgressIndicator(color: Colors.black)
                      else
                        Icon(Icons.wifi_off,
                            size: 40, color: Colors.grey.shade700),
                      const SizedBox(height: 12),
                      Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 16),
                        child: Text(
                          _rotationError == null
                              ? 'Generating a fresh code…'
                              : 'Code expired. Reconnecting…',
                          textAlign: TextAlign.center,
                          style: TextStyle(color: Colors.grey.shade800),
                        ),
                      ),
                    ],
                  ),
                ),
              const SizedBox(height: 12),
              Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 12, vertical: 5),
                decoration: BoxDecoration(
                  color: overdue
                      ? Colors.red.shade50
                      : purpose == 'EXIT'
                          ? Colors.blue.shade50
                          : Colors.green.shade50,
                  borderRadius: BorderRadius.circular(999),
                ),
                child: Text(
                  switch (purpose) {
                    'EXIT' => 'EXIT PASS · SHOW AT THE GATE',
                    'RETURN' => overdue
                        ? 'OVERDUE RETURN · STILL VALID AT THE GATE'
                        : 'RETURN PASS · SHOW AT THE GATE',
                    _ => 'GATE PASS',
                  },
                  style: TextStyle(
                    color: overdue
                        ? Colors.red.shade800
                        : purpose == 'EXIT'
                            ? Colors.blue.shade800
                            : Colors.green.shade800,
                    fontSize: 11,
                    fontWeight: FontWeight.w800,
                    letterSpacing: 0.6,
                  ),
                ),
              ),
              const SizedBox(height: 8),
              Text(
                fresh
                    ? 'Refreshes automatically · this code is valid for ${_secondsLeft}s'
                    : 'Waiting for the hostel server to issue a new code…',
                textAlign: TextAlign.center,
                style: TextStyle(color: Colors.grey.shade700, fontSize: 13),
              ),
              const SizedBox(height: 4),
              Text(
                'Never screenshot or share this QR — it stops working within seconds.',
                textAlign: TextAlign.center,
                style: TextStyle(color: Colors.grey.shade600, fontSize: 11),
              ),
            ],
          ),
        ),
        if (_rotationError != null) ...[
          const SizedBox(height: 14),
          Container(
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: Colors.amber.shade900.withValues(alpha: 0.25),
              borderRadius: BorderRadius.circular(12),
              border: Border.all(color: Colors.amber.shade700),
            ),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Icon(Icons.wifi_off, color: Colors.amber.shade300, size: 18),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    'Can\'t refresh the QR right now. A screenshot or the expired '
                    'code will be rejected. Go to the gate with your student ID: '
                    'the warden can verify you with an audited manual override, '
                    'and your return is never blocked. This screen retries '
                    'automatically.',
                    style:
                        TextStyle(color: Colors.amber.shade100, fontSize: 12),
                  ),
                ),
              ],
            ),
          ),
        ],
        const SizedBox(height: 20),
        _detail('Student',
            '${pass['studentName'] ?? ''} · Room ${pass['studentRoom'] ?? ''}'),
        _detail('Destination', pass['destination'] as String? ?? '—'),
        _detail('Status', _statusLabel(status)),
        _detail('Departure', _format(pass['departureTime'])),
        _detail('Expected return', _format(pass['expectedReturn'])),
        if (pass['actualDeparture'] != null)
          _detail('Left the gate', _format(pass['actualDeparture'])),
        const SizedBox(height: 24),
        FilledButton.icon(
          onPressed: _sendingSos ? null : _sendOffCampusSos,
          style: FilledButton.styleFrom(
            backgroundColor: Colors.red.shade700,
            foregroundColor: Colors.white,
            minimumSize: const Size.fromHeight(56),
          ),
          icon: _sendingSos
              ? const SizedBox(
                  width: 18,
                  height: 18,
                  child: CircularProgressIndicator(
                      strokeWidth: 2, color: Colors.white),
                )
              : const Icon(Icons.sos),
          label: Text(_sendingSos ? 'Sending SOS…' : 'Off-campus SOS'),
        ),
        const SizedBox(height: 10),
        const Text(
          'Use this only while you are outside the hostel. It alerts the warden '
          'with your location and starts the same 60-second escalation.',
          textAlign: TextAlign.center,
          style: TextStyle(color: Colors.white38, fontSize: 12),
        ),
      ],
    );
  }

  Widget _detail(String label, String value) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 6),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 130,
            child: Text(label,
                style: const TextStyle(color: Colors.white54, fontSize: 13)),
          ),
          Expanded(
            child: Text(value,
                style: const TextStyle(color: Colors.white, fontSize: 14)),
          ),
        ],
      ),
    );
  }

  static String _statusLabel(String status) => switch (status) {
        'APPROVED' => 'Approved — not yet left',
        'DEPARTED' => 'Away from the hostel',
        'OVERDUE' => 'Overdue — return at the gate',
        _ => status,
      };

  static const _months = [
    'Jan',
    'Feb',
    'Mar',
    'Apr',
    'May',
    'Jun',
    'Jul',
    'Aug',
    'Sep',
    'Oct',
    'Nov',
    'Dec',
  ];

  static String _format(dynamic raw) {
    if (raw is! String || raw.isEmpty) return '—';
    final parsed = DateTime.tryParse(raw)?.toLocal();
    if (parsed == null) return raw;
    final hour = parsed.hour.toString().padLeft(2, '0');
    final minute = parsed.minute.toString().padLeft(2, '0');
    return '${parsed.day} ${_months[parsed.month - 1]} ${parsed.year}, $hour:$minute';
  }
}
