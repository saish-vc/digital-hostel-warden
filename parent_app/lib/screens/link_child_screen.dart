import 'package:flutter/material.dart';

import '../services/api.dart';
import '../util/format.dart';
import '../widgets/empty_state.dart';

class LinkChildScreen extends StatefulWidget {
  const LinkChildScreen({super.key});

  @override
  State<LinkChildScreen> createState() => _LinkChildScreenState();
}

class _LinkChildScreenState extends State<LinkChildScreen> {
  final _codeController = TextEditingController();

  bool _submitting = false;
  bool _loadingLinks = true;
  String? _error;
  List<Map<String, dynamic>> _links = const [];
  bool _linked = false;

  @override
  void initState() {
    super.initState();
    _loadLinks();
  }

  @override
  void dispose() {
    _codeController.dispose();
    super.dispose();
  }

  Future<void> _loadLinks() async {
    try {
      final links = await ApiService.links();
      if (!mounted) return;
      setState(() => _links = links);
    } catch (_) {
      // The form still works if the history read fails.
    } finally {
      if (mounted) setState(() => _loadingLinks = false);
    }
  }

  Future<void> _submit() async {
    final code = _codeController.text.trim();
    if (code.isEmpty) {
      setState(() => _error = 'Enter the invite code from your child');
      return;
    }

    setState(() {
      _submitting = true;
      _error = null;
    });

    try {
      final response = await ApiService.redeemInvite(code);
      final link = Map<String, dynamic>.from(response['link'] as Map? ?? {});
      final student = Map<String, dynamic>.from(link['student'] as Map? ?? {});

      if (!mounted) return;
      setState(() {
        _linked = true;
        _codeController.clear();
      });
      await _loadLinks();

      if (!mounted) return;
      await showDialog<void>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          backgroundColor: const Color(0xFF111827),
          title: const Text(
            'Waiting for approval',
            style: TextStyle(color: Colors.white),
          ),
          content: Text(
            'A request was sent to ${student['name'] ?? 'your child'}. '
            'They must approve it in their HostelGuard app before you can see '
            'any safety information.',
            style: const TextStyle(color: Colors.white70, height: 1.45),
          ),
          actions: [
            FilledButton(
              onPressed: () => Navigator.of(dialogContext).pop(),
              child: const Text('Got it'),
            ),
          ],
        ),
      );
    } on ApiException catch (error) {
      if (mounted) setState(() => _error = error.message);
    } catch (error) {
      if (mounted) setState(() => _error = 'Network error: $error');
    } finally {
      if (mounted) setState(() => _submitting = false);
    }
  }

  Future<void> _revoke(String linkId) async {
    try {
      await ApiService.revokeLink(linkId);
      await _loadLinks();
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Link revoked')),
      );
    } on ApiException catch (error) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(error.message)),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    return PopScope(
      canPop: true,
      onPopInvokedWithResult: (didPop, _) {},
      child: Scaffold(
        appBar: AppBar(
          title: const Text('Link a child'),
          leading: IconButton(
            icon: const Icon(Icons.close_rounded),
            onPressed: () => Navigator.of(context).pop(_linked),
          ),
        ),
        body: ListView(
          padding: const EdgeInsets.all(24),
          children: [
            const Icon(
              Icons.vpn_key_rounded,
              size: 52,
              color: Color(0xFF2DD4BF),
            ),
            const SizedBox(height: 14),
            const Text(
              'Enter the one-time code',
              textAlign: TextAlign.center,
              style: TextStyle(
                color: Colors.white,
                fontSize: 20,
                fontWeight: FontWeight.w700,
              ),
            ),
            const SizedBox(height: 8),
            const Text(
              'Your child generates a code in their app under “Parent access”. '
              'Codes expire in 24 hours and can only be used once. After you '
              'enter it, they still have to approve the request.',
              textAlign: TextAlign.center,
              style: TextStyle(color: Colors.white60, height: 1.45),
            ),
            const SizedBox(height: 24),
            TextField(
              controller: _codeController,
              autocorrect: false,
              textCapitalization: TextCapitalization.characters,
              textAlign: TextAlign.center,
              style: const TextStyle(
                color: Colors.white,
                fontSize: 18,
                letterSpacing: 2,
                fontWeight: FontWeight.w600,
              ),
              decoration: const InputDecoration(
                labelText: 'Invite code',
                hintText: 'HGP-XXXX-XXXX-XXXX-XXXX',
                hintStyle: TextStyle(color: Colors.white24, letterSpacing: 1),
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
            const SizedBox(height: 20),
            FilledButton(
              onPressed: _submitting ? null : _submit,
              style: FilledButton.styleFrom(
                backgroundColor: const Color(0xFF0F766E),
                padding: const EdgeInsets.symmetric(vertical: 16),
              ),
              child: _submitting
                  ? const SizedBox(
                      height: 20,
                      width: 20,
                      child: CircularProgressIndicator(
                        strokeWidth: 2,
                        color: Colors.white,
                      ),
                    )
                  : const Text('Send link request'),
            ),
            const SizedBox(height: 32),
            const Text(
              'Your link requests',
              style: TextStyle(
                color: Colors.white,
                fontSize: 16,
                fontWeight: FontWeight.w700,
              ),
            ),
            const SizedBox(height: 10),
            if (_loadingLinks)
              const Padding(
                padding: EdgeInsets.all(24),
                child: Center(
                  child: CircularProgressIndicator(color: Color(0xFF2DD4BF)),
                ),
              )
            else if (_links.isEmpty)
              const EmptyState(
                icon: Icons.link_off_rounded,
                title: 'No links yet',
                message: 'A child appears here after you redeem their invite code.',
              )
            else
              for (final link in _links)
                _LinkTile(link: link, onRevoke: () => _revoke(link['id'].toString())),
          ],
        ),
      ),
    );
  }
}

class _LinkTile extends StatelessWidget {
  const _LinkTile({required this.link, required this.onRevoke});

  final Map<String, dynamic> link;
  final VoidCallback onRevoke;

  @override
  Widget build(BuildContext context) {
    final student = Map<String, dynamic>.from(link['student'] as Map? ?? {});
    final status = link['status']?.toString() ?? 'PENDING';
    final active = status == 'ACTIVE';

    return Card(
      margin: const EdgeInsets.only(bottom: 10),
      child: ListTile(
        leading: Icon(
          active ? Icons.check_circle_rounded : Icons.hourglass_top_rounded,
          color: active ? const Color(0xFF34D399) : const Color(0xFFF59E0B),
        ),
        title: Text(
          student['name']?.toString() ?? 'Child',
          style: const TextStyle(color: Colors.white, fontWeight: FontWeight.w600),
        ),
        subtitle: Text(
          active
              ? 'Active since ${formatDay(DateTime.tryParse(link['consentAt']?.toString() ?? ''))}'
              : status == 'PENDING'
                  ? 'Waiting for your child to approve'
                  : 'Revoked',
          style: const TextStyle(color: Colors.white54, fontSize: 12),
        ),
        trailing: active || status == 'PENDING'
            ? IconButton(
                tooltip: 'Revoke',
                onPressed: onRevoke,
                icon: const Icon(Icons.link_off_rounded, color: Colors.white38),
              )
            : null,
      ),
    );
  }
}
