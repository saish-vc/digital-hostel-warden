/**
 * Measured acceptance checks for the QR gate-pass targets in
 * docs/QR_GATE_PASS.md §7:
 *
 *   - invalid / replayed / expired accepts: 0
 *   - legitimate first-scan success: >= 99%
 *   - completion with manual-override fallback: >= 99.9%
 *   - verify API latency p95: <= 300 ms (local in-process server + real
 *     Postgres/Redis; field latency and availability still require the
 *     shadow pilot)
 *
 * The suite logs a one-line summary per measured run so repeated runs can be
 * compared. It is deliberately small enough for normal `npm test` runs.
 */
import { performance } from 'node:perf_hooks';
import request from 'supertest';
import { afterAll, beforeAll, beforeEach, describe, expect, it } from 'vitest';
import { prisma } from '../src/config/prisma';
import { signGateChallenge } from '../src/config/gate';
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

interface Setup {
  tenancy: { organizationId: string; campusId: string; blockId: string };
  student: ReturnType<typeof createStudent>;
  warden: ReturnType<typeof createWarden>;
  studentToken: string;
  wardenToken: string;
}

let setup: Setup;

function auth(token: string) {
  return { Authorization: bearer(token) };
}

function json(res: request.Response) {
  return res.body as Record<string, unknown>;
}

function leavePayload() {
  const departure = new Date(Date.now() + 10 * 60 * 1000);
  const expectedReturn = new Date(departure.getTime() + 4 * 60 * 60 * 1000);
  return {
    type: 'DAY_OUTING',
    reason: 'Family function at home',
    destination: 'Pune',
    departureTime: departure.toISOString(),
    expectedReturn: expectedReturn.toISOString(),
  };
}

async function createApprovedLeave(
  studentToken = setup.studentToken,
  wardenToken = setup.wardenToken,
): Promise<string> {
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
  return leaveId;
}

interface Credentials {
  deviceId: string;
  deviceSecret: string;
}

async function enroll(wardenToken = setup.wardenToken): Promise<Credentials> {
  const response = await request(server.app)
    .post('/gate/devices')
    .set(auth(wardenToken))
    .send({ label: 'Measurement tablet' });
  expect(response.status).toBe(201);
  return json(response) as unknown as Credentials;
}

async function issueToken(
  studentToken: string,
  leaveId: string,
): Promise<{ token: string; purpose: string }> {
  const response = await request(server.app)
    .get(`/leaves/${leaveId}/pass`)
    .set(auth(studentToken));
  expect(response.status).toBe(200);
  return {
    token: json(response).passToken as string,
    purpose: String(json(response).purpose),
  };
}

async function freshChallenge(
  wardenToken: string,
  deviceId: string,
): Promise<{ challengeId: string; nonce: string }> {
  const response = await request(server.app)
    .post('/gate/challenge')
    .set(auth(wardenToken))
    .send({ deviceId });
  expect(response.status).toBe(201);
  return json(response) as unknown as { challengeId: string; nonce: string };
}

function signedBody(
  token: string,
  credentials: Credentials,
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

async function timedVerify(
  wardenToken: string,
  body: Record<string, unknown>,
): Promise<{ response: request.Response; ms: number }> {
  const started = performance.now();
  const response = await request(server.app)
    .post('/gate/verify')
    .set(auth(wardenToken))
    .send(body);
  return { response, ms: performance.now() - started };
}

async function scan(
  wardenToken: string,
  credentials: Credentials,
  token: string,
  overrides: Record<string, unknown> = {},
  challenge?: { challengeId: string; nonce: string },
) {
  const issued = challenge ?? (await freshChallenge(wardenToken, credentials.deviceId));
  return timedVerify(wardenToken, signedBody(token, credentials, issued, overrides));
}

function p95(values: number[]): number {
  const sorted = [...values].sort((a, b) => a - b);
  return sorted[Math.ceil(sorted.length * 0.95) - 1] ?? 0;
}

async function leaveStatus(leaveId: string): Promise<string> {
  return (
    await prisma.leaveRequest.findUniqueOrThrow({ where: { id: leaveId } })
  ).status;
}

beforeAll(async () => {
  await resetDatabaseOnly();
  server = await startTestServer();

  const tenancy = await createCampusBlock('Measurement campus');
  const student = await createStudent({ blockId: tenancy.blockId });
  const warden = await createWarden({ blockId: tenancy.blockId });
  setup = {
    tenancy,
    student,
    warden,
    studentToken: tokenFor(student, 'STUDENT'),
    wardenToken: tokenFor(warden, 'WARDEN'),
  };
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

describe('QR gate-pass measured targets', () => {
  it('meets legitimate first-scan success and verify p95 latency targets', async () => {
    const credentials = await enroll();
    const rounds = 30;
    const latencies: number[] = [];
    let firstScanAttempts = 0;
    let firstScanSuccesses = 0;
    let serverErrors = 0;

    for (let round = 0; round < rounds; round += 1) {
      const leaveId = await createApprovedLeave();

      // EXIT: issue a fresh rotating pass, challenge, sign, verify once.
      const exitPass = await issueToken(setup.studentToken, leaveId);
      expect(exitPass.purpose).toBe('EXIT');
      const exitChallenge = await freshChallenge(
        setup.wardenToken,
        credentials.deviceId,
      );
      firstScanAttempts += 1;
      const exitScan = await scan(
        setup.wardenToken,
        credentials,
        exitPass.token,
        {},
        exitChallenge,
      );
      latencies.push(exitScan.ms);
      if (exitScan.response.status >= 500) serverErrors += 1;
      if (exitScan.response.status === 200 && json(exitScan.response).purpose === 'EXIT') {
        firstScanSuccesses += 1;
      }
      expect(exitScan.response.status).toBe(200);
      expect(json(exitScan.response).purpose).toBe('EXIT');

      // RETURN: same device, fresh return pass and challenge.
      const returnPass = await issueToken(setup.studentToken, leaveId);
      expect(returnPass.purpose).toBe('RETURN');
      const returnChallenge = await freshChallenge(
        setup.wardenToken,
        credentials.deviceId,
      );
      firstScanAttempts += 1;
      const returnScan = await scan(
        setup.wardenToken,
        credentials,
        returnPass.token,
        {},
        returnChallenge,
      );
      latencies.push(returnScan.ms);
      if (returnScan.response.status >= 500) serverErrors += 1;
      if (
        returnScan.response.status === 200 &&
        json(returnScan.response).purpose === 'RETURN'
      ) {
        firstScanSuccesses += 1;
      }
      expect(returnScan.response.status).toBe(200);
      expect(json(returnScan.response).purpose).toBe('RETURN');
      expect(json(returnScan.response).lateReturn).toBe(false);
      expect(await leaveStatus(leaveId)).toBe('RETURNED');
    }

    const successRate = firstScanSuccesses / firstScanAttempts;
    const p95Ms = p95(latencies);
    console.log(
      `[gate-accuracy] legitimate: ${firstScanSuccesses}/${firstScanAttempts} first-scan success ` +
        `(${(successRate * 100).toFixed(2)}%), verify p95=${p95Ms.toFixed(1)}ms ` +
        `(min=${Math.min(...latencies).toFixed(1)}ms, max=${Math.max(...latencies).toFixed(1)}ms, ` +
        `n=${latencies.length}, 5xx=${serverErrors})`,
    );

    expect(serverErrors).toBe(0);
    expect(successRate).toBeGreaterThanOrEqual(0.99);
    // Target is <= 300ms; cap includes local test-runner jitter headroom.
    expect(p95Ms).toBeLessThanOrEqual(300);
  }, 120_000);

  it('accepts zero forged, replayed, expired, superseded, foreign or cross-campus scans', async () => {
    const credentials = await enroll();
    let attempts = 0;
    let accepted = 0;

    const expectRejected = async (label: string, response: request.Response) => {
      attempts += 1;
      if (response.status === 200) {
        accepted += 1;
        throw new Error(`Unauthorized scan accepted: ${label}`);
      }
      expect(response.status, label).toBeGreaterThanOrEqual(400);
    };

    // 1. Forged opaque token (valid shape, never issued).
    {
      const leaveId = await createApprovedLeave();
      await issueToken(setup.studentToken, leaveId);
      const forged = `hgpass://v1/${'A'.repeat(43)}`;
      const res = await scan(setup.wardenToken, credentials, forged);
      await expectRejected('forged token', res.response);
      expect(await leaveStatus(leaveId)).toBe('APPROVED');
    }

    // 2. Tampered issued token (last character changed).
    {
      const leaveId = await createApprovedLeave();
      const { token } = await issueToken(setup.studentToken, leaveId);
      const last = token.at(-1) === 'A' ? 'B' : 'A';
      const tampered = `${token.slice(0, -1)}${last}`;
      const res = await scan(setup.wardenToken, credentials, tampered);
      await expectRejected('tampered token', res.response);
      expect(await leaveStatus(leaveId)).toBe('APPROVED');
    }

    // 3. Superseded rotating token (older pass after a refresh).
    {
      const leaveId = await createApprovedLeave();
      const older = await issueToken(setup.studentToken, leaveId);
      const newer = await issueToken(setup.studentToken, leaveId);
      expect(older.token).not.toBe(newer.token);
      const res = await scan(setup.wardenToken, credentials, older.token);
      await expectRejected('superseded token', res.response);
      expect(json(res.response).code).toBe('pass_superseded');
      expect(await leaveStatus(leaveId)).toBe('APPROVED');
    }

    // 4. Expired rotating token.
    {
      const leaveId = await createApprovedLeave();
      const { token } = await issueToken(setup.studentToken, leaveId);
      await prisma.gatePassToken.updateMany({
        where: { leaveRequestId: leaveId },
        data: { expiresAt: new Date(Date.now() - 5_000) },
      });
      const res = await scan(setup.wardenToken, credentials, token);
      await expectRejected('expired token', res.response);
      expect(json(res.response).code).toBe('pass_expired');
      expect(await leaveStatus(leaveId)).toBe('APPROVED');
    }

    // 5. Replayed token + replayed challenge after a legitimate exit.
    {
      const leaveId = await createApprovedLeave();
      const { token } = await issueToken(setup.studentToken, leaveId);
      const challenge = await freshChallenge(
        setup.wardenToken,
        credentials.deviceId,
      );
      const first = await scan(
        setup.wardenToken,
        credentials,
        token,
        {},
        challenge,
      );
      expect(first.response.status).toBe(200);
      expect(await leaveStatus(leaveId)).toBe('DEPARTED');

      // Same token, fresh challenge.
      const replayToken = await scan(setup.wardenToken, credentials, token);
      await expectRejected('replayed token', replayToken.response);

      // Same token + same challenge (raw request replay).
      const replayChallenge = await scan(
        setup.wardenToken,
        credentials,
        token,
        {},
        challenge,
      );
      await expectRejected('replayed challenge', replayChallenge.response);
      expect(await leaveStatus(leaveId)).toBe('DEPARTED');
    }

    // 6. Signature computed for a different token.
    {
      const leaveId = await createApprovedLeave();
      const tokenA = await issueToken(setup.studentToken, leaveId);
      const tokenB = await issueToken(setup.studentToken, leaveId);
      const challenge = await freshChallenge(
        setup.wardenToken,
        credentials.deviceId,
      );
      const body = signedBody(tokenA.token, credentials, challenge);
      const res = await timedVerify(setup.wardenToken, {
        ...body,
        token: tokenB.token,
      });
      await expectRejected('signature bound to another token', res.response);
      expect(await leaveStatus(leaveId)).toBe('APPROVED');
    }

    // 7. Missing identity verification.
    {
      const leaveId = await createApprovedLeave();
      const { token } = await issueToken(setup.studentToken, leaveId);
      const res = await scan(setup.wardenToken, credentials, token, {
        identityVerified: false,
      });
      await expectRejected('identity not verified', res.response);
      expect(await leaveStatus(leaveId)).toBe('APPROVED');
    }

    // 8. Foreign / non-existent device id.
    {
      const leaveId = await createApprovedLeave();
      const { token } = await issueToken(setup.studentToken, leaveId);
      const challenge = await freshChallenge(
        setup.wardenToken,
        credentials.deviceId,
      );
      const res = await timedVerify(setup.wardenToken, {
        ...signedBody(token, credentials, challenge),
        deviceId: 'foreign-device-id',
      });
      await expectRejected('foreign device', res.response);
      expect(await leaveStatus(leaveId)).toBe('APPROVED');
    }

    // 9. Cross-campus student pass presented to this campus' device.
    {
      const campusB = await createCampusBlock('Measurement other campus');
      const studentB = await createStudent({ blockId: campusB.blockId });
      const studentBToken = tokenFor(studentB, 'STUDENT');
      const leaveId = await createApprovedLeave(
        studentBToken,
        setup.wardenToken,
      );
      const { token } = await issueToken(studentBToken, leaveId);
      const res = await scan(setup.wardenToken, credentials, token);
      await expectRejected('cross-campus pass', res.response);
      expect(json(res.response).code).toBe('campus_mismatch');
      expect(await leaveStatus(leaveId)).toBe('APPROVED');
    }

    // 10. Legacy static gate-pass code.
    {
      const leaveId = await createApprovedLeave();
      const res = await scan(setup.wardenToken, credentials, 'HG-482913');
      await expectRejected('legacy static code', res.response);
      expect(await leaveStatus(leaveId)).toBe('APPROVED');
    }

    // 11. RETURN token for an APPROVED (not yet departed) leave.
    {
      const leaveId = await createApprovedLeave();
      await issueToken(setup.studentToken, leaveId); // EXIT pass
      await prisma.leaveRequest.update({
        where: { id: leaveId },
        data: { status: 'DEPARTED', actualDeparture: new Date() },
      });
      const returnPass = await issueToken(setup.studentToken, leaveId);
      expect(returnPass.purpose).toBe('RETURN');
      await prisma.leaveRequest.update({
        where: { id: leaveId },
        data: { status: 'APPROVED' },
      });
      const res = await scan(setup.wardenToken, credentials, returnPass.token);
      await expectRejected('RETURN token on APPROVED leave', res.response);
      expect(await leaveStatus(leaveId)).toBe('APPROVED');
    }

    // 12. Revoked device cannot even obtain a challenge.
    {
      const leaveId = await createApprovedLeave();
      const temp = await enroll();
      await request(server.app)
        .delete(`/gate/devices/${temp.deviceId}`)
        .set(auth(setup.wardenToken))
        .expect(200);
      const res = await request(server.app)
        .post('/gate/challenge')
        .set(auth(setup.wardenToken))
        .send({ deviceId: temp.deviceId });
      attempts += 1;
      if (res.status === 200) accepted += 1;
      expect(res.status).toBe(403);
      expect(json(res).code).toBe('device_revoked');
      expect(await leaveStatus(leaveId)).toBe('APPROVED');
    }

    console.log(
      `[gate-accuracy] unauthorized: ${accepted}/${attempts} accepted ` +
        `(${((accepted / attempts) * 100).toFixed(2)}%)`,
    );
    expect(accepted).toBe(0);
  }, 120_000);

  it('completes every offline manual-override fallback, including idempotent replays', async () => {
    const rounds = 20;
    let completed = 0;
    const started = performance.now();

    for (let round = 0; round < rounds; round += 1) {
      const leaveId = await createApprovedLeave();
      const occurredAt = new Date().toISOString();

      const exitBody = {
        leaveId,
        direction: 'EXIT',
        reason: 'Offline outage: QR unavailable, physical ID checked',
        identityVerified: true,
        offlineFallback: true,
        occurredAt,
        clientEventId: `measure-offline-exit-${round}`,
      };
      const exitFirst = await request(server.app)
        .post('/gate/override')
        .set(auth(setup.wardenToken))
        .send(exitBody);
      expect(exitFirst.status).toBe(200);
      expect(json(exitFirst).purpose).toBe('EXIT');

      // Simulate a response lost after server commit: the queued event is
      // replayed on reconnect and must be accepted idempotently exactly once.
      const exitReplay = await request(server.app)
        .post('/gate/override')
        .set(auth(setup.wardenToken))
        .send(exitBody);
      expect(exitReplay.status).toBe(200);
      expect(json(exitReplay).purpose).toBe('EXIT');
      expect(await leaveStatus(leaveId)).toBe('DEPARTED');

      const returnBody = {
        leaveId,
        direction: 'RETURN',
        reason: 'Offline outage: return recorded locally and synced',
        identityVerified: true,
        offlineFallback: true,
        occurredAt: new Date().toISOString(),
        clientEventId: `measure-offline-return-${round}`,
      };
      const returnFirst = await request(server.app)
        .post('/gate/override')
        .set(auth(setup.wardenToken))
        .send(returnBody);
      expect(returnFirst.status).toBe(200);
      expect(json(returnFirst).purpose).toBe('RETURN');

      const returnReplay = await request(server.app)
        .post('/gate/override')
        .set(auth(setup.wardenToken))
        .send(returnBody);
      expect(returnReplay.status).toBe(200);
      expect(json(returnReplay).purpose).toBe('RETURN');

      if ((await leaveStatus(leaveId)) === 'RETURNED') {
        completed += 1;
      }

      const acceptedAudits = await prisma.gateVerificationAudit.count({
        where: {
          leaveRequestId: leaveId,
          result: 'ACCEPTED',
          method: 'MANUAL_OVERRIDE',
        },
      });
      expect(acceptedAudits, `round ${round} accepted audit rows`).toBe(2);
    }

    const completionRate = completed / rounds;
    console.log(
      `[gate-accuracy] offline fallback: ${completed}/${rounds} completed ` +
        `(${(completionRate * 100).toFixed(2)}%) in ${(performance.now() - started).toFixed(0)}ms`,
    );
    expect(completionRate).toBeGreaterThanOrEqual(0.999);
  }, 120_000);
});
