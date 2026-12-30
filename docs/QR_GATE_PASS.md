# QR Gate Pass — Security & Verification Contract

Status: **implemented** across the backend, warden Flutter app, student Flutter
app and warden dashboard. This document is the contract for the rotating QR
gate-pass system, its threat model, outage behaviour, accuracy targets and the
rollout gates that must be met before enforcement.

The legacy static pass (`gatePassCode` / `gatePassQr`, `HG-XXXXXX`) no longer
authorizes anything. Those columns are kept inert for migration safety; the
legacy gate routes return `410 qr_verification_required`.

---

## 1. Token model

| Property | Value |
| --- | --- |
| Payload format | `hgpass://v1/<43 base64url chars>` (32 random bytes = 256 bits) |
| Purpose | Bound at issuance: `EXIT` for `APPROVED`, `RETURN` for `DEPARTED`/`OVERDUE` |
| TTL | `GATE_QR_TTL_SECONDS`, bounded **45–60 s** (default **60 s**) |
| Rotation | Client re-fetches every `rotateAfterSeconds`, bounded **10–20 s** (default **15 s**) |
| Server storage | SHA-256 hash of the full payload only; raw token is never persisted |
| Rotation semantics | Advisory-locked transaction issues the new token and revokes the previous active token for that leave + purpose |
| Single use | Atomic `UPDATE ... WHERE used_at IS NULL AND revoked_at IS NULL AND expires_at > now()` inside the verification transaction |
| Phases | A leave needs a fresh token per phase; an exit token can never be used to return and vice versa |

`GET /leaves/:id/pass` returns the current rotating pass for the owning student
and also marks `OVERDUE` leaves as eligible for a `RETURN` pass:

```json
{
  "passToken": "hgpass://v1/...",
  "purpose": "EXIT",
  "issuedAt": "...",
  "expiresAt": "...",
  "ttlSeconds": 60,
  "rotateAfterSeconds": 15,
  "passId": "...",
  "status": "APPROVED",
  "type": "DAY_OUTING",
  "destination": "Pune",
  "studentName": "Aarav Sharma",
  "studentRoom": "A-101",
  "departureTime": "...",
  "expectedReturn": "...",
  "actualDeparture": null,
  "lateReturn": false
}
```

If the leave cannot be moved at the gate (already returned, cancelled,
rejected, or outside the exit window when issuing an `EXIT` pass) the endpoint
returns `409` with `code: "pass_closed"`. The student app treats that as a
closed pass and tells the student to check their leave status.

---

## 2. Enrolled gate devices and challenge signing

Gate verification is only accepted from a **warden-owned device bound to the
warden's campus**.

1. A signed-in warden enrolls a device with `POST /gate/devices` (`{ label }`).
   The server resolves the warden's campus block (or refuses with
   `409 campus_assignment_required`), generates a 256-bit device secret, stores
   it encrypted with **AES-256-GCM** (`GATE_DEVICE_KEY`), and returns the secret
   **once**.
2. The client stores the secret locally (Android secure storage in the warden
   app; browser storage on the gate dashboard) and never displays it again.
3. For every scan the client requests `POST /gate/challenge` with its
   `deviceId`. The server mints a single-use nonce with TTL
   `GATE_CHALLENGE_TTL_SECONDS` (bounded 15–300 s, default 60 s).
4. The client signs the canonical message

   ```
   v1:<challengeId>:<nonce>:<qrPayload>
   ```

   with **HMAC-SHA256** using the device secret and sends the lowercase hex
   digest, the payload, the device id, the challenge id and
   `identityVerified: true` to `POST /gate/verify`.
5. The server consumes the challenge (`usedAt`), verifies the signature against
   the decrypted device secret, parses the payload, and consumes the token and
   transitions the leave in one transaction.

The dashboard prefers WebCrypto `crypto.subtle` HMAC and falls back to the
pure-JS `js-sha256` implementation when served over plain HTTP on a LAN (no
secure context), so signing matches the backend byte-for-byte in both cases.

---

## 3. Verification rules

- **Role**: only `WARDEN` tokens can call `/gate/*`.
- **Device**: must exist, be owned by the calling warden, be `ACTIVE`, and be
  bound to the warden's current campus (`403 device_not_enrolled`,
  `device_revoked`, `campus_mismatch`).
- **Challenge**: single use, unexpired, bound to the device
  (`409 challenge_used`).
- **Token format**: strict `hgpass://v1/` + 43 base64url chars decoding to
  exactly 32 bytes (`400 invalid_pass`).
- **Token state**: hash must exist, be unused, unrevoked, unexpired, for the
  same student campus, and match the leave's current phase. Replayed,
  superseded, expired, forged or cross-campus tokens are denied
  (`409 pass_already_used`, `409 invalid_transition`, `400 invalid_pass`,
  `403 campus_mismatch`, etc.).
- **Exit window**: `EXIT` is accepted only from `departureTime −
  GATE_EXIT_WINDOW_BEFORE_MINUTES` to `departureTime +
  GATE_EXIT_WINDOW_AFTER_MINUTES` (defaults 60 min before / 180 min after).
  Deviation is denied as outside the exit window.
- **Return**: accepted from `DEPARTED` or `OVERDUE`. Returning after
  `expectedReturn` sets `lateReturn = true` and `lateReturnMinutes` (whole
  minutes, minimum 1); the response and leave row carry both.
- **Identity**: `identityVerified: true` is mandatory on both `/gate/verify`
  and `/gate/override`; otherwise `400 identity_verification_required`. The
  warden must physically check the student's ID card or photo. The QR only
  proves possession of the student's live phone; it never proves identity.
- **Audit**: every accepted and denied QR attempt, and every manual override,
  writes a `GateVerificationAudit` row (warden, device, campus, leave, student,
  purpose, method `QR`/`MANUAL_OVERRIDE`, result, reason, identity flag,
  late-return flag, offline flag, occurred-at, IP, client event id).

### Manual override

`POST /gate/override` is the audited fallback when the QR cannot be presented
(cracked screen, dead phone, device failure, network outage):

| Field | Rule |
| --- | --- |
| `leaveId`, `direction` | Required; `EXIT` requires `APPROVED`, `RETURN` requires `DEPARTED`/`OVERDUE` |
| `reason` | Required, 3–500 characters after trim |
| `identityVerified` | Must be `true` |
| `offlineFallback` | `true` when the client queued the event during an outage |
| `occurredAt` | Optional strict ISO-8601 date-time with timezone (`Z` or `±HH:MM`), within the last 7 days and at most 5 minutes in the future (defaults now) |
| `clientEventId` | Optional idempotency key (max 128 chars); replaying the same accepted event returns the accepted result instead of moving the leave twice |

---

## 4. API map

All routes require `Authorization: Bearer <WARDEN token>` except the student
pass route.

| Purpose | Route | Role |
| --- | --- | --- |
| Fetch rotating pass | `GET /leaves/:id/pass` | STUDENT (owner, eligible statuses) |
| Enroll gate device | `POST /gate/devices` `{label}` | WARDEN |
| List own devices | `GET /gate/devices` | WARDEN |
| Revoke device | `DELETE /gate/devices/:id` | WARDEN |
| Mint challenge | `POST /gate/challenge` `{deviceId}` | WARDEN |
| Verify QR + record movement | `POST /gate/verify` `{token, deviceId, challengeId, signature, identityVerified}` | WARDEN |
| Audited manual override / offline sync | `POST /gate/override` | WARDEN |
| Own gate audit trail | `GET /gate/audit?leaveId=&limit=` | WARDEN |
| Legacy exit route | `POST /leaves/:id/gate-departure` | **410** `qr_verification_required` |
| Legacy return route | `POST /leaves/:id/gate-return` | **410** `qr_verification_required` |

`GET /leaves/:id/pass` no longer returns usable legacy `gatePassCode` /
`gatePassQr` values (they are `null` when present). Approval no longer issues a
static pass code.

---

## 5. Offline strategy

Nothing usable is cached offline as a pass:

- **No static offline QR.** A rotating pass is fetched live; the student app
  hides the QR when it expires or fails to refresh and shows outage guidance
  (go to the gate with student ID; the warden can use an audited manual
  override; return is never blocked). The student screen retries automatically
  and only renders a fresh server token.
- **Return is never blocked by an outage.** Gate staff can record a manual
  override from the leave row/detail in the warden app or dashboard. The
  override requires a reason and identity confirmation.
- **Offline queue with idempotent replay.** If the server is unreachable, the
  warden app (per-warden `SharedPreferences`) and the dashboard (per-warden
  `localStorage`) store the override with its `occurredAt` and a stable
  `clientEventId`, show a pending-sync banner/count, and retry automatically
  when the network returns (plus a manual *Sync now* action). The server
  deduplicates by `clientEventId`, so retries cannot double-transition a leave.
  Permanent server rejections are dropped from the queue instead of blocking
  later events.

---

## 6. Threat / loophole register

| Threat | Control |
| --- | --- |
| Screenshot / photo replay of a QR | 45–60 s token TTL, 15 s rotation with server-side revocation of the superseded token, atomic single-use consumption |
| Replaying a captured HTTP verify request | Single-use challenge nonce + single-use token consumption; replays return `409` and are audited as denied |
| Forging a pass code or QR | 256-bit opaque random token, server stores only SHA-256 hash; static `HG-XXXXXX` matches need no longer exist |
| Sharing a live QR over chat | Short TTL + single use + mandatory physical ID/photo check; a shared code fails after first scan or expiry |
| Using an unenrolled or other campus device | Warden-owned, campus-bound device enrollment; every scan HMAC-signed with a challenge; revocation supported |
| Device secret database leak | Secrets encrypted at rest with AES-256-GCM (`GATE_DEVICE_KEY`); plaintext shown once at enrollment |
| Expired or out-of-window exit | Server-side TTL check on the token hash and configured exit window around `departureTime` |
| Return blocked by phone/network failure | Audited manual override with offline queue + idempotent replay; never requires a QR for return |
| Warden ghosting / approving without identity | Override reason required, identity checkbox required, immutable audit row captures warden/device/time/reason/IP |
| Stale legacy clients | Legacy gate routes return `410`; old static columns are ignored by all clients |
| Token enumeration | Random 256-bit tokens; lookups by hash only; generic `invalid_pass` for unknown/malformed payloads after device auth |

---

## 7. Accuracy targets and rollout gates

Required verification targets:

| Metric | Target |
| --- | --- |
| Invalid / replayed / expired accepts in automated tests | **0** (enforced by `tests/gate-pass.test.ts`, `tests/gate-edge.test.ts` and `tests/gate-accuracy.test.ts`) |
| Field unauthorized accepts | **< 0.01%** (target **0**) |
| Legitimate first-scan success | **≥ 99%** |
| Completion with fallback (manual override / offline queue) | **≥ 99.9%** |
| Verify API latency | **p95 ≤ 300 ms** |
| Availability | **≥ 99.9%** |

Rollout order:

1. **Decisions & threat model** — this document and `docs/LEAVE_APPROVAL.md`.
2. **Backend** — schema migration, rotating pass issuance, `/gate` device +
   challenge + verify + override + audit routes, legacy routes `410`.
3. **Clients** — student rotating QR screen, warden app camera scanner + secure
   device store + override queue, dashboard scanner/upload/paste + override
   queue.
4. **Shadow pilot (before enforcement)** — run a controlled site with the
   rotating QR flow and manual override in parallel with the old operating
   procedure. Collect: unauthorized accept count (must be 0 in trial),
   first-scan success, fallback completion, p95 verify latency, availability,
   queue drain time after outages, and staff feedback. Define and rehearse
   offline-return drills; enroll and label every gate device; revoke lost or
   replaced devices.
5. **Enforcement** — move to QR-only gate verification once the shadow pilot
   meets every target above with zero critical security findings and staff
   sign-off. Only after enforcement should a later migration drop the inert
   legacy columns and remove the `410` stubs.

Do not skip the shadow pilot. If any target is missed, fix the cause and repeat
the pilot window before enforcing.

---

## 8. Configuration

| Env var | Bounds | Default | Meaning |
| --- | --- | --- | --- |
| `GATE_QR_TTL_SECONDS` | 45–60 | 60 | Rotating token lifetime |
| `GATE_QR_ROTATE_SECONDS` | 10–20 | 15 | Client refresh cadence returned in `rotateAfterSeconds` |
| `GATE_CHALLENGE_TTL_SECONDS` | 15–300 | 60 | Single-use device challenge lifetime |
| `GATE_EXIT_WINDOW_BEFORE_MINUTES` | 0–1440 | 60 | Earliest accepted exit relative to `departureTime` |
| `GATE_EXIT_WINDOW_AFTER_MINUTES` | 0–1440 | 180 | Latest accepted exit relative to `departureTime` |
| `GATE_DEVICE_KEY` | 32-byte base64/base64url or passphrase | derived from `JWT_SECRET` outside prod | AES-256-GCM key for device secrets at rest |
| `GATE_QR_RATE_LIMIT_PER_MINUTE` | 0–10000 (0 disables this bucket) | 120 | Per-warden online challenge+verify budget (each scan uses two requests); fail-open Redis store; manual overrides are not counted in this bucket |

Out-of-range numeric values are clamped server-side. In production the API
startup guard requires a dedicated `GATE_DEVICE_KEY` (32+ characters, not a
placeholder) rather than falling back to `JWT_SECRET`.

---

## 9. Clients

- **Student app** (`student_app/lib/screens/gate_pass_qr_screen.dart`): full
  rotating QR on a white card, 1-second countdown, auto-refresh every
  `rotateAfterSeconds`, hides the QR on expiry/outage and retries quickly,
  handles `pass_closed`, keeps the off-campus SOS button, and treats `OVERDUE`
  as an active return pass. Never caches a static pass.
- **Warden app** (`warden_app/lib/screens/gate_scanner_screen.dart`,
  `lib/state/leaves_controller.dart`, `lib/services/gate_device_store.dart`,
  `lib/screens/settings_screen.dart`): `mobile_scanner` camera scan with manual
  `hgpass://v1/...` paste, inline enrollment prompt, per-warden secure device
  credentials, mandatory identity checkbox, HMAC-SHA256 challenge signing,
  audited manual override from the leave detail sheet, late-return tags, offline
  override queue and Settings gate-device enrollment/reset + pending sync.
- **Warden dashboard** (`src/pages/Leaves.tsx`,
  `src/components/GateCheckModal.tsx`, `src/components/ManualOverrideModal.tsx`,
  `src/lib/gate.ts`, `src/api/client.ts`): browser camera or photo-upload QR
  decoding (`jsqr`) plus paste fallback, device enrollment/reset, WebCrypto
  HMAC signing (with `js-sha256` fallback), identity confirmation, audited
  manual override dialog, offline override queue with sync banner, late-return
  indicators, and no static pass code matching or legacy gate calls.

---

## 10. How to verify

```bash
# Backend (Postgres 16 + Redis 7 test services)
cd backend
npm run test:db:up
npx vitest run tests/gate-pass.test.ts tests/gate-edge.test.ts \
  tests/gate-config.test.ts tests/gate-accuracy.test.ts
npx vitest run tests/hardening.test.ts   # rate limiters with RATE_LIMIT_ENABLED=1
npm test                                 # full regression suite

# Clients
cd ../warden_app && flutter pub get && flutter analyze --no-pub && flutter test
cd ../student_app && flutter analyze --no-pub && flutter test
cd ../warden-dashboard && npm run build
```

`tests/gate-pass.test.ts` covers rotating issuance + hash-only storage, valid
exit with audit, replay of token and challenge, forged/malformed/superseded/
expired passes, return from `DEPARTED` and `OVERDUE` with late flags, rejection
of return while still `APPROVED`, concurrent single-use consumption, role and
device ownership, campus isolation / cross-campus rejection, revoked devices,
and audited manual override with idempotent offline replay.

`tests/gate-edge.test.ts` covers boundary and failure edges: issuance windows
and `expectedReturn` clamping, concurrent rotations, runtime config bounds,
malformed/oversized inputs, audit rows on every denial, signature forms,
expired challenges/tokens, campus reassignment/corruption, QR transition
matrix, strict `occurredAt` parsing, override replay/conflict/races with QR
verification, role isolation, and `Cache-Control: no-store` on token/audit
responses. `tests/gate-config.test.ts` covers token parsing/hashing, AES-GCM
key/tag/IV validation and strict ISO-8601 parsing. `tests/gate-accuracy.test.ts`
logs measured in-process results for legitimate first-scan success, verify p95
latency, unauthorized accepts and offline-fallback completion (requires
`p95 <= 300 ms` locally; field latency/availability still require the shadow
pilot). `tests/hardening.test.ts` verifies the per-warden gate QR limiter
(challenge+verify share a bucket, `0` disables it, manual override is exempt).

Client tests: `warden_app/test/gate_override_queue_test.dart` covers queue merge
after flush and transient/permanent error classification;
`student_app/test/gate_pass_freshness_test.dart` covers monotonic TTL
countdown, clear-on-failure and no device-clock comparisons.
