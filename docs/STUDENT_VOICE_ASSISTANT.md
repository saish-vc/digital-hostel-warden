# Student Voice Assistant & Launcher Shortcuts (M1 + M2A + on-device voice)

This document describes the zero-cost student productivity features:

- **M1 — Android launcher shortcuts:** long-press the app icon for **New leave**
  and **Show gate pass**.
- **M2A — Voice-to-leave draft:** speak a leave request; speech recognition
  runs **on the phone** using the bundled TinyASR engine (English + Hindi
  packs and Silero VAD), falling back to the Android OS speech recognizer only
  if TinyASR cannot run. The backend's deterministic rule-based parser turns
  the transcript into a *draft*, and the student reviews the pre-filled form
  and taps **Submit** themselves.

There is **no paid AI subscription, model endpoint, or API key** in this path,
and **no speech audio leaves the handset**. M3 (student push notifications) is
intentionally deferred until the student package is registered in Firebase.

---

## Student flow (M2A)

1. Student opens **Apply for leave** and taps **Speak to fill (optional)**.
2. The bottom sheet captures audio directly on the phone and shows partial
   words as they are spoken:
   - **Primary — TinyASR (on-device):** bundled English/Hindi INT4 model +
     Silero VAD, called through TinyASR's C API via JNI. Audio is processed
     in-process and never uploaded or written to storage. The model loads from
     the APK when dictation starts and is freed when the sheet closes.
   - **Fallback — Android OS speech recognizer (`speech_to_text`):** used
     automatically when the TinyASR native library/assets are unavailable
     (for example on a 32-bit-only phone) or when TinyASR cannot load its model
     or start the microphone. A microphone permission denial is shown as a
     message and does not bounce between engines.
   - The student taps **Done**, then **Use this draft**.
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

- **Speech audio stays on the phone.** TinyASR and Silero VAD run entirely in
  the app process; audio frames from `AudioRecord` are converted to 16 kHz mono
  floats and passed straight to the native session, then discarded. No audio is
  recorded to disk, buffered for upload, or sent to Azure or any other service.
- Only the transcript text is handed to the leave form. It leaves the device
  only after the student taps **Use this draft**, and only as the
  `POST /ai/leave-draft` request described below.
- The TinyASR model is loaded only while the voice sheet is open and is freed
  when the sheet closes (and when TinyASR fails and the app falls back to the
  OS recognizer).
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

## On-device speech recognition (TinyASR)

Speech recognition runs on the student's phone CPU using upstream
[TinyASR](https://github.com/dkaraush/tinyasr) v11 (Apache-2.0), linked as a
prebuilt native library. No Android `RecognitionService`, paid STT API, or
Azure GPU is involved in the primary path. There is no third-party
`tinyasr_flutter` (GPL-3.0) dependency.

### Runtime flow

1. `VoiceListenSheet` asks `VoiceInput` to start. `VoiceInput` prefers
   `TinyAsrEngine` (`hostelguard/tiny_asr` MethodChannel) and falls back to
   `OsSpeechEngine` (`speech_to_text`) when TinyASR is unavailable, a model
   cannot load, or the microphone cannot start.
2. `TinyAsrChannel` requests `RECORD_AUDIO` if needed, then
   `TinyAsrSpeechEngine` loads the language pack on a dedicated worker thread:
   - Device locale `hi*` → `tinyasr/hi.tzf` and language code `hi`.
   - Everything else → `tinyasr/en.tzf` and language code `en`.
   - TinyASR v11 takes exactly one language per session; never pass a list.
   - The worker thread is pinned to the phone's fast CPU cluster
     (`/sys/devices/system/cpu/cpu*/cpu_capacity`) and TinyASR is given up to
     4 worker threads.
3. `AudioRecord` captures 16 kHz mono PCM16 with a 2-second buffer. Every
   100 ms chunk (`1600` samples) is normalized to floats in `[-1, 1]` and passed
   to `tinyasr_session_push`. JSON events are folded into committed + partial
   words (`commit`, `replace`, `partial` with `open` + `tail`; `join: true`
   attaches without a space, which also handles Devanagari and punctuation).
   Partials are posted to Flutter as `onPartial`.
4. Tapping **Done** sets a stop flag; the worker finishes with
   `tinyasr_session_finish`, emits the final `onDone` text, and releases the
   `AudioRecord` + session. Dictation is capped at 45 s, matching the previous
   OS recognizer limit. **Cancel** or closing the sheet aborts the session,
   frees the session/microphone, and posts `release` to unload the model.
5. `VoiceInput` maps failures to the existing manual-form messages:
   `error_permission`, `error_audio`, `error_engine`, `error_busy`. Any
   failure leaves the manual leave form usable; nothing is auto-submitted.

### Files

| Path | Purpose |
|---|---|
| `student_app/android/app/src/main/cpp/tinyasr_jni.c` | JNI shim for TinyASR v11 C API. Reads uncompressed model assets via `AAssetManager` (`AAsset_getBuffer`) and calls `tinyasr_load`, pins fast cores, calls `tinyasr_set_threads`, exposes version/session/push/finish/free. |
| `student_app/android/app/src/main/kotlin/com/example/student_app/TinyAsrNative.kt` | JNI declarations (`System.loadLibrary("tinyasr_jni")`). |
| `student_app/android/app/src/main/kotlin/com/example/student_app/TinyAsrSpeechEngine.kt` | Worker thread, `AudioRecord` capture, model loading/release, JSON transcript assembly, generation-based cancel safety. |
| `student_app/android/app/src/main/kotlin/com/example/student_app/TinyAsrChannel.kt` | `hostelguard/tiny_asr` MethodChannel (`isAvailable`, `start`, `stop`, `cancel`, `release`) + runtime permission flow. |
| `student_app/android/app/src/main/kotlin/com/example/student_app/MainActivity.kt` | Registers the channel and forwards `onRequestPermissionsResult`. |
| `student_app/lib/services/speech_engine.dart` | `SpeechEngine` interface + `OsSpeechEngine` fallback. |
| `student_app/lib/services/tiny_asr_engine.dart` | Dart MethodChannel client for TinyASR (start/stop/cancel/release, event handling, timeouts). |
| `student_app/lib/services/voice_input.dart` | Primary/fallback orchestration and user-facing error messages; preserves `VoiceInput(speech: ...)` injection. |
| `student_app/android/app/src/main/jniLibs/arm64-v8a/libtinyasr_jni.so` | Prebuilt native library for physical ARM64 phones (16 KB page aligned). |
| `student_app/android/app/src/main/jniLibs/x86_64/libtinyasr_jni.so` | Prebuilt native library for x86_64 emulators (16 KB page aligned). |
| `student_app/android/app/src/main/assets/tinyasr/` | Bundled models + license texts (see below). |

### Bundled models

| Asset | Bytes | SHA-256 | Notes |
|---|---:|---|---|
| `en.tzf` | 39,890,767 | `23bdcaa1fa8d67162e9445edf5940ab615dd761c69729337292efb5453e732bb` | TinyASR v11 TZF8 English pack (`en-US`, `en-CA`, `en-GB`, `en-AU`; session uses `en`) |
| `hi.tzf` | 42,916,681 | `8b936c34c4aa1857425c016e5e304db87419129d3509835fd539ade5ddd4a133` | Upstream `hi-mr-ur.tzf` TZF6 pack (`hi`, `hi-Deva`, `mr`, `mr-Deva`, `ur`; session uses `hi`) |
| `silero_vad.onnx` | 2,204,103 | `f6f4407b41e05e277e7f5cfd9b9ae957b1dfe763c6076a934734c0b448e09b31` | Silero VAD v5/v6 used by TinyASR |

- Total bundled assets ≈ 85 MB (81 MiB). They are stored **uncompressed** in
  the APK (`androidResources.noCompress` for `tzf`/`onnx`) and mapped directly
  from the APK by the native loader, so there is **no second copy** extracted
  into app storage. The licenses (`TINYASR_LICENSE.txt` Apache-2.0,
  `SILERO_VAD_LICENSE.txt` MIT) are packaged next to them.
- **Device target:** Android 7.0+ (API 24), 64-bit ARMv8-A/NEON (`arm64-v8a`)
  is required for TinyASR; x86_64 emulators are also packaged. On other ABIs
  (for example 32-bit-only phones) `isAvailable` returns false and the OS
  speech recognizer fallback is used.
- **Memory:** upstream recommends ~120 MiB of RAM for a loaded TinyASR model;
  planning target is ~250 MB free RAM during dictation (3 GB device minimum,
  4 GB recommended). Only the selected language pack is loaded; the mapping of
  the APK asset during load is transient. The model is unloaded when the voice
  sheet closes.
- **Storage:** no runtime downloads and no model extraction; the packs live
  only inside the installed APK (~85 MB asset payload).

### Rebuilding the native library

Built from upstream TinyASR commit `e708d11` (library version 11) with Rust
1.97 and Android NDK `28.2.13676358` (clang `aarch64-linux-android24-clang` /
`x86_64-linux-android24-clang`):

```powershell
git clone https://github.com/dkaraush/tinyasr.git
cd tinyasr
git checkout e708d11
rustup target add aarch64-linux-android x86_64-linux-android
cargo build --release --features c-api --target aarch64-linux-android
cargo build --release --features c-api --target x86_64-linux-android
```

Then link each target's `libtinyasr.a` into `libtinyasr_jni.so` (run from the
repository root; repeat with the x86_64 target/clang/output dir):

```powershell
$tinyasr = "C:\path\to\tinyasr"
$ndk = "$env:LOCALAPPDATA\Android\Sdk\ndk\28.2.13676358"
$clang = "$ndk\toolchains\llvm\prebuilt\windows-x86_64\bin\aarch64-linux-android24-clang.cmd"
& $clang -shared -fPIC -O2 -I "$tinyasr\include" `
  student_app\android\app\src\main\cpp\tinyasr_jni.c `
  "$tinyasr\target\aarch64-linux-android\release\libtinyasr.a" `
  -landroid -llog -ldl -lm -Wl,-z,max-page-size=16384 `
  -o student_app\android\app\src\main\jniLibs\arm64-v8a\libtinyasr_jni.so
```

`-Wl,-z,max-page-size=16384` keeps the shared library compatible with 16 KB
page-size devices; the APK is verified with
`zipalign -c -P 16 -v 4 build\app\outputs\flutter-apk\app-debug.apk`.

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
- On-device speech recognition only produces a transcript for the draft; the
  backend still parses with the deterministic rule-based parser and records no
  audio. Speech capture has no background/always-on mode and runs only while
  the voice sheet is open.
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
flutter build apk --debug
flutter build apk --release --target-platform android-arm64
```

APK asset check (models must be present, uncompressed, and 16 KB aligned):

```powershell
python -c "import zipfile; z=zipfile.ZipFile(r'build/app/outputs/flutter-apk/app-debug.apk'); [print(i.filename, i.file_size, i.compress_type) for i in z.infolist() if 'tinyasr' in i.filename or 'libtinyasr' in i.filename]"
zipalign -c -P 16 -v 4 build\app\outputs\flutter-apk\app-debug.apk
```

**Not verified locally:** real-device Android launcher shortcut behavior,
microphone permission prompt, actual English/Hindi TinyASR recognition quality
and latency, live RAM usage on a 3 GB device, lock-screen/voice behavior, and
physical-device fallback behavior. These require a physical Android device;
the JVM/Dart tests cover engine selection, fallback, cancellation, transcript
events, and packaging.
