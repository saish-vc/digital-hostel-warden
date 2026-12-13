import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:qr_flutter/qr_flutter.dart';

import '../services/api.dart';

/// Student-controlled guardian sharing.
///
/// This screen is the consent gate for the whole parent app:
///   generate a one-time code -> a guardian redeems it -> the request sits in
///   PENDING until the student approves it here. Access can be withdrawn at any
///   moment, and the server enforces that on the very next request.
class ParentAccessScreen extends StatefulWidget {
  const ParentAccessScreen({super.key});

  @override
  State<ParentAccessScreen> createState() => _ParentAccessScreenState();
}

class _ParentAccessScreenState extends State<ParentAccessScreen> {
  bool _loading = true;
  bool _generating = false;
  String? _error;

  List<Map<String, dynamic>> _links = const [];
  Map<String, dynamic>? _invite;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    if (mounted) setState(() => _loading = true);
    try {
      final links = await ApiService.parentLinks();
      if (!mounted) return;
      setState(() {
        _links = links;
        _error = null;
      });
    } on ApiException catch (error) {
      if (mounted) setState(() => _error = error.message);
    } catch (error) {
      if (mounted) setState(() => _error = 'Could not load links. $error');
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _generateInvite() async {
    setState(() {
      _generating = true;
      _error = null;
    });

    try {
      final response = await ApiService.createParentInvite();
      final invite = Map<String, dynamic>.from(response['invite'] as Map? ?? {});
      if (!mounted) return;
      setState(() => _invite = invite);
      await _showInviteSheet(invite);
    } on ApiException catch (error) {
      if (mounted) setState(() => _error = error.message);
    } catch (error) {
      if (mounted) setState(() => _error = 'Could not create a code. $error');
    } finally {
      if (mounted) setState(() => _generating = false);
    }
  }

  Future<void> _showInviteSheet(Map<String, dynamic> invite) async {
    final code = invite['code']?.toString() ?? '';

    await showModalBottomSheet<void>(
      context: context,
      backgroundColor: const Color(0xFF0F172A),
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
      ),
      builder: (sheetContext) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(24, 24, 24, 24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Text(
                'One-time guardian code',
                style: TextStyle(
                  color: Colors.white,
                  fontSize: 20,
                  fontWeight: FontWeight.bold,
                ),
              ),
              const SizedBox(height: 8),
              const Text(
                'Share this with one parent or guardian. It expires in 24 hours '
                'and works once. They still cannot see anything until you '
                'approve their request below.',
                textAlign: TextAlign.center,
                style: TextStyle(color: Colors.white60, height: 1.45),
              ),
              const SizedBox(height: 22),
              Container(
                padding: const EdgeInsets.all(16),
                decoration: BoxDecoration(
                  color: Colors.white,
                  borderRadius: BorderRadius.circular(16),
                ),
                child: QrImageView(
                  data: invite['qrPayload']?.toString() ?? code,
                  size: 190,
                  backgroundColor: Colors.white,
                ),
              ),
              const SizedBox(height: 18),
              SelectableText(
                code,
                textAlign: TextAlign.center,
                style: const TextStyle(
                  color: Colors.white,
                  fontSize: 24,
                  letterSpacing: 3,
                  fontWeight: FontWeight.w700,
                ),
              ),
              const SizedBox(height: 18),
              FilledButton.icon(
                onPressed: () async {
                  await Clipboard.setData(ClipboardData(text: code));
                  if (!sheetContext.mounted) return;
                  ScaffoldMessenger.of(sheetContext).showSnackBar(
                    const SnackBar(content: Text('Code copied')),
                  );
                },
                icon: const Icon(Icons.copy_rounded),
                label: const Text('Copy code'),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _approve(Map<String, dynamic> link, {required bool shareLocation}) async {
    final linkId = link['id'].toString();
    try {
      await ApiService.approveParentLink(
        linkId,
        scopes: [
          'SOS_STATUS',
          'LEAVE_STATUS',
          if (shareLocation) 'SOS_LOCATION',
        ],
      );
      await _load();
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Guardian approved')),
      );
    } on ApiException catch (error) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(error.message)),
      );
    }
  }

  Future<void> _revoke(Map<String, dynamic> link) async {
    final linkId = link['id'].toString();
    try {
      await ApiService.revokeParentLink(linkId);
      await _load();
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Access removed')),
      );
    } on ApiException catch (error) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(error.message)),
      );
    }
  }

  Future<void> _promptApprove(Map<String, dynamic> link) async {
    var shareLocation = false;
    final approved = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => StatefulBuilder(
        builder: (context, setDialogState) => AlertDialog(
          backgroundColor: const Color(0xFF111827),
          title: const Text(
            'Approve this guardian?',
            style: TextStyle(color: Colors.white),
          ),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                '${link['parent'] is Map ? (link['parent'] as Map)['name'] : 'This guardian'} '
                'will see your SOS status, timestamps and leave status. '
                'You can remove access at any time.',
                style: const TextStyle(color: Colors.white70, height: 1.45),
              ),
              const SizedBox(height: 12),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                value: shareLocation,
                activeTrackColor: Colors.red.shade700,
                title: const Text(
                  'Also share SOS location',
                  style: TextStyle(color: Colors.white, fontSize: 14),
                ),
                subtitle: const Text(
                  'Only the coordinates captured when you press SOS. '
                  'No continuous tracking, ever.',
                  style: TextStyle(color: Colors.white54, fontSize: 12, height: 1.4),
                ),
                onChanged: (value) => setDialogState(() => shareLocation = value),
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(false),
              child: const Text('Not now'),
            ),
            FilledButton(
              onPressed: () => Navigator.of(dialogContext).pop(true),
              child: const Text('Approve'),
            ),
          ],
        ),
      ),
    );

    if (approved == true) {
      await _approve(link, shareLocation: shareLocation);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: const Color(0xFF0B1120),
      appBar: AppBar(
        backgroundColor: Colors.transparent,
        elevation: 0,
        title: const Text('Parent access'),
      ),
      body: RefreshIndicator(
        onRefresh: _load,
        child: ListView(
          physics: const AlwaysScrollableScrollPhysics(),
          padding: const EdgeInsets.fromLTRB(20, 8, 20, 32),
          children: [
            const Icon(
              Icons.family_restroom_rounded,
              size: 56,
              color: Colors.tealAccent,
            ),
            const SizedBox(height: 14),
            const Text(
              'Share with a guardian',
              textAlign: TextAlign.center,
              style: TextStyle(
                color: Colors.white,
                fontSize: 20,
                fontWeight: FontWeight.bold,
              ),
            ),
            const SizedBox(height: 8),
            const Text(
              'Generate a one-time code and give it to your parent. They enter '
              'it in the HostelGuard Parent app, and you approve the request '
              'before any safety information is shared.',
              textAlign: TextAlign.center,
              style: TextStyle(color: Colors.white60, height: 1.45),
            ),
            const SizedBox(height: 20),
            FilledButton.icon(
              onPressed: _generating ? null : _generateInvite,
              style: FilledButton.styleFrom(
                backgroundColor: Colors.teal.shade700,
                padding: const EdgeInsets.symmetric(vertical: 16),
              ),
              icon: _generating
                  ? const SizedBox(
                      height: 18,
                      width: 18,
                      child: CircularProgressIndicator(
                        strokeWidth: 2,
                        color: Colors.white,
                      ),
                    )
                  : const Icon(Icons.qr_code_2_rounded),
              label: const Text('Generate guardian code'),
            ),
            if (_invite != null) ...[
              const SizedBox(height: 10),
              TextButton(
                onPressed: () => _showInviteSheet(_invite!),
                child: const Text('Show my last code again'),
              ),
            ],
            if (_error != null) ...[
              const SizedBox(height: 12),
              Text(
                _error!,
                textAlign: TextAlign.center,
                style: const TextStyle(color: Colors.redAccent),
              ),
            ],
            const SizedBox(height: 28),
            const Text(
              'Guardians',
              style: TextStyle(
                color: Colors.white,
                fontSize: 16,
                fontWeight: FontWeight.bold,
              ),
            ),
            const SizedBox(height: 10),
            if (_loading)
              const Padding(
                padding: EdgeInsets.all(24),
                child: Center(
                  child: CircularProgressIndicator(color: Colors.tealAccent),
                ),
              )
            else if (_links.isEmpty)
              const Padding(
                padding: EdgeInsets.symmetric(vertical: 18),
                child: Text(
                  'No guardian requests yet.',
                  style: TextStyle(color: Colors.white38),
                ),
              )
            else
              for (final link in _links) _linkCard(link),
            const SizedBox(height: 24),
            const Text(
              'Access is per-guardian and revocable. Removing a guardian takes '
              'effect immediately — their app stops working on the next '
              'request, even if they are still signed in.',
              style: TextStyle(color: Colors.white38, fontSize: 12, height: 1.45),
            ),
          ],
        ),
      ),
    );
  }

  Widget _linkCard(Map<String, dynamic> link) {
    final parent = Map<String, dynamic>.from(link['parent'] as Map? ?? {});
    final status = link['status']?.toString() ?? 'PENDING';
    final pending = status == 'PENDING';
    final active = status == 'ACTIVE';

    return Card(
      color: const Color(0xFF111827),
      margin: const EdgeInsets.only(bottom: 10),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(16),
        side: BorderSide(
          color: pending
              ? Colors.amber.withValues(alpha: 0.5)
              : active
                  ? Colors.teal.withValues(alpha: 0.4)
                  : const Color(0xFF1F2937),
        ),
      ),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 12, 8, 12),
        child: Row(
          children: [
            Icon(
              active
                  ? Icons.verified_user_rounded
                  : pending
                      ? Icons.hourglass_top_rounded
                      : Icons.link_off_rounded,
              color: active
                  ? Colors.tealAccent
                  : pending
                      ? Colors.amber
                      : Colors.white38,
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    parent['name']?.toString() ?? 'Guardian',
                    style: const TextStyle(
                      color: Colors.white,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  Text(
                    parent['email']?.toString() ?? '',
                    style: const TextStyle(color: Colors.white38, fontSize: 12),
                  ),
                  const SizedBox(height: 3),
                  Text(
                    active
                        ? 'Approved'
                        : pending
                            ? 'Waiting for your approval'
                            : 'Access removed',
                    style: TextStyle(
                      color: active
                          ? Colors.tealAccent
                          : pending
                              ? Colors.amber
                              : Colors.white38,
                      fontSize: 12,
                    ),
                  ),
                ],
              ),
            ),
            if (pending)
              TextButton(
                onPressed: () => _promptApprove(link),
                child: const Text('Approve'),
              ),
            if (active)
              TextButton(
                onPressed: () => _revoke(link),
                child: const Text(
                  'Remove',
                  style: TextStyle(color: Colors.redAccent),
                ),
              ),
          ],
        ),
      ),
    );
  }
}
