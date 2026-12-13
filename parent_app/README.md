# HostelGuard Parent (guardian app)

Read-only, per-child, consent-gated companion to HostelGuard. Flutter, Android +
web. Design record: [`../docs/PARENT_APP_PLAN.md`](../docs/PARENT_APP_PLAN.md).

**What it is not:** no continuous GPS, no warden messaging, no leave approval, no
medical notes, no room numbers. It shows an SOS/leave status snapshot for a child
who explicitly approved the link, and nothing else.

## What the guardian sees

| Screen | Data |
| --- | --- |
| Home | One card per linked child: `SAFE` / `AWAY` / `OVERDUE` / `ACTIVE SOS`, last update, open alert or leave summary |
| Child detail | Status, alert timeline, leave timeline. Location only if the student consented to `SOS_LOCATION` |
| Link a child | Redeem a one-time invite code; list and revoke link requests |
| Settings | Notification toggle, quiet hours, linked children, sign out |

## Run it

The backend must be running and `PARENT_APP_ENABLED` must not be off.

```powershell
# backend (repo root)
cd backend
npm run dev                     # http://localhost:3001

# guardian app, web
cd parent_app
flutter run -d chrome --dart-define=API_BASE_URL=http://localhost:3001

# guardian app, Android emulator (default already points at 10.0.2.2:3001)
flutter run
```

Release builds:

```powershell
flutter build apk --release --dart-define=API_BASE_URL=https://api.example.com
flutter build web --release --dart-define=API_BASE_URL=https://api.example.com
```

`API_BASE_URL` is the single switch for the backend address
(`lib/config.dart`). Web defaults to the page's own host on port 3001; native
defaults to the emulator host alias.

## Demo flow (dev only)

1. **Student app** → app bar → *Parent access* → *Generate guardian code*.
   Copy the code (dev builds also show a QR).
2. **Parent app** → *Create an account* → name, email, E.164 phone, password.
   In dev the verification code is returned by the API and prefilled.
3. **Parent app** → *Link a child* → paste the code → *Send link request*.
4. **Student app** → *Parent access* → **Approve** (optionally sharing SOS
   location).
5. Parent home now shows the child's status; new SOS/leave transitions arrive
   over the socket and pull-to-refresh.

Seeded demo accounts are documented in the repo handoff notes, never here.

## Behaviour you can rely on

- The JWT contains `role: PARENT`. No warden or student endpoint accepts it, and
  the guardian endpoints reject every other role.
- Every guardian read re-checks an **ACTIVE** link on the server. Revoking a link
  denies the very next request even with a live token — the client cannot cache
  its way past it.
- An institution with `parentAccessEnabled=false` gets `403
  parent_access_disabled` on redeem and every read.
- A `PENDING` link grants nothing; only the student's approval activates it.
- An unknown or unlinked child is a flat `404`, so the API cannot be used to
  probe for student IDs.
- Quiet hours suppress routine pushes only. An open SOS and an overdue return
  always break through.

## Enabling guardian access for a campus

`Organization.parentAccessEnabled` defaults to **false**, so a freshly migrated
database returns `403 parent_access_disabled` on redeem for every existing
campus. That is intentional: an institution opts in. For local development:

```sql
UPDATE "Organization"
   SET "parentAccessEnabled" = true,
       "parentLeaveDetailsEnabled" = true
 WHERE slug = 'acme-university';
```

`parentLeaveDetailsEnabled` is the separate switch for showing a leave's
destination and reason; leave it false to show status and timings only.

Students with no campus (legacy/test fixtures) are treated as enabled, because
there is no institution that could have opted out.

## Not wired yet

- **FCM delivery.** The server sends data-only pushes and prunes dead tokens,
  but the client does not register a token because that needs a Firebase project
  and `google-services.json`. Realtime sockets and pull-to-refresh are the
  current path; add `firebase_messaging` + a `POST /parent/devices` call when the
  project exists.
- **iOS.** `flutter create` was run for Android + web only, matching the rest of
  the repo.
