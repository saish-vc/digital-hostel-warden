/**
 * QR gate-pass security contract.
 *
 * Every accept in this suite comes from a fresh rotating hgpass://v1/ token,
 * a single-use HMAC challenge, an active campus-bound device and an explicit
 * identity check. Static HG-XXXXXX codes are retired.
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

async function approvedLeave(options: { sameCampus?: boolean } = {}) {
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

async function enroll(wardenToken: string, label = 'Main gate tablet') {
  const response = await request(server.app)
    .post('/gate/devices')
    .set(auth(wardenToken))
    .send({ label });
  expect(response.status).toBe(201);
  return json(response) as {
    deviceId: string;
    deviceSecret: string;
    campusId: string;
  };
}

async function issuePass(studentToken: string, leaveId: string) {
  const response = await request(server.app)
    .get(`/leaves/${leaveId}/pass`)
    .set(auth(studentToken));
  return response;
}

async function freshChallenge(wardenToken: string, deviceId: string) {
  const response = await request(server.app)
    .post('/gate/challenge')
    .set(auth(wardenToken))
    .send({ deviceId });
  expect(response.status).toBe(201);
  return json(response) as { challengeId: string; nonce: string; expiresAt: string };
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
  const pass = await issuePass(setup.studentToken, setup.leaveId);
  expect(pass.status).toBe(200);
  const body = signedBody(
    json(pass).passToken as string,
    credentials,
    await freshChallenge(setup.wardenToken, credentials.deviceId),
  );
  const verified = await request(server.app)
    .post('/gate/verify')
    .set(auth(setup.wardenToken))
    .send(body);
  expect(verified.status).toBe(200);
  return { ...setup, credentials };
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

describe('rotating pass issuance', () => {
  it('issues an opaque hgpass token, stores only its hash, and rotates on every read', async () => {
    const setup = await approvedLeave();

    const first = await issuePass(setup.studentToken, setup.leaveId);
    expect(first.status).toBe(200);
    expect(first.headers['cache-control']).toContain('no-store');
    const firstBody = json(first);
    const token1 = firstBody.passToken as string;
    expect(token1).toMatch(/^hgpass:\/\/v1\/[A-Za-z0-9_-]{43}$/);
    expect(firstBody.purpose).toBe('EXIT');
    expect(firstBody.gatePassCode).toBeNull();
    expect(firstBody.gatePassQr).toBeNull();
    expect(firstBody.ttlSeconds).toBeGreaterThanOrEqual(45);
    expect(firstBody.ttlSeconds).toBeLessThanOrEqual(60);
    expect(firstBody.rotateAfterSeconds).toBeGreaterThanOrEqual(10);
    expect(firstBody.rotateAfterSeconds).toBeLessThanOrEqual(20);

    const stored = await prisma.gatePassToken.findMany({
      where: { leaveRequestId: setup.leaveId },
    });
    expect(stored).toHaveLength(1);
    expect(stored[0].tokenHash).toBe(hashGateQrPayload(token1));
    expect(stored[0].tokenHash).not.toContain(token1);

    const second = await issuePass(setup.studentToken, setup.leaveId);
    const token2 = json(second).passToken as string;
    expect(token2).not.toBe(token1);

    const rows = await prisma.gatePassToken.findMany({
      where: { leaveRequestId: setup.leaveId },
      orderBy: { createdAt: 'asc' },
    });
    expect(rows).toHaveLength(2);
    expect(rows.filter((row) => row.revokedAt === null)).toHaveLength(1);
    expect(rows[0].revokedAt).not.toBeNull();
  });

  it('forbids another student, a warden and closed leaves from reading a pass', async () => {
    const setup = await approvedLeave();
    const intruder = await createStudent({ blockId: setup.tenancy.blockId });

    const other = await issuePass(tokenFor(intruder, 'STUDENT'), setup.leaveId);
    expect(other.status).toBe(403);

    const byWarden = await issuePass(setup.wardenToken, setup.leaveId);
    expect(byWarden.status).toBe(403);

    const unknown = await issuePass(setup.studentToken, '00000000-0000-0000-0000-000000000000');
    expect(unknown.status).toBe(404);

    const submitted = await request(server.app)
      .post('/leaves')
      .set(auth(setup.studentToken))
      .send(leavePayload());
    const closed = await issuePass(setup.studentToken, json(submitted).id as string);
    expect(closed.status).toBe(409);
    expect(json(closed).code).toBe('pass_closed');
  });

  it('retires legacy static pass endpoints (410) and never accepts static codes', async () => {
    const setup = await approvedLeave();
    await prisma.leaveRequest.update({
      where: { id: setup.leaveId },
      data: { gatePassCode: 'HG-ABC123' },
    });

    const legacy = await request(server.app)
      .post(`/leaves/${setup.leaveId}/gate-departure`)
      .set(auth(setup.wardenToken))
      .send({ gatePassCode: 'HG-ABC123' });
    expect(legacy.status).toBe(410);
    expect(json(legacy).code).toBe('qr_verification_required');

    const stored = await prisma.leaveRequest.findUniqueOrThrow({
      where: { id: setup.leaveId },
    });
    expect(stored.status).toBe('APPROVED');
  });
});

describe('QR verification', () => {
  it('accepts a valid exit, stamps the warden and writes an audit row', async () => {
    const setup = await approvedLeave();
    const credentials = await enroll(setup.wardenToken);
    const pass = await issuePass(setup.studentToken, setup.leaveId);
    const token = json(pass).passToken as string;

    const verified = await verify(setup.wardenToken, credentials, token);
    expect(verified.status).toBe(200);
    expect(json(verified).result).toBe('ACCEPTED');
    expect(json(verified).purpose).toBe('EXIT');

    const updated = await prisma.leaveRequest.findUniqueOrThrow({
      where: { id: setup.leaveId },
    });
    expect(updated.status).toBe('DEPARTED');
    expect(updated.actualDeparture).not.toBeNull();
    expect(updated.departedGateBy).toBe(setup.warden.id);

    const audits = await prisma.gateVerificationAudit.findMany({
      where: { leaveRequestId: setup.leaveId },
    });
    expect(audits).toHaveLength(1);
    expect(audits[0]).toMatchObject({
      result: 'ACCEPTED',
      method: 'QR',
      purpose: 'EXIT',
      wardenId: setup.warden.id,
      identityVerified: true,
    });
  });

  it('requires explicit physical ID/photo confirmation', async () => {
    const setup = await approvedLeave();
    const credentials = await enroll(setup.wardenToken);
    const token = json(await issuePass(setup.studentToken, setup.leaveId))
      .passToken as string;

    const response = await verify(setup.wardenToken, credentials, token, {
      identityVerified: false,
    });
    expect(response.status).toBe(400);
    expect(json(response).code).toBe('identity_verification_required');

    const stored = await prisma.leaveRequest.findUniqueOrThrow({
      where: { id: setup.leaveId },
    });
    expect(stored.status).toBe('APPROVED');
  });

  it('rejects replayed tokens and replayed challenges', async () => {
    const { wardenToken, studentToken, leaveId, credentials } = await acceptExit();
    expect(
      (await prisma.leaveRequest.findUniqueOrThrow({ where: { id: leaveId } })).status,
    ).toBe('DEPARTED');

    const nextPass = json(await issuePass(studentToken, leaveId)).passToken as string;
    const challenge = await freshChallenge(wardenToken, credentials.deviceId);
    const firstReturn = await request(server.app)
      .post('/gate/verify')
      .set(auth(wardenToken))
      .send(signedBody(nextPass, credentials, challenge));
    expect(firstReturn.status).toBe(200);
    expect(json(firstReturn).purpose).toBe('RETURN');

    // Replaying the same token with a brand-new challenge fails.
    const replayToken = await verify(wardenToken, credentials, nextPass);
    expect(replayToken.status).toBe(409);
    expect(json(replayToken).code).toBe('pass_already_used');

    // Replaying the consumed challenge with a new pass fails before accepting.
    const another = await approvedLeave();
    const anotherCreds = await enroll(another.wardenToken);
    const anotherToken = json(await issuePass(another.studentToken, another.leaveId))
      .passToken as string;
    const stale = await freshChallenge(another.wardenToken, anotherCreds.deviceId);
    const ok = await request(server.app)
      .post('/gate/verify')
      .set(auth(another.wardenToken))
      .send(signedBody(anotherToken, anotherCreds, stale));
    expect(ok.status).toBe(200);
    const replayChallenge = await request(server.app)
      .post('/gate/verify')
      .set(auth(another.wardenToken))
      .send(signedBody(anotherToken, anotherCreds, stale));
    expect(replayChallenge.status).toBe(409);
    expect(json(replayChallenge).code).toBe('challenge_used');
  });

  it('rejects forged, malformed, superseded and expired passes', async () => {
    const setup = await approvedLeave();
    const credentials = await enroll(setup.wardenToken);

    const malformed = await verify(setup.wardenToken, credentials, 'HG-ABC123');
    expect(malformed.status).toBe(400);
    expect(json(malformed).code).toBe('invalid_pass');

    const forged = `hgpass://v1/${'A'.repeat(43)}`;
    const notFound = await verify(setup.wardenToken, credentials, forged);
    expect(notFound.status).toBe(400);
    expect(json(notFound).code).toBe('invalid_pass');

    const pass1 = json(await issuePass(setup.studentToken, setup.leaveId))
      .passToken as string;
    const pass2 = json(await issuePass(setup.studentToken, setup.leaveId))
      .passToken as string;
    const superseded = await verify(setup.wardenToken, credentials, pass1);
    expect(superseded.status).toBe(409);
    expect(json(superseded).code).toBe('pass_superseded');

    const challenge = await freshChallenge(setup.wardenToken, credentials.deviceId);
    const badSignature = await request(server.app)
      .post('/gate/verify')
      .set(auth(setup.wardenToken))
      .send(
        signedBody(pass2, credentials, challenge, {
          signature: '0'.repeat(64),
        }),
      );
    expect(badSignature.status).toBe(401);
    expect(json(badSignature).code).toBe('invalid_device_signature');

    await prisma.gatePassToken.updateMany({
      where: { tokenHash: hashGateQrPayload(pass2) },
      data: { expiresAt: new Date(Date.now() - 1000) },
    });
    const expired = await verify(setup.wardenToken, credentials, pass2);
    expect(expired.status).toBe(410);
    expect(json(expired).code).toBe('pass_expired');
    expect(
      (await prisma.leaveRequest.findUniqueOrThrow({ where: { id: setup.leaveId } })).status,
    ).toBe('APPROVED');
  });

  it('enforces the configured exit window on issuance and verification', async () => {
    const setup = await approvedLeave();
    const credentials = await enroll(setup.wardenToken);
    const farFuture = new Date(Date.now() + 3 * 60 * 60 * 1000);
    await prisma.leaveRequest.update({
      where: { id: setup.leaveId },
      data: {
        departureTime: farFuture,
        expectedReturn: new Date(farFuture.getTime() + 2 * 60 * 60 * 1000),
      },
    });

    // Issuance refuses to mint an EXIT pass outside the window.
    const closed = await issuePass(setup.studentToken, setup.leaveId);
    expect(closed.status).toBe(409);
    expect(json(closed).code).toBe('pass_closed');

    // A token minted inside the window is still refused if the leave's
    // departure is moved outside the window before the scan.
    await prisma.leaveRequest.update({
      where: { id: setup.leaveId },
      data: {
        departureTime: new Date(Date.now() + 30 * 60 * 1000),
        expectedReturn: new Date(Date.now() + 4 * 60 * 60 * 1000),
      },
    });
    const token = json(await issuePass(setup.studentToken, setup.leaveId))
      .passToken as string;
    await prisma.leaveRequest.update({
      where: { id: setup.leaveId },
      data: {
        departureTime: farFuture,
        expectedReturn: new Date(farFuture.getTime() + 2 * 60 * 60 * 1000),
      },
    });

    const response = await verify(setup.wardenToken, credentials, token);
    expect(response.status).toBe(409);
    expect(json(response).code).toBe('outside_exit_window');
  });

  it('returns from DEPARTED and OVERDUE, flagging late returns', async () => {
    const { wardenToken, studentToken, leaveId, credentials } = await acceptExit();
    const expectedReturn = new Date(Date.now() - 90 * 60 * 1000);
    await prisma.leaveRequest.update({
      where: { id: leaveId },
      data: { status: 'OVERDUE', expectedReturn },
    });

    const issuedReturn = await issuePass(studentToken, leaveId);
    expect(json(issuedReturn).purpose).toBe('RETURN');
    const activeReturnToken = json(issuedReturn).passToken as string;

    const returned = await verify(wardenToken, credentials, activeReturnToken);
    expect(returned.status).toBe(200);
    expect(json(returned).purpose).toBe('RETURN');
    expect(json(returned).lateReturn).toBe(true);

    const updated = await prisma.leaveRequest.findUniqueOrThrow({ where: { id: leaveId } });
    expect(updated.status).toBe('RETURNED');
    expect(updated.lateReturn).toBe(true);
    expect(updated.lateReturnMinutes).toBeGreaterThanOrEqual(90);
    expect(updated.returnedGateBy).not.toBeNull();

    const audit = await prisma.gateVerificationAudit.findFirstOrThrow({
      where: { leaveRequestId: leaveId, result: 'ACCEPTED', purpose: 'RETURN' },
    });
    expect(audit.lateReturn).toBe(true);
  });

  it('rejects a RETURN token when the leave is still APPROVED', async () => {
    const setup = await approvedLeave();
    const credentials = await enroll(setup.wardenToken);
    const pass = json(await issuePass(setup.studentToken, setup.leaveId))
      .passToken as string;
    const opaque = pass.slice('hgpass://v1/'.length);
    await prisma.gatePassToken.update({
      where: { tokenHash: hashGateQrPayload(pass) },
      data: { purpose: 'RETURN', tokenHash: hashGateQrPayload(`hgpass://v1/${opaque}`) },
    });

    const response = await verify(setup.wardenToken, credentials, pass);
    expect(response.status).toBe(409);
    expect(json(response).code).toBe('invalid_transition');
  });

  it('consumes a token atomically under concurrent verification', async () => {
    const setup = await approvedLeave();
    const credentials = await enroll(setup.wardenToken);
    const token = json(await issuePass(setup.studentToken, setup.leaveId))
      .passToken as string;
    const challengeA = await freshChallenge(setup.wardenToken, credentials.deviceId);
    const challengeB = await freshChallenge(setup.wardenToken, credentials.deviceId);

    const [a, b] = await Promise.all([
      request(server.app)
        .post('/gate/verify')
        .set(auth(setup.wardenToken))
        .send(signedBody(token, credentials, challengeA)),
      request(server.app)
        .post('/gate/verify')
        .set(auth(setup.wardenToken))
        .send(signedBody(token, credentials, challengeB)),
    ]);
    expect([a.status, b.status].sort()).toEqual([200, 409]);

    const stored = await prisma.leaveRequest.findUniqueOrThrow({
      where: { id: setup.leaveId },
    });
    expect(stored.status).toBe('DEPARTED');
    expect(
      await prisma.gateVerificationAudit.count({
        where: { leaveRequestId: setup.leaveId, result: 'ACCEPTED' },
      }),
    ).toBe(1);
  });
});

describe('device, role and campus isolation', () => {
  it('requires a warden and an enrolled device owned by that warden', async () => {
    const setup = await approvedLeave();
    const credentials = await enroll(setup.wardenToken);
    const token = json(await issuePass(setup.studentToken, setup.leaveId))
      .passToken as string;

    const asStudent = await request(server.app)
      .post('/gate/challenge')
      .set(auth(setup.studentToken))
      .send({ deviceId: credentials.deviceId });
    expect(asStudent.status).toBe(403);

    const coWarden = await createWarden({ blockId: setup.tenancy.blockId });
    const otherWardenChallenge = await request(server.app)
      .post('/gate/challenge')
      .set(auth(tokenFor(coWarden, 'WARDEN')))
      .send({ deviceId: credentials.deviceId });
    expect(otherWardenChallenge.status).toBe(403);
    expect(json(otherWardenChallenge).code).toBe('device_not_enrolled');

    // Mint a challenge before revocation; using it afterwards must fail at the
    // device check rather than accepting a movement from a revoked terminal.
    const preRevokeChallenge = await freshChallenge(
      setup.wardenToken,
      credentials.deviceId,
    );
    await request(server.app)
      .delete(`/gate/devices/${credentials.deviceId}`)
      .set(auth(setup.wardenToken))
      .expect(200);

    const challengeAfterRevoke = await request(server.app)
      .post('/gate/challenge')
      .set(auth(setup.wardenToken))
      .send({ deviceId: credentials.deviceId });
    expect(challengeAfterRevoke.status).toBe(403);
    expect(json(challengeAfterRevoke).code).toBe('device_revoked');

    const revoked = await request(server.app)
      .post('/gate/verify')
      .set(auth(setup.wardenToken))
      .send(signedBody(token, credentials, preRevokeChallenge));
    expect(revoked.status).toBe(403);
    expect(json(revoked).code).toBe('device_revoked');
  });

  it('refuses enrollment without a campus block and rejects cross-campus passes', async () => {
    const unassigned = await createWarden();
    const refused = await request(server.app)
      .post('/gate/devices')
      .set(auth(tokenFor(unassigned, 'WARDEN')))
      .send({ label: 'No campus' });
    expect(refused.status).toBe(409);
    expect(json(refused).code).toBe('campus_assignment_required');

    const campusA = await createCampusBlock('Campus A');
    const campusB = await createCampusBlock('Campus B');
    const wardenA = await createWarden({ blockId: campusA.blockId });
    const wardenAToken = tokenFor(wardenA, 'WARDEN');
    const studentB = await createStudent({ blockId: campusB.blockId });
    const studentBToken = tokenFor(studentB, 'STUDENT');
    const created = await request(server.app)
      .post('/leaves')
      .set(auth(studentBToken))
      .send(leavePayload());
    await request(server.app)
      .patch(`/leaves/${json(created).id}/approve`)
      .set(auth(wardenAToken))
      .send({})
      .expect(200);
    const token = json(await issuePass(studentBToken, json(created).id as string))
      .passToken as string;
    const credentials = await enroll(wardenAToken);

    const response = await verify(wardenAToken, credentials, token);
    expect(response.status).toBe(403);
    expect(json(response).code).toBe('campus_mismatch');
  });
});

describe('audited manual override and outage fallback', () => {
  it('requires a reason and identity check, records audit, and is idempotent offline', async () => {
    const setup = await approvedLeave();
    const outsideWindow = new Date(Date.now() + 3 * 60 * 60 * 1000);
    await prisma.leaveRequest.update({
      where: { id: setup.leaveId },
      data: {
        departureTime: outsideWindow,
        expectedReturn: new Date(outsideWindow.getTime() + 60 * 60 * 1000),
      },
    });

    const noReason = await request(server.app)
      .post('/gate/override')
      .set(auth(setup.wardenToken))
      .send({ leaveId: setup.leaveId, direction: 'EXIT', identityVerified: true });
    expect(noReason.status).toBe(400);
    expect(json(noReason).code).toBe('override_reason_required');

    const noId = await request(server.app)
      .post('/gate/override')
      .set(auth(setup.wardenToken))
      .send({
        leaveId: setup.leaveId,
        direction: 'EXIT',
        reason: 'QR screen cracked',
        identityVerified: false,
      });
    expect(noId.status).toBe(400);
    expect(json(noId).code).toBe('identity_verification_required');

    const exitOverride = await request(server.app)
      .post('/gate/override')
      .set(auth(setup.wardenToken))
      .send({
        leaveId: setup.leaveId,
        direction: 'EXIT',
        reason: 'QR screen cracked; physical ID checked',
        identityVerified: true,
      });
    expect(exitOverride.status).toBe(200);
    expect(json(exitOverride).result).toBe('ACCEPTED');
    expect(
      (await prisma.leaveRequest.findUniqueOrThrow({ where: { id: setup.leaveId } })).status,
    ).toBe('DEPARTED');

    // Student returns after an outage; the app queues the event and syncs it
    // once connectivity is restored. Replays must not double-apply.
    const expectedReturn = new Date(Date.now() - 45 * 60 * 1000);
    await prisma.leaveRequest.update({
      where: { id: setup.leaveId },
      data: { status: 'OVERDUE', expectedReturn },
    });
    const clientEventId = `offline-${Date.now()}`;
    const syncBody = {
      leaveId: setup.leaveId,
      direction: 'RETURN',
      reason: 'Offline fallback: network down at gate; ID verified',
      identityVerified: true,
      offlineFallback: true,
      occurredAt: new Date().toISOString(),
      clientEventId,
    };
    const synced = await request(server.app)
      .post('/gate/override')
      .set(auth(setup.wardenToken))
      .send(syncBody);
    expect(synced.status).toBe(200);
    expect(json(synced).lateReturn).toBe(true);
    expect(json(synced).offlineFallback).toBe(true);

    await new Promise((resolve) => setTimeout(resolve, 20));
    const replay = await request(server.app)
      .post('/gate/override')
      .set(auth(setup.wardenToken))
      .send(syncBody);
    expect(replay.status).toBe(200);

    const audits = await prisma.gateVerificationAudit.findMany({
      where: { leaveRequestId: setup.leaveId, result: 'ACCEPTED' },
      orderBy: { createdAt: 'asc' },
    });
    expect(audits).toHaveLength(2);
    expect(audits[0]).toMatchObject({
      method: 'MANUAL_OVERRIDE',
      purpose: 'EXIT',
      identityVerified: true,
      reason: 'QR screen cracked; physical ID checked',
    });
    expect(audits[1]).toMatchObject({
      method: 'MANUAL_OVERRIDE',
      purpose: 'RETURN',
      offlineFallback: true,
      lateReturn: true,
      clientEventId,
    });

    const auditApi = await request(server.app)
      .get(`/gate/audit?leaveId=${setup.leaveId}`)
      .set(auth(setup.wardenToken));
    expect(auditApi.status).toBe(200);
    expect((json(auditApi) as unknown as unknown[]).length).toBeGreaterThanOrEqual(2);
    expect(JSON.stringify(json(auditApi))).not.toContain('deviceSecret');
  });

  it('rejects cross-campus and student override attempts', async () => {
    const setup = await approvedLeave();
    const student = await request(server.app)
      .post('/gate/override')
      .set(auth(setup.studentToken))
      .send({
        leaveId: setup.leaveId,
        direction: 'RETURN',
        reason: 'Student trying to override',
        identityVerified: true,
      });
    expect(student.status).toBe(403);

    const campusB = await createCampusBlock('Other campus');
    const wardenB = await createWarden({ blockId: campusB.blockId });
    const response = await request(server.app)
      .post('/gate/override')
      .set(auth(tokenFor(wardenB, 'WARDEN')))
      .send({
        leaveId: setup.leaveId,
        direction: 'RETURN',
        reason: 'Wrong campus override',
        identityVerified: true,
      });
    expect(response.status).toBe(403);
    expect(json(response).code).toBe('campus_mismatch');
  });
});
