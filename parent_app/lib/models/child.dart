/// One linked child as returned by GET /parent/children.
///
/// Only least-privilege fields exist here on purpose: no room number, no
/// medical notes, no warden identity. Those never leave the server for a
/// guardian.
class ChildSummary {
  const ChildSummary({
    required this.linkId,
    required this.id,
    required this.name,
    required this.status,
    required this.updatedAt,
    this.activeAlert,
    this.activeLeave,
  });

  final String linkId;
  final String id;
  final String name;
  final String status;
  final DateTime updatedAt;
  final Map<String, dynamic>? activeAlert;
  final Map<String, dynamic>? activeLeave;

  factory ChildSummary.fromJson(Map<String, dynamic> json) {
    final student = Map<String, dynamic>.from(json['student'] as Map? ?? {});
    return ChildSummary(
      linkId: json['linkId']?.toString() ?? '',
      id: student['id']?.toString() ?? '',
      name: student['name']?.toString() ?? 'Child',
      status: json['status']?.toString() ?? 'SAFE',
      updatedAt:
          DateTime.tryParse(json['updatedAt']?.toString() ?? '')?.toLocal() ??
              DateTime.now(),
      activeAlert: json['activeAlert'] is Map
          ? Map<String, dynamic>.from(json['activeAlert'] as Map)
          : null,
      activeLeave: json['activeLeave'] is Map
          ? Map<String, dynamic>.from(json['activeLeave'] as Map)
          : null,
    );
  }

  bool get hasActiveSos => status == 'ACTIVE_SOS';
}

class ParentAlert {
  const ParentAlert({
    required this.id,
    required this.type,
    required this.status,
    required this.createdAt,
    this.acknowledgedAt,
    this.resolvedAt,
    this.latitude,
    this.longitude,
  });

  final String id;
  final String type;
  final String status;
  final DateTime createdAt;
  final DateTime? acknowledgedAt;
  final DateTime? resolvedAt;
  final double? latitude;
  final double? longitude;

  factory ParentAlert.fromJson(Map<String, dynamic> json) {
    return ParentAlert(
      id: json['id']?.toString() ?? '',
      type: json['type']?.toString() ?? 'OTHER',
      status: json['status']?.toString() ?? 'PENDING',
      createdAt:
          DateTime.tryParse(json['createdAt']?.toString() ?? '')?.toLocal() ??
              DateTime.now(),
      acknowledgedAt: DateTime.tryParse(
        json['acknowledgedAt']?.toString() ?? '',
      )?.toLocal(),
      resolvedAt:
          DateTime.tryParse(json['resolvedAt']?.toString() ?? '')?.toLocal(),
      latitude: (json['latitude'] as num?)?.toDouble(),
      longitude: (json['longitude'] as num?)?.toDouble(),
    );
  }
}

class ParentLeave {
  const ParentLeave({
    required this.id,
    required this.type,
    required this.status,
    required this.departureTime,
    required this.expectedReturn,
    this.actualDeparture,
    this.actualReturn,
    this.destination,
    this.reason,
  });

  final String id;
  final String type;
  final String status;
  final DateTime departureTime;
  final DateTime expectedReturn;
  final DateTime? actualDeparture;
  final DateTime? actualReturn;
  final String? destination;
  final String? reason;

  factory ParentLeave.fromJson(Map<String, dynamic> json) {
    return ParentLeave(
      id: json['id']?.toString() ?? '',
      type: json['type']?.toString() ?? 'LEAVE',
      status: json['status']?.toString() ?? 'SUBMITTED',
      departureTime:
          DateTime.tryParse(json['departureTime']?.toString() ?? '')?.toLocal() ??
              DateTime.now(),
      expectedReturn:
          DateTime.tryParse(json['expectedReturn']?.toString() ?? '')?.toLocal() ??
              DateTime.now(),
      actualDeparture: DateTime.tryParse(
        json['actualDeparture']?.toString() ?? '',
      )?.toLocal(),
      actualReturn:
          DateTime.tryParse(json['actualReturn']?.toString() ?? '')?.toLocal(),
      destination: json['destination']?.toString(),
      reason: json['reason']?.toString(),
    );
  }
}
