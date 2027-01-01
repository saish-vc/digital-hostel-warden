# Student Voice Assistant & Launcher Shortcuts (M1 + M2A)

This document describes the zero-cost student productivity features:

- **M1 — Android launcher shortcuts:** long-press the app icon for **New leave**
  and **Show gate pass**.
- **M2A — Voice-to-leave draft:** speak a leave request; the Android OS speech
  recognizer produces a transcript, the backend's deterministic rule-based
  parser turns it into a *draft*, and the student reviews the pre-filled form
  and taps **Submit** themselves.

There is **no paid AI subscription, model endpoint, or API key** in this path.
M3 (student push notifications) is intentionally deferred until the student
package is registered in Firebase.

---

## Student flow (M2A)

1. Student opens **Apply for leave** and taps **Speak to fill (optional)**.
2. The bottom sheet uses the Android system speech recognizer
   (`speech_to_text`) — partial words appear as they are spoken; the student
   taps **Done**, then **Use this draft**.
3. The app sends only:
   - `transcript`
   - `locale` (`en-IN` or `hi-IN`)
   - `referenceNow` (local clock converted to UTC ISO string)
   - `timezoneOffsetMinutes`
4. `POST /ai/leave-draft` runs the deterministic parser and returns candidate
   fields plus `missingFields` and `clarification`. **No database rows are
   created, updated, or read.**
5. The form is pre-filled with what was parsed:
   - **Teal** fields: filled from voice — shown with "Filled from voice —
     please check".
   - **Amber** fields: not heard — shown with "Not heard — please fill this
     in".
   - A banner shows the clarification question until the missing fields are
     edited.
6. Nothing is submitted automatically. `POST /leaves` remains the only leave
   submission endpoint and is called only when the student taps **Submit
   request**.
7. If voice is disabled, unavailable, rate-limited, offline, or fails for any
   reason, the app shows a short message and the manual form remains fully
   usable. The mic button is shown only when `GET /ai/capabilities` reports
   `voiceLeaveDraft: true` and the platform is Android.

### Privacy

- Raw transcripts, reasons, and destinations are **not logged** by the backend
  by default. The draft endpoint logs only anonymous metadata: student id,
  locale, provider (`rule_based`), outcome (`complete`/`partial`), missing field
  names, and duration.
- No profile, parent, medical history, contacts list, or GPS location is sent.
- `GET /ai/capabilities` and `POST /ai/leave-draft` respond with
  `Cache-Control: no-store`, including authentication, validation,
  disabled-feature, rate-limit, server-error, and malformed-body responses.
- Microphone permission (`RECORD_AUDIO`) is requested only when voice is
  first used; there is no background audio capture.

---

## Backend API (M2A)

### `GET /ai/capabilities`

- Auth: any authenticated user.
- Response: `{ "voiceLeaveDraft": boolean }` with `Cache-Control: no-store`.
- The student app treats any error (including 404 on old servers) as `false`.

### `POST /ai/leave-draft`

- Auth: `STUDENT` only (401 unauthenticated, 403 for warden/parent).
- Rate limit: per-student in-memory/Redis bucket (`AI_DRAFT_RATE_LIMIT_PER_MINUTE`,
  default `10`, `0` disables only this bucket). When rate limiting is disabled
  or Redis is unavailable the limiter fails open (`RATE_LIMIT_ENABLED=0` in
  tests). On 429: `{ error, code: "rate_limited", retryAfter: 60 }` and
  `Retry-After: 60`.
- Request body:

```json
{
  "transcript": "Medical leave tomorrow from 9 am to 6 pm, going home to Pune for fever.",
  "locale": "en-IN",
  "referenceNow": "2027-01-01T05:00:00.000Z",
  "timezoneOffsetMinutes": 330
}
```

Validation: `transcript` 1–1500 chars; `locale` one of `en-IN`, `hi-IN`;
`timezoneOffsetMinutes` integer in `[-840, 840]`; `referenceNow` valid ISO
timestamp within 10 minutes of server time.

- Response (`200`, `Cache-Control: no-store`):

```json
{
  "type": "MEDICAL",
  "reason": "fever",
  "destination": "Pune",
  "emergencyContact": null,
  "departureTime": "2027-01-02T09:00:00+05:30",
  "expectedReturn": "2027-01-02T18:00:00+05:30",
  "missingFields": [],
  "clarification": null
}
```

- `type` is one of `DAY_OUTING`, `NIGHT_OUT`, `HOME_VISIT`, `MEDICAL` or
  `null`.
- `missingFields` lists any of `type`, `reason`, `destination`,
  `departureTime`, `expectedReturn` that could not be confidently parsed.
  The parser returns `null` rather than guessing (for example missing dates,
  past departures, or bare durations like "for 2 days").
- `emergencyContact` is optional and never appears in `missingFields`.
- Response fields are validated against the same constraints as `POST /leaves`
  (`backend/src/config/leave.ts`).
- When the feature flag is off the endpoint returns `503` with
  `{ error, code: "ai_voice_disabled" }` before the per-student limiter runs,
  so disabled requests do not consume quota.

### Deterministic parser

Implemented in `backend/src/services/leave-draft.service.ts`. It supports:

- Leave types from explicit phrases (`medical leave`, `night out`,
  `home visit`, `day outing`) or keyword inference (medical symptoms,
  hospital, `night out`, `outing`, `home`/`ghar`/`घर`).
- Destinations from `destination ...`, `going/go/heading to ...`, `to Pune`
  (capitalised fallback), `home`/`ghar`/`घर` → `Home`; trims trailing clauses
  (`for ...`, `because ...`, `from ...`, contact/clause tails) while keeping
  multi-word place names such as `Jammu and Kashmir`.
- Reasons from `because`, `because of`, `due to`, `reason`, `for ...`,
  Hindi `क्योंकि`/`वजह से`/`कारण`, and medical symptom keywords (English and
  common Hinglish terms); standalone durations (`for 2 days`, `for 2-3 days`,
  Hindi units) and count phrases (`for 2 to 3 people`) are not treated as
  reasons.
- Dates: ISO `YYYY-MM-DD`, Indian day-first `DD/MM/YYYY` or `DD-MM-YYYY`,
  `5 Jan[uary] [2027]`, `Jan 5[, 2027]`, relative `today`/`tomorrow`/`day after
  tomorrow`/`tonight`, Hindi `आज`/`कल`/`परसों`/`parso`/`aaj`/`kal`, and weekday
  names (with optional `next`/`this`). Invalid calendar dates (for example
  `31/02/2027`) and past departures yield `null` times instead of guessing.
- Times: `9 am`, `9:30 pm`, `9.30 am`, `21:00`, `9 o'clock`, `9 o'clock at
  night`, `noon`/`midnight`, `12 am`/`12 pm`, `9 baje`/`9 बजे`, Devanagari
  period words (`सुबह`/`दोपहर`/`शाम`/`रात`), and `at 9` as a fallback. Explicit
  and bare ranges (`9 am to 6 pm`, `9 to 6`, `9 pm to 6`, `9 to 6 am`,
  `between 9 and 6`, `9 se 6`, `9-6`) fill departure and expected return;
  bare `9 to 6` infers a daytime range, `9 to 6 am` resolves to the intended
  morning end, and a range crossing midnight moves the return to the next day.
  Count phrases (`2 to 3 people`) and durations (`2 to 3 days`) are never
  mistaken for clock ranges.
- Emergency contact: 10–15 digit phone numbers (optional, including `+91`
  spaced formats); short/long digit runs are rejected.
- Text is matched with Unicode-aware boundaries including combining marks
  (`\p{L}\p{M}\p{N}`), so Devanagari words like `मेडिकल` are not split by
  relative-day tokens such as `कल`.

### Feature flag & rate limiter

| Env var | Default | Notes |
|---|---|---|
| `AI_VOICE_ENABLED` | unset → ON in dev/test, OFF in production | Checked per request (`isAiVoiceEnabled()` in `backend/src/config/features.ts`); `false`/`0` is a runtime kill switch (503 + capabilities false). |
| `AI_DRAFT_RATE_LIMIT_PER_MINUTE` | `10` | Per-student requests/min; `0` disables only this bucket. All limiters fail open. |

---

## Launcher shortcuts (M1)

- Registration: `quick_actions` sets two dynamic shortcuts after sign-in
  (`HomeScreen.initState`) using `AppShortcuts.registerSignedIn()`:
  - `new_leave` — **New leave**: opens `LeaveApplyScreen`.
  - `show_gate_pass` — **Show gate pass**: opens `LeaveStatusScreen` with
    `openActivePass: true`.
- Logout clears shortcut items and any pending shortcut action
  (`AppShortcuts.clearSignedOut()`).
- Cold or warm launches:
  - Warm (signed-in shell mounted): the tap is dispatched immediately via the
    root navigator key.
  - Cold start before sign-in or before the shell mounts: the action is held
    in memory as pending and dispatched after the signed-in `HomeScreen`
    attaches its handler. Nothing sensitive is persisted.
  - Logged out: tapping a shortcut opens the app to login; after successful
    sign-in, the pending action resumes.
- **Show gate pass** always opens the live rotating pass fetched from the
  server (`GET /leaves/:id/pass` via `GatePassScreen`); no pass token is cached
  or stored in shortcut payloads. If no leave is `APPROVED`, `DEPARTED`, or
  `OVERDUE`, the leave screen shows a persistent notice: "No active gate pass
  right now. A pass appears here once a warden approves your leave request."

Android manifest additions:

- `<uses-permission android:name="android.permission.RECORD_AUDIO"/>`
  (microphone, only while the speak sheet is open).
- `<queries><intent><action android:name="android.speech.RecognitionService"/></intent></queries>`
  for Android 11+ package visibility.

---

## Guardrails

- AI/voice is restricted to filling a leave form draft. It does **not** touch
  SOS/escalation, QR token validation, gate override/return, leave
  approval/rejection, consent/authorization, or Azure/SMS actions.
- `POST /leaves` remains the only submission path; no auto-submit exists.
- Safety invariants from the rest of the system remain unchanged: single-instance
  escalation/leave workers, alert first-check ordering, fail-open SOS limiters,
  dashboard "SMS sent" driven by `escalatedAt`, tests forcing
  `RATE_LIMIT_ENABLED=0`, configurable fail-open limiters.
- Release builds still require `--dart-define=API_BASE_URL=https://...`.
- The Android application ID `com.example.student_app` is unchanged.

---

## Optional future providers (not required)

The zero-cost deterministic parser is the default and only implementation for
Release 1. If a campus later wants richer parsing, a local Ollama model (for
dev/demo on an RTX 2050) or Azure OpenAI could be wired behind the same
`LeaveDraftInput → LeaveDraftResult` contract and endpoint, with the same
validation, privacy logging rules, rate limiter, and mandatory student review.
No such provider is configured or called today.

M3 (student push notifications) remains deferred until Firebase registers the
student package (`com.example.student_app`) and a `google-services.json` is
provided.

---

## Verification

Backend (requires Docker test DB/Redis):

```powershell
cd backend
npm run test:db:up
npx vitest run tests/ai-voice.test.ts
npm test
npm run test:db:down
```

Student app:

```powershell
cd student_app
flutter analyze
flutter test
flutter build web
```

**Not verified locally:** real-device Android launcher shortcut behavior,
microphone permission prompt, actual OS speech recognition quality, and
lock-screen/voice behavior. These require a physical Android device.
