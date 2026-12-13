/**
 * Parent account lifecycle: register -> phone OTP -> login.
 *
 * Pins the contracts the Flutter parent app depends on:
 * - registration never returns a token before phone verification;
 * - verification returns a PARENT token;
 * - login is constant-shaped for unknown email / wrong password;
 * - a PARENT token cannot read the warden board, and student/warden tokens
 *   cannot reach the guardian endpoints.
 */
import { randomUUID } from 'node:crypto';
import jwt from 'jsonwebtoken';
import request from 'supertest';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { prisma } from '../src/config/prisma';
import { resetDatabaseAndQueue } from './helpers/db';
import { startTestServer, type TestServer } from './helpers/testServer';

let server!: TestServer;

beforeAll(async () => {
  await resetDatabaseAndQueue();
  server = await startTestServer();
}, 60_000);

afterAll(async () => {
  await server.close();
});

function uniqueEmail(prefix = 'parent') {
  return `${prefix}.${randomUUID()}@test.hostel`;
}

function uniquePhone() {
  const digits = String(Math.floor(10_000_000 + Math.random() * 89_999_999));
  return `+9198${digits}`;
}

async function register(overrides: Record<string, unknown> = {}) {
  const email = (overrides.email as string | undefined) ?? uniqueEmail();
  const phone = (overrides.phone as string | undefined) ?? uniquePhone();
  const response = await request(server.app)
    .post('/parent/auth/register')
    .send({
      name: 'Guardian Test',
      email,
      phone,
      password: 'GuardianPass123!',
      ...overrides,
    });
  return { response, email, phone };
}

describe('POST /parent/auth/register + verify', () => {
  it('registers an unverified parent and activates it with the dev OTP', async () => {
    const { response, email } = await register();

    expect(response.status).toBe(201);
    expect(response.body.parent).toMatchObject({ email, phoneVerified: false });
    expect(response.body.parent).not.toHaveProperty('passwordHash');
    expect(response.body.verification.devCode).toMatch(/^\d{6}$/);

    const verify = await request(server.app)
      .post('/parent/auth/verify')
      .send({ email, code: response.body.verification.devCode });

    expect(verify.status).toBe(200);
    expect(verify.body.user).toMatchObject({ name: 'Guardian Test', role: 'PARENT' });

    const decoded = jwt.decode(verify.body.token) as Record<string, unknown> | null;
    expect(decoded).toMatchObject({ role: 'PARENT' });

    const parent = await prisma.parent.findUniqueOrThrow({ where: { email } });
    expect(parent.phoneVerified).toBe(true);
    expect(parent.verificationCodeHash).toBeNull();
  });

  it('rejects a duplicate email or phone with a generic 409', async () => {
    const { email, phone } = await register();

    const duplicateEmail = await request(server.app)
      .post('/parent/auth/register')
      .send({
        name: 'Another Guardian',
        email,
        phone: uniquePhone(),
        password: 'GuardianPass123!',
      });
    expect(duplicateEmail.status).toBe(409);
    expect(duplicateEmail.body).not.toHaveProperty('parent');

    const duplicatePhone = await request(server.app)
      .post('/parent/auth/register')
      .send({
        name: 'Another Guardian',
        email: uniqueEmail('other'),
        phone,
        password: 'GuardianPass123!',
      });
    expect(duplicatePhone.status).toBe(409);
  });

  it('rejects a wrong code and burns the code after 5 attempts', async () => {
    const { response, email } = await register();
    expect(response.status).toBe(201);

    for (let attempt = 1; attempt <= 4; attempt++) {
      const wrong = await request(server.app)
        .post('/parent/auth/verify')
        .send({ email, code: '000000' });
      expect(wrong.status).toBe(401);
      expect(wrong.body.attemptsLeft).toBe(5 - attempt);
    }

    const fifth = await request(server.app)
      .post('/parent/auth/verify')
      .send({ email, code: '000000' });
    expect(fifth.status).toBe(401);
    expect(fifth.body.error).toMatch(/Too many attempts/i);

    const correctNow = await request(server.app)
      .post('/parent/auth/verify')
      .send({ email, code: response.body.verification.devCode });
    expect(correctNow.status).toBe(401);
    expect(correctNow.body).not.toHaveProperty('token');
  });

  it('rate-limits an immediate resend, then issues a fresh code after the cooldown', async () => {
    const { response, email } = await register();

    const immediate = await request(server.app)
      .post('/parent/auth/resend')
      .send({ email });
    expect(immediate.status).toBe(429);

    await prisma.parent.update({
      where: { email },
      data: { lastVerificationSentAt: new Date(Date.now() - 120_000) },
    });

    const resent = await request(server.app)
      .post('/parent/auth/resend')
      .send({ email });
    expect(resent.status).toBe(202);
    expect(resent.body.verification.devCode).toMatch(/^\d{6}$/);
    expect(resent.body.verification.devCode).not.toBe(
      response.body.verification.devCode,
    );
  });

  it('returns 202 for an unknown email so resend is not an existence oracle', async () => {
    const response = await request(server.app)
      .post('/parent/auth/resend')
      .send({ email: uniqueEmail('nobody') });

    expect(response.status).toBe(202);
    expect(response.body).toEqual({ sent: true });
  });
});

describe('POST /parent/auth/login', () => {
  it('returns a PARENT token only after phone verification', async () => {
    const { response, email } = await register();

    const beforeVerify = await request(server.app)
      .post('/parent/auth/login')
      .send({ email, password: 'GuardianPass123!' });
    expect(beforeVerify.status).toBe(403);
    expect(beforeVerify.body.error).toBe('phone_not_verified');
    expect(beforeVerify.body).not.toHaveProperty('token');

    await request(server.app)
      .post('/parent/auth/verify')
      .send({ email, code: response.body.verification.devCode });

    const afterVerify = await request(server.app)
      .post('/parent/auth/login')
      .send({ email, password: 'GuardianPass123!', role: 'PARENT' });

    expect(afterVerify.status).toBe(200);
    expect(afterVerify.body.user.role).toBe('PARENT');
    expect(afterVerify.body.token).toEqual(expect.any(String));
  });

  it('returns 401 for a wrong password or unknown email', async () => {
    const { response, email } = await register();
    await request(server.app)
      .post('/parent/auth/verify')
      .send({ email, code: response.body.verification.devCode });

    const wrongPassword = await request(server.app)
      .post('/parent/auth/login')
      .send({ email, password: 'not-the-password' });
    expect(wrongPassword.status).toBe(401);
    expect(wrongPassword.body).not.toHaveProperty('token');

    const unknown = await request(server.app)
      .post('/parent/auth/login')
      .send({ email: uniqueEmail('ghost'), password: 'not-the-password' });
    expect(unknown.status).toBe(401);
    expect(unknown.body.error).toBe('Invalid credentials');
  });

  it('rejects a non-PARENT role on the parent endpoint', async () => {
    const response = await request(server.app)
      .post('/parent/auth/login')
      .send({ email: uniqueEmail(), password: 'GuardianPass123!', role: 'STUDENT' });

    expect(response.status).toBe(400);
  });
});

describe('parent role isolation', () => {
  it('does not let a PARENT token read the warden board', async () => {
    const { response, email } = await register();
    const verify = await request(server.app)
      .post('/parent/auth/verify')
      .send({ email, code: response.body.verification.devCode });

    const board = await request(server.app)
      .get('/alerts')
      .set('Authorization', `Bearer ${verify.body.token}`);

    expect(board.status).toBe(403);
  });

  it('does not let student or warden tokens reach guardian reads', async () => {
    const student = await prisma.student.findFirstOrThrow();
    const warden = await prisma.warden.findFirstOrThrow();
    const { signToken } = await import('../src/config/jwt');

    const studentToken = signToken({ id: student.id, role: 'STUDENT' });
    const wardenToken = signToken({ id: warden.id, role: 'WARDEN' });

    for (const token of [studentToken, wardenToken]) {
      const response = await request(server.app)
        .get('/parent/children')
        .set('Authorization', `Bearer ${token}`);
      expect(response.status).toBe(403);
    }
  });
});
