/**
 * Pure unit coverage for QR gate-pass token parsing, policy bounds, device
 * secret encryption and challenge signatures. No database or HTTP server.
 */
import crypto from 'node:crypto';
import { describe, expect, it } from 'vitest';
import {
  decryptGateDeviceSecret,
  encryptGateDeviceSecret,
  gateChallengeMessage,
  gateDeviceKey,
  generateGateDeviceSecret,
  getGateConfig,
  GATE_TOKEN_PREFIX,
  hashGateQrPayload,
  parseGateQrPayload,
  parseStrictIsoDateTime,
  sha256Hex,
  signGateChallenge,
  verifyGateChallengeSignature,
} from '../src/config/gate';

function validToken(): string {
  return `${GATE_TOKEN_PREFIX}${crypto.randomBytes(32).toString('base64url')}`;
}

describe('gate token parsing and hashing', () => {
  it('accepts a canonical 256-bit hgpass payload, trimming surrounding whitespace', () => {
    const token = validToken();
    const opaque = token.slice(GATE_TOKEN_PREFIX.length);
    expect(opaque).toHaveLength(43);
    expect(parseGateQrPayload(token)).toBe(opaque);
    expect(parseGateQrPayload(`  ${token}\n`)).toBe(opaque);
    expect(Buffer.from(parseGateQrPayload(token)!, 'base64url')).toHaveLength(32);
  });

  it('rejects malformed, legacy and non-string payloads', () => {
    const opaque = crypto.randomBytes(32).toString('base64url');
    const bad: unknown[] = [
      null,
      undefined,
      123,
      {},
      [],
      'HG-ABC123',
      '',
      '   ',
      `hgpass://v2/${opaque}`,
      `hgpass://v1/${opaque.slice(0, 42)}`,
      `hgpass://v1/${opaque}A`,
      `hgpass://v1/${opaque.slice(0, 42)}+`,
      `hgpass://v1/${opaque.slice(0, 42)}/`,
      `hgpass://v1/${opaque.slice(0, 42)}=`,
      `hgpass://v1/${'!'.repeat(43)}`,
      `hgpass://v1/${opaque}extra`,
      `hgpass://v1/${opaque}\u0000`,
      `${GATE_TOKEN_PREFIX}${'A'.repeat(44)}`,
      `${GATE_TOKEN_PREFIX}${'A'.repeat(40)}`,
    ];
    for (const value of bad) {
      expect(parseGateQrPayload(value)).toBeNull();
    }
  });

  it('rejects non-canonical base64url encodings whose unused low bits are set', () => {
    // 32 bytes => 43 base64url chars; the final character carries 4 payload
    // bits + 2 unused bits. Flip one unused bit to build a second encoding of
    // the same bytes; only the canonical form may parse.
    const opaque = crypto.randomBytes(32).toString('base64url');
    const alphabet = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_';
    const last = opaque[42];
    const index = alphabet.indexOf(last);
    const nonCanonical = `${opaque.slice(0, 42)}${alphabet[index ^ 1]}`;
    expect(Buffer.from(nonCanonical, 'base64url').equals(Buffer.from(opaque, 'base64url'))).toBe(
      true,
    );
    expect(parseGateQrPayload(`${GATE_TOKEN_PREFIX}${opaque}`)).toBe(opaque);
    expect(parseGateQrPayload(`${GATE_TOKEN_PREFIX}${nonCanonical}`)).toBeNull();
  });

  it('hashes trimmed payloads with SHA-256 and never stores the plaintext', () => {
    const token = validToken();
    const hash = hashGateQrPayload(token);
    expect(hash).toMatch(/^[0-9a-f]{64}$/);
    expect(hash).toBe(hashGateQrPayload(`  ${token}\n`));
    expect(hash).toBe(crypto.createHash('sha256').update(token).digest('hex'));
    expect(hash).not.toContain(token);
    expect(hash).not.toContain(token.slice(GATE_TOKEN_PREFIX.length));
    expect(hashGateQrPayload(validToken())).not.toBe(hash);
    expect(sha256Hex('abc')).toBe(
      'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad',
    );
  });
});

describe('gate config bounds', () => {
  it('uses documented defaults when env is empty', () => {
    expect(getGateConfig({})).toEqual({
      tokenTtlSeconds: 60,
      rotateAfterSeconds: 15,
      challengeTtlSeconds: 60,
      exitWindowBeforeMinutes: 60,
      exitWindowAfterMinutes: 180,
    });
  });

  it('clamps out-of-range and non-numeric values', () => {
    expect(
      getGateConfig({
        GATE_QR_TTL_SECONDS: '1',
        GATE_QR_ROTATE_SECONDS: '999',
        GATE_CHALLENGE_TTL_SECONDS: '-5',
        GATE_EXIT_WINDOW_BEFORE_MINUTES: '99999',
        GATE_EXIT_WINDOW_AFTER_MINUTES: '-10',
      }),
    ).toEqual({
      tokenTtlSeconds: 45,
      rotateAfterSeconds: 20,
      challengeTtlSeconds: 15,
      exitWindowBeforeMinutes: 1440,
      exitWindowAfterMinutes: 0,
    });

    expect(
      getGateConfig({
        GATE_QR_TTL_SECONDS: 'not-a-number',
        GATE_QR_ROTATE_SECONDS: '   ',
        GATE_CHALLENGE_TTL_SECONDS: 'Infinity',
        GATE_EXIT_WINDOW_BEFORE_MINUTES: '12.9',
        GATE_EXIT_WINDOW_AFTER_MINUTES: '240',
      }),
    ).toEqual({
      tokenTtlSeconds: 60,
      rotateAfterSeconds: 15,
      challengeTtlSeconds: 60,
      exitWindowBeforeMinutes: 12,
      exitWindowAfterMinutes: 240,
    });
  });

  it('honours mid-range overrides', () => {
    expect(
      getGateConfig({
        GATE_QR_TTL_SECONDS: '50',
        GATE_QR_ROTATE_SECONDS: '12',
        GATE_CHALLENGE_TTL_SECONDS: '300',
        GATE_EXIT_WINDOW_BEFORE_MINUTES: '0',
        GATE_EXIT_WINDOW_AFTER_MINUTES: '1440',
      }),
    ).toEqual({
      tokenTtlSeconds: 50,
      rotateAfterSeconds: 12,
      challengeTtlSeconds: 300,
      exitWindowBeforeMinutes: 0,
      exitWindowAfterMinutes: 1440,
    });
  });
});

describe('device secret encryption and challenge signatures', () => {
  const keyBytes = crypto.randomBytes(32);

  it('round-trips AES-256-GCM with Base64, Base64URL and passphrase keys', () => {
    const secret = generateGateDeviceSecret();
    expect(secret.raw).toHaveLength(32);
    expect(secret.encoded).toMatch(/^[A-Za-z0-9_-]{43}$/);

    const first = encryptGateDeviceSecret(secret.raw, {
      GATE_DEVICE_KEY: keyBytes.toString('base64'),
    });
    const second = encryptGateDeviceSecret(secret.raw, {
      GATE_DEVICE_KEY: keyBytes.toString('base64'),
    });
    // Fresh random IV every time: same plaintext never yields same ciphertext.
    expect(first.secretIv).not.toBe(second.secretIv);
    expect(first.secretCiphertext).not.toBe(second.secretCiphertext);
    expect(first.secretCiphertext).not.toContain(secret.encoded);
    expect(
      decryptGateDeviceSecret(first, { GATE_DEVICE_KEY: keyBytes.toString('base64') }),
    ).toEqual(secret.raw);
    expect(
      decryptGateDeviceSecret(first, { GATE_DEVICE_KEY: keyBytes.toString('base64url') }),
    ).toEqual(secret.raw);

    const passphraseEnc = encryptGateDeviceSecret(secret.raw, {
      GATE_DEVICE_KEY: 'a long passphrase for the gate device key',
    });
    expect(
      decryptGateDeviceSecret(passphraseEnc, {
        GATE_DEVICE_KEY: 'a long passphrase for the gate device key',
      }),
    ).toEqual(secret.raw);
    expect(() =>
      decryptGateDeviceSecret(passphraseEnc, {
        GATE_DEVICE_KEY: 'a different passphrase for the gate device key',
      }),
    ).toThrow();
  });

  it('derives a stable fallback key from JWT_SECRET outside prod', () => {
    const a = gateDeviceKey({ JWT_SECRET: 'jwt-secret-one' });
    const b = gateDeviceKey({ JWT_SECRET: 'jwt-secret-one' });
    const c = gateDeviceKey({ JWT_SECRET: 'jwt-secret-two' });
    expect(a).toHaveLength(32);
    expect(a.equals(b)).toBe(true);
    expect(a.equals(c)).toBe(false);
    expect(gateDeviceKey({})).toHaveLength(32);
  });

  it('detects tampered IV, tag and ciphertext', () => {
    const secret = generateGateDeviceSecret().raw;
    const env = { GATE_DEVICE_KEY: keyBytes.toString('base64') };
    const encrypted = encryptGateDeviceSecret(secret, env);

    const tamper = (field: 'secretCiphertext' | 'secretIv' | 'secretTag') => {
      const raw = Buffer.from(encrypted[field], 'base64url');
      raw[0] ^= 0xff;
      return { ...encrypted, [field]: raw.toString('base64url') };
    };
    for (const field of ['secretCiphertext', 'secretIv', 'secretTag'] as const) {
      expect(() => decryptGateDeviceSecret(tamper(field), env)).toThrow();
    }
  });

  it('rejects malformed IV/tag/ciphertext lengths before GCM decrypt', () => {
    const secret = generateGateDeviceSecret().raw;
    const env = { GATE_DEVICE_KEY: keyBytes.toString('base64') };
    const encrypted = encryptGateDeviceSecret(secret, env);

    // A short auth tag previously reached Node's GCM parser and emitted a
    // deprecation warning; validation must reject it up front.
    expect(() =>
      decryptGateDeviceSecret(
        { ...encrypted, secretTag: Buffer.alloc(8).toString('base64url') },
        env,
      ),
    ).toThrow(/Invalid encrypted gate device secret/);
    expect(() =>
      decryptGateDeviceSecret(
        { ...encrypted, secretTag: Buffer.alloc(17).toString('base64url') },
        env,
      ),
    ).toThrow(/Invalid encrypted gate device secret/);
    expect(() =>
      decryptGateDeviceSecret(
        { ...encrypted, secretIv: Buffer.alloc(11).toString('base64url') },
        env,
      ),
    ).toThrow(/Invalid encrypted gate device secret/);
    expect(() =>
      decryptGateDeviceSecret(
        { ...encrypted, secretCiphertext: Buffer.alloc(31).toString('base64url') },
        env,
      ),
    ).toThrow(/Invalid encrypted gate device secret/);
    expect(() =>
      decryptGateDeviceSecret(
        { ...encrypted, secretTag: 'not base64url!!!' },
        env,
      ),
    ).toThrow(/Invalid encrypted gate device secret/);
  });

  it('parses strict ISO-8601 date-times with timezone only', () => {
    expect(parseStrictIsoDateTime('2026-12-27T10:00:00.123Z')?.toISOString()).toBe(
      '2026-12-27T10:00:00.123Z',
    );
    expect(parseStrictIsoDateTime('2026-12-27T10:00:00+05:30')?.toISOString()).toBe(
      '2026-12-27T04:30:00.000Z',
    );
    expect(parseStrictIsoDateTime('2026-02-29T00:00:00Z')).toBeNull();
    expect(parseStrictIsoDateTime('2028-02-29T00:00:00Z')?.toISOString()).toBe(
      '2028-02-29T00:00:00.000Z',
    );

    for (const bad of [
      '2026-12-27',
      '2026-12-27T10:00:00',
      '2026-12-27 10:00:00Z',
      ' 2026-12-27T10:00:00Z',
      '2026-12-27T10:00:00Z ',
      '2026-02-31T10:00:00Z',
      '2026-13-01T10:00:00Z',
      '2026-12-27T24:00:00Z',
      '2026-12-27T10:60:00Z',
      '2026-12-27T10:00:60Z',
      '2026-12-27T10:00:00+25:00',
      '2026-12-27T10:00:00+05:60',
      'December 27, 2026 10:00:00 UTC',
      '2026-12-27T10:00:00.1234567890Z',
      '',
    ]) {
      expect(parseStrictIsoDateTime(bad), bad).toBeNull();
    }
    expect(parseStrictIsoDateTime(12345)).toBeNull();
    expect(parseStrictIsoDateTime(null)).toBeNull();
    expect(parseStrictIsoDateTime(new Date())).toBeNull();
  });

  it('verifies lowercase hex, uppercase hex and base64url HMAC signatures only', () => {
    const key = crypto.randomBytes(32);
    const otherKey = crypto.randomBytes(32);
    const message = gateChallengeMessage('challenge-1', 'nonce-1', validToken());
    expect(message.startsWith('v1:challenge-1:nonce-1:hgpass://v1/')).toBe(true);

    const hex = signGateChallenge(key, message);
    expect(hex).toMatch(/^[0-9a-f]{64}$/);
    expect(verifyGateChallengeSignature(key, message, hex)).toBe(true);
    expect(verifyGateChallengeSignature(key, message, hex.toUpperCase())).toBe(true);
    expect(
      verifyGateChallengeSignature(
        key,
        message,
        Buffer.from(hex, 'hex').toString('base64url'),
      ),
    ).toBe(true);

    expect(verifyGateChallengeSignature(otherKey, message, hex)).toBe(false);
    expect(
      verifyGateChallengeSignature(key, message.replace('nonce-1', 'nonce-2'), hex),
    ).toBe(false);
    expect(verifyGateChallengeSignature(key, message, `${hex}0`)).toBe(false);
    expect(verifyGateChallengeSignature(key, message, hex.slice(0, 63))).toBe(false);
    expect(verifyGateChallengeSignature(key, message, '')).toBe(false);
    expect(verifyGateChallengeSignature(key, message, 'not-a-signature!!!')).toBe(false);
    expect(verifyGateChallengeSignature(key, message, '0'.repeat(64))).toBe(false);
  });
});
