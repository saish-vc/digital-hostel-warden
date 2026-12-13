import 'package:flutter/material.dart';

import '../config.dart';
import '../models/child.dart';
import '../services/api.dart';
import '../services/socket.dart';
import '../util/format.dart';
import '../widgets/empty_state.dart';
import '../widgets/status_pill.dart';
import 'child_detail_screen.dart';
import 'link_child_screen.dart';
import 'login_screen.dart';
import 'settings_screen.dart';

class HomeScreen extends StatefulWidget {
  const HomeScreen({super.key});

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> {
  List<ChildSummary> _children = const [];
  bool _loading = true;
  String? _error;

  @override
  void initState() {
    super.initState();
    _bootstrap();
  }

  Future<void> _bootstrap() async {
    final token = await ApiService.token;
    if (token != null && token.isNotEmpty) {
      SocketService.instance.connect(
        token,
        onChildEvent: (_, _) => _load(silent: true),
      );
    }
    await _load();
  }

  @override
  void dispose() {
    SocketService.instance.disconnect();
    super.dispose();
  }

  Future<void> _load({bool silent = false}) async {
    if (!silent && mounted) setState(() => _loading = true);
    try {
      final children = await ApiService.children();
      if (!mounted) return;
      setState(() {
        _children = children;
        _error = null;
      });
    } on ApiException catch (error) {
      if (error.statusCode == 401) {
        await _forceLogin();
        return;
      }
      if (mounted) setState(() => _error = error.message);
    } catch (error) {
      if (mounted) setState(() => _error = 'Could not refresh. $error');
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _forceLogin() async {
    await ApiService.logout();
    if (!mounted) return;
    Navigator.of(context).pushAndRemoveUntil(
      MaterialPageRoute(builder: (_) => const LoginScreen()),
      (_) => false,
    );
  }

  Future<void> _openLinkChild() async {
    final linked = await Navigator.of(context).push<bool>(
      MaterialPageRoute(builder: (_) => const LinkChildScreen()),
    );
    if (linked == true) {
      await _load();
    }
  }

  Future<void> _openSettings() async {
    await Navigator.of(context).push(
      MaterialPageRoute(builder: (_) => const SettingsScreen()),
    );
    await _load(silent: true);
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('My children'),
        actions: [
          IconButton(
            tooltip: 'Link a child',
            onPressed: _openLinkChild,
            icon: const Icon(Icons.person_add_alt_1_rounded),
          ),
          IconButton(
            tooltip: 'Settings',
            onPressed: _openSettings,
            icon: const Icon(Icons.settings_outlined),
          ),
        ],
      ),
      floatingActionButton: _children.isEmpty
          ? null
          : FloatingActionButton.extended(
              onPressed: _openLinkChild,
              backgroundColor: const Color(0xFF0F766E),
              icon: const Icon(Icons.add_link_rounded),
              label: const Text('Link child'),
            ),
      body: RefreshIndicator(
        onRefresh: _load,
        child: ListView(
          physics: const AlwaysScrollableScrollPhysics(),
          padding: const EdgeInsets.fromLTRB(20, 12, 20, 96),
          children: [
            const InfoBanner(text: AppConfig.emergencyNotice),
            const SizedBox(height: 18),
            if (_loading)
              const Padding(
                padding: EdgeInsets.only(top: 80),
                child: Center(
                  child: CircularProgressIndicator(color: Color(0xFF2DD4BF)),
                ),
              )
            else if (_error != null)
              EmptyState(
                icon: Icons.cloud_off_rounded,
                title: 'Can’t refresh right now',
                message: '$_error\nPull down to try again.',
                action: FilledButton.tonal(
                  onPressed: _load,
                  child: const Text('Retry'),
                ),
              )
            else if (_children.isEmpty)
              EmptyState(
                icon: Icons.family_restroom_rounded,
                title: 'No child linked yet',
                message:
                    'Ask your child for a one-time invite code in their HostelGuard app, then link it here. They approve the link before anything is shared.',
                action: FilledButton(
                  onPressed: _openLinkChild,
                  style: FilledButton.styleFrom(
                    backgroundColor: const Color(0xFF0F766E),
                  ),
                  child: const Text('Enter invite code'),
                ),
              )
            else ...[
              for (final child in _children) ...[
                _ChildCard(
                  child: child,
                  onTap: () async {
                    await Navigator.of(context).push(
                      MaterialPageRoute(
                        builder: (_) => ChildDetailScreen(child: child),
                      ),
                    );
                    await _load(silent: true);
                  },
                ),
                const SizedBox(height: 14),
              ],
              const SizedBox(height: 8),
              const Text(
                'Every status is the server’s latest snapshot. If something '
                'looks urgent, call the warden desk — do not wait for the app.',
                textAlign: TextAlign.center,
                style: TextStyle(color: Colors.white38, fontSize: 12, height: 1.45),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _ChildCard extends StatelessWidget {
  const _ChildCard({required this.child, required this.onTap});

  final ChildSummary child;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final sos = child.hasActiveSos;
    return Card(
      clipBehavior: Clip.antiAlias,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(18),
        side: BorderSide(
          color: sos ? const Color(0xFF7F1D1D) : const Color(0xFF1F2937),
        ),
      ),
      child: InkWell(
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.all(18),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  CircleAvatar(
                    radius: 23,
                    backgroundColor: const Color(0xFF0F766E).withValues(alpha: 0.25),
                    child: Text(
                      child.name.isEmpty ? '?' : child.name[0].toUpperCase(),
                      style: const TextStyle(
                        color: Color(0xFF5EEAD4),
                        fontWeight: FontWeight.bold,
                        fontSize: 19,
                      ),
                    ),
                  ),
                  const SizedBox(width: 14),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          child.name,
                          style: const TextStyle(
                            color: Colors.white,
                            fontSize: 18,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                        const SizedBox(height: 3),
                        Text(
                          'Updated ${relativeSince(child.updatedAt)}',
                          style: const TextStyle(color: Colors.white38, fontSize: 12),
                        ),
                      ],
                    ),
                  ),
                  StatusPill(status: child.status),
                ],
              ),
              if (child.activeAlert != null) ...[
                const SizedBox(height: 14),
                _SummaryRow(
                  icon: Icons.sos_rounded,
                  color: const Color(0xFFF87171),
                  text:
                      '${prettyEnum(child.activeAlert!['type']?.toString() ?? 'SOS')} · '
                      '${prettyEnum(child.activeAlert!['status']?.toString() ?? '')} · '
                      '${formatTimestamp(DateTime.tryParse(child.activeAlert!['createdAt']?.toString() ?? ''))}',
                ),
              ],
              if (child.activeLeave != null) ...[
                const SizedBox(height: 10),
                _SummaryRow(
                  icon: Icons.directions_walk_rounded,
                  color: const Color(0xFF38BDF8),
                  text:
                      '${prettyEnum(child.activeLeave!['type']?.toString() ?? 'Leave')} · '
                      'returns ${formatTimestamp(DateTime.tryParse(child.activeLeave!['expectedReturn']?.toString() ?? ''))}',
                ),
              ],
              const SizedBox(height: 12),
              const Row(
                children: [
                  Text(
                    'View alerts & leaves',
                    style: TextStyle(color: Color(0xFF5EEAD4), fontSize: 13),
                  ),
                  SizedBox(width: 4),
                  Icon(Icons.chevron_right_rounded, size: 18, color: Color(0xFF5EEAD4)),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _SummaryRow extends StatelessWidget {
  const _SummaryRow({required this.icon, required this.color, required this.text});

  final IconData icon;
  final Color color;
  final String text;

  @override
  Widget build(BuildContext context) {
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Icon(icon, size: 17, color: color),
        const SizedBox(width: 8),
        Expanded(
          child: Text(
            text,
            style: const TextStyle(color: Colors.white70, fontSize: 13, height: 1.35),
          ),
        ),
      ],
    );
  }
}
