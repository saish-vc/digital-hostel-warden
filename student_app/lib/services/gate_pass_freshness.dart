/// Local freshness window for a rotating gate-pass token.
///
/// The server's `expiresAt` is compared against the device wall clock in many
/// apps, which makes a wrong/misconfigured phone clock show an expired QR as
/// valid (or hide a fresh one). Instead we trust only the server-issued TTL
/// and measure elapsed time locally with a monotonic stopwatch, trimming a
/// small safety margin for request transit.
class GatePassFreshness {
  GatePassFreshness({
    int Function()? elapsedMs,
    this.safetyMarginSeconds = 1,
  }) : _elapsedMsOverride = elapsedMs;

  final int Function()? _elapsedMsOverride;
  final int safetyMarginSeconds;
  final Stopwatch _stopwatch = Stopwatch();

  int _ttlSeconds = 0;

  int get _elapsedMs =>
      _elapsedMsOverride?.call() ?? _stopwatch.elapsedMilliseconds;

  /// Start counting down a server TTL (clamped to 1..300s).
  void armSeconds(int ttlSeconds) {
    final clamped = ttlSeconds.clamp(1, 300);
    final margin = clamped > safetyMarginSeconds ? safetyMarginSeconds : 0;
    _ttlSeconds = clamped - margin;
    _stopwatch
      ..reset()
      ..start();
  }

  void clear() {
    _ttlSeconds = 0;
    _stopwatch
      ..stop()
      ..reset();
  }

  /// Seconds still considered fresh (rounded up; 0 when expired/cleared).
  int get remainingSeconds {
    if (_ttlSeconds <= 0) return 0;
    final remainingMs = _ttlSeconds * 1000 - _elapsedMs;
    if (remainingMs <= 0) return 0;
    return (remainingMs / 1000).ceil();
  }

  bool get isFresh => remainingSeconds > 0;

  /// Derive the token lifetime from the API response without consulting the
  /// device clock: explicit `ttlSeconds`, then `expiresAt - issuedAt`, then
  /// the documented 60s default.
  static int ttlSecondsFromPass(Map<String, dynamic> pass) {
    final rawTtl = pass['ttlSeconds'];
    if (rawTtl is num && rawTtl.toInt() > 0) {
      return rawTtl.toInt().clamp(1, 300);
    }
    final issued = DateTime.tryParse(pass['issuedAt']?.toString() ?? '');
    final expires = DateTime.tryParse(pass['expiresAt']?.toString() ?? '');
    if (issued != null && expires != null) {
      final diff = expires.difference(issued).inSeconds;
      if (diff > 0) return diff.clamp(1, 300);
    }
    return 60;
  }
}
