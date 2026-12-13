import crypto from 'node:crypto';
import bcrypt from 'bcryptjs';
import twilio from 'twilio';
import type { Parent } from '@prisma/client';
import { prisma } from '../config/prisma';
import { logger } from '../config/logger';

/**
 * Parent account verification.
 *
 * A guardian registers with email + phone + password, then activates the
 * account with a 6-digit code sent to the phone. Only an HMAC of the code is
 * stored (never the code itself): a 6-digit value is too small for a slow
 * password hash to protect meaningfully if the database leaks, but an HMAC
 * keyed by a server secret keeps offline guessing useless without the secret.
 *
 * The code is single-use, expires in OTP_TTL_MS and dies after
 * MAX_VERIFICATION_ATTEMPTS wrong guesses. Resends are rate-limited per
 * account by RESEND_COOLDOWN_MS.
 */

export const OTP_TTL_MS = 10 * 60 * 1000;
export const MAX_VERIFICATION_ATTEMPTS = 5;
export const RESEND_COOLDOWN_MS = 60 * 1000;

const OTP_SECRET =
  process.env.PARENT_OTP_SECRET ?? process.env.JWT_SECRET ?? '';

if (!OTP_SECRET) {
  throw new Error(
    'PARENT_OTP_SECRET/JWT_SECRET is not defined; parent verification cannot be signed.',
  );
}

export function normalizeEmail(value: unknown): string | null {
  if (typeof value !== 'string') {
    return null;
  }
  const email = value.trim().toLowerCase();
  if (email.length < 3 || email.length > 254 || !email.includes('@')) {
    return null;
  }
  // A deliberately small shape check: full RFC 5322 validation rejects
  // addresses real users have. The auth endpoint normalises, and the DB
  // unique index is the actual duplicate guard.
  return /^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(email) ? email : null;
}

/** Returns E.164 (`+` + 7-15 digits) or null. */
export function normalizePhone(value: unknown): string | null {
  if (typeof value !== 'string') {
    return null;
  }
  const phone = value.replace(/[\s()-]/g, '');
  return /^\+[1-9]\d{6,14}$/.test(phone) ? phone : null;
}

export function generateVerificationCode(): string {
  return crypto.randomInt(0, 1_000_000).toString().padStart(6, '0');
}

export function hashVerificationCode(code: string): string {
  return crypto.createHmac('sha256', OTP_SECRET).update(code).digest('hex');
}

function codeMatches(code: string, expectedHash: string): boolean {
  const actual = Buffer.from(hashVerificationCode(code), 'hex');
  const expected = Buffer.from(expectedHash, 'hex');
  return actual.length === expected.length && crypto.timingSafeEqual(actual, expected);
}

function twilioConfigured(): boolean {
  return Boolean(
    process.env.TWILIO_ACCOUNT_SID &&
      process.env.TWILIO_AUTH_TOKEN &&
      process.env.TWILIO_FROM_NUMBER,
  );
}

/**
 * Send the activation code by SMS when Twilio is configured.
 *
 * Returns false when no provider is available. We intentionally do NOT log
 * the code: the register route returns it only in non-production so the demo
 * and the test suite can complete the flow without a real phone.
 */
async function sendVerificationSms(phone: string, code: string): Promise<boolean> {
  if (!twilioConfigured()) {
    return false;
  }

  try {
    const client = twilio(
      process.env.TWILIO_ACCOUNT_SID,
      process.env.TWILIO_AUTH_TOKEN,
    );
    await client.messages.create({
      to: phone,
      from: process.env.TWILIO_FROM_NUMBER!,
      body: `HostelGuard guardian verification code: ${code}. Expires in 10 minutes.`,
    });
    return true;
  } catch (error) {
    // A failed SMS must not roll back the account: the guardian can resend.
    logger.warn(
      { err: error instanceof Error ? error.message : error },
      '[parent-auth] verification SMS failed',
    );
    return false;
  }
}

export interface IssuedVerification {
  sent: boolean;
  /** Present only outside production, for the demo + test suite. */
  devCode?: string;
}

export async function issueVerificationCode(
  parent: Pick<Parent, 'id' | 'phone'>,
): Promise<IssuedVerification> {
  const code = generateVerificationCode();
  const now = new Date();

  await prisma.parent.update({
    where: { id: parent.id },
    data: {
      verificationCodeHash: hashVerificationCode(code),
      verificationExpiresAt: new Date(now.getTime() + OTP_TTL_MS),
      verificationAttempts: 0,
      lastVerificationSentAt: now,
    },
  });

  const sent = await sendVerificationSms(parent.phone, code);

  return {
    sent,
    ...(process.env.NODE_ENV !== 'production' ? { devCode: code } : {}),
  };
}

export type VerifyOutcome =
  | { ok: true }
  | { ok: false; reason: 'missing' | 'expired' | 'too_many_attempts' | 'mismatch'; attemptsLeft?: number };

export async function verifyCode(
  parent: Pick<
    Parent,
    | 'id'
    | 'verificationCodeHash'
    | 'verificationExpiresAt'
    | 'verificationAttempts'
  >,
  code: string,
): Promise<VerifyOutcome> {
  if (
    !parent.verificationCodeHash ||
    !parent.verificationExpiresAt ||
    parent.verificationAttempts >= MAX_VERIFICATION_ATTEMPTS
  ) {
    return { ok: false, reason: 'missing' };
  }

  if (parent.verificationExpiresAt.getTime() < Date.now()) {
    return { ok: false, reason: 'expired' };
  }

  if (!/^\d{6}$/.test(code)) {
    return { ok: false, reason: 'mismatch', attemptsLeft: MAX_VERIFICATION_ATTEMPTS };
  }

  if (!codeMatches(code, parent.verificationCodeHash)) {
    const attempts = parent.verificationAttempts + 1;
    const exhausted = attempts >= MAX_VERIFICATION_ATTEMPTS;
    await prisma.parent.update({
      where: { id: parent.id },
      data: {
        verificationAttempts: attempts,
        // Burn the code on the last wrong guess: a further request must
        // resend, which is rate-limited.
        ...(exhausted
          ? { verificationCodeHash: null, verificationExpiresAt: null }
          : {}),
      },
    });
    return {
      ok: false,
      reason: exhausted ? 'too_many_attempts' : 'mismatch',
      attemptsLeft: Math.max(0, MAX_VERIFICATION_ATTEMPTS - attempts),
    };
  }

  await prisma.parent.update({
    where: { id: parent.id },
    data: {
      phoneVerified: true,
      // Email verification needs an email provider; until one is configured
      // an account is activated by phone possession, which is the stronger
      // factor for the guardian flow. emailVerified stays false rather than
      // claiming a check that did not happen.
      verificationCodeHash: null,
      verificationExpiresAt: null,
      verificationAttempts: 0,
    },
  });

  return { ok: true };
}

/**
 * Password hashing cost. Plan §8 pins cost 12; tests override it to 4 so the
 * suite does not spend seconds on registration fixtures.
 */
export function parentPasswordCost(): number {
  const raw = Number(process.env.PARENT_BCRYPT_COST ?? process.env.BCRYPT_COST ?? 12);
  return Number.isInteger(raw) && raw >= 4 && raw <= 15 ? raw : 12;
}

export function hashParentPassword(password: string): Promise<string> {
  return bcrypt.hash(password, parentPasswordCost());
}
