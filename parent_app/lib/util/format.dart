import 'package:intl/intl.dart';

final DateFormat _dayTime = DateFormat('d MMM, HH:mm');
final DateFormat _day = DateFormat('d MMM');

String formatTimestamp(DateTime? value) {
  if (value == null) return '—';
  return _dayTime.format(value.toLocal());
}

String formatDay(DateTime? value) {
  if (value == null) return '—';
  return _day.format(value.toLocal());
}

String prettyEnum(String value) {
  final lower = value.toLowerCase().replaceAll('_', ' ');
  return lower.isEmpty
      ? value
      : '${lower[0].toUpperCase()}${lower.substring(1)}';
}

String relativeSince(DateTime value) {
  final diff = DateTime.now().difference(value);
  if (diff.inSeconds < 60) return 'just now';
  if (diff.inMinutes < 60) return '${diff.inMinutes} min ago';
  if (diff.inHours < 24) return '${diff.inHours} h ago';
  if (diff.inDays == 1) return 'yesterday';
  return '${diff.inDays} days ago';
}
