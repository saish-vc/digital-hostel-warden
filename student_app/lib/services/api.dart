import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

import '../config.dart';
import '../models/leave_draft.dart';
import 'session_store.dart';

class ApiException implements Exception {
  ApiException(
    this.message, {
    this.statusCode,
    this.code,
    this.retryAfterSeconds,
  });

  final String message;
  final int? statusCode;

  /// Machine-readable server code (for example `pass_closed`).
  final String? code;

  /// Seconds to wait before re-enabling the SOS button (from the 429
  /// body's `retryAfter`). UI code uses it to schedule the cooldown timer.
  final int? retryAfterSeconds;

  @override
  String toString() => message;
}

class ApiService {
  static const _requestTimeout = Duration(seconds: 15);

  static Future<http.Response> _run(Future<http.Response> Function() call) async {
    try {
      return await call().timeout(_requestTimeout);
    } on TimeoutException {
      throw ApiException('Request timed out. Check your mobile data connection.');
    } on http.ClientException catch (error) {
      throw ApiException('Network error: ${error.message}');
    } catch (error) {
      final msg = error.toString();
      if (msg.contains('SocketException') || msg.contains('HandshakeException')) {
        throw ApiException('Cannot reach server. Check your mobile data connection.');
      }
      throw ApiException('Network error: $msg');
    }
  }

  static Future<String?> get token => SessionStore.readToken();

  static Future<bool> hasSession() async {
    final value = await token;
    return value != null && value.isNotEmpty;
  }

  static Future<Map<String, dynamic>> login(String email, String password) async {
    final response = await _run(
      () => http.post(
        Uri.parse('${AppConfig.apiBase}/auth/login'),
        headers: {'Content-Type': 'application/json'},
        body: jsonEncode({
          'email': email,
          'password': password,
          'role': 'STUDENT',
        }),
      ),
    );

    final body = _decode(response);

    if (response.statusCode != 200) {
      throw ApiException(
        body['error']?.toString() ?? 'Login failed',
        statusCode: response.statusCode,
      );
    }

    final user = Map<String, dynamic>.from(body['user'] as Map);

    await SessionStore.writeToken(body['token'] as String);
    await SessionStore.saveProfile(
      userId: user['id'].toString(),
      userName: user['name'].toString(),
    );

    return user;
  }

  /// Sends an SOS. Location is optional; a GPS failure must never block it.
  static Future<Map<String, dynamic>> createAlert(
    String type, {
    double? latitude,
    double? longitude,
    double? locationAccuracy,
  }) async {
    final token = await ApiService.token;

    if (token == null) {
      throw ApiException('Not logged in');
    }

    final payload = <String, dynamic>{'type': type};
    if (latitude != null && longitude != null) {
      payload['latitude'] = latitude;
      payload['longitude'] = longitude;
      if (locationAccuracy != null) {
        payload['locationAccuracy'] = locationAccuracy;
      }
    }

    final response = await _run(
      () => http.post(
        Uri.parse('${AppConfig.apiBase}/alerts'),
        headers: {
          'Content-Type': 'application/json',
          'Authorization': 'Bearer $token',
        },
        body: jsonEncode(payload),
      ),
    );

    final body = _decode(response);

    if (response.statusCode != 200 && response.statusCode != 201) {
      // Rate-limited (429): the SOS limiter tripped. Per the hardening
      // stage's UX decision this is NOT an error for the student — the
      // warden already received the first alerts, and the backend logged
      // sos_rate_limit_overridden. Reassure instead of alarming; surface
      // the server-provided retryAfter so the button can un-disable.
      if (response.statusCode == 429 && body['error'] == 'rate_limited') {
        throw ApiException(
          "You've sent several alerts — the warden is on the way",
          statusCode: 429,
          retryAfterSeconds: body['retryAfter'] is int
              ? body['retryAfter'] as int
              : int.tryParse('${body['retryAfter'] ?? ''}'),
        );
      }

      throw ApiException(
        body['error']?.toString() ?? 'Could not send the alert',
        statusCode: response.statusCode,
      );
    }

    return body;
  }

  // ---------------------------------------------------------------------
  // Leave requests & gate passes
  // ---------------------------------------------------------------------

  /// Shared request path for the leave endpoints: one auth header, one error
  /// shape (`{ error }` from the backend), one place to unwrap list bodies
  /// (`_decode` wraps a JSON array as `{ data: [...] }`).
  static Future<Map<String, dynamic>> _send(
    String method,
    String path, {
    Map<String, dynamic>? body,
  }) async {
    final token = await ApiService.token;
    if (token == null) {
      throw ApiException('Not logged in');
    }

    final uri = Uri.parse('${AppConfig.apiBase}$path');
    final headers = <String, String>{
      'Content-Type': 'application/json',
      'Authorization': 'Bearer $token',
    };

    final http.Response response;
    if (method == 'POST') {
      response = await _run(() => http.post(uri, headers: headers, body: jsonEncode(body ?? {})));
    } else if (method == 'PATCH') {
      response = await _run(() => http.patch(uri, headers: headers, body: jsonEncode(body ?? {})));
    } else if (method == 'DELETE') {
      response = await _run(() => http.delete(uri, headers: headers));
    } else {
      response = await _run(() => http.get(uri, headers: headers));
    }

    final decoded = _decode(response);

    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw ApiException(
        decoded['error']?.toString() ?? 'Could not reach the hostel server',
        statusCode: response.statusCode,
        code: decoded['code']?.toString(),
      );
    }

    return decoded;
  }

  static Future<Map<String, dynamic>> createLeave({
    required String type,
    required String reason,
    required String destination,
    String? emergencyContact,
    required DateTime departureTime,
    required DateTime expectedReturn,
  }) {
    return _send('POST', '/leaves', body: {
      'type': type,
      'reason': reason,
      'destination': destination,
      if (emergencyContact != null && emergencyContact.trim().isNotEmpty)
        'emergencyContact': emergencyContact.trim(),
      'departureTime': departureTime.toUtc().toIso8601String(),
      'expectedReturn': expectedReturn.toUtc().toIso8601String(),
    });
  }

  static Future<List<Map<String, dynamic>>> myLeaves() async {
    final body = await _send('GET', '/leaves/my');
    final raw = body['data'];
    if (raw is! List) return const [];
    return raw
        .whereType<Map>()
        .map((item) => Map<String, dynamic>.from(item))
        .toList(growable: false);
  }

  static Future<Map<String, dynamic>> leavePass(String leaveId) {
    return _send('GET', '/leaves/$leaveId/pass');
  }

  static Future<Map<String, dynamic>> cancelLeave(String leaveId) {
    return _send('DELETE', '/leaves/$leaveId');
  }

  /// Off-campus SOS. Location is optional, exactly like the on-campus button:
  /// a GPS failure must never stop the alert.
  static Future<Map<String, dynamic>> leaveEmergency(
    String leaveId, {
    double? latitude,
    double? longitude,
    double? locationAccuracy,
  }) {
    final payload = <String, dynamic>{};
    if (latitude != null && longitude != null) {
      payload['latitude'] = latitude;
      payload['longitude'] = longitude;
      if (locationAccuracy != null) {
        payload['locationAccuracy'] = locationAccuracy;
      }
    }
    return _send('POST', '/leaves/$leaveId/emergency', body: payload);
  }

  // ---------------------------------------------------------------------
  // Deterministic voice-to-leave draft (M2A, zero-cost)
  // ---------------------------------------------------------------------

  /// Whether the server currently offers the voice draft surface. Any error
  /// (old server, network, flag off) simply hides the mic button; the manual
  /// form stays fully usable.
  static Future<bool> aiVoiceDraftCapability() async {
    try {
      final body = await _send('GET', '/ai/capabilities');
      return body['voiceLeaveDraft'] == true;
    } catch (_) {
      return false;
    }
  }

  /// Sends only the transcript, locale, local reference time and timezone
  /// offset. No profile, contact list, medical or location data is attached.
  /// The response is a draft; the student reviews it and submits separately
  /// through [createLeave].
  static Future<LeaveDraft> draftLeave({
    required String transcript,
    required String locale,
    required DateTime referenceNow,
    required int timezoneOffsetMinutes,
  }) async {
    final body = await _send(
      'POST',
      '/ai/leave-draft',
      body: {
        'transcript': transcript,
        'locale': locale,
        'referenceNow': referenceNow.toUtc().toIso8601String(),
        'timezoneOffsetMinutes': timezoneOffsetMinutes,
      },
    );
    return LeaveDraft.fromJson(body);
  }

  // ---------------------------------------------------------------------
  // Parent / guardian sharing (consent-based, student-controlled)
  // ---------------------------------------------------------------------

  /// One-time invite for a guardian. The raw code is only ever in this
  /// response; the server stores a hash.
  static Future<Map<String, dynamic>> createParentInvite() {
    return _send('POST', '/students/me/parent-invites', body: {});
  }

  static Future<List<Map<String, dynamic>>> parentLinks() async {
    final body = await _send('GET', '/students/me/parent-links');
    final raw = body['links'];
    if (raw is! List) return const [];
    return raw
        .whereType<Map>()
        .map((item) => Map<String, dynamic>.from(item))
        .toList(growable: false);
  }

  /// Approving is the consent act. `scopes` defaults to SOS status + leave
  /// status; add `SOS_LOCATION` only if the student explicitly opts in.
  static Future<Map<String, dynamic>> approveParentLink(
    String linkId, {
    List<String>? scopes,
  }) {
    return _send(
      'POST',
      '/students/me/parent-links/$linkId/approve',
      body: {if (scopes != null) 'scopes': scopes},
    );
  }

  static Future<Map<String, dynamic>> revokeParentLink(String linkId) {
    return _send('POST', '/students/me/parent-links/$linkId/revoke');
  }

  static Future<String?> userName() => SessionStore.userName();

  static Future<void> logout() async {
    await SessionStore.clearToken();
    await SessionStore.clearProfile();
  }

  static Map<String, dynamic> _decode(http.Response response) {
    try {
      final decoded = jsonDecode(response.body);
      if (decoded is Map<String, dynamic>) return decoded;
      return {'data': decoded};
    } catch (_) {
      return {'error': 'Unexpected server response'};
    }
  }
}
