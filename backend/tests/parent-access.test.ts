/**
 * Guardian access control: invite -> redeem -> student approval -> read ->
 * revoke, plus the IDOR and socket-room guarantees from the plan (§6/§7/§11).
 *
 * The critical assertions are negative: a parent must NOT reach an unlinked
 * child, and revoking a link must deny the very next request even though the
 * parent still holds a valid JWT.
 */
import { io as ioClient, type Socket } from 'socket.io-client';
import request from 'supertest';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { prisma } from '../src/config/prisma';
import { signToken } from '../src/config/jwt';
import { resetDatabaseAndQueue } from './helpers/db';
import {
  createAlert,
  createParent,
  createParentLink,
  createStudent,
  tokenFor,
} from './helpers/factories';
import { startTestServer, type TestServer } from './helpers/testServer';

let server!: TestServer;

beforeAll(async () => {
  await resetDatabaseAndQueue();
  server = await startTestServer();
}, 60_000);

afterAll(async () => {
  await server.close();
});

async function inviteAndApprove(parentId: string, studentId: string) {
  const parentToken = tokenFor({ id: parentId }, 'PARENT');
  const studentToken = tokenFor({ id: studentId }, 'STUDENT');

  const invite = await request(server.app)
    .post('/students/me/parent-invites')
    .set('Authorization', `Bearer ${studentToken}`)
    .send({});
  expect(invite.status).toBe(201);

  const redeem = await request(server.app)
    .post('/parent/links/redeem')
    .set('Authorization', `Bearer ${parentToken}`)
    .send({ code: invite.body.invite.code });
  expect(redeem.status).toBe(201);
  expect(redeem.body.link.status).toBe('PENDING');

  const approve = await request(server.app)
    .post(`/students/me/parent-links/${redeem.body.link.id}/approve`)
    .set('Authorization', `Bearer ${studentToken}`)
    .send({});
  expect(approve.status).toBe(200);
  expect(approve.body.link.status).toBe('ACTIVE');

  return { parentToken, studentToken, linkId: redeem.body.link.id as string };
}

describe('invite / approve / revoke flow', () => {
  it('links a guardian only after the student approves', async () => {
    const parent = await createParent();
    const student = await createStudent();
    const parentToken = tokenFor({ id: parent.id }, 'PARENT');
    const studentToken = tokenFor({ id: student.id }, 'STUDENT');

    const invite = await request(server.app)
      .post('/students/me/parent-invites')
      .set('Authorization', `Bearer ${studentToken}`)
      .send({});
    expect(invite.status).toBe(201);
    expect(invite.body.invite.code).toMatch(/^HGP-/);
    expect(invite.body.invite.qrPayload).toContain(invite.body.invite.code);

    const redeem = await request(server.app)
      .post('/parent/links/redeem')
      .set('Authorization', `Bearer ${parentToken}`)
      .send({ code: invite.body.invite.code });
    expect(redeem.status).toBe(201);
    expect(redeem.body.link).toMatchObject({
      status: 'PENDING',
      student: { id: student.id },
    });

    // PENDING is not access.
    const before = await request(server.app)
      .get('/parent/children')
      .set('Authorization', `Bearer ${parentToken}`);
    expect(before.status).toBe(200);
    expect(before.body.children).toEqual([]);

    const pendingRead = await request(server.app)
      .get(`/parent/children/${student.id}/alerts`)
      .set('Authorization', `Bearer ${parentToken}`);
    expect(pendingRead.status).toBe(404);

    const approve = await request(server.app)
      .post(`/students/me/parent-links/${redeem.body.link.id}/approve`)
      .set('Authorization', `Bearer ${studentToken}`)
      .send({});
    expect(approve.status).toBe(200);
    expect(approve.body.scopes).toEqual(['SOS_STATUS', 'LEAVE_STATUS']);

    const after = await request(server.app)
      .get('/parent/children')
      .set('Authorization', `Bearer ${parentToken}`);
    expect(after.status).toBe(200);
    expect(after.body.children).toHaveLength(1);
    expect(after.body.children[0]).toMatchObject({
      status: 'SAFE',
      student: { id: student.id, name: student.name },
    });

    const link = await prisma.parentStudentLink.findUniqueOrThrow({
      where: { id: redeem.body.link.id },
    });
    expect(link.status).toBe('ACTIVE');
    expect(link.consentAt).not.toBeNull();

    const consent = await prisma.consentRecord.findFirstOrThrow({
      where: { parentId: parent.id, studentId: student.id, revokedAt: null },
    });
    expect(consent.actor).toBe('STUDENT');
    expect(consent.scopes).toEqual(['SOS_STATUS', 'LEAVE_STATUS']);
  });

  it('does not allow the same invite code twice', async () => {
    const parent = await createParent();
    const otherParent = await createParent();
    const student = await createStudent();
    const studentToken = tokenFor({ id: student.id }, 'STUDENT');

    const invite = await request(server.app)
      .post('/students/me/parent-invites')
      .set('Authorization', `Bearer ${studentToken}`)
      .send({});

    const first = await request(server.app)
      .post('/parent/links/redeem')
      .set('Authorization', `Bearer ${tokenFor({ id: parent.id }, 'PARENT')}`)
      .send({ code: invite.body.invite.code });
    expect(first.status).toBe(201);

    const second = await request(server.app)
      .post('/parent/links/redeem')
      .set('Authorization', `Bearer ${tokenFor({ id: otherParent.id }, 'PARENT')}`)
      .send({ code: invite.body.invite.code });
    expect(second.status).toBe(404);
  });

  it('revoking a link denies the next request even with a live JWT', async () => {
    const parent = await createParent();
    const student = await createStudent();
    const { parentToken, linkId } = await inviteAndApprove(parent.id, student.id);

    const before = await request(server.app)
      .get(`/parent/children/${student.id}/status`)
      .set('Authorization', `Bearer ${parentToken}`);
    expect(before.status).toBe(200);

    const revoke = await request(server.app)
      .post(`/parent/links/${linkId}/revoke`)
      .set('Authorization', `Bearer ${parentToken}`);
    expect(revoke.status).toBe(200);
    expect(revoke.body.link.status).toBe('REVOKED');

    const after = await request(server.app)
      .get(`/parent/children/${student.id}/status`)
      .set('Authorization', `Bearer ${parentToken}`);
    expect(after.status).toBe(404);

    const consent = await prisma.consentRecord.findFirstOrThrow({
      where: { parentId: parent.id, studentId: student.id },
    });
    expect(consent.revokedAt).not.toBeNull();
  });

  it('honours an institution that has disabled guardian access', async () => {
    const organization = await prisma.organization.create({
      data: {
        name: `Disabled ${Date.now()}`,
        slug: `disabled-${Date.now()}`,
        parentAccessEnabled: false,
      },
    });
    const campus = await prisma.campus.create({
      data: { organizationId: organization.id, name: 'Main' },
    });
    const block = await prisma.block.create({
      data: { campusId: campus.id, name: 'A' },
    });
    const student = await createStudent();
    await prisma.student.update({
      where: { id: student.id },
      data: { blockId: block.id },
    });

    const parent = await createParent();
    const studentToken = tokenFor({ id: student.id }, 'STUDENT');

    const invite = await request(server.app)
      .post('/students/me/parent-invites')
      .set('Authorization', `Bearer ${studentToken}`)
      .send({});

    const redeem = await request(server.app)
      .post('/parent/links/redeem')
      .set('Authorization', `Bearer ${tokenFor({ id: parent.id }, 'PARENT')}`)
      .send({ code: invite.body.invite.code });

    expect(redeem.status).toBe(403);
    expect(redeem.body.error).toBe('parent_access_disabled');
  });
});

describe('per-child reads', () => {
  it('returns status + safe alert fields, and never another child', async () => {
    const parent = await createParent();
    const child = await createStudent();
    const otherChild = await createStudent();
    const { parentToken } = await inviteAndApprove(parent.id, child.id);

    await createAlert(child.id, { type: 'MEDICAL', status: 'PENDING', latitude: 12.9 });
    await createAlert(otherChild.id, { type: 'FIRE', status: 'PENDING' });

    const status = await request(server.app)
      .get(`/parent/children/${child.id}/status`)
      .set('Authorization', `Bearer ${parentToken}`);
    expect(status.status).toBe(200);
    expect(status.body.status).toBe('ACTIVE_SOS');
    expect(status.body.activeAlert).toMatchObject({
      type: 'MEDICAL',
      status: 'PENDING',
    });
    expect(status.body.activeAlert).not.toHaveProperty('latitude');

    const alerts = await request(server.app)
      .get(`/parent/children/${child.id}/alerts`)
      .set('Authorization', `Bearer ${parentToken}`);
    expect(alerts.status).toBe(200);
    expect(alerts.body.data).toHaveLength(1);
    expect(alerts.body.data[0]).not.toHaveProperty('resolutionNote');
    expect(alerts.body.data[0]).not.toHaveProperty('acknowledgedBy');
    expect(alerts.body.data[0]).not.toHaveProperty('latitude');

    // IDOR: the other child exists, but this parent has no link -> 404.
    const idor = await request(server.app)
      .get(`/parent/children/${otherChild.id}/alerts`)
      .set('Authorization', `Bearer ${parentToken}`);
    expect(idor.status).toBe(404);
    expect(idor.body).not.toHaveProperty('data');
  });

  it('shares SOS coordinates only when SOS_LOCATION was consented', async () => {
    const parent = await createParent();
    const student = await createStudent();
    const parentToken = tokenFor({ id: parent.id }, 'PARENT');

    await createParentLink(parent.id, student.id, 'ACTIVE', [
      'SOS_STATUS',
      'LEAVE_STATUS',
      'SOS_LOCATION',
    ]);
    await createAlert(student.id, { latitude: 12.9716, longitude: 77.5946 });

    const alerts = await request(server.app)
      .get(`/parent/children/${student.id}/alerts`)
      .set('Authorization', `Bearer ${parentToken}`);

    expect(alerts.status).toBe(200);
    expect(alerts.body.data[0]).toMatchObject({
      latitude: 12.9716,
      longitude: 77.5946,
    });
  });

  it('reports AWAY / OVERDUE from leave rows and hides destination by default', async () => {
    const parent = await createParent();
    const student = await createStudent();
    const { parentToken } = await inviteAndApprove(parent.id, student.id);

    const away = await prisma.leaveRequest.create({
      data: {
        studentId: student.id,
        type: 'HOME_VISIT',
        reason: 'Family function',
        destination: 'Pune',
        emergencyContact: '+919876543210',
        departureTime: new Date(Date.now() - 60_000),
        expectedReturn: new Date(Date.now() + 60 * 60 * 1000),
        status: 'DEPARTED',
      },
    });

    const awayStatus = await request(server.app)
      .get(`/parent/children/${student.id}/status`)
      .set('Authorization', `Bearer ${parentToken}`);
    expect(awayStatus.body.status).toBe('AWAY');

    await prisma.leaveRequest.update({
      where: { id: away.id },
      data: { expectedReturn: new Date(Date.now() - 60_000) },
    });

    const overdueStatus = await request(server.app)
      .get(`/parent/children/${student.id}/status`)
      .set('Authorization', `Bearer ${parentToken}`);
    expect(overdueStatus.body.status).toBe('OVERDUE');

    const leaves = await request(server.app)
      .get(`/parent/children/${student.id}/leaves`)
      .set('Authorization', `Bearer ${parentToken}`);
    expect(leaves.status).toBe(200);
    expect(leaves.body.data[0]).toMatchObject({ status: 'DEPARTED' });
    expect(leaves.body.data[0]).not.toHaveProperty('destination');
    expect(leaves.body.data[0]).not.toHaveProperty('reason');
  });

  it('forbids a parent from reading the raw leave detail endpoint (IDOR)', async () => {
    const parent = await createParent();
    const student = await createStudent();
    const otherParent = await createParent();
    const { parentToken } = await inviteAndApprove(parent.id, student.id);

    const leave = await prisma.leaveRequest.create({
      data: {
        studentId: student.id,
        type: 'MEDICAL',
        reason: 'Private medical reason',
        destination: 'Clinic',
        emergencyContact: '+919876543210',
        departureTime: new Date(Date.now() + 60 * 60 * 1000),
        expectedReturn: new Date(Date.now() + 3 * 60 * 60 * 1000),
        status: 'SUBMITTED',
      },
    });

    // Even a linked parent must use /parent/children/:id/leaves, which
    // redacts reason/destination per consent; GET /leaves/:id exposes the raw
    // row including medicalConditions/emergencyContact/reason.
    const linked = await request(server.app)
      .get(`/leaves/${leave.id}`)
      .set('Authorization', `Bearer ${parentToken}`);
    expect(linked.status).toBe(403);

    const unlinked = await request(server.app)
      .get(`/leaves/${leave.id}`)
      .set('Authorization', `Bearer ${tokenFor({ id: otherParent.id }, 'PARENT')}`);
    expect(unlinked.status).toBe(403);

    // The student owner still gets the detail.
    const owner = await request(server.app)
      .get(`/leaves/${leave.id}`)
      .set('Authorization', `Bearer ${tokenFor({ id: student.id }, 'STUDENT')}`);
    expect(owner.status).toBe(200);
  });

  it('audit-logs every guardian read', async () => {
    const parent = await createParent();
    const student = await createStudent();
    const { parentToken } = await inviteAndApprove(parent.id, student.id);

    await request(server.app)
      .get('/parent/children')
      .set('Authorization', `Bearer ${parentToken}`);
    await request(server.app)
      .get(`/parent/children/${student.id}/status`)
      .set('Authorization', `Bearer ${parentToken}`);

    const actions = await prisma.parentAuditLog.findMany({
      where: { parentId: parent.id },
      select: { action: true },
    });

    expect(actions.map((row) => row.action)).toEqual(
      expect.arrayContaining(['VIEW_CHILDREN', 'VIEW_STATUS']),
    );
  });
});

describe('parent socket room', () => {
  it('delivers a new SOS only for an actively linked child', async () => {
    const parent = await createParent();
    const linkedChild = await createStudent();
    const otherChild = await createStudent();
    await createParentLink(parent.id, linkedChild.id, 'ACTIVE');

    const parentSocket: Socket = ioClient(server.url, {
      auth: { token: signToken({ id: parent.id, role: 'PARENT' }) },
      transports: ['websocket'],
      reconnection: false,
    });

    await new Promise<void>((resolve, reject) => {
      parentSocket.once('connected', () => resolve());
      parentSocket.once('connect_error', reject);
    });

    const received: Array<Record<string, unknown>> = [];
    parentSocket.on('child:alert:new', (payload: Record<string, unknown>) => {
      received.push(payload);
    });

    const studentToken = signToken({ id: linkedChild.id, role: 'STUDENT' });
    const created = await request(server.app)
      .post('/alerts')
      .set('Authorization', `Bearer ${studentToken}`)
      .send({ type: 'MEDICAL' });
    expect(created.status).toBe(201);

    await new Promise((resolve) => setTimeout(resolve, 300));
    parentSocket.close();

    expect(received).toHaveLength(1);
    expect(received[0]).toMatchObject({
      childId: linkedChild.id,
      resourceId: created.body.id,
      type: 'ALERT',
      action: 'CREATED',
    });
    expect(JSON.stringify(received[0])).not.toContain(otherChild.id);
  });

  it('stops delivering socket events immediately after the link is revoked', async () => {
    const parent = await createParent();
    const child = await createStudent();
    const { parentToken, linkId } = await inviteAndApprove(parent.id, child.id);

    const parentSocket: Socket = ioClient(server.url, {
      auth: { token: signToken({ id: parent.id, role: 'PARENT' }) },
      transports: ['websocket'],
      reconnection: false,
    });
    await new Promise<void>((resolve, reject) => {
      parentSocket.once('connected', () => resolve());
      parentSocket.once('connect_error', reject);
    });

    const received: Array<Record<string, unknown>> = [];
    parentSocket.on('child:alert:new', (payload: Record<string, unknown>) => {
      received.push(payload);
    });

    // Link is ACTIVE: first SOS arrives on the already-connected socket.
    const first = await request(server.app)
      .post('/alerts')
      .set('Authorization', `Bearer ${tokenFor({ id: child.id }, 'STUDENT')}`)
      .send({ type: 'MEDICAL' });
    expect(first.status).toBe(201);
    await new Promise((resolve) => setTimeout(resolve, 300));
    expect(received).toHaveLength(1);

    const revoke = await request(server.app)
      .post(`/parent/links/${linkId}/revoke`)
      .set('Authorization', `Bearer ${parentToken}`);
    expect(revoke.status).toBe(200);

    // Same socket, still connected: a second SOS must NOT reach it.
    const second = await request(server.app)
      .post('/alerts')
      .set('Authorization', `Bearer ${tokenFor({ id: child.id }, 'STUDENT')}`)
      .send({ type: 'MEDICAL' });
    expect(second.status).toBe(201);
    await new Promise((resolve) => setTimeout(resolve, 300));

    parentSocket.close();
    expect(received).toHaveLength(1);
    expect(received[0]).toMatchObject({ resourceId: first.body.id });
  });
});
