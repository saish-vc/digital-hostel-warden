import { pino } from 'pino';
import { instanceId } from './instance';

/**
 * THE application logger (pino).
 *
 * Why pino and not console.* / winston:
 * - Structured JSON to stdout: every line parses as JSON, so `pm2 logs` /
 *   `grep` / any future log aggregator can filter by field — this is what
 *   makes `pm2 logs | grep <X-Request-Id>` work in the verification drills.
 * - Redaction at serialization time: secrets are REPLACED in the output, so
 *   a logger call with a token in the object can never leak it (below).
 * - `base` binds `instanceId` into every line, so with 3 API instances + 1
 *   worker interleaved in `pm2 logs` you can always tell which process
 *   emitted a line.
 *
 * LOG_LEVEL: defaults to `info` in every environment. Set LOG_LEVEL=debug
 * in dev when chasing a bug. Do NOT set `silent` in production — the
 * break-glass override and EscalationFailuresHigh trails depend on warns
 * and errors reaching stdout.
 *
 * REDACTION IS NON-NEGOTIABLE. The paths below cover:
 * - structured fields at the top level ({ passwordHash, password, token,
 *   authorization })
 * - one level of nesting ({ auth: { token }, user: { password } })
 * - pino-http's `req.headers` serializer ({ req: { headers: { authorization } } })
 * - anyone accidentally logging whole env objects
 * Every occurrence is replaced with [redacted] in the output, never dropped
 * (the key stays visible, the value does not).
 *
 * %{CENSORED}% is used instead of removing the key on purpose: a missing key
 * is indistinguishable from "never logged it", while %{CENSORED}% visibly
 * proves redaction happened — which is what the secret-scan grep verifies.
 */
const CENSORED = '[redacted]';

export const REDACT_PATHS: readonly string[] = [
  // Top-level structured fields (auth, PII, GPS).
  'passwordHash',
  'password',
  'token',
  'jwt',
  'accessToken',
  'refreshToken',
  'authorization',
  'name',
  'studentName',
  'wardenName',
  'phone',
  'phoneNumber',
  'emergencyContact',
  'wardenOncallPhone',
  'latitude',
  'longitude',
  'lat',
  'lon',
  'lng',
  'locationAccuracy',
  // If a whole env/config object is ever logged.
  'JWT_SECRET',
  'TWILIO_AUTH_TOKEN',
  'TWILIO_FROM_NUMBER',
  'WARDEN_ONCALL_PHONE',
  'FIREBASE_SERVICE_ACCOUNT_B64',
  // One level of nesting (e.g. { student: { name, emergencyContact }, req: { ... } }).
  '*.passwordHash',
  '*.password',
  '*.token',
  '*.jwt',
  '*.accessToken',
  '*.refreshToken',
  '*.authorization',
  '*.name',
  '*.studentName',
  '*.wardenName',
  '*.phone',
  '*.phoneNumber',
  '*.emergencyContact',
  '*.wardenOncallPhone',
  '*.latitude',
  '*.longitude',
  '*.lat',
  '*.lon',
  '*.lng',
  '*.locationAccuracy',
  // Two levels of nesting (e.g. req.body.*, alert.student.*).
  '*.*.name',
  '*.*.phone',
  '*.*.phoneNumber',
  '*.*.emergencyContact',
  '*.*.latitude',
  '*.*.longitude',
  '*.*.lat',
  '*.*.lon',
  '*.*.lng',
  '*.*.token',
  '*.*.jwt',
  // pino-http request/response serializers (headers, auth headers).
  'headers.authorization',
  'req.headers.authorization',
  'req.headers.token',
  'req.headers["x-auth-token"]',
  'req.headers["x-internal-token"]',
  'req.headers["x-loadtest-token"]',
  'res.headers["www-authenticate"]',
];

const isTest = process.env.NODE_ENV === 'test';
const isProd = process.env.NODE_ENV === 'production';

export function createLogger(
  destination?: pino.DestinationStream,
  levelOverride?: pino.LevelWithSilent,
) {
  return pino(
    {
      level: levelOverride ?? (isTest ? 'silent' : process.env.LOG_LEVEL || 'info'),
      redact: {
        paths: [...REDACT_PATHS],
        censor: CENSORED,
      },
      base: {
        // Every log line carries the instance identity (port / "worker") so
        // multi-instance logs are distinguishable in a shared `pm2 logs` stream.
        instanceId: instanceId(),
      },
      // Spread keeps `transport` absent outside development — no worker thread
      // in production or in the vitest threads pool.
      ...(destination || isProd || isTest
        ? {}
        : {
            transport: {
              target: 'pino-pretty',
              options: { colorize: true, translateTime: 'SYS:HH:MM:ss' },
            },
          }),
    },
    destination,
  );
}

/**
 * Development only: pino-pretty (devDependency) runs pino's log lines
 * through a worker thread for coloured, human-readable output.
 */
export const logger = createLogger();

export type Logger = typeof logger;
