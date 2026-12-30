import 'dart:convert';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';

/// Per-warden gate device credentials. The server returns the HMAC secret
/// exactly once at enrollment; it is kept in Android Keystore-backed storage
/// so the gate phone can sign single-use challenges without ever sending the
/// secret back to the API.
class GateDeviceCredentials {
  const GateDeviceCredentials({
    required this.deviceId,
    required this.deviceSecret,
    required this.campusId,
    required this.label,
  });

  final String deviceId;
  final String deviceSecret;
  final String campusId;
  final String label;

  factory GateDeviceCredentials.fromJson(Map<String, dynamic> json) {
    return GateDeviceCredentials(
      deviceId: json['deviceId']?.toString() ?? '',
      deviceSecret: json['deviceSecret']?.toString() ?? '',
      campusId: json['campusId']?.toString() ?? '',
      label: json['label']?.toString() ?? 'Gate device',
    );
  }

  Map<String, dynamic> toJson() => {
        'deviceId': deviceId,
        'deviceSecret': deviceSecret,
        'campusId': campusId,
        'label': label,
      };
}

class GateDeviceStore {
  const GateDeviceStore();

  static const FlutterSecureStorage _secure = FlutterSecureStorage();

  static String _key(String wardenId) => 'gate.device.$wardenId';

  Future<GateDeviceCredentials?> read(String wardenId) async {
    if (wardenId.isEmpty) return null;
    final raw = await _secure.read(key: _key(wardenId));
    if (raw == null || raw.isEmpty) return null;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return null;
      final credentials =
          GateDeviceCredentials.fromJson(decoded.cast<String, dynamic>());
      if (credentials.deviceId.isEmpty || credentials.deviceSecret.isEmpty) {
        return null;
      }
      return credentials;
    } on FormatException {
      return null;
    }
  }

  Future<void> save(String wardenId, GateDeviceCredentials credentials) {
    return _secure.write(
      key: _key(wardenId),
      value: jsonEncode(credentials.toJson()),
    );
  }

  Future<void> clear(String wardenId) {
    if (wardenId.isEmpty) return Future<void>.value();
    return _secure.delete(key: _key(wardenId));
  }
}
