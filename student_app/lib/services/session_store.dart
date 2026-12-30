import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// The JWT is a bearer credential, so it lives in Android Keystore-backed
/// storage. Only the non-secret display fields stay in SharedPreferences.
class SessionStore {
  static const _tokenKey = 'session.token';
  static const _userIdKey = 'userId';
  static const _userNameKey = 'userName';
  static const FlutterSecureStorage _secure = FlutterSecureStorage();

  static Future<String?> readToken() async {
    try {
      final token = await _secure.read(key: _tokenKey);
      if (token == null || token.isEmpty) return null;
      return token;
    } on MissingPluginException {
      // Widget tests / unsupported platforms have no platform channel.
      return null;
    } on PlatformException {
      // A broken keystore must force re-authentication, never fall back to
      // plaintext SharedPreferences.
      return null;
    }
  }

  static Future<void> writeToken(String token) {
    return _secure.write(key: _tokenKey, value: token);
  }

  static Future<void> clearToken() async {
    try {
      await _secure.delete(key: _tokenKey);
    } on MissingPluginException {
      // Nothing was written in a test environment.
    } on PlatformException {
      // Best effort on logout; the token is short-lived and server-validated.
    }
  }

  static Future<String?> userName() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getString(_userNameKey);
  }

  static Future<void> saveProfile({required String userId, required String userName}) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_userIdKey, userId);
    await prefs.setString(_userNameKey, userName);
  }

  static Future<void> clearProfile() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_userIdKey);
    await prefs.remove(_userNameKey);
  }
}
