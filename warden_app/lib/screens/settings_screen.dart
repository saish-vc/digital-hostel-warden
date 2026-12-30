import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:package_info_plus/package_info_plus.dart';

import '../config.dart';
import '../services/api.dart';
import '../services/device_service.dart';
import '../services/formatting.dart';
import '../services/gate_device_store.dart';
import '../services/notifications.dart';
import '../services/push.dart';
import '../services/reliability.dart';
import '../services/socket.dart';
import '../state/app_scope.dart';
import '../theme.dart';
import '../widgets/indicators.dart';

class SettingsScreen extends StatefulWidget {
  const SettingsScreen({super.key});

  @override
  State<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends State<SettingsScreen> {
  late Future<bool> _notificationsEnabled;
  bool _refreshing = false;
  bool _onDuty = false;
  bool _secureScreen = false;
  final TextEditingController _gateLabelController =
      TextEditingController(text: 'Gate phone');
  GateDeviceCredentials? _gateDevice;
  int _pendingOverrides = 0;
  bool _gateBusy = false;

  @override
  void initState() {
    super.initState();
    _notificationsEnabled = NotificationService.areNotificationsEnabled();
    Reliability.refreshBattery();
    _loadDevicePrefs();
    WidgetsBinding.instance.addPostFrameCallback((_) => _loadGateState());
  }

  @override
  void dispose() {
    _gateLabelController.dispose();
    super.dispose();
  }

  Future<void> _loadGateState() async {
    if (!mounted) return;
    final leaves = AppScope.read(context).leaves;
    final device = await leaves.currentGateDevice();
    final pending = await leaves.pendingOverrideCount();
    if (!mounted) return;
    setState(() {
      _gateDevice = device;
      _pendingOverrides = pending;
    });
  }

  Future<void> _enrollGateDevice() async {
    if (_gateBusy) return;
    final leaves = AppScope.read(context).leaves;
    final label = _gateLabelController.text.trim().isEmpty
        ? 'Gate phone'
        : _gateLabelController.text.trim();
    setState(() => _gateBusy = true);
    try {
      final device = await leaves.enrollGateDevice(label);
      if (!mounted) return;
      setState(() {
        _gateDevice = device;
        _gateBusy = false;
      });
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text(
            'This phone is enrolled as a campus gate device. The signing key is kept in secure storage.',
          ),
        ),
      );
    } on ApiException catch (error) {
      if (!mounted) return;
      setState(() => _gateBusy = false);
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(error.message), backgroundColor: AppColors.pending),
      );
    } catch (_) {
      if (!mounted) return;
      setState(() => _gateBusy = false);
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Could not enroll this phone. Check the connection and try again.'),
          backgroundColor: AppColors.pending,
        ),
      );
    }
  }

  Future<void> _resetGateDevice() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Reset gate device?'),
        content: const Text(
          'This revokes the phone\'s enrollment on the server and deletes the '
          'signing key from this phone. Gate checks on this phone stop working '
          'until it is enrolled again.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: AppColors.pending),
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text('Reset device'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    final leaves = AppScope.read(context).leaves;
    setState(() => _gateBusy = true);
    try {
      await leaves.resetGateDevice();
      if (!mounted) return;
      setState(() {
        _gateDevice = null;
        _gateBusy = false;
      });
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Gate device reset.')),
      );
    } on ApiException catch (error) {
      if (!mounted) return;
      setState(() => _gateBusy = false);
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(error.message), backgroundColor: AppColors.pending),
      );
    } catch (_) {
      if (!mounted) return;
      setState(() => _gateBusy = false);
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Could not reset the gate device.'),
          backgroundColor: AppColors.pending,
        ),
      );
    }
  }

  Future<void> _syncOverrides() async {
    final leaves = AppScope.read(context).leaves;
    await leaves.syncPendingOverrides();
    await _loadGateState();
  }

  Future<void> _loadDevicePrefs() async {
    final onDuty = await DevicePrefs.onDuty();
    final secure = await DevicePrefs.secureScreen();
    if (!mounted) return;
    setState(() {
      _onDuty = onDuty;
      _secureScreen = secure;
    });
  }

  Future<void> _toggleOnDuty(bool value) async {
    setState(() => _onDuty = value);
    await DevicePrefs.setOnDuty(value);
    await DeviceService.setOnDuty(value);
  }

  Future<void> _toggleSecure(bool value) async {
    setState(() => _secureScreen = value);
    await DevicePrefs.setSecureScreen(value);
    await DeviceService.setSecure(value);
  }

  void _recheck() {
    setState(() {
      _notificationsEnabled = NotificationService.areNotificationsEnabled();
    });
    PushService.instance.refreshPermission();
    Reliability.refreshBattery();
  }

  Future<void> _enableNotifications() async {
    final granted = await NotificationService.requestPermission();
    await PushService.instance.start();
    _recheck();
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          granted
              ? 'Notifications allowed. Send a test below.'
              : 'Still blocked. Open Android Settings › Apps › HostelGuard Warden › '
                  'Notifications to allow them.',
        ),
      ),
    );
  }

  Future<void> _refreshAll() async {
    final app = AppScope.read(context);
    setState(() => _refreshing = true);
    await app.reloadAll();
    await _loadGateState();
    if (!mounted) return;
    setState(() => _refreshing = false);
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('Alert board and leave desk refreshed.')),
    );
  }

  Future<void> _logout() async {
    final app = AppScope.read(context);
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Sign out?'),
        content: const Text(
          'This device stops receiving push alerts until a warden signs in again.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: AppColors.pending),
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text('Sign out'),
          ),
        ],
      ),
    );
    if (confirmed != true) return;
    await app.logout();
  }

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    final user = app.user;

    return Scaffold(
      appBar: AppBar(
        title: const Text(
          'Settings',
          style: TextStyle(fontWeight: FontWeight.w700),
        ),
        actions: const [
          Padding(
            padding: EdgeInsets.only(right: 14),
            child: Center(child: ConnectionDot()),
          ),
        ],
      ),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 28),
        children: [
          Container(
            padding: const EdgeInsets.all(14),
            decoration: BoxDecoration(
              color: AppColors.surface,
              borderRadius: BorderRadius.circular(14),
              border: Border.all(color: AppColors.border),
            ),
            child: Row(
              children: [
                CircleAvatar(
                  radius: 23,
                  backgroundColor: AppColors.accent.withValues(alpha: 0.16),
                  child: Text(
                    initials(user?.name ?? 'Warden'),
                    style: const TextStyle(
                      color: AppColors.accent,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        (user?.name ?? '').isEmpty ? 'Warden' : user!.name,
                        style: const TextStyle(
                          fontSize: 16,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        '${user?.role ?? 'WARDEN'} · signed in',
                        style: const TextStyle(
                          color: AppColors.muted,
                          fontSize: 12,
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 14),
          _Section(
            title: 'PUSH NOTIFICATIONS',
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                ValueListenableBuilder<PushPermissionState>(
                  valueListenable: PushService.instance.permission,
                  builder: (context, state, _) {
                    return Column(
                      children: [
                        _StatusRow(
                          label: 'Firebase permission',
                          value: switch (state) {
                            PushPermissionState.granted => 'Granted',
                            PushPermissionState.denied => 'Blocked',
                            PushPermissionState.unsupported => 'Unavailable',
                            PushPermissionState.unknown => 'Not asked yet',
                          },
                          ok: state == PushPermissionState.granted,
                        ),
                        FutureBuilder<bool>(
                          future: _notificationsEnabled,
                          builder: (context, snapshot) {
                            final enabled = snapshot.data;
                            return _StatusRow(
                              label: 'Android notifications',
                              value: enabled == null
                                  ? 'Checking…'
                                  : enabled
                                      ? 'Allowed'
                                      : 'Blocked',
                              ok: enabled == true,
                            );
                          },
                        ),
                        _StatusRow(
                          label: 'Server registration',
                          value: app.pushRegistered ? 'Registered' : 'Pending',
                          ok: app.pushRegistered,
                        ),
                        const _StatusRow(
                          label: 'Channel',
                          value: '${NotificationService.channelId} · max',
                          ok: true,
                        ),
                      ],
                    );
                  },
                ),
                const SizedBox(height: 8),
                Row(
                  children: [
                    Expanded(
                      child: OutlinedButton.icon(
                        onPressed: _enableNotifications,
                        icon: const Icon(Icons.notifications_active_outlined, size: 18),
                        label: const Text('Enable'),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: OutlinedButton.icon(
                        onPressed: _recheck,
                        icon: const Icon(Icons.refresh, size: 18),
                        label: const Text('Re-check'),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                SizedBox(
                  width: double.infinity,
                  child: FilledButton.tonalIcon(
                    onPressed: () async {
                      await NotificationService.showTest();
                      if (!context.mounted) return;
                      ScaffoldMessenger.of(context).showSnackBar(
                        const SnackBar(
                          content: Text('Test notification sent to the tray.'),
                        ),
                      );
                    },
                    icon: const Icon(Icons.campaign_outlined, size: 18),
                    label: const Text('Send test notification'),
                  ),
                ),
                const SizedBox(height: 8),
                const Text(
                  'Alerts also arrive through the live socket while the app is '
                  'open. If Android blocks notifications, the in-app board still '
                  'updates.',
                  style: TextStyle(color: AppColors.faint, fontSize: 11),
                ),
              ],
            ),
          ),
          const SizedBox(height: 14),
          _Section(
            title: 'DELIVERY RELIABILITY',
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                ValueListenableBuilder<bool?>(
                  valueListenable: Reliability.batteryOptimized,
                  builder: (context, optimized, _) => _StatusRow(
                    label: 'Battery optimisation',
                    value: optimized == null
                        ? 'Unknown'
                        : optimized
                            ? 'On — Android may delay alerts'
                            : 'Unrestricted',
                    ok: optimized == false,
                  ),
                ),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  dense: true,
                  value: _onDuty,
                  onChanged: _toggleOnDuty,
                  title: const Text(
                    'On-duty mode',
                    style: TextStyle(fontSize: 13),
                  ),
                  subtitle: const Text(
                    'Keeps the live socket in a foreground service while this '
                    'phone is on duty.',
                    style: TextStyle(fontSize: 11, color: AppColors.faint),
                  ),
                ),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  dense: true,
                  value: _secureScreen,
                  onChanged: _toggleSecure,
                  title: const Text(
                    'Hide screen in recents',
                    style: TextStyle(fontSize: 13),
                  ),
                  subtitle: const Text(
                    'Blocks screenshots and the task-switcher preview of '
                    'student medical data.',
                    style: TextStyle(fontSize: 11, color: AppColors.faint),
                  ),
                ),
                const SizedBox(height: 6),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    OutlinedButton(
                      onPressed: Reliability.requestBatteryExemption,
                      child: const Text('Battery exemption'),
                    ),
                    OutlinedButton(
                      onPressed: Reliability.openAppNotificationSettings,
                      child: const Text('App settings'),
                    ),
                    OutlinedButton(
                      onPressed: Reliability.openChannelSettings,
                      child: const Text('Alert channel'),
                    ),
                    OutlinedButton(
                      onPressed: Reliability.openDndAccess,
                      child: const Text('Do Not Disturb'),
                    ),
                    OutlinedButton(
                      onPressed: Reliability.openFullScreenIntentSettings,
                      child: const Text('Full-screen alerts'),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                const Text(
                  'The SMS escalation is server-side and still runs if this '
                  'phone is offline or muted.',
                  style: TextStyle(color: AppColors.faint, fontSize: 11),
                ),
              ],
            ),
          ),
          const SizedBox(height: 14),
          _Section(
            title: 'GATE DEVICE',
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                _StatusRow(
                  label: 'Enrollment',
                  value: _gateDevice == null
                      ? 'Not enrolled'
                      : 'Enrolled · ${_gateDevice!.label}',
                  ok: _gateDevice != null,
                ),
                if (_gateDevice != null) ...[
                  _StatusRow(
                    label: 'Device ID',
                    value: _shortId(_gateDevice!.deviceId),
                    ok: true,
                    wrap: true,
                  ),
                  _StatusRow(
                    label: 'Campus',
                    value: _shortId(_gateDevice!.campusId),
                    ok: true,
                    wrap: true,
                  ),
                  const SizedBox(height: 6),
                  const Text(
                    'The HMAC signing key was shown once at enrollment and is '
                    'stored in Android secure storage. It never leaves the phone.',
                    style: TextStyle(color: AppColors.faint, fontSize: 11),
                  ),
                  const SizedBox(height: 8),
                  SizedBox(
                    width: double.infinity,
                    child: OutlinedButton.icon(
                      onPressed: _gateBusy ? null : _resetGateDevice,
                      style: OutlinedButton.styleFrom(
                        foregroundColor: AppColors.pending,
                        side: BorderSide(
                          color: AppColors.pending.withValues(alpha: 0.5),
                        ),
                      ),
                      icon: const Icon(Icons.link_off, size: 18),
                      label: Text(
                        _gateBusy ? 'Working…' : 'Reset gate device',
                      ),
                    ),
                  ),
                ] else ...[
                  const SizedBox(height: 6),
                  const Text(
                    'Enroll this phone to scan students\' rotating QR passes at '
                    'the gate. The device is bound to your campus and signs a '
                    'single-use challenge for every scan.',
                    style: TextStyle(color: AppColors.faint, fontSize: 11),
                  ),
                  const SizedBox(height: 8),
                  TextField(
                    controller: _gateLabelController,
                    maxLength: 80,
                    decoration: const InputDecoration(
                      labelText: 'Device label',
                      hintText: 'Main gate phone 1',
                      prefixIcon: Icon(Icons.phone_android),
                    ),
                  ),
                  const SizedBox(height: 8),
                  SizedBox(
                    width: double.infinity,
                    child: FilledButton.tonalIcon(
                      onPressed: _gateBusy ? null : _enrollGateDevice,
                      icon: _gateBusy
                          ? const SizedBox(
                              width: 16,
                              height: 16,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            )
                          : const Icon(Icons.verified_user_outlined, size: 18),
                      label: Text(
                        _gateBusy ? 'Enrolling…' : 'Enroll this phone',
                      ),
                    ),
                  ),
                ],
                const SizedBox(height: 10),
                _StatusRow(
                  label: 'Offline overrides',
                  value: _pendingOverrides == 0
                      ? 'None pending'
                      : '$_pendingOverrides pending',
                  ok: _pendingOverrides == 0,
                ),
                if (_pendingOverrides > 0) ...[
                  const SizedBox(height: 4),
                  SizedBox(
                    width: double.infinity,
                    child: OutlinedButton.icon(
                      onPressed: _syncOverrides,
                      icon: const Icon(Icons.cloud_upload_outlined, size: 18),
                      label: const Text('Sync offline overrides now'),
                    ),
                  ),
                ],
              ],
            ),
          ),
          const SizedBox(height: 14),
          _Section(
            title: 'CONNECTION',
            child: Column(
              children: [
                ValueListenableBuilder<SocketStatus>(
                  valueListenable: SocketService.instance.status,
                  builder: (context, status, _) {
                    return _StatusRow(
                      label: 'Live socket',
                      value: switch (status) {
                        SocketStatus.connected => 'Connected',
                        SocketStatus.connecting => 'Connecting',
                        SocketStatus.disconnected => 'Offline',
                      },
                      ok: status == SocketStatus.connected,
                    );
                  },
                ),
                _StatusRow(
                  label: 'Server',
                  value: AppConfig.apiBase,
                  ok: true,
                  wrap: true,
                ),
                _StatusRow(
                  label: 'Board synced',
                  value: timeHms(app.alerts.lastUpdated),
                  ok: app.alerts.lastUpdated != null,
                ),
                _StatusRow(
                  label: 'Leaves synced',
                  value: timeHms(app.leaves.lastUpdated),
                  ok: app.leaves.lastUpdated != null,
                ),
              ],
            ),
          ),
          const SizedBox(height: 14),
          _Section(
            title: 'APP',
            child: FutureBuilder<PackageInfo>(
              future: PackageInfo.fromPlatform(),
              builder: (context, snapshot) {
                final info = snapshot.data;
                return Column(
                  children: [
                    _StatusRow(
                      label: 'Version',
                      value: info == null
                          ? AppConfig.version
                          : '${info.version} (${info.buildNumber})',
                      ok: true,
                    ),
                    _StatusRow(
                      label: 'Package',
                      value: info?.packageName ?? 'com.hostelguard.warden',
                      ok: true,
                      wrap: true,
                    ),
                    _StatusRow(
                      label: 'Build',
                      value: kReleaseMode
                          ? 'Release'
                          : kProfileMode
                              ? 'Profile'
                              : 'Debug',
                      ok: true,
                    ),
                  ],
                );
              },
            ),
          ),
          const SizedBox(height: 16),
          SizedBox(
            width: double.infinity,
            child: OutlinedButton.icon(
              onPressed: _refreshing ? null : _refreshAll,
              icon: _refreshing
                  ? const SizedBox(
                      width: 16,
                      height: 16,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Icon(Icons.sync, size: 18),
              label: Text(_refreshing ? 'Refreshing…' : 'Refresh all data'),
            ),
          ),
          const SizedBox(height: 8),
          SizedBox(
            width: double.infinity,
            child: OutlinedButton.icon(
              onPressed: _logout,
              style: OutlinedButton.styleFrom(
                foregroundColor: AppColors.pending,
                side: BorderSide(color: AppColors.pending.withValues(alpha: 0.5)),
              ),
              icon: const Icon(Icons.logout, size: 18),
              label: const Text('Sign out'),
            ),
          ),
          const SizedBox(height: 18),
          const Text(
            'HostelGuard Warden · Android\n'
            'Emergency alerts via Firebase Cloud Messaging\n'
            'Maps © OpenStreetMap contributors',
            textAlign: TextAlign.center,
            style: TextStyle(color: AppColors.faint, fontSize: 11, height: 1.5),
          ),
        ],
      ),
    );
  }
}

String _shortId(String value) {
  if (value.length <= 8) return value;
  return '${value.substring(0, 8)}…';
}

class _Section extends StatelessWidget {
  const _Section({required this.title, required this.child});

  final String title;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: AppColors.surface,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: AppColors.border),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            title,
            style: const TextStyle(
              color: AppColors.faint,
              fontSize: 10,
              fontWeight: FontWeight.w700,
              letterSpacing: 0.8,
            ),
          ),
          const SizedBox(height: 10),
          child,
        ],
      ),
    );
  }
}

class _StatusRow extends StatelessWidget {
  const _StatusRow({
    required this.label,
    required this.value,
    required this.ok,
    this.wrap = false,
  });

  final String label;
  final String value;
  final bool ok;
  final bool wrap;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 132,
            child: Text(
              label,
              style: const TextStyle(color: AppColors.muted, fontSize: 12),
            ),
          ),
          Expanded(
            child: Text(
              value,
              textAlign: wrap ? TextAlign.start : TextAlign.end,
              style: TextStyle(
                color: ok ? AppColors.text : AppColors.pending,
                fontSize: 12,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
        ],
      ),
    );
  }
}
