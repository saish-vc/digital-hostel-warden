import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/leave.dart';
import '../models/paging.dart';
import '../services/api.dart';
import '../services/gate_device_store.dart';

enum LeaveHistoryFilter { all, rejected, cancelled, returned }

enum GateOutcomeKind {
  departed,
  returned,
  queuedOffline,
  enrollmentRequired,
  notFound,
  error,
}

/// Reconcile a flush attempt with the queue as it exists now.
///
/// [snapshot] was read before any network awaits. Events in [settled] were
/// either synced or permanently rejected and are removed. Everything else is
/// kept: unprocessed/blocked snapshot events, plus any event queued on this
/// phone while requests were in flight.
List<Map<String, dynamic>> mergeOverrideQueueAfterFlush(
  List<Map<String, dynamic>> snapshot,
  List<Map<String, dynamic>> current,
  Set<String> settled,
) {
  final merged = <Map<String, dynamic>>[];
  final seen = <String>{};
  void append(List<Map<String, dynamic>> rows) {
    for (final event in rows) {
      final id = event['clientEventId']?.toString() ?? '';
      final key = id.isNotEmpty ? 'id:$id' : 'raw:${jsonEncode(event)}';
      if (id.isNotEmpty && settled.contains(id)) continue;
      if (!seen.add(key)) continue;
      merged.add(event);
    }
  }

  append(snapshot);
  append(current);
  return merged;
}

class GateOutcome {
  const GateOutcome({
    required this.kind,
    this.leave,
    this.message,
    this.lateReturn = false,
  });

  final GateOutcomeKind kind;
  final Leave? leave;
  final String? message;
  final bool lateReturn;

  bool get isSuccess =>
      kind == GateOutcomeKind.departed ||
      kind == GateOutcomeKind.returned ||
      kind == GateOutcomeKind.queuedOffline;
}

/// Leave desk state: four operational lists, the counters, the review and gate
/// transitions, and the "new request" banner.
class LeavesController extends ChangeNotifier {
  LeavesController(this._api, {String? Function()? userIdProvider})
    : _userId = userIdProvider ?? (() => '');

  final ApiClient _api;
  final String? Function() _userId;
  final GateDeviceStore _deviceStore = const GateDeviceStore();

  static const _overrideQueuePrefix = 'gate.pending_overrides.';
  static const _gatePrefix = 'hgpass://v1/';

  LeaveStats _stats = LeaveStats.empty;
  List<Leave> _pending = const [];
  List<Leave> _approved = const [];
  List<Leave> _away = const [];
  List<Leave> _overdue = const [];
  List<Leave> _history = const [];
  LeaveHistoryFilter _historyFilter = LeaveHistoryFilter.all;
  bool _loading = false;
  bool _hasNewRequests = false;
  String? _error;
  String? _busyId;
  DateTime? _lastUpdated;
  bool _flushingOverrides = false;
  int _pendingOverrides = 0;
  Future<void> _queueWork = Future<void>.value();

  LeaveStats get stats => _stats;
  List<Leave> get pending => _pending;
  List<Leave> get approved => _approved;
  List<Leave> get away => _away;
  List<Leave> get overdue => _overdue;
  bool get loading => _loading;
  bool get hasNewRequests => _hasNewRequests;
  String? get error => _error;
  String? get busyId => _busyId;
  DateTime? get lastUpdated => _lastUpdated;
  LeaveHistoryFilter get historyFilter => _historyFilter;
  int get pendingOverrides => _pendingOverrides;

  String get _wardenId => _userId() ?? '';

  List<Leave> get history {
    switch (_historyFilter) {
      case LeaveHistoryFilter.all:
        return _history;
      case LeaveHistoryFilter.rejected:
        return _history
            .where((leave) => leave.status == 'REJECTED')
            .toList(growable: false);
      case LeaveHistoryFilter.cancelled:
        return _history
            .where((leave) => leave.status == 'CANCELLED')
            .toList(growable: false);
      case LeaveHistoryFilter.returned:
        return _history
            .where((leave) => leave.status == 'RETURNED')
            .toList(growable: false);
    }
  }

  void setHistoryFilter(LeaveHistoryFilter filter) {
    if (_historyFilter == filter) return;
    _historyFilter = filter;
    notifyListeners();
  }

  void markRequestsSeen() {
    if (!_hasNewRequests) return;
    _hasNewRequests = false;
    notifyListeners();
  }

  Future<void> loadAll({bool silent = false}) async {
    if (_loading) return;
    _loading = true;
    if (!silent) _error = null;
    notifyListeners();
    try {
      final results = await Future.wait<Object?>([
        _api.fetchLeaveStats(),
        _api.fetchLeaves(limit: 100),
        _api.fetchActiveLeaves(),
        _api.fetchOverdueLeaves(),
      ]);
      _stats = results[0] as LeaveStats;
      final page = results[1] as ApiPage<Leave>;
      final rows = page.data;
      final active = (results[2] as List).cast<Leave>();
      final overdue = (results[3] as List).cast<Leave>();

      _pending = rows
          .where((leave) => leave.status == 'SUBMITTED')
          .toList(growable: false);
      _approved = rows
          .where((leave) => leave.status == 'APPROVED')
          .toList(growable: false);
      _history = rows
          .where(
            (leave) =>
                leave.status == 'RETURNED' ||
                leave.status == 'REJECTED' ||
                leave.status == 'CANCELLED',
          )
          .toList(growable: false);

      final overdueIds = overdue.map((leave) => leave.id).toSet();
      _overdue = overdue;
      _away = active
          .where((leave) => !overdueIds.contains(leave.id))
          .toList(growable: false);
      _lastUpdated = DateTime.now();
      _error = null;
      if (_pending.isEmpty) _hasNewRequests = false;
      unawaited(_flushPendingOverrides());
    } on ApiException catch (error) {
      _error = error.message;
    } finally {
      _loading = false;
      unawaited(_refreshPendingOverrides());
      notifyListeners();
    }
  }

  Future<bool> review(String id, String decision, {String? remarks}) async {
    if (_busyId != null) return false;
    _busyId = id;
    _error = null;
    notifyListeners();
    try {
      await _api.reviewLeave(id, decision, remarks: remarks);
      await loadAll(silent: true);
      return true;
    } on ApiException catch (error) {
      _error = error.message;
      return false;
    } finally {
      _busyId = null;
      notifyListeners();
    }
  }

  /// Enroll this phone as a campus-bound gate device for the signed-in warden.
  Future<GateDeviceCredentials> enrollGateDevice(String label) async {
    final wardenId = _wardenId;
    if (wardenId.isEmpty) {
      throw ApiException('Sign in again before enrolling a gate device.');
    }
    final result = await _api.enrollGateDevice(label);
    final credentials = GateDeviceCredentials.fromJson(result);
    if (credentials.deviceId.isEmpty || credentials.deviceSecret.isEmpty) {
      throw ApiException(
        'Enrollment response did not include device credentials.',
      );
    }
    await _deviceStore.save(wardenId, credentials);
    notifyListeners();
    return credentials;
  }

  Future<GateDeviceCredentials?> currentGateDevice() {
    return _deviceStore.read(_wardenId);
  }

  /// Revoke the server-side enrollment (best effort) and wipe the local key.
  Future<void> resetGateDevice() async {
    final wardenId = _wardenId;
    if (wardenId.isEmpty) return;
    final credentials = await _deviceStore.read(wardenId);
    if (credentials != null) {
      try {
        await _api.revokeGateDevice(credentials.deviceId);
      } on ApiException catch (error) {
        // If the server already forgot it, still wipe local credentials.
        if (error.statusCode != 404) rethrow;
      }
    }
    await _deviceStore.clear(wardenId);
    notifyListeners();
  }

  /// Verify a rotating `hgpass://v1/...` token: request a single-use challenge,
  /// sign it with the enrolled device secret, and let the server atomically
  /// consume token + challenge and transition the leave.
  Future<GateOutcome> gateCheck(
    String rawPayload, {
    required bool identityVerified,
  }) async {
    final token = rawPayload.trim();
    if (token.isEmpty) {
      return const GateOutcome(
        kind: GateOutcomeKind.error,
        message: 'Scan or paste the student\'s rotating gate pass QR.',
      );
    }
    if (!token.startsWith(_gatePrefix)) {
      return const GateOutcome(
        kind: GateOutcomeKind.error,
        message: 'Not a valid rotating gate pass. Static HG-XXXXXX codes are no longer accepted.',
      );
    }
    if (!identityVerified) {
      return const GateOutcome(
        kind: GateOutcomeKind.error,
        message: 'Check the student\'s physical ID or photo before recording a movement.',
      );
    }
    if (_busyId != null) {
      return const GateOutcome(
        kind: GateOutcomeKind.error,
        message: 'Another leave action is still running.',
      );
    }

    _busyId = 'gate';
    _error = null;
    notifyListeners();
    var challengeIssued = false;
    try {
      final wardenId = _wardenId;
      final credentials = await _deviceStore.read(wardenId);
      if (credentials == null) {
        return const GateOutcome(
          kind: GateOutcomeKind.enrollmentRequired,
          message: 'Enroll this phone as a gate device before scanning.',
        );
      }

      final challenge = await _api.createGateChallenge(credentials.deviceId);
      challengeIssued = true;
      final challengeId = challenge['challengeId']?.toString() ?? '';
      final nonce = challenge['nonce']?.toString() ?? '';
      if (challengeId.isEmpty || nonce.isEmpty) {
        return const GateOutcome(
          kind: GateOutcomeKind.error,
          message: 'Server did not return a gate challenge. Try again.',
        );
      }

      final message = 'v1:$challengeId:$nonce:$token';
      final keyBytes = base64Url.decode(
        base64Url.normalize(credentials.deviceSecret),
      );
      final signature = Hmac(
        sha256,
        keyBytes,
      ).convert(utf8.encode(message)).toString();

      final result = await _api.verifyGateQr(
        token: token,
        deviceId: credentials.deviceId,
        challengeId: challengeId,
        signature: signature,
        identityVerified: true,
      );

      final leaveRaw = result['leave'];
      final leave = leaveRaw is Map
          ? Leave.fromJson(leaveRaw.cast<String, dynamic>())
          : null;
      final purpose = result['purpose']?.toString();
      final lateReturn = result['lateReturn'] == true;

      await loadAll(silent: true);
      return GateOutcome(
        kind: purpose == 'RETURN'
            ? GateOutcomeKind.returned
            : GateOutcomeKind.departed,
        leave: leave,
        lateReturn: lateReturn,
      );
    } on ApiException catch (error) {
      // campus_mismatch before a challenge means this phone's enrolled device
      // belongs to another campus and must be re-enrolled. campus_mismatch on
      // verify means the *student* is from another campus: reject the scan but
      // keep this device enrolled.
      if (error.code == 'device_not_enrolled' ||
          error.code == 'device_revoked' ||
          (error.code == 'campus_mismatch' && !challengeIssued)) {
        await _deviceStore.clear(wardenIdOrEmpty());
        return GateOutcome(
          kind: GateOutcomeKind.enrollmentRequired,
          message: '${error.message}. Enroll this phone again.',
        );
      }
      _error = error.message;
      return GateOutcome(kind: GateOutcomeKind.error, message: error.message);
    } catch (_) {
      _error =
          'Could not reach the hostel server. Use the audited manual override.';
      return const GateOutcome(
        kind: GateOutcomeKind.error,
        message: 'Could not verify the pass. Check your connection and try again, or use the audited manual override.',
      );
    } finally {
      _busyId = null;
      notifyListeners();
    }
  }

  String wardenIdOrEmpty() => _wardenId;

  /// Audited manual override for a specific approved/away leave. When the
  /// network is down the event is stored locally with a stable clientEventId
  /// and retried automatically once the server is reachable.
  Future<GateOutcome> gateManualOverride({
    required Leave leave,
    required String reason,
    required bool identityVerified,
  }) async {
    final trimmedReason = reason.trim();
    if (!identityVerified) {
      return const GateOutcome(
        kind: GateOutcomeKind.error,
        message:
            'Physical ID or photo check is mandatory for a manual override.',
      );
    }
    if (trimmedReason.length < 3) {
      return const GateOutcome(
        kind: GateOutcomeKind.error,
        message: 'Enter a reason (at least 3 characters) for the override audit trail.',
      );
    }
    final direction = leave.isApproved
        ? 'EXIT'
        : leave.isAway
        ? 'RETURN'
        : null;
    if (direction == null) {
      return GateOutcome(
        kind: GateOutcomeKind.error,
        message: 'Leave in ${leave.status} status cannot be moved at the gate.',
      );
    }
    if (_busyId != null) {
      return const GateOutcome(
        kind: GateOutcomeKind.error,
        message: 'Another leave action is still running.',
      );
    }

    _busyId = 'gate';
    _error = null;
    notifyListeners();
    final clientEventId =
        'gate-${DateTime.now().microsecondsSinceEpoch}-${Random.secure().nextInt(1 << 32).toRadixString(16)}';
    final occurredAt = DateTime.now().toUtc().toIso8601String();
    try {
      final result = await _api.manualGateOverride(
        leaveId: leave.id,
        direction: direction,
        reason: trimmedReason,
        identityVerified: true,
        occurredAt: occurredAt,
        clientEventId: clientEventId,
      );
      final leaveRaw = result['leave'];
      final updated = leaveRaw is Map
          ? Leave.fromJson(leaveRaw.cast<String, dynamic>())
          : null;
      await loadAll(silent: true);
      return GateOutcome(
        kind: direction == 'RETURN'
            ? GateOutcomeKind.returned
            : GateOutcomeKind.departed,
        leave: updated ?? leave,
        lateReturn: result['lateReturn'] == true,
      );
    } on ApiException catch (error) {
      if (error.isTransientOutage) {
        await _queueOverride({
          'leaveId': leave.id,
          'direction': direction,
          'reason': trimmedReason,
          'identityVerified': true,
          'occurredAt': occurredAt,
          'clientEventId': clientEventId,
        });
        return GateOutcome(
          kind: GateOutcomeKind.queuedOffline,
          leave: leave,
          message: 'Offline: override saved on this phone and will sync automatically when the network returns.',
        );
      }
      _error = error.message;
      return GateOutcome(kind: GateOutcomeKind.error, message: error.message);
    } catch (_) {
      await _queueOverride({
        'leaveId': leave.id,
        'direction': direction,
        'reason': trimmedReason,
        'identityVerified': true,
        'occurredAt': occurredAt,
        'clientEventId': clientEventId,
      });
      return GateOutcome(
        kind: GateOutcomeKind.queuedOffline,
        leave: leave,
        message: 'Offline: override saved on this phone and will sync automatically when the network returns.',
      );
    } finally {
      _busyId = null;
      notifyListeners();
    }
  }

  String get _overrideQueueKey => '$_overrideQueuePrefix$_wardenId';

  Future<List<Map<String, dynamic>>> _readOverrideQueue() async {
    if (_wardenId.isEmpty) return const [];
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getStringList(_overrideQueueKey);
      if (raw == null || raw.isEmpty) return const [];
      final rows = <Map<String, dynamic>>[];
      for (final entry in raw) {
        try {
          final decoded = jsonDecode(entry);
          if (decoded is Map) rows.add(decoded.cast<String, dynamic>());
        } on FormatException {
          // Ignore a corrupt queue entry rather than wedging sync forever.
        }
      }
      return rows;
    } catch (_) {
      return const [];
    }
  }

  Future<void> _writeOverrideQueue(List<Map<String, dynamic>> rows) async {
    if (_wardenId.isEmpty) return;
    final prefs = await SharedPreferences.getInstance();
    if (rows.isEmpty) {
      await prefs.remove(_overrideQueueKey);
      return;
    }
    await prefs.setStringList(
      _overrideQueueKey,
      rows.map((row) => jsonEncode(row)).toList(growable: false),
    );
  }

  Future<T> _withQueueLock<T>(Future<T> Function() action) {
    final completer = Completer<T>();
    _queueWork = _queueWork.then((_) async {
      try {
        completer.complete(await action());
      } catch (error, stackTrace) {
        completer.completeError(error, stackTrace);
      }
    });
    return completer.future;
  }

  Future<void> _queueOverride(Map<String, dynamic> event) {
    return _withQueueLock(() async {
      final queue = await _readOverrideQueue();
      final id = event['clientEventId']?.toString() ?? '';
      final exists =
          id.isNotEmpty &&
          queue.any((row) => row['clientEventId']?.toString() == id);
      if (!exists) {
        queue.add(event);
        await _writeOverrideQueue(queue);
      }
      _pendingOverrides = queue.length;
      notifyListeners();
    });
  }

  Future<int> pendingOverrideCount() {
    return _withQueueLock(() async => (await _readOverrideQueue()).length);
  }

  Future<void> _refreshPendingOverrides() async {
    final count = await pendingOverrideCount();
    if (count != _pendingOverrides) {
      _pendingOverrides = count;
      notifyListeners();
    }
  }

  /// Retry queued offline overrides now (also called automatically after a
  /// successful leave refresh and when the socket reconnects).
  Future<void> syncPendingOverrides() => _flushPendingOverrides();

  Future<void> _flushPendingOverrides() async {
    if (_flushingOverrides) return;
    // Set before the first await so two callers cannot both start a flush.
    _flushingOverrides = true;
    var synced = 0;
    try {
      final snapshot = await _withQueueLock(_readOverrideQueue);
      if (snapshot.isEmpty) {
        if (_pendingOverrides != 0) {
          _pendingOverrides = 0;
          notifyListeners();
        }
        return;
      }
      final settled = <String>{};
      for (final event in snapshot) {
        try {
          await _api.manualGateOverride(
            leaveId: event['leaveId']?.toString() ?? '',
            direction: event['direction']?.toString() ?? '',
            reason: event['reason']?.toString() ?? '',
            identityVerified: event['identityVerified'] == true,
            offlineFallback: true,
            occurredAt: event['occurredAt']?.toString(),
            clientEventId: event['clientEventId']?.toString(),
          );
          final id = event['clientEventId']?.toString() ?? '';
          if (id.isNotEmpty) settled.add(id);
          synced++;
        } on ApiException catch (error) {
          if (error.isTransientGateway) {
            // Network/outage, expired session, timeout, rate limit or 5xx:
            // keep this event and every later snapshot event for retry.
            break;
          }
          // A 409 duplicate_client_event means this id was already consumed by
          // a different accepted gate action; it is a permanent rejection, not
          // a success. Drop it (and any other permanent rejection) without
          // blocking later queued events.
          final id = event['clientEventId']?.toString() ?? '';
          if (id.isNotEmpty) settled.add(id);
          _error = error.message;
        } catch (_) {
          break;
        }
      }
      final remaining = await _withQueueLock(() async {
        final current = await _readOverrideQueue();
        final merged = mergeOverrideQueueAfterFlush(snapshot, current, settled);
        await _writeOverrideQueue(merged);
        return merged;
      });
      _pendingOverrides = remaining.length;
    } finally {
      _flushingOverrides = false;
    }
    if (synced > 0) {
      unawaited(loadAll(silent: true));
    }
    notifyListeners();
  }

  Leave? byId(String id) {
    for (final leave in [
      ..._pending,
      ..._approved,
      ..._away,
      ..._overdue,
      ..._history,
    ]) {
      if (leave.id == id) return leave;
    }
    return null;
  }

  void handleSocketEvent(String event, Map<String, dynamic> payload) {
    if (event == 'leave:created') {
      _hasNewRequests = true;
      notifyListeners();
    }
    // Every leave event can change more than one list (counters, gate state),
    // so refetch rather than patching payloads.
    loadAll(silent: true);
  }

  void reset() {
    _stats = LeaveStats.empty;
    _pending = const [];
    _approved = const [];
    _away = const [];
    _overdue = const [];
    _history = const [];
    _historyFilter = LeaveHistoryFilter.all;
    _error = null;
    _busyId = null;
    _hasNewRequests = false;
    _lastUpdated = null;
    _pendingOverrides = 0;
    notifyListeners();
  }
}
