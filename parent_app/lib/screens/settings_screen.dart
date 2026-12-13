import 'package:flutter/material.dart';

import '../config.dart';
import '../services/api.dart';
import '../util/format.dart';
import '../widgets/empty_state.dart';
import 'login_screen.dart';

/// Guardian-side controls. Everything here affects only this parent's own
/// account or notification delivery — never the child's data, and never the
/// institution's policy.
class SettingsScreen extends StatefulWidget {
  const SettingsScreen({super.key});

  @override
  State<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends State<SettingsScreen> {
  bool _loading = true;
  bool _saving = false;
  String? _error;
  String? _name;

  bool _notificationsEnabled = true;
  TimeOfDay? _quietStart;
  TimeOfDay? _quietEnd;
  String _timezone = 'Asia/Kolkata';

  List<Map<String, dynamic>> _links = const [];

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    if (mounted) setState(() => _loading = true);
    try {
      final results = await Future.wait([
        ApiService.preferences(),
        ApiService.links(),
        ApiService.userName(),
      ]);

      if (!mounted) return;
      final prefs = results[0] as Map<String, dynamic>;
      setState(() {
        _notificationsEnabled = prefs['notificationsEnabled'] as bool? ?? true;
        _quietStart = _parseTime(prefs['quietHoursStart']?.toString());
        _quietEnd = _parseTime(prefs['quietHoursEnd']?.toString());
        _timezone = prefs['timezone']?.toString() ?? 'Asia/Kolkata';
        _links = results[1] as List<Map<String, dynamic>>;
        _name = results[2] as String?;
        _error = null;
      });
    } on ApiException catch (error) {
      if (mounted) setState(() => _error = error.message);
    } catch (error) {
      if (mounted) setState(() => _error = 'Could not load settings. $error');
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  TimeOfDay? _parseTime(String? value) {
    if (value == null || !value.contains(':')) return null;
    final parts = value.split(':');
    final hour = int.tryParse(parts[0]);
    final minute = int.tryParse(parts.length > 1 ? parts[1] : '');
    if (hour == null || minute == null) return null;
    return TimeOfDay(hour: hour, minute: minute);
  }

  String _formatTime(TimeOfDay? value) {
    if (value == null) return 'Off';
    return '${value.hour.toString().padLeft(2, '0')}:'
        '${value.minute.toString().padLeft(2, '0')}';
  }

  Future<void> _saveQuietHours() async {
    setState(() => _saving = true);
    try {
      await ApiService.updatePreferences({
        'notificationsEnabled': _notificationsEnabled,
        'quietHoursStart':
            _quietStart == null ? null : _formatTime(_quietStart),
        'quietHoursEnd': _quietEnd == null ? null : _formatTime(_quietEnd),
      });
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Notification settings saved')),
      );
    } on ApiException catch (error) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(error.message)),
      );
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Future<void> _toggleNotifications(bool value) async {
    setState(() => _notificationsEnabled = value);
    try {
      await ApiService.updatePreferences({'notificationsEnabled': value});
    } on ApiException catch (error) {
      if (!mounted) return;
      // Roll the switch back: the server did not accept the change.
      setState(() => _notificationsEnabled = !value);
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(error.message)),
      );
    }
  }

  Future<void> _pickQuietHour({required bool start}) async {
    final initial = (start ? _quietStart : _quietEnd) ??
        const TimeOfDay(hour: 22, minute: 0);
    final picked = await showTimePicker(
      context: context,
      initialTime: initial,
      helpText: start ? 'Quiet hours start' : 'Quiet hours end',
    );
    if (picked == null || !mounted) return;
    setState(() {
      if (start) {
        _quietStart = picked;
      } else {
        _quietEnd = picked;
      }
    });
    await _saveQuietHours();
  }

  Future<void> _clearQuietHours() async {
    setState(() {
      _quietStart = null;
      _quietEnd = null;
    });
    await _saveQuietHours();
  }

  Future<void> _revoke(String linkId, String studentName) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        backgroundColor: const Color(0xFF111827),
        title: const Text(
          'Stop sharing?',
          style: TextStyle(color: Colors.white),
        ),
        content: Text(
          'You will lose access to $studentName’s status immediately. '
          'They can invite you again later.',
          style: const TextStyle(color: Colors.white70, height: 1.45),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: const Color(0xFFB91C1C)),
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text('Revoke'),
          ),
        ],
      ),
    );
    if (confirmed != true) return;

    try {
      await ApiService.revokeLink(linkId);
      await _load();
    } on ApiException catch (error) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(error.message)),
      );
    }
  }

  Future<void> _logout() async {
    await ApiService.logout();
    if (!mounted) return;
    Navigator.of(context).pushAndRemoveUntil(
      MaterialPageRoute(builder: (_) => const LoginScreen()),
      (_) => false,
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Settings')),
      body: _loading
          ? const Center(child: CircularProgressIndicator(color: Color(0xFF2DD4BF)))
          : RefreshIndicator(
              onRefresh: _load,
              child: ListView(
                physics: const AlwaysScrollableScrollPhysics(),
                padding: const EdgeInsets.all(20),
                children: [
                  if (_error != null) ...[
                    InfoBanner(text: _error!, icon: Icons.cloud_off_rounded),
                    const SizedBox(height: 16),
                  ],
                  _SectionHeader(
                    title: _name == null || _name!.isEmpty
                        ? 'Your account'
                        : _name!,
                  ),
                  Card(
                    child: Column(
                      children: [
                        SwitchListTile(
                          value: _notificationsEnabled,
                          onChanged: _toggleNotifications,
                          activeTrackColor: const Color(0xFF0F766E),
                          title: const Text(
                            'Notifications',
                            style: TextStyle(color: Colors.white),
                          ),
                          subtitle: const Text(
                            'SOS and leave updates for linked children',
                            style: TextStyle(color: Colors.white54, fontSize: 12),
                          ),
                        ),
                        const Divider(color: Color(0xFF1F2937), height: 1),
                        ListTile(
                          title: const Text(
                            'Quiet hours',
                            style: TextStyle(color: Colors.white),
                          ),
                          subtitle: Text(
                            _quietStart == null || _quietEnd == null
                                ? 'Urgent SOS still breaks through'
                                : '${_formatTime(_quietStart)} – ${_formatTime(_quietEnd)} · '
                                    'urgent SOS still breaks through',
                            style: const TextStyle(
                              color: Colors.white54,
                              fontSize: 12,
                              height: 1.4,
                            ),
                          ),
                          trailing: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              TextButton(
                                onPressed: () => _pickQuietHour(start: true),
                                child: Text(_formatTime(_quietStart)),
                              ),
                              const Text('–', style: TextStyle(color: Colors.white38)),
                              TextButton(
                                onPressed: () => _pickQuietHour(start: false),
                                child: Text(_formatTime(_quietEnd)),
                              ),
                            ],
                          ),
                        ),
                        if (_quietStart != null || _quietEnd != null)
                          Align(
                            alignment: Alignment.centerRight,
                            child: Padding(
                              padding: const EdgeInsets.only(right: 8, bottom: 6),
                              child: TextButton(
                                onPressed: _saving ? null : _clearQuietHours,
                                child: const Text('Clear quiet hours'),
                              ),
                            ),
                          ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 22),
                  const _SectionHeader(title: 'Shared with me'),
                  if (_links.isEmpty)
                    const Card(
                      child: Padding(
                        padding: EdgeInsets.all(18),
                        child: Text(
                          'No children linked yet.',
                          style: TextStyle(color: Colors.white54),
                        ),
                      ),
                    )
                  else
                    for (final link in _links)
                      _LinkCard(
                        link: link,
                        onRevoke: () => _revoke(
                          link['id'].toString(),
                          Map<String, dynamic>.from(link['student'] as Map? ?? {})[
                                      'name']
                                  ?.toString() ??
                              'your child',
                        ),
                      ),
                  const SizedBox(height: 22),
                  const _SectionHeader(title: 'About'),
                  Card(
                    child: Padding(
                      padding: const EdgeInsets.all(18),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          const Text(
                            AppConfig.emergencyNotice,
                            style: TextStyle(color: Colors.white70, height: 1.45),
                          ),
                          const SizedBox(height: 12),
                          Text(
                            'This app is read-only. It cannot raise an SOS, '
                            'approve leave, or contact the hostel on your behalf. '
                            'Quiet hours use $_timezone.',
                            style: const TextStyle(
                              color: Colors.white38,
                              fontSize: 12,
                              height: 1.45,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                  const SizedBox(height: 22),
                  OutlinedButton.icon(
                    onPressed: _logout,
                    icon: const Icon(Icons.logout_rounded),
                    label: const Text('Sign out'),
                    style: OutlinedButton.styleFrom(
                      foregroundColor: Colors.white70,
                      side: const BorderSide(color: Color(0xFF1F2937)),
                      padding: const EdgeInsets.symmetric(vertical: 14),
                    ),
                  ),
                  const SizedBox(height: 24),
                ],
              ),
            ),
    );
  }
}

class _SectionHeader extends StatelessWidget {
  const _SectionHeader({required this.title});

  final String title;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(left: 6, bottom: 8),
      child: Text(
        title.toUpperCase(),
        style: const TextStyle(
          color: Colors.white38,
          fontSize: 11,
          fontWeight: FontWeight.w700,
          letterSpacing: 1.1,
        ),
      ),
    );
  }
}

class _LinkCard extends StatelessWidget {
  const _LinkCard({required this.link, required this.onRevoke});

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
                  ? 'Waiting for approval'
                  : 'Revoked',
          style: const TextStyle(color: Colors.white54, fontSize: 12),
        ),
        trailing: active || status == 'PENDING'
            ? TextButton(
                onPressed: onRevoke,
                child: const Text(
                  'Revoke',
                  style: TextStyle(color: Color(0xFFF87171)),
                ),
              )
            : null,
      ),
    );
  }
}
