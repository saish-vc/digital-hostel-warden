# Parent App — Design & Delivery Plan

> Branch: `feature/parent-app`
> Status: **Phases 1–2 implemented** — backend (models, auth, linking, reads,
> sockets, push, audit) and the Flutter `parent_app/` MVP are in this branch and
> covered by tests. Phase 3 (hardening/pilot) and the five product decisions in
> §4 remain open.
> This document is the decision record + build plan for a parent/guardian-facing
> application that consumes the existing HostelGuard platform.

---

## 1. Why a parent app

HostelGuard today has three surfaces:

| Surface | Who | What they do |
| --- | --- | --- |
| `student_app/` (Flutter) | Student | Raise SOS, apply for leave, carry a gate pass |
| `warden_app/` + `warden-dashboard/` | Warden | Acknowledge/resolve SOS, approve leaves, scan gate passes |
| Backend (`backend/`) | — | Auth, alerts, leaves, Socket.IO, BullMQ, Twilio, FCM |

Parents are the missing stakeholder. They are already referenced in the schema
(`Student.emergencyContact`, `LeaveRequest.parentConsent`,
`LeaveRequest.parentContactedAt`) but there is **no parent identity, no link to a
student, and no parent-facing API or app**.

A parent app adds value only if it answers: *“Is my child okay right now, and
what is happening?”* — without turning into surveillance.

---

## 2. Scope

### MVP (must ship)
- Parent account (email + phone + password, OTP-verified).
- Link to **one or more** students via a consent-based invite.
- Home: each child’s current safety status (`SAFE` / `ACTIVE SOS` / `AWAY` /
  `OVERDUE`).
- SOS timeline for own child: raised → acknowledged → resolved, with timestamps.
  **No warden-only fields** (no resolver notes, no other students, no board).
- Leave/gate-pass status for own child: applied → approved → departed →
  returned / overdue.
- Push notifications for the above transitions.
- Revoke access (parent side) and student-initiated revoke.
- Audit trail of parent access.

### Explicit non-goals (v1)
- Continuous live GPS tracking of the student.
- Parent acknowledging/resolving SOS or approving leaves.
- Parent seeing the warden board, other students, medical notes, or room details
  beyond what the institution opts in to.
- Chat between parent and warden.
- Payments/fees.

> **Design principle:** the parent app is a *read-only, per-child, consent-gated
> window* — not an admin console and not a tracker.

---

## 3. The hard problems (read this before coding)

These are the failure modes that sink parent apps. Each one has a decision in
§4 and a control in §8/§9.

| # | Problem | Why it matters | Control |
| --- | --- | --- | --- |
| P1 | **Consent & minors** | Many hostel students are 18+; sharing their data with a parent without consent is a privacy breach. Under India’s DPDP Act 2023, processing a child’s (<18) data needs verifiable parental consent; FERPA applies to education records in the US. | Consent-based linking, recorded `ConsentRecord`, institution policy flag, legal review |
| P2 | **Over-surveillance / abusive guardians** | Live location feeds enable stalking and controlling behaviour. | No continuous GPS; event-only location, off by default, student-controlled |
| P3 | **Impersonation / false guardians** | Anyone could claim to be a parent and get a child’s location. | Invite code + OTP to parent phone + student/institution approval + revocation |
| P4 | **IDOR (cross-child data leaks)** | A parent must never read another student’s alert/leave by changing an id. | Every read resolves `ParentStudentLink` and fails closed with 404/403 |
| P5 | **Notification fatigue / panic** | Duplicate or stale “SOS” pushes destroy trust and cause panic. | Dedupe by event id, state-machine messages, quiet hours except active SOS |
| P6 | **Stale or misleading state** | “SOS” shown after the warden resolved it is worse than no app. | Server is source of truth; every payload carries `updatedAt` + status |
| P7 | **Custody disputes** | Two guardians, revoked access, institution override. | Link status `PENDING/ACTIVE/REVOKED`, institution admin can revoke, audit log |
| P8 | **Multi-tenancy** | A parent may have children in different blocks/campuses. | Link carries `studentId`; scope by `organizationId`; no implicit tenant |
| P9 | **Offline / poor network** | Parents on weak mobile data must still see last-known truth. | Cache last snapshot with timestamp; retry/backoff; deep-link from push |
| P10 | **Token & device management** | FCM tokens are currently warden-only (`DeviceToken.wardenId`). | New `ParentDeviceToken` model; prune on logout |
| P11 | **Auth abuse** | Parent login/OTP endpoints are enumeration targets. | Rate limit per IP + per account, constant-time responses, OTP TTL + attempts |
| P12 | **Legal/operational** | Privacy policy, DPA with institution, data-subject requests. | Retention policy, export/delete, audit, breach runbook |
| P13 | **Institutional policy** | Some colleges forbid sharing leave/safety data. | Per-organization feature flag + data-sharing matrix |
| P14 | **False sense of safety** | Parents think the app guarantees safety. | Explicit “informational only — call the warden in an emergency” copy |

---

## 4. Product decisions (recommended defaults)

| Decision | Recommendation | Rationale |
| --- | --- | --- |
| Primary client | **Flutter `parent_app/` (Android first), plus a Flutter web build** | Matches existing team skills; one codebase; web build doubles as a no-store pilot |
| Linking | **Student-generated invite code → parent OTP → student approves** | Keeps the student in control; satisfies consent |
| Minor students | Institution admin can create/approve the link; `ConsentRecord.actor = GUARDIAN/INSTITUTION` | DPDP/FERPA |
| Location | **Off by default.** If enabled by the student, share the SOS point only, never a live trail | Anti-surveillance |
| SOS visibility | Status + timestamps + type. No warden name, no resolution note | Least privilege |
| Leave visibility | Status + type + departure/expected return. Destination/reason optional per institution | Data minimisation |
| Parent actions | Read-only + revoke + notification preferences | Parents are not responders |
| Quiet hours | 22:00–07:00 local, **except** an active SOS or escalation | Prevent panic, preserve emergencies |
| Multi-child | Supported in the data model from day one; MVP UI can show one at a time | Avoid a migration later |
| Notification channel | FCM push; SMS fallback only for critical SOS escalation | SMS costs money |

### Open questions for the product owner
1. Is the pilot for **minors** or **college adults**? This changes the consent flow.
2. Must parent access be **opt-in per student**, or can the institution mandate it?
3. Should parents ever see the **destination/reason** on a leave, or only status?
4. Is **iOS** required in v1, or is Android + web acceptable?
5. Which organization/campus is the pilot tenant?

---

## 5. Data model (new Prisma models)

Additive migration only; nothing existing is altered or dropped.

```prisma
model Parent {
  id             String   @id @default(uuid())
  name           String
  email          String   @unique
  phone          String   @unique          // E.164
  passwordHash   String
  organizationId String?
  organization   Organization? @relation(fields: [organizationId], references: [id])
  emailVerified  Boolean  @default(false)
  phoneVerified  Boolean  @default(false)
  links          ParentStudentLink[]
  deviceTokens   ParentDeviceToken[]
  consents       ConsentRecord[]
  createdAt      DateTime @default(now())

  @@index([organizationId], map: "idx_parents_org")
}

model ParentStudentLink {
  id          String   @id @default(uuid())
  parentId    String
  parent      Parent   @relation(fields: [parentId], references: [id], onDelete: Cascade)
  studentId   String
  student     Student  @relation(fields: [studentId], references: [id], onDelete: Cascade)
  status      String   @default("PENDING") // PENDING | ACTIVE | REVOKED
  invitedBy   String?                       // studentId | wardenId | adminId
  consentAt   DateTime?
  revokedAt   DateTime?
  revokedBy   String?
  createdAt   DateTime @default(now())

  @@unique([parentId, studentId], map: "uniq_parent_student")
  @@index([studentId, status], map: "idx_links_student_status")
}

model ParentDeviceToken {
  id         Int      @id @default(autoincrement())
  parentId   String
  parent     Parent   @relation(fields: [parentId], references: [id], onDelete: Cascade)
  token      String   @unique
  platform   String   @default("android") // android | ios | web
  createdAt  DateTime @default(now())
  lastSeenAt DateTime @default(now())

  @@index([parentId], map: "idx_parent_tokens")
}

model ConsentRecord {
  id         String   @id @default(uuid())
  parentId   String
  parent     Parent   @relation(fields: [parentId], references: [id], onDelete: Cascade)
  studentId  String
  scopes     String[] // ["SOS_STATUS", "LEAVE_STATUS", "SOS_LOCATION"]
  actor      String   // STUDENT | GUARDIAN | INSTITUTION
  grantedAt  DateTime @default(now())
  revokedAt  DateTime?
  ip         String?
  userAgent  String?
}

model ParentAuditLog {
  id         String   @id @default(uuid())
  parentId   String
  studentId  String?
  action     String   // VIEW_ALERTS | VIEW_LEAVE | REVOKE | LOGIN
  resourceId String?
  ip         String?
  createdAt  DateTime @default(now())

  @@index([parentId, createdAt(sort: Desc)], map: "idx_parent_audit")
}
```

Also required:
- `Role` in `backend/src/config/jwt.ts` becomes `'STUDENT' | 'WARDEN' | 'PARENT'`,
  and `verifyToken` accepts it.
- `Student` gets `parentLinks ParentStudentLink[]`.
- `Organization` gets `parents Parent[]` and (optionally) a
  `parentAccessEnabled Boolean @default(false)` policy flag.
- Reuse `LeaveRequest.parentConsent` / `parentContactedAt` instead of adding
  duplicates.

---

## 6. API contract (read-only, per-child)

All endpoints require `authenticate` + `requireRole('PARENT')`, and every
student-scoped route **resolves the link** before touching data.

| Method | Path | Purpose |
| --- | --- | --- |
| `POST` | `/parent/auth/register` | Create parent, send email/phone OTP |
| `POST` | `/parent/auth/verify` | Verify OTP, activate account |
| `POST` | `/parent/auth/login` | Email + password + role `PARENT` |
| `GET`  | `/parent/children` | Active linked children + status summary |
| `GET`  | `/parent/children/:studentId/status` | `SAFE`/`ACTIVE_SOS`/`AWAY`/`OVERDUE` + `updatedAt` |
| `GET`  | `/parent/children/:studentId/alerts` | Own-child alert timeline (paged) |
| `GET`  | `/parent/children/:studentId/leaves` | Own-child leave list (paged) |
| `POST` | `/parent/links/:linkId/revoke` | Parent revokes own link |
| `GET`  | `/parent/notifications/preferences` | Read prefs |
| `PATCH`| `/parent/notifications/preferences` | Quiet hours, channels |
| `POST` | `/parent/devices` | Register FCM token |
| `DELETE` | `/parent/devices` | Unregister on logout |

Student side (small additions):
| Method | Path | Purpose |
| --- | --- | --- |
| `POST` | `/students/me/parent-invites` | Generate one-time invite code/QR |
| `POST` | `/students/me/parent-links/:linkId/approve` | Approve a pending link |
| `POST` | `/students/me/parent-links/:linkId/revoke` | Revoke access |

Institution side (later): `GET/PATCH /admin/.../parent-policy`,
`POST /admin/students/:id/guardians`.

**IDOR rule:** `GET /parent/children/:studentId/*` must first do
`prisma.parentStudentLink.findFirst({ where: { parentId: req.user.id, studentId, status: 'ACTIVE' } })`.
If not found → `404` (do not reveal existence).

---

## 7. Real-time + push

### Socket.IO
- Socket handshake verifies the JWT and requires `role === 'PARENT'`.
- On connect, join only the guardian's own `parent:<parentId>` room.
- Events are emitted to the `parent:<id>` rooms of guardians whose link is
  ACTIVE at notify time, so revoking a link stops delivery on an
  already-connected socket immediately (no reconnect required).
- Events (server → parent):
  - `child:alert:new`
  - `child:alert:updated` (ACKNOWLEDGED / RESOLVED / escalated)
  - `child:leave:updated`
- Never emit warden-room events (`alert:new`, `alert:updated`) to parents.
- Redis adapter already makes this work across API replicas; no new infra.

### FCM
- New `ParentDeviceToken`; reuse the existing Firebase admin initialization.
- Data-only payload, no PII:
  `{ type, childId, resourceId, status, ts }`.
- Deep link: `hostelguard-parent://child/<id>/alerts/<alertId>`.
- Dedupe: one push per state transition, keyed by `eventId` in the worker.
- Quiet hours suppress non-urgent pushes; **active SOS always delivers**.

### Backend hooks
Add a single `notifyGuardians(studentId, event)` called from:
- `POST /alerts` (new)
- acknowledge/resolve handlers
- escalation worker result relay
- leave status transitions (approve/reject/depart/return/overdue)

Keep it best-effort and non-blocking: a failed push must never fail the SOS or
leave write (same fail-open philosophy as the existing queue enqueue).

---

## 8. Security & privacy controls

- **Auth:** password (bcrypt cost 12), OTP for phone/email, rate limits on
  login/register/verify (reuse `authLimiter` pattern).
- **Authorisation:** link check on every read; `requireRole('PARENT')`.
- **Token revocation:** revoking a link must deny access even if the JWT is still
  valid — check the link on each request (and/or add a `tokenVersion`).
- **No secrets client-side:** parent app only holds the JWT + FCM token.
- **Least data:** no medical conditions, no room number, no other students, no
  warden identity, no resolution notes.
- **Location:** event-only, opt-in, coarsened if policy requires (e.g. 3-decimal
  precision).
- **Audit:** `ParentAuditLog` on every read and on link changes.
- **Retention:** define per-scope TTL (e.g. location purged after 30 days; audit
  after 1 year) and implement a cleanup job.
- **Consent:** `ConsentRecord` is append-only; revocation sets `revokedAt`.
- **Transport:** HTTPS/WSS only; parent app uses the same certificate story as
  the student app.
- **Compliance:** DPDP Act 2023 (India), FERPA (US) if applicable; privacy
  policy + institution DPA; data-subject export/delete.

---

## 9. Parent app architecture (`parent_app/`)

Mirror `student_app/` so the team reuses patterns:

```
parent_app/
  lib/
    config.dart              # API_BASE_URL via --dart-define
    services/api.dart        # token storage, REST client
    services/realtime.dart   # Socket.IO client, reconnect
    services/push.dart       # FCM token registration
    models/                  # Child, AlertSummary, LeaveSummary
    state/                   # controllers (auth, children, alerts)
    screens/
      login_screen.dart
      verify_otp_screen.dart
      link_child_screen.dart   # invite code entry
      home_screen.dart         # per-child status cards
      child_alerts_screen.dart
      child_leaves_screen.dart
      settings_screen.dart     # notifications, revoke access
    widgets/                 # status pill, timeline item, empty states
```

Build/release: same `--dart-define=API_BASE_URL=...` pattern as the student app;
add `--obfuscate --split-debug-info` once the hardening work lands. No secrets in
the bundle.

### UX rules
- Home answers “Is my child okay?” in one glance; timestamp on every status.
- Emergency state is unmistakable but never panics without context.
- Empty/offline states say “last updated …”, not a blank screen.
- Accessibility: large text, screen-reader labels, one-hand use.
- Localization hooks from day one (en + one pilot language).

---

## 10. Delivery phases

| Phase | Duration | Deliverable | Exit criteria |
| --- | --- | --- | --- |
| **0. Decisions & compliance** | ~1 wk | Decisions in §4, DPDP review, data-sharing matrix, API contract, wireframes | Product owner signs off the 5 open questions |
| **1. Backend foundation** | ~2 wk | Role `PARENT`, 4 models, migration, auth/OTP, linking, reads, socket rooms, push, audit | Integration tests pass; IDOR tests fail closed |
| **2. Parent app MVP** | ~2–3 wk | Login, link, home status, alert timeline, leave status, push, settings | E2E on a real Android device against staging |
| **3. Hardening & pilot** | ~2 wk | Rate limits, retention job, observability, privacy review, pilot with one campus | Security review + DPDP checklist signed; pilot feedback |
| **4. Scale (optional)** | — | Multi-child UI, localization, iOS, safe check-in, weekly digest | Only after pilot data |

### Acceptance criteria (MVP)
- [x] Parent registers, verifies OTP, links to a child, and sees status.
- [x] Parent cannot read another child’s alerts/leaves (IDOR suite).
- [x] SOS create/ack/resolve emits to the parent socket room; duplicate
      transitions do not double-notify (one emit per transition).
- [x] Leave approve/depart/return/overdue emits to the parent socket room.
- [x] Revoking a link denies access on the next request, even with a live JWT.
- [x] No continuous location is ever stored or shown.
- [x] Every read is audit-logged (`ParentAuditLog`).
- [ ] p95 <300ms for parent reads under 500 concurrent parents (needs a load
      test against staging; not measurable locally).
- [ ] FCM push delivery on a real device (client registration is deferred until
      a Firebase project + `google-services.json` exist; sockets + pull-to-refresh
      work without it).

---

## 11. Testing plan

- **Unit:** link resolution, consent state machine, quiet-hours logic, payload
  shaping (no PII).
- **Integration (Supertest + test DB):** register/verify/login, invite/approve,
  IDOR matrix (parent A vs child B), revoke, audit rows.
- **Socket:** parent joins only its own `parent:<id>` room; server fans out
  only to ACTIVE links, so cross-child events never arrive and revocation
  takes effect immediately on connected sockets.
- **Push:** token registration/pruning; one push per transition.
- **Load (k6):** parent reads + reconnect storm; p95 gate.
- **Manual:** real Android device, airplane-mode/offline, push permission denied,
  revoked link, two guardians.

---

## 12. Risks & mitigations

| Risk | Impact | Mitigation |
| --- | --- | --- |
| Student refuses sharing | Feature unused | Opt-in; explain benefit; institution policy |
| Parent over-reliance | Safety/legal | “Informational only” copy; emergency instructions |
| Data leak via IDOR | Severe | Link check on every route; automated IDOR tests |
| Notification storm | Trust loss | Dedupe, quiet hours, state-machine messages |
| DPDP non-compliance | Legal | Consent records, retention, DPO review, export/delete |
| iOS delay | Scope slip | Android + web first |
| SMS/OTP cost | Ops cost | Email OTP default; SMS only for critical/phone verify |
| FCM token sprawl | Deliverability | Prune stale tokens; `lastSeenAt` job |

---

## 13. What we deliberately will not build (v1)
- Live location tracking or geofencing.
- Parent → warden messaging.
- Parent approval of leave (institution keeps that authority).
- Parent access to medical notes, room numbers, or the warden board.
- A second admin console.

---

## 14. Immediate next steps
1. Answer the five open questions in §4.
2. Legal/privacy review of the consent + retention model.
3. Approve the data model (§5) and API contract (§6).
4. Then start Phase 1 with a single additive Prisma migration and the `PARENT`
   role behind a feature flag.

---

## 15. Implementation notes (as built)

Phases 1–2 are implemented on this branch. This section records the places
where the code made a concrete choice the plan left open.

### Backend

| Area | File |
| --- | --- |
| Migration | `backend/prisma/migrations/20261213090000_add_parent_app/migration.sql` |
| Models | `backend/prisma/schema.prisma` — `Parent`, `ParentStudentLink`, `ParentInvite`, `ParentDeviceToken`, `ConsentRecord`, `ParentAuditLog` |
| Feature flag | `backend/src/config/features.ts` — `isParentAppEnabled()` (`PARENT_APP_ENABLED`; on in dev/test, off in prod) |
| Parent auth | `backend/src/services/parent-auth.service.ts` — HMAC-SHA256 OTP, 10-min TTL, 5 attempts, 60-s resend cooldown |
| Status model | `backend/src/services/parent-status.service.ts` — `ACTIVE_SOS > OVERDUE > AWAY > SAFE` |
| Notify | `backend/src/services/parent-notify.service.ts` — socket `parent:<id>` rooms resolved from ACTIVE links + data-only FCM, quiet hours, dead-token pruning |
| Guardian API | `backend/src/routes/parent.routes.ts` |
| Student consent API | `backend/src/routes/student.routes.ts` |

Choices worth knowing:

- **Invites are a separate model** (`ParentInvite`): one-time, 24-hour TTL,
  64 bits of entropy, only the SHA-256 of the normalised code is stored. The
  plan's link row alone cannot express "issued but not yet redeemed".
- **Redemption creates a `PENDING` link**; only the student's approve call moves
  it to `ACTIVE` and writes the `ConsentRecord`. A guardian can never
  self-approve.
- **Org policy** (`Organization.parentAccessEnabled`,
  `parentLeaveDetailsEnabled`) is evaluated against the *student's* campus at
  read time, not the parent's `organizationId`, so a stale tenant binding can
  never widen access. Legacy students with no organization are treated as
  enabled (single-tenant demo predates the flags).
- **Audit writes never fail a read.** `ParentAuditLog` is written for every
  guardian read and link change; a failed insert is logged and swallowed.
- **Socket rooms are joined after connect** from `ACTIVE` links only, so a
  revoked link stops receiving events on reconnect even while its JWT is valid.
- **Push payloads are data-only and PII-free** (`type`, `action`, `childId`,
  `resourceId`, `status`, `ts`, `url`). The client builds any notification copy.
- **`PARENT_OTP_SECRET`** is optional and falls back to `JWT_SECRET`, so rotating
  the JWT secret does not silently invalidate outstanding activation codes when
  the dedicated key is set.
- **SOS location is opt-in per consent.** `SOS_LOCATION` is never granted
  implicitly; when absent, alert payloads omit coordinates entirely.

### Client

- `parent_app/` — Flutter (Android + web). Screens: login, register, phone
  verification, home (children + status), child detail (status/alerts/leaves),
  link a child, settings (notifications, quiet hours, link management, sign
  out). No location permission is declared.
- `student_app/` gained a **Parent access** screen (app bar action on the home
  screen): generates the invite + QR, lists requests, approves with an explicit
  "share SOS location" switch, and revokes.
- FCM client registration is deliberately not wired yet: it needs a Firebase
  project and `google-services.json`, which this environment does not have.
  Sockets plus pull-to-refresh deliver every update without it.

### Tests

- `backend/tests/parent-auth.test.ts` — register/verify/login, attempt burn-out,
  resend cooldown, role isolation.
- `backend/tests/parent-access.test.ts` — invite → redeem → approve → read →
  revoke, single-use invites, IDOR fail-closed, org kill switch, consent-gated
  location, leave detail visibility, audit logging, socket room isolation.
- `parent_app/test/widget_test.dart` — boots to sign-in with no session.

> Locked invariants from `PROJECT_ROADMAP.md` still apply: workers stay
> single-instance, the escalation idempotency guard stays first, SOS limiters
> fail open, and the “SMS sent” pill stays driven by server `escalatedAt`.
