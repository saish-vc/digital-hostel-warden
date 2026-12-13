import 'package:flutter/material.dart';

import '../models/child.dart';
import '../services/api.dart';
import '../util/format.dart';
import '../widgets/empty_state.dart';
import '../widgets/status_pill.dart';

/// Per-child detail: the current status plus the alert and leave timelines.
///
/// Read-only by construction — there is no button on this screen that changes
/// anything on the server. Every list is fetched from `/parent/children/:id/*`,
/// which re-checks the ACTIVE link on the server for this request.
class ChildDetailScreen extends StatefulWidget {
  const ChildDetailScreen({super.key, required this.child});

  final ChildSummary child;

  @override
  State<ChildDetailScreen> createState() => _ChildDetailScreenState();
}

class _ChildDetailScreenState extends State<ChildDetailScreen>
    with SingleTickerProviderStateMixin {
  late final TabController _tabs = TabController(length: 3, vsync: this);

  late ChildSummary _child;
  Map<String, dynamic>? _status;
  List<ParentAlert> _alerts = const [];
  List<ParentLeave> _leaves = const [];

  bool _loading = true;
  String? _error;
  bool _accessLost = false;

  @override
  void initState() {
    super.initState();
    _child = widget.child;
    _load();
  }

  @override
  void dispose() {
    _tabs.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    if (mounted) setState(() => _loading = true);

    try {
      final results = await Future.wait([
        ApiService.childStatus(_child.id),
        ApiService.alerts(_child.id),
        ApiService.leaves(_child.id),
      ]);

      if (!mounted) return;
      setState(() {
        _status = results[0] as Map<String, dynamic>;
        _alerts = results[1] as List<ParentAlert>;
        _leaves = results[2] as List<ParentLeave>;
        _child = ChildSummary(
          linkId: _child.linkId,
          id: _child.id,
          name: _child.name,
          status: _status!['status']?.toString() ?? _child.status,
          updatedAt: DateTime.tryParse(
                _status!['updatedAt']?.toString() ?? '',
              )?.toLocal() ??
              DateTime.now(),
          activeAlert: _status!['activeAlert'] is Map
              ? Map<String, dynamic>.from(_status!['activeAlert'] as Map)
              : null,
          activeLeave: _status!['activeLeave'] is Map
              ? Map<String, dynamic>.from(_status!['activeLeave'] as Map)
              : null,
        );
        _error = null;
        _accessLost = false;
      });
    } on ApiException catch (error) {
      if (!mounted) return;
      // 404 = the link was revoked or never existed. 403 = the campus switched
      // guardian access off. Both are terminal for this screen; there is
      // nothing to retry.
      if (error.statusCode == 404 || error.statusCode == 403) {
        setState(() {
          _accessLost = true;
          _error = error.message;
        });
      } else {
        setState(() => _error = error.message);
      }
    } catch (error) {
      if (mounted) setState(() => _error = 'Could not refresh. $error');
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: Text(_child.name),
        bottom: TabBar(
          controller: _tabs,
          indicatorColor: const Color(0xFF2DD4BF),
          labelColor: Colors.white,
          unselectedLabelColor: Colors.white38,
          tabs: const [
            Tab(text: 'Status'),
            Tab(text: 'Alerts'),
            Tab(text: 'Leaves'),
          ],
        ),
      ),
      body: _accessLost
          ? EmptyState(
              icon: Icons.link_off_rounded,
              title: 'Access ended',
              message: _error ??
                  'This link is no longer active. Ask your child for a new invite if they want to share again.',
            )
          : TabBarView(
              controller: _tabs,
              children: [
                _StatusTab(
                  child: _child,
                  status: _status,
                  loading: _loading,
                  error: _error,
                  onRefresh: _load,
                ),
                _TimelineTab<ParentAlert>(
                  loading: _loading,
                  error: _error,
                  onRefresh: _load,
                  items: _alerts,
                  emptyIcon: Icons.notifications_none_rounded,
                  emptyTitle: 'No alerts yet',
                  emptyMessage:
                      'SOS events appear here with their acknowledged and resolved times.',
                  itemBuilder: (alert) => _AlertTile(alert: alert),
                ),
                _TimelineTab<ParentLeave>(
                  loading: _loading,
                  error: _error,
                  onRefresh: _load,
                  items: _leaves,
                  emptyIcon: Icons.luggage_rounded,
                  emptyTitle: 'No leave requests yet',
                  emptyMessage:
                      'Approved, pending and completed leaves are listed here.',
                  itemBuilder: (leave) => _LeaveTile(leave: leave),
                ),
              ],
            ),
    );
  }
}

class _StatusTab extends StatelessWidget {
  const _StatusTab({
    required this.child,
    required this.status,
    required this.loading,
    required this.error,
    required this.onRefresh,
  });

  final ChildSummary child;
  final Map<String, dynamic>? status;
  final bool loading;
  final String? error;
  final Future<void> Function() onRefresh;

  @override
  Widget build(BuildContext context) {
    if (loading && status == null) {
      return const Center(
        child: CircularProgressIndicator(color: Color(0xFF2DD4BF)),
      );
    }
    if (status == null) {
      return EmptyState(
        icon: Icons.cloud_off_rounded,
        title: 'Could not load status',
        message: error ?? 'Pull down to retry.',
        action: FilledButton.tonal(
          onPressed: onRefresh,
          child: const Text('Retry'),
        ),
      );
    }

    final alert = child.activeAlert;
    final leave = child.activeLeave;
    final locationHidden = alert != null && !alert.containsKey('latitude');

    return RefreshIndicator(
      onRefresh: onRefresh,
      child: ListView(
        physics: const AlwaysScrollableScrollPhysics(),
        padding: const EdgeInsets.all(20),
        children: [
          Center(child: StatusPill(status: child.status)),
          const SizedBox(height: 8),
          Center(
            child: Text(
              'Updated ${relativeSince(child.updatedAt)}',
              style: const TextStyle(color: Colors.white38, fontSize: 12),
            ),
          ),
          const SizedBox(height: 24),
          if (alert == null && leave == null)
            Card(
              child: Padding(
                padding: const EdgeInsets.all(18),
                child: Row(
                  children: [
                    const Icon(
                      Icons.verified_user_rounded,
                      color: Color(0xFF34D399),
                    ),
                    const SizedBox(width: 14),
                    Expanded(
                      child: Text(
                        'Nothing needs attention right now. '
                        '${child.name.split(' ').first} is on campus and no '
                        'leave is open.',
                        style: const TextStyle(
                          color: Colors.white70,
                          height: 1.45,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          if (alert != null) _EventCard(
            title: 'Active SOS',
            icon: Icons.sos_rounded,
            color: const Color(0xFFEF4444),
            rows: [
              ('Type', prettyEnum(alert['type']?.toString() ?? 'SOS')),
              ('Status', prettyEnum(alert['status']?.toString() ?? '')),
              (
                'Raised',
                formatTimestamp(
                  DateTime.tryParse(alert['createdAt']?.toString() ?? ''),
                ),
              ),
              if (alert['acknowledgedAt'] != null)
                (
                  'Acknowledged',
                  formatTimestamp(
                    DateTime.tryParse(alert['acknowledgedAt']?.toString() ?? ''),
                  ),
                ),
              if (alert['resolvedAt'] != null)
                (
                  'Resolved',
                  formatTimestamp(
                    DateTime.tryParse(alert['resolvedAt']?.toString() ?? ''),
                  ),
                ),
            ],
            footnote: locationHidden
                ? 'Your child has not shared SOS location with you.'
                : null,
          ),
          if (alert != null) const SizedBox(height: 14),
          if (leave != null) _EventCard(
            title: 'Open leave',
            icon: Icons.directions_walk_rounded,
            color: const Color(0xFF38BDF8),
            rows: [
              ('Type', prettyEnum(leave['type']?.toString() ?? 'Leave')),
              ('Status', prettyEnum(leave['status']?.toString() ?? '')),
              (
                'Departed',
                formatTimestamp(
                  DateTime.tryParse(
                    (leave['actualDeparture'] ?? leave['departureTime'])
                            ?.toString() ??
                        '',
                  ),
                ),
              ),
              (
                'Expected back',
                formatTimestamp(
                  DateTime.tryParse(leave['expectedReturn']?.toString() ?? ''),
                ),
              ),
            ],
            footnote: 'Destination and reason are shared only if the campus '
                'enables it.',
          ),
          const SizedBox(height: 24),
          const InfoBanner(
            text: 'This screen is a snapshot, not a live guarantee. If your '
                'child is in danger, call the warden desk immediately.',
          ),
        ],
      ),
    );
  }
}

class _EventCard extends StatelessWidget {
  const _EventCard({
    required this.title,
    required this.icon,
    required this.color,
    required this.rows,
    this.footnote,
  });

  final String title;
  final IconData icon;
  final Color color;
  final List<(String, String)> rows;
  final String? footnote;

  @override
  Widget build(BuildContext context) {
    return Card(
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(18),
        side: BorderSide(color: color.withValues(alpha: 0.45)),
      ),
      child: Padding(
        padding: const EdgeInsets.all(18),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(icon, color: color, size: 20),
                const SizedBox(width: 8),
                Text(
                  title,
                  style: TextStyle(
                    color: color,
                    fontWeight: FontWeight.w700,
                    fontSize: 15,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 14),
            for (final row in rows) ...[
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  SizedBox(
                    width: 120,
                    child: Text(
                      row.$1,
                      style: const TextStyle(
                        color: Colors.white38,
                        fontSize: 12.5,
                      ),
                    ),
                  ),
                  Expanded(
                    child: Text(
                      row.$2,
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: 13,
                        height: 1.35,
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 8),
            ],
            if (footnote != null)
              Text(
                footnote!,
                style: const TextStyle(
                  color: Colors.white38,
                  fontSize: 11.5,
                  height: 1.4,
                ),
              ),
          ],
        ),
      ),
    );
  }
}

class _TimelineTab<T> extends StatelessWidget {
  const _TimelineTab({
    required this.loading,
    required this.error,
    required this.onRefresh,
    required this.items,
    required this.emptyIcon,
    required this.emptyTitle,
    required this.emptyMessage,
    required this.itemBuilder,
  });

  final bool loading;
  final String? error;
  final Future<void> Function() onRefresh;
  final List<T> items;
  final IconData emptyIcon;
  final String emptyTitle;
  final String emptyMessage;
  final Widget Function(T item) itemBuilder;

  @override
  Widget build(BuildContext context) {
    if (loading && items.isEmpty) {
      return const Center(
        child: CircularProgressIndicator(color: Color(0xFF2DD4BF)),
      );
    }
    if (error != null && items.isEmpty) {
      return EmptyState(
        icon: Icons.cloud_off_rounded,
        title: 'Could not load',
        message: error!,
        action: FilledButton.tonal(
          onPressed: onRefresh,
          child: const Text('Retry'),
        ),
      );
    }
    if (items.isEmpty) {
      return RefreshIndicator(
        onRefresh: onRefresh,
        child: ListView(
          physics: const AlwaysScrollableScrollPhysics(),
          children: [
            SizedBox(
              height: 360,
              child: EmptyState(
                icon: emptyIcon,
                title: emptyTitle,
                message: emptyMessage,
              ),
            ),
          ],
        ),
      );
    }

    return RefreshIndicator(
      onRefresh: onRefresh,
      child: ListView.separated(
        physics: const AlwaysScrollableScrollPhysics(),
        padding: const EdgeInsets.all(18),
        itemCount: items.length,
        separatorBuilder: (_, _) => const SizedBox(height: 10),
        itemBuilder: (_, index) => itemBuilder(items[index]),
      ),
    );
  }
}

class _AlertTile extends StatelessWidget {
  const _AlertTile({required this.alert});

  final ParentAlert alert;

  @override
  Widget build(BuildContext context) {
    final pending = alert.status == 'PENDING';
    final color = pending
        ? const Color(0xFFEF4444)
        : alert.status == 'RESOLVED'
            ? const Color(0xFF34D399)
            : const Color(0xFFF59E0B);

    return Card(
      child: ListTile(
        leading: Icon(Icons.sos_rounded, color: color),
        title: Text(
          prettyEnum(alert.type),
          style: const TextStyle(
            color: Colors.white,
            fontWeight: FontWeight.w600,
          ),
        ),
        subtitle: Text(
          '${prettyEnum(alert.status)} · ${formatTimestamp(alert.createdAt)}'
          '${alert.resolvedAt != null ? ' · resolved ${formatTimestamp(alert.resolvedAt)}' : ''}'
          '${alert.latitude != null ? '\nLocation shared' : ''}',
          style: const TextStyle(color: Colors.white54, fontSize: 12, height: 1.4),
        ),
        isThreeLine: alert.latitude != null,
      ),
    );
  }
}

class _LeaveTile extends StatelessWidget {
  const _LeaveTile({required this.leave});

  final ParentLeave leave;

  @override
  Widget build(BuildContext context) {
    final overdue = leave.status == 'OVERDUE';
    final color = overdue
        ? const Color(0xFFF59E0B)
        : leave.status == 'REJECTED' || leave.status == 'CANCELLED'
            ? Colors.white38
            : const Color(0xFF38BDF8);

    return Card(
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(18),
        side: BorderSide(
          color: overdue ? const Color(0x7FF59E0B) : const Color(0xFF1F2937),
        ),
      ),
      child: ListTile(
        leading: Icon(Icons.luggage_rounded, color: color),
        title: Text(
          prettyEnum(leave.type),
          style: const TextStyle(
            color: Colors.white,
            fontWeight: FontWeight.w600,
          ),
        ),
        subtitle: Text(
          '${prettyEnum(leave.status)}\n'
          '${formatTimestamp(leave.departureTime)} → '
          '${formatTimestamp(leave.expectedReturn)}'
          '${leave.destination != null ? '\n${leave.destination}' : ''}',
          style: const TextStyle(color: Colors.white54, fontSize: 12, height: 1.45),
        ),
        isThreeLine: true,
      ),
    );
  }
}
