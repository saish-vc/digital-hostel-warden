import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:quick_actions/quick_actions.dart';

/// Actions reachable from the Android launcher long-press shortcuts (M1).
enum ShortcutAction { newLeave, showGatePass }

/// Owns Android app shortcuts and routes a tap to the signed-in UI.
///
/// - Shortcuts are registered after sign-in and cleared on logout.
/// - A shortcut tapped while logged out (or during cold start before the
///   signed-in shell is mounted) is kept as a pending action and dispatched
///   after login. Pending state is in-memory only: it never carries a gate
///   pass token — `Show gate pass` always resolves the live pass from the
///   server through the normal screens.
class AppShortcuts {
  AppShortcuts._();

  static final AppShortcuts instance = AppShortcuts._();

  static const String newLeaveType = 'new_leave';
  static const String showGatePassType = 'show_gate_pass';

  /// Root navigator: shortcut navigation must work even while another route
  /// (for example the leave status screen) is on top.
  final GlobalKey<NavigatorState> navigatorKey = GlobalKey<NavigatorState>();

  final QuickActions _quickActions = const QuickActions();

  /// A stuck or missing platform channel must never delay app startup or logout.
  static const Duration _pluginTimeout = Duration(seconds: 3);

  bool _initialized = false;
  ShortcutAction? _pendingAction;
  Future<void> Function(ShortcutAction action)? _handler;

  static bool get isSupported =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.android;

  static ShortcutAction? actionForType(String type) => switch (type) {
        newLeaveType => ShortcutAction.newLeave,
        showGatePassType => ShortcutAction.showGatePass,
        _ => null,
      };

  Future<void> initialize() async {
    if (_initialized || !isSupported) return;
    _initialized = true;
    try {
      await _quickActions.initialize((type) {
        final action = actionForType(type);
        if (action != null) _dispatch(action);
      }).timeout(_pluginTimeout);
    } catch (_) {
      // MissingPluginException in widget tests / unsupported embedder.
      _initialized = false;
    }
  }

  /// Called once the student is signed in and the home shell is alive.
  Future<void> registerSignedIn() async {
    if (!isSupported) return;
    try {
      await _quickActions.setShortcutItems(const [
        ShortcutItem(
          type: newLeaveType,
          localizedTitle: 'New leave',
          localizedSubtitle: 'Apply for a gate pass',
        ),
        ShortcutItem(
          type: showGatePassType,
          localizedTitle: 'Show gate pass',
          localizedSubtitle: 'Open your active QR pass',
        ),
      ]).timeout(_pluginTimeout);
    } catch (_) {
      // Shortcuts are a convenience; never block the app on them.
    }
  }

  /// Called on logout: no shortcuts or pending actions survive sign-out.
  Future<void> clearSignedOut() async {
    _pendingAction = null;
    if (!isSupported) return;
    try {
      await _quickActions.clearShortcutItems().timeout(_pluginTimeout);
    } catch (_) {
      // Best effort.
    }
  }

  @visibleForTesting
  void debugReset() {
    _pendingAction = null;
    _handler = null;
    _initialized = false;
  }

  void attachHandler(Future<void> Function(ShortcutAction action) handler) {
    _handler = handler;
    final pending = _pendingAction;
    _pendingAction = null;
    if (pending != null) {
      // Let the signed-in screen finish its first frame before navigating.
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (_handler == handler) {
          unawaited(handler(pending));
        }
      });
    }
  }

  void detachHandler(Future<void> Function(ShortcutAction action) handler) {
    if (_handler == handler) _handler = null;
  }

  /// Simulates a shortcut tap; used by unit tests and cold-start wiring tests.
  @visibleForTesting
  void debugHandleType(String type) {
    final action = actionForType(type);
    if (action != null) _dispatch(action);
  }

  @visibleForTesting
  bool get debugHasPendingAction => _pendingAction != null;

  void _dispatch(ShortcutAction action) {
    final handler = _handler;
    if (handler != null) {
      unawaited(handler(action));
    } else {
      _pendingAction = action;
    }
  }
}
