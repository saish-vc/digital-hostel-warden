import 'package:flutter/foundation.dart' show kIsWeb;

/// Single source of truth for the backend address.
///
/// Override per build, e.g. the public tunnel:
///   flutter run --dart-define=API_BASE_URL=https://api.yourdomain.com
class AppConfig {
  static const bool hasApiBase = bool.hasEnvironment('API_BASE_URL');
  static const _override = String.fromEnvironment('API_BASE_URL');

  static String get apiBase {
    if (_override.isNotEmpty) return _override;
    if (kIsWeb) return 'http://${Uri.base.host}:3001';
    return 'http://10.0.2.2:3001';
  }

  static String get socketUrl => apiBase
      .replaceFirst('https://', 'wss://')
      .replaceFirst('http://', 'ws://');

  /// Shown on every status screen. The app is informational: it never
  /// replaces a phone call to the warden in an emergency.
  static const emergencyNotice =
      'Informational only. In an emergency, call the warden desk directly.';
}
