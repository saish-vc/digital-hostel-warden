/// A candidate leave form draft produced by the deterministic backend parser
/// (`POST /ai/leave-draft`, M2A).
///
/// Every field is nullable: the parser returns `null` + a matching entry in
/// [missingFields] instead of guessing. The form only pre-fills what was
/// clearly heard and never submits on its own.
class LeaveDraft {
  const LeaveDraft({
    this.type,
    this.reason,
    this.destination,
    this.emergencyContact,
    this.departureTime,
    this.expectedReturn,
    this.missingFields = const <String>[],
    this.clarification,
  });

  final String? type;
  final String? reason;
  final String? destination;
  final String? emergencyContact;

  /// Local times converted from the server's offset-aware ISO strings.
  final DateTime? departureTime;
  final DateTime? expectedReturn;

  /// Required form fields the parser could not fill.
  final List<String> missingFields;

  /// One short question the student can answer by editing the highlighted field.
  final String? clarification;

  static const _validTypes = <String>{
    'DAY_OUTING',
    'NIGHT_OUT',
    'HOME_VISIT',
    'MEDICAL',
  };

  static const _missingFieldNames = <String>{
    'type',
    'reason',
    'destination',
    'departureTime',
    'expectedReturn',
  };

  factory LeaveDraft.fromJson(Map<String, dynamic> json) {
    String? text(String key) {
      final value = json[key];
      if (value is! String) return null;
      final trimmed = value.trim();
      return trimmed.isEmpty ? null : trimmed;
    }

    final rawType = text('type');
    final rawMissing = json['missingFields'];

    return LeaveDraft(
      type: rawType != null && _validTypes.contains(rawType) ? rawType : null,
      reason: text('reason'),
      destination: text('destination'),
      emergencyContact: text('emergencyContact'),
      departureTime: _date(json['departureTime']),
      expectedReturn: _date(json['expectedReturn']),
      missingFields: rawMissing is List
          ? rawMissing
              .whereType<String>()
              .where(_missingFieldNames.contains)
              .toList(growable: false)
          : const <String>[],
      clarification: text('clarification'),
    );
  }

  static DateTime? _date(dynamic value) {
    if (value is! String || value.isEmpty) return null;
    return DateTime.tryParse(value)?.toLocal();
  }

  /// True if the draft pre-filled at least one editable field.
  bool get hasAnyField =>
      type != null ||
      reason != null ||
      destination != null ||
      emergencyContact != null ||
      departureTime != null ||
      expectedReturn != null;

  bool isMissing(String field) => missingFields.contains(field);
}
