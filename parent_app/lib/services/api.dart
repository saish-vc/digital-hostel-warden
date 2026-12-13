import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

import '../config.dart';
import '../models/child.dart';

class ApiException implements Exception {
  ApiException(this.message, {this.statusCode, this.retryAfterSeconds});

  final String message;
  final int? statusCode;
  final int? retryAfterSeconds;

  @override
  String toString() => message;
}

/// Guardian REST client. Every method that touches student data goes through
/// the same `_send` path so the bearer token, timeout and `{ error }`
/// contract are handled in exactly one place.
class ApiService {
  static const _tokenKey = 'token';
  static const _userIdKey = 'userId';
  static const _userNameKey = 'userName';
  static const _requestTimeout = Duration(seconds: 15);

  static Future<http.Response> _run(Future<http.Response> Function() call) async {
    try {
      return await call().timeout(_requestTimeout);
    } on TimeoutException {
      throw ApiException('Request timed out. Check your connection.');
    } on http.ClientException catch (error) {
      throw ApiException('Network error: ${error.message}');
    } catch (error) {
      final msg = error.toString();
      if (msg.contains('SocketException') || msg.contains('HandshakeException')) {
        throw ApiException('Cannot reach the server. Check your connection.');
      }
      throw ApiException('Network error: $msg');
    }
  }

  static Future<String?> get token async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getString(_tokenKey);
  }

  static Future<String?> userName() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getString(_userNameKey);
  }

  static Future<bool> hasSession() async {
    final value = await token;
    return value != null && value.isNotEmpty;
  }

  static Future<void> _storeSession(Map<String, dynamic> body) async {
    final user = Map<String, dynamic>.from(body['user'] as Map);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_tokenKey, body['token'] as String);
    await prefs.setString(_userIdKey, user['id']?.toString() ?? '');
    await prefs.setString(_userNameKey, user['name']?.toString() ?? '');
  }

  // -------------------------------------------------------------------------
  // Auth
  // -------------------------------------------------------------------------

  static Future<Map<String, dynamic>> login(String email, String password) async {
    final body = await _send(
      'POST',
      '/parent/auth/login',
      auth: false,
      body: {'email': email, 'password': password, 'role': 'PARENT'},
    );
    await _storeSession(body);
    return body;
  }

  /// Returns the backend response. In dev it includes
  /// `verification.devCode`; in production that key is absent.
  static Future<Map<String, dynamic>> register({
    required String name,
    required String email,
    required String phone,
    required String password,
    String? organizationSlug,
  }) {
    return _send(
      'POST',
      '/parent/auth/register',
      auth: false,
      body: {
        'name': name,
        'email': email,
        'phone': phone,
        'password': password,
        if (organizationSlug != null && organizationSlug.trim().isNotEmpty)
          'organizationSlug': organizationSlug.trim(),
      },
    );
  }

  static Future<Map<String, dynamic>> verify(String email, String code) async {
    final body = await _send(
      'POST',
      '/parent/auth/verify',
      auth: false,
      body: {'email': email, 'code': code},
    );
    await _storeSession(body);
    return body;
  }

  static Future<Map<String, dynamic>> resend(String email) {
    return _send(
      'POST',
      '/parent/auth/resend',
      auth: false,
      body: {'email': email},
    );
  }

  // -------------------------------------------------------------------------
  // Children, alerts, leaves
  // -------------------------------------------------------------------------

  static Future<List<ChildSummary>> children() async {
    final body = await _send('GET', '/parent/children');
    final raw = body['children'];
    if (raw is! List) return const [];
    return raw
        .whereType<Map>()
        .map((item) => ChildSummary.fromJson(Map<String, dynamic>.from(item)))
        .toList(growable: false);
  }

  static Future<Map<String, dynamic>> childStatus(String studentId) {
    return _send('GET', '/parent/children/$studentId/status');
  }

  static Future<List<ParentAlert>> alerts(String studentId) async {
    final body = await _send('GET', '/parent/children/$studentId/alerts');
    final raw = body['data'];
    if (raw is! List) return const [];
    return raw
        .whereType<Map>()
        .map((item) => ParentAlert.fromJson(Map<String, dynamic>.from(item)))
        .toList(growable: false);
  }

  static Future<List<ParentLeave>> leaves(String studentId) async {
    final body = await _send('GET', '/parent/children/$studentId/leaves');
    final raw = body['data'];
    if (raw is! List) return const [];
    return raw
        .whereType<Map>()
        .map((item) => ParentLeave.fromJson(Map<String, dynamic>.from(item)))
        .toList(growable: false);
  }

  // -------------------------------------------------------------------------
  // Links
  // -------------------------------------------------------------------------

  static Future<List<Map<String, dynamic>>> links() async {
    final body = await _send('GET', '/parent/links');
    final raw = body['links'];
    if (raw is! List) return const [];
    return raw
        .whereType<Map>()
        .map((item) => Map<String, dynamic>.from(item))
        .toList(growable: false);
  }

  static Future<Map<String, dynamic>> redeemInvite(String code) {
    return _send('POST', '/parent/links/redeem', body: {'code': code});
  }

  static Future<void> revokeLink(String linkId) async {
    await _send('POST', '/parent/links/$linkId/revoke');
  }

  // -------------------------------------------------------------------------
  // Notification preferences
  // -------------------------------------------------------------------------

  static Future<Map<String, dynamic>> preferences() {
    return _send('GET', '/parent/notifications/preferences');
  }

  static Future<Map<String, dynamic>> updatePreferences(
    Map<String, dynamic> changes,
  ) {
    return _send('PATCH', '/parent/notifications/preferences', body: changes);
  }

  static Future<void> logout() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_tokenKey);
    await prefs.remove(_userIdKey);
    await prefs.remove(_userNameKey);
  }

  // -------------------------------------------------------------------------

  static Future<Map<String, dynamic>> _send(
    String method,
    String path, {
    Map<String, dynamic>? body,
    bool auth = true,
  }) async {
    final uri = Uri.parse('${AppConfig.apiBase}$path');
    final headers = <String, String>{'Content-Type': 'application/json'};

    if (auth) {
      final token = await ApiService.token;
      if (token == null) {
        throw ApiException('Not logged in', statusCode: 401);
      }
      headers['Authorization'] = 'Bearer $token';
    }

    final http.Response response;
    if (method == 'POST') {
      response = await _run(
        () => http.post(uri, headers: headers, body: jsonEncode(body ?? {})),
      );
    } else if (method == 'PATCH') {
      response = await _run(
        () => http.patch(uri, headers: headers, body: jsonEncode(body ?? {})),
      );
    } else if (method == 'DELETE') {
      response = await _run(
        () => http.delete(uri, headers: headers, body: jsonEncode(body ?? {})),
      );
    } else {
      response = await _run(() => http.get(uri, headers: headers));
    }

    final decoded = _decode(response);
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw ApiException(
        _messageFor(decoded, response.statusCode),
        statusCode: response.statusCode,
        retryAfterSeconds: decoded['retryAfter'] is int
            ? decoded['retryAfter'] as int
            : int.tryParse('${decoded['retryAfter'] ?? ''}'),
      );
    }
    return decoded;
  }

  static String _messageFor(Map<String, dynamic> body, int statusCode) {
    final raw = body['error']?.toString();
    switch (raw) {
      case 'phone_not_verified':
        return 'Verify your phone number before signing in.';
      case 'parent_access_disabled':
        return 'This campus has not enabled guardian access yet.';
      case 'rate_limited':
        return 'Too many attempts. Please wait and try again.';
      case 'already_verified':
        return 'This account is already verified. Please sign in.';
      default:
        if (raw != null && raw.isNotEmpty) return raw;
        return 'Request failed ($statusCode)';
    }
  }

  static Map<String, dynamic> _decode(http.Response response) {
    if (response.body.isEmpty) return {};
    try {
      final decoded = jsonDecode(response.body);
      if (decoded is Map<String, dynamic>) return decoded;
      return {'data': decoded};
    } catch (_) {
      return {'error': 'Unexpected server response'};
    }
  }
}
