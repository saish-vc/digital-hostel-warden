/**
 * Exhaustive QR gate-pass edge cases.
 *
 * Complements tests/gate-pass.test.ts (happy path + core security contract)
 * with boundary values, malformed inputs, concurrent races, audit coverage,
 * offline-replay consistency and late-return semantics.
 */
import request from 'supertest';
import { afterAll, beforeAll, beforeEach, describe, expect, it } from 'vitest';
import { prisma } from '../src/config/prisma';
import {
  hashGateQrPayload,
  signGateChallenge,
} from '../src/config/gate';
import { resetDatabaseOnly } from './helpers/db';
import {
  bearer,
  createCampusBlock,
  createStudent,
  createWarden,
  tokenFor,
} from './helpers/factories';
import { startTestServer, type TestServer } from './helpers/testServer';

let server!: TestServer;

function json(res: request.Response) {
  return res.body as Record<string, unknown>;
}

function auth(token: string) {
  return { Authorization: bearer(token) };
}

function leavePayload(hoursFromNow = 0.1) {
  const departure = new Date(Date.now() + hoursFromNow * 60 * 60 * 1000);
  const expectedReturn = new Date(departure.getTime() + 4 * 60 * 60 * 1000);
  return {
    type: 'DAY_OUTING',
    reason: 'Family function at home',
    destination: 'Pune',
    departureTime: departure.toISOString(),
    expectedReturn: expectedReturn.toISOString(),
  };
}

async function withEnv<T>(
  vars: Record<string, string | undefined>,
  fn: () => Promise<T>,
): Promise<T> {
  const saved: Record<string, string | undefined> = {};
  for (const [key, value] of Object.entries(vars)) {
    saved[key] = process.env[key];
    if (value === undefined) delete process.env[key];
    else process.env[key] = value;
  }
  try {
    return await fn();
  } finally {
    for (const [key, value] of Object.entries(saved)) {
      if (value === undefined) delete process.env[key];
      else process.env[key] = value;
    }
  }
}

interface Setup {
  tenancy: { organizationId: string; campusId: string; blockId: string };
  student: Awaited<ReturnType<typeof createStudent>>;
  warden: Awaited<ReturnType<typeof createWarden>>;
  studentToken: string;
  wardenToken: string;
  leaveId: string;
}

async function approvedLeave(options: { sameCampus?: boolean } = {}): Promise<Setup> {
  const tenancy = await createCampusBlock();
  const student = await createStudent({ blockId: tenancy.blockId });
  const warden = await createWarden({ blockId: tenancy.blockId });
  const studentToken = tokenFor(student, 'STUDENT');
  const wardenToken = tokenFor(warden, 'WARDEN');

  const created = await request(server.app)
    .post('/leaves')
    .set(auth(studentToken))
    .send(leavePayload());
  expect(created.status).toBe(201);
  const leaveId = json(created).id as string;

  const approved = await request(server.app)
    .patch(`/leaves/${leaveId}/approve`)
    .set(auth(wardenToken))
    .send({ decisionNote: 'Approved at desk' });
  expect(approved.status).toBe(200);

  return {
    tenancy,
    student,
    warden,
    studentToken,
    wardenToken,
    leaveId,
  };
}

interface Credentials {
  deviceId: string;
  deviceSecret: string;
  campusId: string;
}

async function enroll(wardenToken: string, label = 'Main gate tablet'): Promise<Credentials> {
  const response = await request(server.app)
    .post('/gate/devices')
    .set(auth(wardenToken))
    .send({ label });
  expect(response.status).toBe(201);
  return json(response) as unknown as Credentials;
}

async function issuePass(studentToken: string, leaveId: string) {
  return request(server.app)
    .get(`/leaves/${leaveId}/pass`)
    .set(auth(studentToken));
}

async function issueToken(studentToken: string, leaveId: string): Promise<string> {
  const response = await issuePass(studentToken, leaveId);
  expect(response.status).toBe(200);
  return json(response).passToken as string;
}

async function freshChallenge(wardenToken: string, deviceId: string) {
  const response = await request(server.app)
    .post('/gate/challenge')
    .set(auth(wardenToken))
    .send({ deviceId });
  expect(response.status).toBe(201);
  return json(response) as unknown as {
    challengeId: string;
    nonce: string;
    expiresAt: string;
  };
}

function signedBody(
  token: string,
  credentials: { deviceId: string; deviceSecret: string },
  challenge: { challengeId: string; nonce: string },
  overrides: Record<string, unknown> = {},
) {
  const message = `v1:${challenge.challengeId}:${challenge.nonce}:${token}`;
  const signature = signGateChallenge(
    Buffer.from(credentials.deviceSecret, 'base64url'),
    message,
  );
  return {
    token,
    deviceId: credentials.deviceId,
    challengeId: challenge.challengeId,
    signature,
    identityVerified: true,
    ...overrides,
  };
}

async function verify(
  wardenToken: string,
  credentials: { deviceId: string; deviceSecret: string },
  token: string,
  overrides: Record<string, unknown> = {},
) {
  const challenge = await freshChallenge(wardenToken, credentials.deviceId);
  return request(server.app)
    .post('/gate/verify')
    .set(auth(wardenToken))
    .send(signedBody(token, credentials, challenge, overrides));
}

async function acceptExit() {
  const setup = await approvedLeave();
  const credentials = await enroll(setup.wardenToken);
  const token = await issueToken(setup.studentToken, setup.leaveId);
  const challenge = await freshChallenge(setup.wardenToken, credentials.deviceId);
  const verified = await request(server.app)
    .post('/gate/verify')
    .set(auth(setup.wardenToken))
    .send(signedBody(token, credentials, challenge));
  expect(verified.status).toBe(200);
  return { ...setup, credentials };
}

async function override(
  wardenToken: string,
  body: Record<string, unknown>,
) {
  return request(server.app)
    .post('/gate/override')
    .set(auth(wardenToken))
    .send(body);
}

function overrideBody(
  leaveId: string,
  direction: 'EXIT' | 'RETURN',
  extra: Record<string, unknown> = {},
) {
  return {
    leaveId,
    direction,
    reason: 'QR screen cracked; physical ID checked at desk',
    identityVerified: true,
    ...extra,
  };
}

function auditRows(leaveId?: string) {
  return prisma.gateVerificationAudit.findMany({
    where: leaveId ? { leaveRequestId: leaveId } : undefined,
    orderBy: { createdAt: 'asc' },
  });
}

beforeAll(async () => {
  await resetDatabaseOnly();
  server = await startTestServer();
}, 60_000);

beforeEach(async () => {
  await prisma.gateVerificationAudit.deleteMany();
  await prisma.gatePassToken.deleteMany();
  await prisma.gateChallenge.deleteMany();
  await prisma.gateDevice.deleteMany();
  await prisma.leaveRequest.deleteMany();
});

afterAll(async () => {
  await server.close();
});

describe('issuance edge cases', () => {
  it('issues RETURN passes from DEPARTED/OVERDUE and pass_closed for terminal statuses', async () => {
    const setup = await approvedLeave();

    // APPROVED -> EXIT
    const exit = await issuePass(setup.studentToken, setup.leaveId);
    expect(exit.status).toBe(200);
    expect(json(exit).purpose).toBe('EXIT');

    for (const status of ['SUBMITTED', 'REJECTED', 'CANCELLED', 'RETURNED']) {
      await prisma.leaveRequest.update({
        where: { id: setup.leaveId },
        data: { status },
      });
      const closed = await issuePass(setup.studentToken, setup.leaveId);
      expect(closed.status, `status ${status}`).toBe(409);
      expect(json(closed).code).toBe('pass_closed');
    }

    for (const status of ['DEPARTED', 'OVERDUE']) {
      await prisma.leaveRequest.update({
        where: { id: setup.leaveId },
        data: { status },
      });
      const returnPass = await issuePass(setup.studentToken, setup.leaveId);
      expect(returnPass.status, `status ${status}`).toBe(200);
      expect(json(returnPass).purpose).toBe('RETURN');
      expect(json(returnPass).status).toBe(status);
    }

    // Unknown, malformed and unauthenticated pass reads stay closed.
    const unknown = await issuePass(
      setup.studentToken,
      'not-a-real-leave-id',
    );
    expect(unknown.status).toBe(404);

    const unauthenticated = await request(server.app).get(
      `/leaves/${setup.leaveId}/pass`,
    );
    expect(unauthenticated.status).toBe(401);
  });

  it('refuses issuance outside the exit window and clamps the window to expectedReturn', async () => {
    const setup = await approvedLeave();
    const now = Date.now();

    await withEnv(
      {
        GATE_EXIT_WINDOW_BEFORE_MINUTES: '0',
        GATE_EXIT_WINDOW_AFTER_MINUTES: '0',
      },
      async () => {
        // Before departureTime.
        await prisma.leaveRequest.update({
          where: { id: setup.leaveId },
          data: {
            departureTime: new Date(now + 5 * 60_000),
            expectedReturn: new Date(now + 3 * 60 * 60_000),
          },
        });
        const early = await issuePass(setup.studentToken, setup.leaveId);
        expect(early.status).toBe(409);
        expect(json(early).code).toBe('pass_closed');

        // After departureTime (zero-minute after-window).
        await prisma.leaveRequest.update({
          where: { id: setup.leaveId },
          data: {
            departureTime: new Date(now - 2 * 60_000),
            expectedReturn: new Date(now + 3 * 60 * 60_000),
          },
        });
        const late = await issuePass(setup.studentToken, setup.leaveId);
        expect(late.status).toBe(409);
        expect(json(late).code).toBe('pass_closed');
      },
    );

    // A generous after-window is still clamped by expectedReturn.
    await withEnv(
      {
        GATE_EXIT_WINDOW_BEFORE_MINUTES: '60',
        GATE_EXIT_WINDOW_AFTER_MINUTES: '1440',
      },
      async () => {
        await prisma.leaveRequest.update({
          where: { id: setup.leaveId },
          data: {
            departureTime: new Date(now - 30 * 60_000),
            expectedReturn: new Date(now - 10 * 60_000),
          },
        });
        const clamped = await issuePass(setup.studentToken, setup.leaveId);
        expect(clamped.status).toBe(409);
        expect(json(clamped).code).toBe('pass_closed');

        // Inside the window just before departure.
        await prisma.leaveRequest.update({
          where: { id: setup.leaveId },
          data: {
            departureTime: new Date(Date.now() + 10_000),
            expectedReturn: new Date(Date.now() + 2 * 60 * 60_000),
          },
        });
        const inside = await issuePass(setup.studentToken, setup.leaveId);
        expect(inside.status).toBe(200);
        expect(json(inside).purpose).toBe('EXIT');
      },
    );
  });

  it('serializes concurrent rotations to one active token and marks the rest superseded', async () => {
    const setup = await approvedLeave();
    const credentials = await enroll(setup.wardenToken);

    const responses = await Promise.all(
      Array.from({ length: 6 }, () => issuePass(setup.studentToken, setup.leaveId)),
    );
    for (const response of responses) expect(response.status).toBe(200);
    const tokens = responses.map((response) => json(response).passToken as string);
    expect(new Set(tokens).size).toBe(tokens.length);

    const rows = await prisma.gatePassToken.findMany({
      where: { leaveRequestId: setup.leaveId },
    });
    expect(rows).toHaveLength(6);
    const activeRows = rows.filter(
      (row) => row.revokedAt === null && row.usedAt === null,
    );
    expect(activeRows).toHaveLength(1);
    const activeToken = tokens.find(
      (token) => hashGateQrPayload(token) === activeRows[0].tokenHash,
    );
    expect(activeToken).toBeDefined();
    const supersededToken = tokens.find((token) => token !== activeToken)!;

    const superseded = await verify(setup.wardenToken, credentials, supersededToken);
    expect(superseded.status).toBe(409);
    expect(json(superseded).code).toBe('pass_superseded');
    expect(
      (await auditRows(setup.leaveId)).some(
        (row) => row.result === 'DENIED' && row.reason === 'pass_superseded',
      ),
    ).toBe(true);

    const accepted = await verify(setup.wardenToken, credentials, activeToken!);
    expect(accepted.status).toBe(200);
    expect(json(accepted).purpose).toBe('EXIT');
  });

  it('applies configured TTL/rotation/challenge bounds at request time', async () => {
    const setup = await approvedLeave();
    const credentials = await enroll(setup.wardenToken);

    await withEnv(
      {
        GATE_QR_TTL_SECONDS: '999',
        GATE_QR_ROTATE_SECONDS: '999',
        GATE_CHALLENGE_TTL_SECONDS: '999',
      },
      async () => {
        const pass = await issuePass(setup.studentToken, setup.leaveId);
        expect(pass.status).toBe(200);
        const body = json(pass);
        expect(body.ttlSeconds).toBe(60);
        expect(body.rotateAfterSeconds).toBe(20);
        expect(
          new Date(body.expiresAt as string).getTime() -
            new Date(body.issuedAt as string).getTime(),
        ).toBe(60_000);

        const challenge = await freshChallenge(setup.wardenToken, credentials.deviceId);
        const remaining = new Date(challenge.expiresAt).getTime() - Date.now();
        expect(remaining).toBeGreaterThan(295_000);
        expect(remaining).toBeLessThanOrEqual(300_000);
      },
    );

    await withEnv(
      {
        GATE_QR_TTL_SECONDS: '1',
        GATE_QR_ROTATE_SECONDS: '1',
        GATE_CHALLENGE_TTL_SECONDS: '1',
      },
      async () => {
        const pass = await issuePass(setup.studentToken, setup.leaveId);
        expect(json(pass).ttlSeconds).toBe(45);
        expect(json(pass).rotateAfterSeconds).toBe(10);

        const challenge = await freshChallenge(setup.wardenToken, credentials.deviceId);
        const remaining = new Date(challenge.expiresAt).getTime() - Date.now();
        expect(remaining).toBeGreaterThan(10_000);
        expect(remaining).toBeLessThanOrEqual(15_000);
      },
    );
  });
});

describe('verification input, challenge and signature edges', () => {
  it('rejects missing/mistyped/oversized verify fields and audits every denial', async () => {
    const setup = await approvedLeave();
    const credentials = await enroll(setup.wardenToken);
    const token = await issueToken(setup.studentToken, setup.leaveId);

    const cases: Array<{ body: Record<string, unknown>; expectedCode: string }> = [
      { body: {}, expectedCode: 'invalid_request' },
      {
        body: { token, deviceId: credentials.deviceId, challengeId: 'c', signature: 's' },
        expectedCode: 'identity_verification_required',
      },
      {
        body: {
          token,
          deviceId: credentials.deviceId,
          challengeId: 'c',
          signature: 's',
          identityVerified: 'true',
        },
        expectedCode: 'identity_verification_required',
      },
      {
        body: { token: 123, deviceId: credentials.deviceId, challengeId: 'c', signature: 's', identityVerified: true },
        expectedCode: 'invalid_request',
      },
      {
        body: { token: ['x'], deviceId: credentials.deviceId, challengeId: 'c', signature: 's', identityVerified: true },
        expectedCode: 'invalid_request',
      },
      {
        body: { token: `hgpass://v1/${'A'.repeat(600)}`, deviceId: credentials.deviceId, challengeId: 'c', signature: 's', identityVerified: true },
        expectedCode: 'invalid_request',
      },
      {
        body: { token, deviceId: '   ', challengeId: 'c', signature: 's', identityVerified: true },
        expectedCode: 'invalid_request',
      },
      {
        body: { token, deviceId: credentials.deviceId, challengeId: null, signature: 's', identityVerified: true },
        expectedCode: 'invalid_request',
      },
      {
        body: { token, deviceId: credentials.deviceId, challengeId: 'c', signature: 42, identityVerified: true },
        expectedCode: 'invalid_request',
      },
    ];

    for (const testCase of cases) {
      const response = await request(server.app)
        .post('/gate/verify')
        .set(auth(setup.wardenToken))
        .send(testCase.body);
      expect(response.status, JSON.stringify(testCase.body).slice(0, 80)).toBe(400);
      expect(json(response).code).toBe(testCase.expectedCode);
    }

    // Non-object JSON body is treated as an empty body.
    const arrayBody = await request(server.app)
      .post('/gate/verify')
      .set(auth(setup.wardenToken))
      .send([1, 2, 3]);
    expect(arrayBody.status).toBe(400);
    expect(json(arrayBody).code).toBe('invalid_request');

    const audits = (await auditRows()).filter(
      (row) => row.wardenId === setup.warden.id,
    );
    expect(audits.length).toBe(cases.length + 1);
    expect(audits.every((row) => row.result === 'DENIED')).toBe(true);
    expect(audits.some((row) => row.reason === 'identity_verification_required')).toBe(true);
    expect(
      await prisma.leaveRequest.findUniqueOrThrow({ where: { id: setup.leaveId } }),
    ).toMatchObject({ status: 'APPROVED', actualDeparture: null });
    expect(
      await prisma.gatePassToken.count({ where: { leaveRequestId: setup.leaveId, usedAt: { not: null } } }),
    ).toBe(0);
  });

  it('rejects malformed/forged tokens after device auth and burns the challenge', async () => {
    const setup = await approvedLeave();
    const credentials = await enroll(setup.wardenToken);
    const valid = await issueToken(setup.studentToken, setup.leaveId);

    const nonCanonical = (() => {
      const alphabet = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_';
      const opaque = valid.slice('hgpass://v1/'.length);
      const idx = alphabet.indexOf(opaque[42]);
      return `hgpass://v1/${opaque.slice(0, 42)}${alphabet[idx ^ 1]}`;
    })();

    const malformed = [
      'HG-ABC123',
      `hgpass://v1/${'A'.repeat(42)}`,
      nonCanonical,
      `${valid}x`,
      `hgpass://v2/${valid.slice('hgpass://v1/'.length)}`,
      `hgpass://v1/${'!'.repeat(43)}`,
    ];
    for (const bad of malformed) {
      const response = await verify(setup.wardenToken, credentials, bad);
      expect(response.status, bad).toBe(400);
      expect(json(response).code).toBe('invalid_pass');
    }

    // One malformed attempt with a specific challenge burns that challenge.
    const challenge = await freshChallenge(setup.wardenToken, credentials.deviceId);
    const badAttempt = await request(server.app)
      .post('/gate/verify')
      .set(auth(setup.wardenToken))
      .send(signedBody('HG-ABC123', credentials, challenge));
    expect(badAttempt.status).toBe(400);
    expect(json(badAttempt).code).toBe('invalid_pass');

    const reuse = await request(server.app)
      .post('/gate/verify')
      .set(auth(setup.wardenToken))
      .send(signedBody(valid, credentials, challenge));
    expect(reuse.status).toBe(409);
    expect(json(reuse).code).toBe('challenge_used');

    // Well-formed but unknown 256-bit tokens are also invalid_pass.
    const unknown = `hgpass://v1/${'A'.repeat(43)}`;
    const unknownRes = await verify(setup.wardenToken, credentials, unknown);
    expect(unknownRes.status).toBe(400);
    expect(json(unknownRes).code).toBe('invalid_pass');

    const audits = await auditRows();
    expect(audits.some((row) => row.reason === 'invalid_token_format')).toBe(true);
    expect(audits.some((row) => row.reason === 'token_not_found')).toBe(true);
    expect(audits.some((row) => row.reason === 'challenge_used')).toBe(true);
    expect(
      (await prisma.leaveRequest.findUniqueOrThrow({ where: { id: setup.leaveId } })).status,
    ).toBe('APPROVED');
  });

  it('rejects wrong/malformed signatures, burns challenges and accepts valid hex/base64url forms', async () => {
    const setup = await approvedLeave();
    const credentials = await enroll(setup.wardenToken);
    const other = await enroll(setup.wardenToken, 'Second tablet');
    const token = await issueToken(setup.studentToken, setup.leaveId);

    // Wrong key.
    const challengeA = await freshChallenge(setup.wardenToken, credentials.deviceId);
    const wrongKey = signedBody(token, credentials, challengeA, {
      signature: signGateChallenge(
        Buffer.from(other.deviceSecret, 'base64url'),
        `v1:${challengeA.challengeId}:${challengeA.nonce}:${token}`,
      ),
    });
    const wrongKeyRes = await request(server.app)
      .post('/gate/verify')
      .set(auth(setup.wardenToken))
      .send(wrongKey);
    expect(wrongKeyRes.status).toBe(401);
    expect(json(wrongKeyRes).code).toBe('invalid_device_signature');

    // Same challenge is burned even though the signature failed.
    const retry = await request(server.app)
      .post('/gate/verify')
      .set(auth(setup.wardenToken))
      .send(signedBody(token, credentials, challengeA));
    expect(retry.status).toBe(409);
    expect(json(retry).code).toBe('challenge_used');

    // Signature for a different payload cannot be transplanted.
    const challengeB = await freshChallenge(setup.wardenToken, credentials.deviceId);
    const differentPayload = `hgpass://v1/${'D'.repeat(43)}`;
    const swapped = signedBody(differentPayload, credentials, challengeB);
    const swappedRes = await request(server.app)
      .post('/gate/verify')
      .set(auth(setup.wardenToken))
      .send({ ...swapped, token });
    expect(swappedRes.status).toBe(401);
    expect(json(swappedRes).code).toBe('invalid_device_signature');

    // Non-hex garbage / wrong length.
    for (const signature of ['', 'zz', '0'.repeat(63), '0'.repeat(65), 'not hex!']) {
      const challenge = await freshChallenge(setup.wardenToken, credentials.deviceId);
      const response = await request(server.app)
        .post('/gate/verify')
        .set(auth(setup.wardenToken))
        .send(signedBody(token, credentials, challenge, { signature }));
      expect(response.status, signature).toBe(signature === '' ? 400 : 401);
    }

    // A challenge minted for device B cannot be used with device A.
    const challengeForB = await freshChallenge(setup.wardenToken, other.deviceId);
    const crossDevice = await request(server.app)
      .post('/gate/verify')
      .set(auth(setup.wardenToken))
      .send(signedBody(token, credentials, challengeForB));
    expect(crossDevice.status).toBe(409);
    expect(json(crossDevice).code).toBe('challenge_invalid');

    // Uppercase hex is the same digest and accepted on a fresh challenge.
    const challengeC = await freshChallenge(setup.wardenToken, credentials.deviceId);
    const body = signedBody(token, credentials, challengeC);
    const uppercase = await request(server.app)
      .post('/gate/verify')
      .set(auth(setup.wardenToken))
      .send({ ...body, signature: (body.signature as string).toUpperCase() });
    expect(uppercase.status).toBe(200);

    const audits = await auditRows();
    expect(audits.some((row) => row.reason === 'invalid_device_signature')).toBe(true);
    expect(audits.some((row) => row.reason === 'challenge_invalid')).toBe(true);
  });

  it('distinguishes expired challenges and expired tokens from used ones', async () => {
    const setup = await approvedLeave();
    const credentials = await enroll(setup.wardenToken);
    const token = await issueToken(setup.studentToken, setup.leaveId);

    const expiredChallenge = await freshChallenge(setup.wardenToken, credentials.deviceId);
    await prisma.gateChallenge.update({
      where: { id: expiredChallenge.challengeId },
      data: { expiresAt: new Date(Date.now() - 1_000) },
    });
    const challengeRes = await request(server.app)
      .post('/gate/verify')
      .set(auth(setup.wardenToken))
      .send(signedBody(token, credentials, expiredChallenge));
    expect(challengeRes.status).toBe(409);
    expect(json(challengeRes).code).toBe('challenge_expired');

    await prisma.gatePassToken.update({
      where: { tokenHash: hashGateQrPayload(token) },
      data: { expiresAt: new Date(Date.now() - 1_000) },
    });
    const expiredTokenRes = await verify(setup.wardenToken, credentials, token);
    expect(expiredTokenRes.status).toBe(410);
    expect(json(expiredTokenRes).code).toBe('pass_expired');

    const audits = await auditRows();
    expect(audits.some((row) => row.reason === 'challenge_expired')).toBe(true);
    expect(audits.some((row) => row.reason === 'pass_expired')).toBe(true);
    expect(
      (await prisma.leaveRequest.findUniqueOrThrow({ where: { id: setup.leaveId } })).status,
    ).toBe('APPROVED');
  });
});

describe('device, campus and transition edges', () => {
  it('rejects campus reassignment, corrupted device secrets and foreign devices with audit rows', async () => {
    const setup = await approvedLeave();
    const credentials = await enroll(setup.wardenToken);

    // Reassign the warden to another campus after enrollment: both challenge
    // and verification must fail as campus_mismatch.
    const otherCampus = await createCampusBlock('Other campus edge');
    const preMoveChallenge = await freshChallenge(
      setup.wardenToken,
      credentials.deviceId,
    );
    await prisma.warden.update({
      where: { id: setup.warden.id },
      data: { blockId: otherCampus.blockId },
    });
    const token = await issueToken(setup.studentToken, setup.leaveId);
    const challengeAfterMove = await request(server.app)
      .post('/gate/challenge')
      .set(auth(setup.wardenToken))
      .send({ deviceId: credentials.deviceId });
    expect(challengeAfterMove.status).toBe(403);
    expect(json(challengeAfterMove).code).toBe('campus_mismatch');

    const verifyAfterMove = await request(server.app)
      .post('/gate/verify')
      .set(auth(setup.wardenToken))
      .send(signedBody(token, credentials, preMoveChallenge));
    expect(verifyAfterMove.status).toBe(403);
    expect(json(verifyAfterMove).code).toBe('campus_mismatch');

    // Restore campus; corrupt the stored device secret so decryption fails.
    await prisma.warden.update({
      where: { id: setup.warden.id },
      data: { blockId: setup.tenancy.blockId },
    });
    await prisma.gateDevice.update({
      where: { id: credentials.deviceId },
      data: { secretTag: Buffer.from('tampered-tag').toString('base64url') },
    });
    const corrupted = await verify(setup.wardenToken, credentials, token);
    expect(corrupted.status).toBe(403);
    expect(json(corrupted).code).toBe('device_not_enrolled');

    // A co-warden on the same campus cannot use or revoke this device.
    const coWarden = await createWarden({ blockId: setup.tenancy.blockId });
    const coToken = tokenFor(coWarden, 'WARDEN');
    const foreignChallenge = await request(server.app)
      .post('/gate/challenge')
      .set(auth(coToken))
      .send({ deviceId: credentials.deviceId });
    expect(foreignChallenge.status).toBe(403);
    expect(json(foreignChallenge).code).toBe('device_not_enrolled');
    const foreignRevoke = await request(server.app)
      .delete(`/gate/devices/${credentials.deviceId}`)
      .set(auth(coToken));
    expect(foreignRevoke.status).toBe(404);

    const audits = await auditRows();
    expect(audits.some((row) => row.reason === 'campus_mismatch')).toBe(true);
    expect(
      (await prisma.gateVerificationAudit.findMany()).some(
        (row) => row.reason === 'device_secret_unreadable',
      ),
    ).toBe(true);
    expect(
      (await prisma.leaveRequest.findUniqueOrThrow({ where: { id: setup.leaveId } })).status,
    ).toBe('APPROVED');
  });

  it('rejects a null-campus student pass as campus_mismatch', async () => {
    const tenancy = await createCampusBlock('Campus null student');
    const student = await createStudent(); // no block -> no campus
    const warden = await createWarden({ blockId: tenancy.blockId });
    const studentToken = tokenFor(student, 'STUDENT');
    const wardenToken = tokenFor(warden, 'WARDEN');

    const created = await request(server.app)
      .post('/leaves')
      .set(auth(studentToken))
      .send(leavePayload());
    expect(created.status).toBe(201);
    const leaveId = json(created).id as string;
    await request(server.app)
      .patch(`/leaves/${leaveId}/approve`)
      .set(auth(wardenToken))
      .send({})
      .expect(200);

    const credentials = await enroll(wardenToken);
    const token = await issueToken(studentToken, leaveId);
    const response = await verify(wardenToken, credentials, token);
    expect(response.status).toBe(403);
    expect(json(response).code).toBe('campus_mismatch');
    const audit = await prisma.gateVerificationAudit.findFirstOrThrow({
      where: { leaveRequestId: leaveId, result: 'DENIED' },
    });
    expect(audit.reason).toBe('campus_mismatch');
    expect(audit.studentId).toBe(student.id);
  });

  it('enforces the QR transition matrix and on-time vs late returns', async () => {
    // EXIT token while the leave is already DEPARTED.
    const exitSetup = await approvedLeave();
    const exitCreds = await enroll(exitSetup.wardenToken);
    const exitToken = await issueToken(exitSetup.studentToken, exitSetup.leaveId);
    await prisma.leaveRequest.update({
      where: { id: exitSetup.leaveId },
      data: { status: 'DEPARTED', actualDeparture: new Date() },
    });
    const staleExit = await verify(exitSetup.wardenToken, exitCreds, exitToken);
    expect(staleExit.status).toBe(409);
    expect(json(staleExit).code).toBe('invalid_transition');

    // EXIT token while CANCELLED.
    const cancelledSetup = await approvedLeave();
    const cancelledCreds = await enroll(cancelledSetup.wardenToken);
    const cancelledToken = await issueToken(
      cancelledSetup.studentToken,
      cancelledSetup.leaveId,
    );
    await prisma.leaveRequest.update({
      where: { id: cancelledSetup.leaveId },
      data: { status: 'CANCELLED' },
    });
    const cancelledRes = await verify(
      cancelledSetup.wardenToken,
      cancelledCreds,
      cancelledToken,
    );
    expect(cancelledRes.status).toBe(409);
    expect(json(cancelledRes).code).toBe('invalid_transition');

    // On-time return from DEPARTED (future expectedReturn).
    const onTimeSetup = await acceptExit();
    const futureReturn = new Date(Date.now() + 2 * 60 * 60 * 1000);
    await prisma.leaveRequest.update({
      where: { id: onTimeSetup.leaveId },
      data: { expectedReturn: futureReturn },
    });
    const onTimeToken = await issueToken(onTimeSetup.studentToken, onTimeSetup.leaveId);
    const onTime = await verify(onTimeSetup.wardenToken, onTimeSetup.credentials, onTimeToken);
    expect(onTime.status).toBe(200);
    expect(json(onTime).purpose).toBe('RETURN');
    expect(json(onTime).lateReturn).toBe(false);
    expect(json(onTime).lateReturnMinutes).toBeNull();
    const onTimeRow = await prisma.leaveRequest.findUniqueOrThrow({
      where: { id: onTimeSetup.leaveId },
    });
    expect(onTimeRow.status).toBe('RETURNED');
    expect(onTimeRow.lateReturn).toBe(false);
    expect(onTimeRow.lateReturnMinutes).toBeNull();
    expect(onTimeRow.actualReturn).not.toBeNull();
    expect(onTimeRow.returnedGateBy).toBe(onTimeSetup.warden.id);

    // DEPARTED but past expectedReturn is late even if the overdue worker has
    // not flipped the status yet.
    const lateSetup = await acceptExit();
    const pastReturn = new Date(Date.now() - 30 * 60 * 1000);
    await prisma.leaveRequest.update({
      where: { id: lateSetup.leaveId },
      data: { expectedReturn: pastReturn, status: 'DEPARTED' },
    });
    const lateToken = await issueToken(lateSetup.studentToken, lateSetup.leaveId);
    const late = await verify(lateSetup.wardenToken, lateSetup.credentials, lateToken);
    expect(late.status).toBe(200);
    expect(json(late).lateReturn).toBe(true);
    expect(json(late).lateReturnMinutes as number).toBeGreaterThanOrEqual(30);

    // OVERDUE status with a future expectedReturn is not late by time.
    const overdueSetup = await acceptExit();
    const futureExpected = new Date(Date.now() + 60 * 60 * 1000);
    await prisma.leaveRequest.update({
      where: { id: overdueSetup.leaveId },
      data: { status: 'OVERDUE', expectedReturn: futureExpected },
    });
    const overdueToken = await issueToken(
      overdueSetup.studentToken,
      overdueSetup.leaveId,
    );
    const overdue = await verify(
      overdueSetup.wardenToken,
      overdueSetup.credentials,
      overdueToken,
    );
    expect(overdue.status).toBe(200);
    expect(json(overdue).lateReturn).toBe(false);
  });

  it('enforces the exit window at verification time including expectedReturn clamp', async () => {
    const setup = await approvedLeave();
    const credentials = await enroll(setup.wardenToken);

    // Issued inside the window, then departure moved far past.
    const tokenPast = await issueToken(setup.studentToken, setup.leaveId);
    await prisma.leaveRequest.update({
      where: { id: setup.leaveId },
      data: {
        departureTime: new Date(Date.now() - 5 * 60 * 60 * 1000),
        expectedReturn: new Date(Date.now() + 2 * 60 * 60 * 1000),
      },
    });
    const past = await verify(setup.wardenToken, credentials, tokenPast);
    expect(past.status).toBe(409);
    expect(json(past).code).toBe('outside_exit_window');

    // Issued inside the window, then expectedReturn moved before now (clamp).
    const setup2 = await approvedLeave();
    const creds2 = await enroll(setup2.wardenToken);
    const tokenClamped = await issueToken(setup2.studentToken, setup2.leaveId);
    await prisma.leaveRequest.update({
      where: { id: setup2.leaveId },
      data: {
        departureTime: new Date(Date.now() - 30 * 60 * 1000),
        expectedReturn: new Date(Date.now() - 5 * 60 * 1000),
      },
    });
    const clamped = await verify(setup2.wardenToken, creds2, tokenClamped);
    expect(clamped.status).toBe(409);
    expect(json(clamped).code).toBe('outside_exit_window');

    // Issued inside the window, then departure moved far into the future.
    const setup3 = await approvedLeave();
    const creds3 = await enroll(setup3.wardenToken);
    const tokenFuture = await issueToken(setup3.studentToken, setup3.leaveId);
    await prisma.leaveRequest.update({
      where: { id: setup3.leaveId },
      data: {
        departureTime: new Date(Date.now() + 4 * 60 * 60 * 1000),
        expectedReturn: new Date(Date.now() + 6 * 60 * 60 * 1000),
      },
    });
    const future = await verify(setup3.wardenToken, creds3, tokenFuture);
    expect(future.status).toBe(409);
    expect(json(future).code).toBe('outside_exit_window');
  });

  it('enforces role boundaries on every gate endpoint and isolates audit/device secrets', async () => {
    const setup = await approvedLeave();
    const credentials = await enroll(setup.wardenToken, `  ${'x'.repeat(120)}  `);
    expect(credentials.deviceSecret.length).toBeGreaterThan(20);

    // Label is trimmed and bounded to 80 characters.
    const deviceRow = await prisma.gateDevice.findUniqueOrThrow({
      where: { id: credentials.deviceId },
    });
    expect(deviceRow.label).toHaveLength(80);
    expect(deviceRow.label.startsWith('x')).toBe(true);

    const routes: Array<{ method: 'get' | 'post' | 'delete'; path: string }> = [
      { method: 'get', path: '/gate/devices' },
      { method: 'post', path: '/gate/devices' },
      { method: 'delete', path: `/gate/devices/${credentials.deviceId}` },
      { method: 'post', path: '/gate/challenge' },
      { method: 'post', path: '/gate/verify' },
      { method: 'post', path: '/gate/override' },
      { method: 'get', path: '/gate/audit' },
    ];
    for (const route of routes) {
      const noAuth =
        route.method === 'get'
          ? await request(server.app).get(route.path)
          : route.method === 'post'
            ? await request(server.app).post(route.path).send({})
            : await request(server.app).delete(route.path).send({});
      expect(noAuth.status, `no auth ${route.method} ${route.path}`).toBe(401);

      const asStudent =
        route.method === 'get'
          ? await request(server.app).get(route.path).set(auth(setup.studentToken))
          : route.method === 'post'
            ? await request(server.app)
                .post(route.path)
                .set(auth(setup.studentToken))
                .send({})
            : await request(server.app)
                .delete(route.path)
                .set(auth(setup.studentToken))
                .send({});
      expect(asStudent.status, `student ${route.method} ${route.path}`).toBe(403);
    }

    // Device listing and audit responses expose no secret material.
    const listed = await request(server.app)
      .get('/gate/devices')
      .set(auth(setup.wardenToken));
    expect(listed.status).toBe(200);
    const listText = JSON.stringify(listed.body);
    expect(listText).not.toContain(credentials.deviceSecret);
    expect(listText).not.toContain(deviceRow.secretCiphertext);
    expect(listText).not.toContain('secretCiphertext');
    expect(listText).not.toContain('secretTag');

    // Audit isolation: a same-campus co-warden does not see this warden's rows.
    const token = await issueToken(setup.studentToken, setup.leaveId);
    const accepted = await verify(setup.wardenToken, credentials, token);
    expect(accepted.status).toBe(200);

    const coWarden = await createWarden({ blockId: setup.tenancy.blockId });
    const coAudit = await request(server.app)
      .get(`/gate/audit?leaveId=${setup.leaveId}`)
      .set(auth(tokenFor(coWarden, 'WARDEN')));
    expect(coAudit.status).toBe(200);
    expect(coAudit.body).toEqual([]);

    const ownAudit = await request(server.app)
      .get(`/gate/audit?leaveId=${setup.leaveId}&limit=999999`)
      .set(auth(setup.wardenToken));
    expect(ownAudit.status).toBe(200);
    expect(ownAudit.headers['cache-control']).toContain('no-store');
    const ownRows = ownAudit.body as Array<Record<string, unknown>>;
    expect(ownRows).toHaveLength(1);
    expect(ownRows[0]).toMatchObject({
      result: 'ACCEPTED',
      method: 'QR',
      purpose: 'EXIT',
      wardenId: setup.warden.id,
    });
    expect(ownRows[0]).toHaveProperty('ip');
    const auditText = JSON.stringify(ownAudit.body);
    expect(auditText).not.toContain(credentials.deviceSecret);
    expect(auditText).not.toContain('secretCiphertext');

    // limit=0 clamps to 1.
    const limited = await request(server.app)
      .get('/gate/audit?limit=0')
      .set(auth(setup.wardenToken));
    expect(limited.status).toBe(200);
    expect((limited.body as unknown[]).length).toBe(1);
  });
});

describe('manual override edge cases', () => {
  it('validates fields, reason bounds, occurredAt and clientEventId with audit rows', async () => {
    const setup = await approvedLeave();
    const badCases: Array<{ body: Record<string, unknown>; status: number; code: string }> = [
      { body: {}, status: 400, code: 'invalid_request' },
      {
        body: { leaveId: setup.leaveId, direction: 'SIDEWAYS', identityVerified: true },
        status: 400,
        code: 'invalid_request',
      },
      {
        body: { leaveId: '  ', direction: 'EXIT', identityVerified: true },
        status: 400,
        code: 'invalid_request',
      },
      {
        body: { leaveId: setup.leaveId, direction: 'EXIT', reason: 'ID checked' },
        status: 400,
        code: 'identity_verification_required',
      },
      {
        body: {
          leaveId: setup.leaveId,
          direction: 'EXIT',
          reason: 'ID checked',
          identityVerified: 'true',
        },
        status: 400,
        code: 'identity_verification_required',
      },
      {
        body: overrideBody(setup.leaveId, 'EXIT', { reason: 'ab' }),
        status: 400,
        code: 'override_reason_required',
      },
      {
        body: overrideBody(setup.leaveId, 'EXIT', { reason: '     ' }),
        status: 400,
        code: 'override_reason_required',
      },
      {
        body: overrideBody(setup.leaveId, 'EXIT', { reason: 'r'.repeat(501) }),
        status: 400,
        code: 'override_reason_required',
      },
      {
        body: overrideBody(setup.leaveId, 'EXIT', { reason: 12345 }),
        status: 400,
        code: 'override_reason_required',
      },
      {
        body: overrideBody(setup.leaveId, 'EXIT', { occurredAt: 12345 }),
        status: 400,
        code: 'invalid_request',
      },
      {
        body: overrideBody(setup.leaveId, 'EXIT', { occurredAt: 'not-a-date' }),
        status: 400,
        code: 'invalid_request',
      },
      {
        body: overrideBody(setup.leaveId, 'EXIT', { occurredAt: '2026-12-27' }),
        status: 400,
        code: 'invalid_request',
      },
      {
        body: overrideBody(setup.leaveId, 'EXIT', {
          occurredAt: '2026-12-27T10:00:00',
        }),
        status: 400,
        code: 'invalid_request',
      },
      {
        body: overrideBody(setup.leaveId, 'EXIT', {
          occurredAt: '2026-02-31T10:00:00Z',
        }),
        status: 400,
        code: 'invalid_request',
      },
      {
        body: overrideBody(setup.leaveId, 'EXIT', {
          occurredAt: ' 2026-12-27T10:00:00Z ',
        }),
        status: 400,
        code: 'invalid_request',
      },
      {
        body: overrideBody(setup.leaveId, 'EXIT', {
          occurredAt: new Date(Date.now() - 8 * 24 * 60 * 60 * 1000).toISOString(),
        }),
        status: 400,
        code: 'invalid_occurred_at',
      },
      {
        body: overrideBody(setup.leaveId, 'EXIT', {
          occurredAt: new Date(Date.now() + 10 * 60 * 1000).toISOString(),
        }),
        status: 400,
        code: 'invalid_occurred_at',
      },
      {
        body: overrideBody(setup.leaveId, 'EXIT', { clientEventId: 123 }),
        status: 400,
        code: 'invalid_request',
      },
      {
        body: overrideBody(setup.leaveId, 'EXIT', { clientEventId: 'e'.repeat(129) }),
        status: 400,
        code: 'invalid_request',
      },
    ];

    for (const testCase of badCases) {
      const response = await override(setup.wardenToken, testCase.body);
      expect(response.status, JSON.stringify(testCase.body).slice(0, 80)).toBe(
        testCase.status,
      );
      expect(json(response).code).toBe(testCase.code);
    }

    const beforeLeave = await prisma.leaveRequest.findUniqueOrThrow({
      where: { id: setup.leaveId },
    });
    expect(beforeLeave.status).toBe('APPROVED');

    const audits = await auditRows();
    expect(audits.length).toBeGreaterThanOrEqual(badCases.length);
    expect(audits.every((row) => row.result === 'DENIED')).toBe(true);
    expect(audits.some((row) => row.reason === 'override_reason_required')).toBe(true);
    expect(audits.some((row) => row.reason === 'invalid_occurred_at')).toBe(true);

    // Unknown leave is a 404 denial that is still audited.
    const missing = await override(setup.wardenToken, overrideBody('missing-leave', 'EXIT'));
    expect(missing.status).toBe(404);
    expect(json(missing).code).toBe('leave_not_found');
    const missingAudit = await prisma.gateVerificationAudit.findFirstOrThrow({
      where: { reason: 'leave_not_found', result: 'DENIED' },
    });
    expect(missingAudit.leaveRequestId).toBeNull();

    // Boundary-accepted values: 3-char reason (after trim), 128-char event id,
    // occurredAt one minute in the past.
    const occurredAt = new Date(Date.now() - 60_000);
    const accepted = await override(
      setup.wardenToken,
      overrideBody(setup.leaveId, 'EXIT', {
        reason: '  ID!  ',
        occurredAt: occurredAt.toISOString(),
        clientEventId: 'c'.repeat(128),
      }),
    );
    expect(accepted.status).toBe(200);
    const audit = await prisma.gateVerificationAudit.findFirstOrThrow({
      where: { leaveRequestId: setup.leaveId, result: 'ACCEPTED' },
    });
    expect(audit.reason).toBe('ID!');
    expect(audit.clientEventId).toBe('c'.repeat(128));
    expect(audit.occurredAt?.toISOString()).toBe(occurredAt.toISOString());
    expect(audit.identityVerified).toBe(true);
    const row = await prisma.leaveRequest.findUniqueOrThrow({
      where: { id: setup.leaveId },
    });
    expect(row.actualDeparture?.toISOString()).toBe(occurredAt.toISOString());
  });

  it('allows audited override outside the exit window, enforces transitions and revokes pass tokens', async () => {
    const setup = await approvedLeave();
    const credentials = await enroll(setup.wardenToken);

    // Mint a real pass while the leave is in-window, then move the leave far
    // outside the window. The override must still work and revoke the token.
    const rawToken = await issueToken(setup.studentToken, setup.leaveId);
    const future = new Date(Date.now() + 5 * 60 * 60 * 1000);
    await prisma.leaveRequest.update({
      where: { id: setup.leaveId },
      data: {
        departureTime: future,
        expectedReturn: new Date(future.getTime() + 2 * 60 * 60 * 1000),
      },
    });

    const exit = await override(
      setup.wardenToken,
      overrideBody(setup.leaveId, 'EXIT', { offlineFallback: false }),
    );
    expect(exit.status).toBe(200);
    expect(json(exit)).toMatchObject({
      result: 'ACCEPTED',
      purpose: 'EXIT',
      lateReturn: false,
      lateReturnMinutes: null,
      offlineFallback: false,
    });
    const departed = await prisma.leaveRequest.findUniqueOrThrow({
      where: { id: setup.leaveId },
    });
    expect(departed.status).toBe('DEPARTED');
    expect(departed.departedGateBy).toBe(setup.warden.id);
    expect(departed.actualDeparture).not.toBeNull();
    expect(
      await prisma.gatePassToken.findUniqueOrThrow({
        where: { tokenHash: hashGateQrPayload(rawToken) },
      }),
    ).toMatchObject({ revokedAt: expect.any(Date) });

    const oldTokenVerify = await verify(setup.wardenToken, credentials, rawToken);
    expect(oldTokenVerify.status).toBe(409);
    expect(json(oldTokenVerify).code).toBe('pass_superseded');

    // Second EXIT override is refused and audited.
    const secondExit = await override(setup.wardenToken, overrideBody(setup.leaveId, 'EXIT'));
    expect(secondExit.status).toBe(409);
    expect(json(secondExit).code).toBe('invalid_transition');

    // RETURN override sets actualReturn/returnedGateBy and late flags.
    const returnOccurred = new Date();
    const returned = await override(
      setup.wardenToken,
      overrideBody(setup.leaveId, 'RETURN', {
        occurredAt: returnOccurred.toISOString(),
        offlineFallback: true,
      }),
    );
    expect(returned.status).toBe(200);
    expect(json(returned)).toMatchObject({
      purpose: 'RETURN',
      lateReturn: false,
      lateReturnMinutes: null,
      offlineFallback: true,
    });
    const returnedRow = await prisma.leaveRequest.findUniqueOrThrow({
      where: { id: setup.leaveId },
    });
    expect(returnedRow.status).toBe('RETURNED');
    expect(returnedRow.returnedGateBy).toBe(setup.warden.id);
    expect(returnedRow.actualReturn?.toISOString()).toBe(returnOccurred.toISOString());
    expect(returnedRow.lateReturn).toBe(false);

    // Further transitions are refused.
    const again = await override(setup.wardenToken, overrideBody(setup.leaveId, 'RETURN'));
    expect(again.status).toBe(409);
    expect(json(again).code).toBe('invalid_transition');

    // RETURN from APPROVED and EXIT from SUBMITTED are refused.
    const fresh = await approvedLeave();
    const wrongReturn = await override(fresh.wardenToken, overrideBody(fresh.leaveId, 'RETURN'));
    expect(wrongReturn.status).toBe(409);
    expect(json(wrongReturn).code).toBe('invalid_transition');
    await prisma.leaveRequest.update({
      where: { id: fresh.leaveId },
      data: { status: 'SUBMITTED' },
    });
    const wrongExit = await override(fresh.wardenToken, overrideBody(fresh.leaveId, 'EXIT'));
    expect(wrongExit.status).toBe(409);
    expect(json(wrongExit).code).toBe('invalid_transition');
  });

  it('computes offline late-return from occurredAt rather than sync time', async () => {
    // Synced late (leave is OVERDUE now), but the offline return happened
    // before expectedReturn: must NOT be flagged late.
    const setup = await acceptExit();
    const expectedReturn = new Date(Date.now() - 2 * 60 * 60 * 1000);
    await prisma.leaveRequest.update({
      where: { id: setup.leaveId },
      data: { status: 'OVERDUE', expectedReturn },
    });
    const occurredBefore = new Date(expectedReturn.getTime() - 5 * 60 * 1000);
    const synced = await override(
      setup.wardenToken,
      overrideBody(setup.leaveId, 'RETURN', {
        offlineFallback: true,
        occurredAt: occurredBefore.toISOString(),
        clientEventId: 'offline-early-return',
      }),
    );
    expect(synced.status).toBe(200);
    expect(json(synced).lateReturn).toBe(false);
    expect(json(synced).lateReturnMinutes).toBeNull();
    expect(json(synced).offlineFallback).toBe(true);
    const row = await prisma.leaveRequest.findUniqueOrThrow({
      where: { id: setup.leaveId },
    });
    expect(row.status).toBe('RETURNED');
    expect(row.lateReturn).toBe(false);
    expect(row.lateReturnMinutes).toBeNull();
    expect(row.actualReturn?.toISOString()).toBe(occurredBefore.toISOString());
    const audit = await prisma.gateVerificationAudit.findFirstOrThrow({
      where: {
        leaveRequestId: setup.leaveId,
        result: 'ACCEPTED',
        method: 'MANUAL_OVERRIDE',
      },
    });
    expect(audit).toMatchObject({
      method: 'MANUAL_OVERRIDE',
      purpose: 'RETURN',
      lateReturn: false,
      offlineFallback: true,
    });
    expect(audit.occurredAt?.toISOString()).toBe(occurredBefore.toISOString());

    // Synced from a still-DEPARTED leave, but occurredAt is exactly 60s after
    // expectedReturn: late with whole-minute count = 1.
    const lateSetup = await acceptExit();
    const lateExpected = new Date(Date.now() - 30 * 60 * 1000);
    await prisma.leaveRequest.update({
      where: { id: lateSetup.leaveId },
      data: { status: 'DEPARTED', expectedReturn: lateExpected },
    });
    const lateOccurred = new Date(lateExpected.getTime() + 60_000);
    const late = await override(
      lateSetup.wardenToken,
      overrideBody(lateSetup.leaveId, 'RETURN', {
        offlineFallback: true,
        occurredAt: lateOccurred.toISOString(),
        clientEventId: 'offline-late-return',
      }),
    );
    expect(late.status).toBe(200);
    expect(json(late).lateReturn).toBe(true);
    expect(json(late).lateReturnMinutes).toBe(1);
    const lateRow = await prisma.leaveRequest.findUniqueOrThrow({
      where: { id: lateSetup.leaveId },
    });
    expect(lateRow.status).toBe('RETURNED');
    expect(lateRow.lateReturn).toBe(true);
    expect(lateRow.lateReturnMinutes).toBe(1);
  });

  it('replays accepted clientEventIds consistently, rejects conflicts and settles concurrent races once', async () => {
    const setup = await approvedLeave();
    const firstOccurred = new Date(Date.now() - 30_000).toISOString();
    const firstBody = overrideBody(setup.leaveId, 'EXIT', {
      offlineFallback: true,
      occurredAt: firstOccurred,
      clientEventId: 'event-1',
    });
    const first = await override(setup.wardenToken, firstBody);
    expect(first.status).toBe(200);
    expect(json(first)).toMatchObject({
      result: 'ACCEPTED',
      purpose: 'EXIT',
      lateReturn: false,
      lateReturnMinutes: null,
      offlineFallback: true,
    });
    const firstRow = await prisma.leaveRequest.findUniqueOrThrow({
      where: { id: setup.leaveId },
    });
    expect(firstRow.status).toBe('DEPARTED');
    expect(firstRow.actualDeparture?.toISOString()).toBe(firstOccurred);

    // Exact replay and replay with a toggled offlineFallback both return the
    // stored accepted result; no second audit row or second transition.
    const replay = await override(setup.wardenToken, firstBody);
    expect(replay.status).toBe(200);
    expect(json(replay).offlineFallback).toBe(true);
    expect(json(replay).purpose).toBe('EXIT');
    const replayToggled = await override(
      setup.wardenToken,
      { ...firstBody, offlineFallback: false },
    );
    expect(replayToggled.status).toBe(200);
    expect(json(replayToggled).offlineFallback).toBe(true);
    expect(json(replayToggled).purpose).toBe('EXIT');
    expect(json(replayToggled).lateReturnMinutes).toBeNull();

    const auditsAfterReplay = await auditRows(setup.leaveId);
    expect(auditsAfterReplay.filter((row) => row.result === 'ACCEPTED')).toHaveLength(1);
    const rowAfterReplay = await prisma.leaveRequest.findUniqueOrThrow({
      where: { id: setup.leaveId },
    });
    expect(rowAfterReplay.actualDeparture?.toISOString()).toBe(
      firstRow.actualDeparture?.toISOString(),
    );

    // Same clientEventId with a different direction, leave or warden conflicts.
    const conflictDirection = await override(
      setup.wardenToken,
      { ...firstBody, direction: 'RETURN' },
    );
    expect(conflictDirection.status).toBe(409);
    expect(json(conflictDirection).code).toBe('duplicate_client_event');
    const conflictLeave = await override(setup.wardenToken, {
      ...firstBody,
      leaveId: 'another-leave',
    });
    expect(conflictLeave.status).toBe(409);
    expect(json(conflictLeave).code).toBe('duplicate_client_event');

    const coWarden = await createWarden({ blockId: setup.tenancy.blockId });
    const conflictWarden = await override(tokenFor(coWarden, 'WARDEN'), firstBody);
    expect(conflictWarden.status).toBe(409);
    expect(json(conflictWarden).code).toBe('duplicate_client_event');

    // The denied duplicates did not steal the unique clientEventId from the
    // accepted row, and the leave is still only DEPARTED.
    expect(
      (await prisma.leaveRequest.findUniqueOrThrow({ where: { id: setup.leaveId } })).status,
    ).toBe('DEPARTED');
    expect(await prisma.gateVerificationAudit.count({ where: { clientEventId: 'event-1' } })).toBe(1);
    const duplicateDenials = (await auditRows(setup.leaveId)).filter(
      (row) => row.reason === 'duplicate_client_event',
    );
    expect(duplicateDenials.length).toBeGreaterThanOrEqual(2);
    expect(duplicateDenials.every((row) => row.clientEventId === null)).toBe(true);

    // Concurrent identical retries: all return 200 but only one transition
    // and one accepted audit row are recorded.
    const raceSetup = await approvedLeave();
    const raceBody = overrideBody(raceSetup.leaveId, 'EXIT', {
      offlineFallback: true,
      occurredAt: new Date().toISOString(),
      clientEventId: 'race-same-event',
    });
    const sameRace = await Promise.all(
      Array.from({ length: 5 }, () => override(raceSetup.wardenToken, raceBody)),
    );
    for (const response of sameRace) {
      expect(response.status).toBe(200);
      expect(json(response).result).toBe('ACCEPTED');
      expect(json(response).purpose).toBe('EXIT');
      expect(json(response).offlineFallback).toBe(true);
    }
    const raceAudits = await auditRows(raceSetup.leaveId);
    expect(raceAudits.filter((row) => row.result === 'ACCEPTED')).toHaveLength(1);
    expect(
      (await prisma.leaveRequest.findUniqueOrThrow({ where: { id: raceSetup.leaveId } })).status,
    ).toBe('DEPARTED');

    // Concurrent different offline events for the same leave: exactly one
    // wins and the other is a 409 invalid_transition audit.
    const diffSetup = await approvedLeave();
    const diffRace = await Promise.all([
      override(
        diffSetup.wardenToken,
        overrideBody(diffSetup.leaveId, 'EXIT', { clientEventId: 'race-a' }),
      ),
      override(
        diffSetup.wardenToken,
        overrideBody(diffSetup.leaveId, 'EXIT', { clientEventId: 'race-b' }),
      ),
    ]);
    expect(diffRace.map((response) => response.status).sort()).toEqual([200, 409]);
    const loser = diffRace.find((response) => response.status === 409)!;
    expect(json(loser).code).toBe('invalid_transition');
    const diffAudits = await auditRows(diffSetup.leaveId);
    expect(diffAudits.filter((row) => row.result === 'ACCEPTED')).toHaveLength(1);
    expect(
      diffAudits.some((row) => row.result === 'DENIED' && row.reason === 'invalid_transition'),
    ).toBe(true);
  });

  it('serializes concurrent QR verification with a manual override for the same leave', async () => {
    for (let round = 0; round < 3; round += 1) {
      const setup = await approvedLeave();
      const credentials = await enroll(setup.wardenToken);
      const token = await issueToken(setup.studentToken, setup.leaveId);
      const challenge = await freshChallenge(
        setup.wardenToken,
        credentials.deviceId,
      );

      const [qrResponse, overrideResponse] = await Promise.all([
        request(server.app)
          .post('/gate/verify')
          .set(auth(setup.wardenToken))
          .send(signedBody(token, credentials, challenge)),
        override(
          setup.wardenToken,
          overrideBody(setup.leaveId, 'EXIT', {
            occurredAt: new Date().toISOString(),
            clientEventId: `qr-vs-override-${round}`,
          }),
        ),
      ]);

      expect([qrResponse.status, overrideResponse.status].sort()).toEqual([
        200, 409,
      ]);
      if (qrResponse.status === 200) {
        expect(json(overrideResponse).code).toBe('invalid_transition');
      } else {
        expect(['pass_superseded', 'pass_already_used']).toContain(
          json(qrResponse).code,
        );
      }

      const row = await prisma.leaveRequest.findUniqueOrThrow({
        where: { id: setup.leaveId },
      });
      expect(row.status).toBe('DEPARTED');
      expect(row.actualDeparture).not.toBeNull();
      const accepted = (await auditRows(setup.leaveId)).filter(
        (audit) => audit.result === 'ACCEPTED',
      );
      expect(accepted).toHaveLength(1);
      expect(['QR', 'MANUAL_OVERRIDE']).toContain(accepted[0].method);
    }
  });

  it('keeps a denied clientEventId from later being applied as a different action', async () => {
    const setup = await approvedLeave();
    const denied = await override(
      setup.wardenToken,
      overrideBody(setup.leaveId, 'RETURN', { clientEventId: 'burned-event' }),
    );
    expect(denied.status).toBe(409);
    expect(json(denied).code).toBe('invalid_transition');
    const stored = await prisma.gateVerificationAudit.findUniqueOrThrow({
      where: { clientEventId: 'burned-event' },
    });
    expect(stored.result).toBe('DENIED');

    // Even after the leave reaches a state where RETURN would be legal, the
    // same clientEventId is rejected instead of silently applying.
    await prisma.leaveRequest.update({
      where: { id: setup.leaveId },
      data: { status: 'DEPARTED', actualDeparture: new Date() },
    });
    const retry = await override(
      setup.wardenToken,
      overrideBody(setup.leaveId, 'RETURN', { clientEventId: 'burned-event' }),
    );
    expect(retry.status).toBe(409);
    expect(json(retry).code).toBe('duplicate_client_event');
    expect(
      (await prisma.leaveRequest.findUniqueOrThrow({ where: { id: setup.leaveId } })).status,
    ).toBe('DEPARTED');
  });
});
