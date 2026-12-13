import 'package:flutter/material.dart';

/// The one-glance answer to "Is my child okay?". Colour + icon + word, so the
/// status does not depend on colour vision alone.
class StatusPill extends StatelessWidget {
  const StatusPill({super.key, required this.status, this.compact = false});

  final String status;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final style = _styleFor(status);
    return Container(
      padding: EdgeInsets.symmetric(
        horizontal: compact ? 10 : 14,
        vertical: compact ? 5 : 8,
      ),
      decoration: BoxDecoration(
        color: style.color.withValues(alpha: 0.14),
        borderRadius: BorderRadius.circular(999),
        border: Border.all(color: style.color.withValues(alpha: 0.45)),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(style.icon, size: compact ? 14 : 18, color: style.color),
          const SizedBox(width: 6),
          Text(
            style.label,
            style: TextStyle(
              color: style.color,
              fontWeight: FontWeight.w700,
              fontSize: compact ? 11 : 13,
              letterSpacing: 0.2,
            ),
          ),
        ],
      ),
    );
  }

  _PillStyle _styleFor(String status) {
    switch (status) {
      case 'ACTIVE_SOS':
        return const _PillStyle(
          label: 'ACTIVE SOS',
          color: Color(0xFFEF4444),
          icon: Icons.sos_rounded,
        );
      case 'OVERDUE':
        return const _PillStyle(
          label: 'OVERDUE',
          color: Color(0xFFF59E0B),
          icon: Icons.schedule_rounded,
        );
      case 'AWAY':
        return const _PillStyle(
          label: 'AWAY',
          color: Color(0xFF38BDF8),
          icon: Icons.directions_walk_rounded,
        );
      case 'SAFE':
      default:
        return const _PillStyle(
          label: 'SAFE',
          color: Color(0xFF34D399),
          icon: Icons.verified_user_rounded,
        );
    }
  }
}

class _PillStyle {
  const _PillStyle({required this.label, required this.color, required this.icon});
  final String label;
  final Color color;
  final IconData icon;
}
