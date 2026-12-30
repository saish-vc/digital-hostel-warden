import crypto from 'node:crypto';

/**
 * QR gate-pass policy. Values are read per call so tests can tweak env without
 * rebuilding the module.
 *
 * Token TTL is deliberately short (45-60s) and clients rotate every 15-20s.
 * The server keeps only SHA-256 hashes of issued tokens.
 */
export interface GateConfig {
  tokenTtlSeconds: number;
  rotateAfterSeconds: number;
  challengeTtlSeconds: number;
  exitWindowBeforeMinutes: number;
  exitWindowAfterMinutes: number;
}

function boundedInt(
  raw: string | undefined,
  fallback: number,
  min: number,
  max: number,
): number {
  if (raw === undefined || raw.trim() === '') return fallback;
  const value = Number(raw);
  if (!Number.isFinite(value)) return fallback;
  return Math.min(max, Math.max(min, Math.floor(value)));
}

export function getGateConfig(env: NodeJS.ProcessEnv = process.env): GateConfig {
  const tokenTtlSeconds = boundedInt(env.GATE_QR_TTL_SECONDS, 60, 45, 60);
  const rotateAfterSeconds = boundedInt(env.GATE_QR_ROTATE_SECONDS, 15, 10, 20);
  return {
    tokenTtlSeconds,
    rotateAfterSeconds: Math.min(rotateAfterSeconds, tokenTtlSeconds),
    challengeTtlSeconds: boundedInt(env.GATE_CHALLENGE_TTL_SECONDS, 60, 15, 300),
    exitWindowBeforeMinutes: boundedInt(env.GATE_EXIT_WINDOW_BEFORE_MINUTES, 60, 0, 1440),
    exitWindowAfterMinutes: boundedInt(env.GATE_EXIT_WINDOW_AFTER_MINUTES, 180, 0, 1440),
  };
}

export const GATE_TOKEN_PREFIX = 'hgpass://v1/';
export const GATE_TOKEN_BYTES = 32;

/** Parse a QR payload into its 256-bit opaque token, or null if malformed. */
export function parseGateQrPayload(raw: unknown): string | null {
  if (typeof raw !== 'string') return null;
  const trimmed = raw.trim();
  if (!trimmed.startsWith(GATE_TOKEN_PREFIX)) return null;
  const opaque = trimmed.slice(GATE_TOKEN_PREFIX.length);
  // 32 random bytes base64url-encoded is exactly 43 chars.
  if (!/^[A-Za-z0-9_-]{43}$/.test(opaque)) return null;
  const decoded = Buffer.from(opaque, 'base64url');
  if (decoded.length !== GATE_TOKEN_BYTES) return null;
  // Reject non-canonical base64url variants (unused low bits in the final
  // character must be zero) so there is exactly one encoding per token.
  if (decoded.toString('base64url') !== opaque) return null;
  return opaque;
}

export function hashGateQrPayload(raw: string): string {
  return crypto.createHash('sha256').update(raw.trim()).digest('hex');
}

export function sha256Hex(value: string): string {
  return crypto.createHash('sha256').update(value).digest('hex');
}

/** AES-256-GCM key for enrolled gate-device secrets. */
export function gateDeviceKey(env: NodeJS.ProcessEnv = process.env): Buffer {
  const configured = env.GATE_DEVICE_KEY?.trim();
  if (configured) {
    const decoded = Buffer.from(configured, 'base64');
    if (decoded.length === 32) return decoded;
    const urlDecoded = Buffer.from(configured, 'base64url');
    if (urlDecoded.length === 32) return urlDecoded;
    // Accept a passphrase too, but domain-separate and stretch it.
    return crypto
      .createHash('sha256')
      .update(`hostelguard:gate-device:v1:${configured}`)
      .digest();
  }
  // Local/dev fallback: still never store device secrets in plaintext.
  const fallback = env.JWT_SECRET ?? 'hostelguard-dev-gate-device-fallback';
  return crypto
    .createHash('sha256')
    .update(`hostelguard:gate-device:v1:${fallback}`)
    .digest();
}

export function encryptGateDeviceSecret(
  secret: Buffer,
  env: NodeJS.ProcessEnv = process.env,
): { secretCiphertext: string; secretIv: string; secretTag: string } {
  const iv = crypto.randomBytes(12);
  const cipher = crypto.createCipheriv('aes-256-gcm', gateDeviceKey(env), iv, {
    authTagLength: 16,
  });
  const ciphertext = Buffer.concat([cipher.update(secret), cipher.final()]);
  const tag = cipher.getAuthTag();
  return {
    secretCiphertext: ciphertext.toString('base64url'),
    secretIv: iv.toString('base64url'),
    secretTag: tag.toString('base64url'),
  };
}

export function decryptGateDeviceSecret(
  device: { secretCiphertext: string; secretIv: string; secretTag: string },
  env: NodeJS.ProcessEnv = process.env,
): Buffer {
  const iv = Buffer.from(device.secretIv, 'base64url');
  const tag = Buffer.from(device.secretTag, 'base64url');
  const ciphertext = Buffer.from(device.secretCiphertext, 'base64url');
  // Reject malformed persisted material before Node's GCM parser runs. In
  // particular a short/invalid auth tag must never reach setAuthTag().
  if (iv.length !== 12 || tag.length !== 16 || ciphertext.length !== 32) {
    throw new Error('Invalid encrypted gate device secret');
  }
  const decipher = crypto.createDecipheriv('aes-256-gcm', gateDeviceKey(env), iv, {
    authTagLength: 16,
  });
  decipher.setAuthTag(tag);
  return Buffer.concat([
    decipher.update(ciphertext),
    decipher.final(),
  ]);
}

/**
 * Parse a strict ISO-8601 date-time with an explicit UTC/offset timezone.
 * Date-only strings, loose formats and calendar overflow (e.g. Feb 31) are
 * rejected so offline override timestamps cannot be ambiguous.
 */
export function parseStrictIsoDateTime(raw: unknown): Date | null {
  if (typeof raw !== 'string') return null;
  const match =
    /^(\d{4})-(\d{2})-(\d{2})T(\d{2}):(\d{2}):(\d{2})(?:\.(\d{1,9}))?(Z|[+-]\d{2}:\d{2})$/.exec(
      raw,
    );
  if (!match) return null;
  const year = Number(match[1]);
  const month = Number(match[2]);
  const day = Number(match[3]);
  const hour = Number(match[4]);
  const minute = Number(match[5]);
  const second = Number(match[6]);
  if (month < 1 || month > 12) return null;
  const leap = year % 4 === 0 && (year % 100 !== 0 || year % 400 === 0);
  const daysInMonth = [
    31,
    leap ? 29 : 28,
    31,
    30,
    31,
    30,
    31,
    31,
    30,
    31,
    30,
    31,
  ][month - 1];
  if (day < 1 || day > daysInMonth) return null;
  if (hour > 23 || minute > 59 || second > 59) return null;
  const offset = match[8];
  if (offset !== 'Z') {
    const offsetHours = Number(offset.slice(1, 3));
    const offsetMinutes = Number(offset.slice(4, 6));
    if (offsetHours > 23 || offsetMinutes > 59) return null;
  }
  const parsed = new Date(raw);
  return Number.isNaN(parsed.getTime()) ? null : parsed;
}

/** Canonical message signed by an enrolled gate device for one challenge. */
export function gateChallengeMessage(
  challengeId: string,
  nonce: string,
  qrPayload: string,
): string {
  return `v1:${challengeId}:${nonce}:${qrPayload}`;
}

export function signGateChallenge(
  secret: Buffer | string,
  message: string,
): string {
  const key = typeof secret === 'string' ? Buffer.from(secret, 'utf8') : secret;
  return crypto.createHmac('sha256', key).update(message).digest('hex');
}

export function verifyGateChallengeSignature(
  secret: Buffer,
  message: string,
  signature: string,
): boolean {
  const expected = Buffer.from(signGateChallenge(secret, message), 'hex');
  let provided: Buffer;
  if (/^[0-9a-fA-F]{64}$/.test(signature)) {
    provided = Buffer.from(signature, 'hex');
  } else {
    try {
      provided = Buffer.from(signature, 'base64url');
    } catch {
      return false;
    }
  }
  return (
    provided.length === expected.length &&
    crypto.timingSafeEqual(provided, expected)
  );
}

export function generateGateDeviceSecret(): { encoded: string; raw: Buffer } {
  const raw = crypto.randomBytes(32);
  return { encoded: raw.toString('base64url'), raw };
}

export function generateGateDeviceSecretFromEncoded(encoded: string): Buffer {
  // Enrollment accepts a client-encoded secret only for deterministic tests;
  // production enrollment generates it server-side.
  return Buffer.from(encoded, 'base64url');
}
