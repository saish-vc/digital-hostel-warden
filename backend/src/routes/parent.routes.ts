import crypto from 'node:crypto';
import { Router, type Request, type Response } from 'express';
import bcrypt from 'bcryptjs';
import { prisma } from '../config/prisma';
import { logger } from '../config/logger';
import { signToken } from '../config/jwt';
import { authenticate, requireRole } from '../middleware/auth';
import { authLimiter } from '../middleware/rateLimiters';
import {
  hashParentPassword,
  issueVerificationCode,
  normalizeEmail,
  normalizePhone,
  RESEND_COOLDOWN_MS,
  verifyCode,
} from '../services/parent-auth.service';
import {
  computeChildStatus,
  loadStatusSnapshots,
  type StatusAlert,
  type StatusLeave,
} from '../services/parent-status.service';
import {
  isValidTimezone,
  parseQuietHour,
} from '../services/parent-notify.service';

const router = Router();

/**
 * A real cost-12 bcrypt hash of a throwaway string, used to equalise timing
 * between "unknown email" and "wrong password". Same value/approach as
 * src/routes/auth.routes.ts; duplicated so the two login surfaces stay
 * independently reviewable.
 */
const DUMMY_PASSWORD_HASH =
  '$2b$12$4nsfd0hHkidO66O48JHUr.3j8iM4YXYNOBYRts/YXAyi0RjWaEmsq';

const CONSENT_SCOPES = ['SOS_STATUS', 'LEAVE_STATUS', 'SOS_LOCATION'] as const;
type ConsentScope = (typeof CONSENT_SCOPES)[number];

const safeStudentSelect = { id: true, name: true } as const;

/** Stable 404 for "not your child" — never reveal that the student exists. */
const CHILD_NOT_FOUND = { error: 'Child not found' } as const;

function param(req: Request, name: string): string {
  const value = req.params[name];
  return Array.isArray(value) ? (value[0] ?? '') : (value ?? '');
}

function clientMeta(req: Request): { ip: string | null; userAgent: string | null } {
  return {
    ip: req.ip ?? null,
    userAgent: req.get('user-agent') ?? null,
  };
}

/**
 * Every guardian read is audit-logged (plan §8). An audit write failure is
 * logged but does NOT turn a successful read into a 500: the read already
 * passed the link check and the alternative is a parent unable to see an
 * open SOS because the audit table hiccuped.
 */
async function audit(
  parentId: string,
  action: string,
  options: { studentId?: string | null; resourceId?: string | null; req?: Request } = {},
): Promise<void> {
  const meta = options.req ? clientMeta(options.req) : { ip: null, userAgent: null };
  try {
    await prisma.parentAuditLog.create({
      data: {
        parentId,
        studentId: options.studentId ?? null,
        action,
        resourceId: options.resourceId ?? null,
        ip: meta.ip,
      },
    });
  } catch (error) {
    logger.error({ err: error, parentId, action }, '[parent-audit] write failed');
  }
}

interface StudentPolicy {
  student: { id: string; name: string };
  organizationId: string | null;
  accessEnabled: boolean;
  leaveDetailsEnabled: boolean;
}

/**
 * Resolve the institution policy that governs this student.
 *
 * Legacy/standalone students (no block -> campus -> organization) are treated
 * as enabled: the single-tenant demo predates the policy flag, and there is no
 * institution that could have opted out. Any student WITH an organization is
 * denied unless that organization explicitly set parentAccessEnabled=true.
 */
async function loadStudentPolicy(studentId: string): Promise<StudentPolicy | null> {
  const student = await prisma.student.findUnique({
    where: { id: studentId },
    select: {
      id: true,
      name: true,
      block: {
        select: {
          campus: {
            select: {
              organizationId: true,
              organization: {
                select: {
                  parentAccessEnabled: true,
                  parentLeaveDetailsEnabled: true,
                },
              },
            },
          },
        },
      },
    },
  });

  if (!student) {
    return null;
  }

  const organization = student.block?.campus.organization ?? null;
  return {
    student: { id: student.id, name: student.name },
    organizationId: student.block?.campus.organizationId ?? null,
    accessEnabled: organization?.parentAccessEnabled ?? true,
    leaveDetailsEnabled: organization?.parentLeaveDetailsEnabled ?? false,
  };
}

async function findActiveLink(parentId: string, studentId: string) {
  return prisma.parentStudentLink.findFirst({
    where: { parentId, studentId, status: 'ACTIVE' },
    select: { id: true, studentId: true, consentAt: true },
  });
}

/**
 * Authorise a per-child read. Returns null AFTER writing the response when the
 * caller must stop; otherwise the policy/student is safe to use.
 */
async function authorizeChild(
  req: Request,
  res: Response,
  studentId: string,
): Promise<StudentPolicy | null> {
  const parentId = req.user!.id;
  const link = await findActiveLink(parentId, studentId);
  if (!link) {
    res.status(404).json(CHILD_NOT_FOUND);
    return null;
  }

  const policy = await loadStudentPolicy(studentId);
  if (!policy) {
    res.status(404).json(CHILD_NOT_FOUND);
    return null;
  }

  if (!policy.accessEnabled) {
    res.status(403).json({ error: 'parent_access_disabled' });
    return null;
  }

  return policy;
}

/** Union of every non-revoked consent row for this parent/child pair. */
async function consentScopes(parentId: string, studentId: string): Promise<Set<string>> {
  const rows = await prisma.consentRecord.findMany({
    where: { parentId, studentId, revokedAt: null },
    select: { scopes: true },
  });
  const scopes = new Set<string>();
  for (const row of rows) {
    for (const scope of row.scopes) {
      scopes.add(scope);
    }
  }
  return scopes;
}

interface AlertRow {
  id: string;
  type: string;
  status: string;
  createdAt: Date;
  acknowledgedAt: Date | null;
  resolvedAt: Date | null;
  latitude: number | null;
  longitude: number | null;
}

/** Least-privilege alert shape: no warden identity, no resolution note. */
function shapeAlert(alert: AlertRow, includeLocation: boolean) {
  return {
    id: alert.id,
    type: alert.type,
    status: alert.status,
    createdAt: alert.createdAt,
    acknowledgedAt: alert.acknowledgedAt,
    resolvedAt: alert.resolvedAt,
    ...(includeLocation
      ? { latitude: alert.latitude, longitude: alert.longitude }
      : {}),
  };
}

interface LeaveRow {
  id: string;
  type: string;
  status: string;
  destination: string;
  reason: string;
  departureTime: Date;
  expectedReturn: Date;
  actualDeparture: Date | null;
  actualReturn: Date | null;
  createdAt: Date;
  updatedAt: Date;
}

function shapeLeave(leave: LeaveRow, includeDetails: boolean) {
  return {
    id: leave.id,
    type: leave.type,
    status: leave.status,
    departureTime: leave.departureTime,
    expectedReturn: leave.expectedReturn,
    actualDeparture: leave.actualDeparture,
    actualReturn: leave.actualReturn,
    createdAt: leave.createdAt,
    updatedAt: leave.updatedAt,
    ...(includeDetails
      ? { destination: leave.destination, reason: leave.reason }
      : {}),
  };
}

function shapeSnapshot(snapshot: {
  status: string;
  updatedAt: Date;
  activeAlert: StatusAlert | null;
  activeLeave: StatusLeave | null;
}) {
  return {
    status: snapshot.status,
    updatedAt: snapshot.updatedAt,
    activeAlert: snapshot.activeAlert
      ? {
          id: snapshot.activeAlert.id,
          type: snapshot.activeAlert.type,
          status: snapshot.activeAlert.status,
          createdAt: snapshot.activeAlert.createdAt,
          acknowledgedAt: snapshot.activeAlert.acknowledgedAt,
          resolvedAt: snapshot.activeAlert.resolvedAt,
        }
      : null,
    activeLeave: snapshot.activeLeave
      ? {
          id: snapshot.activeLeave.id,
          type: snapshot.activeLeave.type,
          status: snapshot.activeLeave.status,
          departureTime: snapshot.activeLeave.departureTime,
          expectedReturn: snapshot.activeLeave.expectedReturn,
          actualDeparture: snapshot.activeLeave.actualDeparture,
          actualReturn: snapshot.activeLeave.actualReturn,
        }
      : null,
  };
}

function pagination(query: Record<string, unknown>, defaultLimit = 20) {
  // Bound the offset so a huge ?page= can never overflow Prisma's Int skip
  // (which would surface as a 500) or ask Postgres to scan an absurd offset.
  const page = Math.min(
    10_000,
    Math.max(1, Number.parseInt(String(query.page ?? '1'), 10) || 1),
  );
  const limit = Math.min(
    100,
    Math.max(1, Number.parseInt(String(query.limit ?? String(defaultLimit)), 10) || defaultLimit),
  );
  return { page, limit, skip: (page - 1) * limit };
}

function normalizeInviteCode(value: unknown): string | null {
  if (typeof value !== 'string') {
    return null;
  }
  const code = value.replace(/[^a-z0-9]/gi, '').toUpperCase();
  return code.length >= 12 && code.length <= 40 ? code : null;
}

function hashInviteCode(code: string): string {
  return crypto.createHash('sha256').update(code).digest('hex');
}

// ===========================================================================
// 1. Registration / verification / login (unauthenticated)
// ===========================================================================

router.post('/auth/register', authLimiter, async (req: Request, res: Response) => {
  const body = req.body ?? {};
  const name = typeof body.name === 'string' ? body.name.trim() : '';
  const email = normalizeEmail(body.email);
  const phone = normalizePhone(body.phone);
  const password = typeof body.password === 'string' ? body.password : '';

  if (!name || name.length < 2 || name.length > 100) {
    res.status(400).json({ error: 'name must be 2-100 characters' });
    return;
  }
  if (!email) {
    res.status(400).json({ error: 'a valid email is required' });
    return;
  }
  if (!phone) {
    res.status(400).json({ error: 'phone must be E.164, e.g. +919876543210' });
    return;
  }
  if (password.length < 8 || password.length > 128) {
    res.status(400).json({ error: 'password must be 8-128 characters' });
    return;
  }

  let organizationId: string | null = null;
  if (typeof body.organizationSlug === 'string' && body.organizationSlug.trim() !== '') {
    const organization = await prisma.organization.findUnique({
      where: { slug: body.organizationSlug.trim() },
      select: { id: true, parentAccessEnabled: true },
    });
    if (!organization) {
      res.status(400).json({ error: 'unknown_organization' });
      return;
    }
    if (!organization.parentAccessEnabled) {
      res.status(403).json({ error: 'parent_access_disabled' });
      return;
    }
    organizationId = organization.id;
  }

  const existing = await prisma.parent.findFirst({
    where: { OR: [{ email }, { phone }] },
    select: { id: true },
  });
  if (existing) {
    res.status(409).json({ error: 'An account with those details already exists' });
    return;
  }

  try {
    const parent = await prisma.parent.create({
      data: {
        name,
        email,
        phone,
        passwordHash: await hashParentPassword(password),
        organizationId,
      },
      select: { id: true, name: true, email: true, phone: true },
    });

    const verification = await issueVerificationCode(parent);

    logger.info({ parentId: parent.id }, '[parent-auth] registered, verification issued');
    res.status(201).json({
      parent: { ...parent, phoneVerified: false },
      verification,
    });
  } catch (error) {
    logger.error({ err: error }, '[parent-auth] registration failed');
    res.status(500).json({ error: 'Could not create the parent account' });
  }
});

router.post('/auth/verify', authLimiter, async (req: Request, res: Response) => {
  const body = req.body ?? {};
  const email = normalizeEmail(body.email);
  const code = String(body.code ?? body.otp ?? '').trim();

  if (!email || code === '') {
    res.status(400).json({ error: 'email and code are required' });
    return;
  }

  const parent = await prisma.parent.findUnique({ where: { email } });
  if (!parent) {
    res.status(401).json({ error: 'Invalid or expired verification code' });
    return;
  }

  if (parent.phoneVerified) {
    res.status(409).json({ error: 'already_verified' });
    return;
  }

  const outcome = await verifyCode(parent, code);
  if (!outcome.ok) {
    res.status(401).json({
      error:
        outcome.reason === 'expired'
          ? 'Verification code expired; request a new one'
          : outcome.reason === 'too_many_attempts'
            ? 'Too many attempts; request a new code'
            : 'Invalid or expired verification code',
      ...(outcome.attemptsLeft !== undefined
        ? { attemptsLeft: outcome.attemptsLeft }
        : {}),
    });
    return;
  }

  const token = signToken({ id: parent.id, role: 'PARENT' });
  await audit(parent.id, 'LOGIN', { req });
  logger.info({ parentId: parent.id }, '[parent-auth] phone verified');

  res.json({
    token,
    user: { id: parent.id, name: parent.name, role: 'PARENT' },
  });
});

router.post('/auth/resend', authLimiter, async (req: Request, res: Response) => {
  const email = normalizeEmail((req.body ?? {}).email);
  if (!email) {
    res.status(400).json({ error: 'a valid email is required' });
    return;
  }

  const parent = await prisma.parent.findUnique({ where: { email } });
  // Same response for unknown/verified accounts: this endpoint must not be an
  // account-existence oracle.
  if (!parent || parent.phoneVerified) {
    res.status(202).json({ sent: true });
    return;
  }

  const lastSent = parent.lastVerificationSentAt?.getTime() ?? 0;
  if (Date.now() - lastSent < RESEND_COOLDOWN_MS) {
    res.setHeader('Retry-After', String(Math.ceil(RESEND_COOLDOWN_MS / 1000)));
    res.status(429).json({
      error: 'rate_limited',
      retryAfter: Math.ceil(RESEND_COOLDOWN_MS / 1000),
    });
    return;
  }

  const verification = await issueVerificationCode(parent);
  res.status(202).json({ sent: true, verification });
});

router.post('/auth/login', authLimiter, async (req: Request, res: Response) => {
  const body = req.body ?? {};
  const email = normalizeEmail(body.email);
  const password = typeof body.password === 'string' ? body.password : '';

  if (!email || !password) {
    res.status(400).json({ error: 'email and password are required' });
    return;
  }
  if (body.role !== undefined && body.role !== 'PARENT') {
    res.status(400).json({ error: 'role must be PARENT for this endpoint' });
    return;
  }

  const parent = await prisma.parent.findUnique({ where: { email } });

  if (!parent) {
    await bcrypt.compare(password, DUMMY_PASSWORD_HASH);
    res.status(401).json({ error: 'Invalid credentials' });
    return;
  }

  if (!(await bcrypt.compare(password, parent.passwordHash))) {
    res.status(401).json({ error: 'Invalid credentials' });
    return;
  }

  if (!parent.phoneVerified) {
    res.status(403).json({ error: 'phone_not_verified' });
    return;
  }

  const token = signToken({ id: parent.id, role: 'PARENT' });
  await audit(parent.id, 'LOGIN', { req });
  logger.info({ parentId: parent.id }, '[parent-auth] login');

  res.json({
    token,
    user: { id: parent.id, name: parent.name, role: 'PARENT' },
  });
});

// ---------------------------------------------------------------------------
// Everything below requires a verified, authenticated parent.
// ---------------------------------------------------------------------------
router.use(authenticate, requireRole('PARENT'));

// ===========================================================================
// 2. Links (invite redemption + revocation)
// ===========================================================================

router.get('/links', async (req: Request, res: Response) => {
  const links = await prisma.parentStudentLink.findMany({
    where: { parentId: req.user!.id },
    orderBy: { createdAt: 'desc' },
    select: {
      id: true,
      status: true,
      consentAt: true,
      revokedAt: true,
      createdAt: true,
      student: { select: safeStudentSelect },
    },
  });

  res.json({ links });
});

router.post('/links/redeem', async (req: Request, res: Response) => {
  const parentId = req.user!.id;
  const code = normalizeInviteCode((req.body ?? {}).code);

  if (!code) {
    res.status(400).json({ error: 'a valid invite code is required' });
    return;
  }

  const invite = await prisma.parentInvite.findUnique({
    where: { codeHash: hashInviteCode(code) },
    select: {
      id: true,
      studentId: true,
      expiresAt: true,
      usedAt: true,
      student: {
        select: {
          id: true,
          name: true,
          block: {
            select: {
              campus: {
                select: {
                  organizationId: true,
                  organization: {
                    select: {
                      parentAccessEnabled: true,
                      parentLeaveDetailsEnabled: true,
                    },
                  },
                },
              },
            },
          },
        },
      },
    },
  });

  if (!invite || invite.usedAt || invite.expiresAt.getTime() < Date.now()) {
    // One generic answer for unknown / used / expired codes.
    res.status(404).json({ error: 'Invite code is invalid or has expired' });
    return;
  }

  const organization = invite.student.block?.campus.organization ?? null;
  if (organization && !organization.parentAccessEnabled) {
    res.status(403).json({ error: 'parent_access_disabled' });
    return;
  }

  const existingLink = await prisma.parentStudentLink.findUnique({
    where: { parentId_studentId: { parentId, studentId: invite.studentId } },
    select: { id: true, status: true },
  });

  if (existingLink?.status === 'ACTIVE') {
    res.status(409).json({ error: 'already_linked' });
    return;
  }

  try {
    const link = await prisma.$transaction(async (tx) => {
      const claimed = await tx.parentInvite.updateMany({
        where: { id: invite.id, usedAt: null },
        data: { usedAt: new Date(), usedByParentId: parentId },
      });
      if (claimed.count === 0) {
        throw new Error('invite_already_used');
      }

      // First tenant binding wins. A parent may still have children in other
      // organizations; reads use the STUDENT's organization policy, never the
      // parent's, so a stale parent.organizationId cannot widen access.
      const parent = await tx.parent.findUniqueOrThrow({
        where: { id: parentId },
        select: { organizationId: true },
      });
      if (!parent.organizationId && invite.student.block?.campus.organizationId) {
        await tx.parent.update({
          where: { id: parentId },
          data: { organizationId: invite.student.block.campus.organizationId },
        });
      }

      if (existingLink) {
        return tx.parentStudentLink.update({
          where: { id: existingLink.id },
          data: {
            status: 'PENDING',
            invitedBy: invite.studentId,
            consentAt: null,
            revokedAt: null,
            revokedBy: null,
          },
          select: {
            id: true,
            status: true,
            createdAt: true,
            student: { select: safeStudentSelect },
          },
        });
      }

      return tx.parentStudentLink.create({
        data: {
          parentId,
          studentId: invite.studentId,
          status: 'PENDING',
          invitedBy: invite.studentId,
        },
        select: {
          id: true,
          status: true,
          createdAt: true,
          student: { select: safeStudentSelect },
        },
      });
    });

    await audit(parentId, 'LINK_REDEEMED', {
      studentId: invite.studentId,
      resourceId: link.id,
      req,
    });

    logger.info(
      { parentId, studentId: invite.studentId, linkId: link.id },
      '[parent-link] invite redeemed; awaiting student approval',
    );
    res.status(201).json({ link });
  } catch (error) {
    if (error instanceof Error && error.message === 'invite_already_used') {
      res.status(409).json({ error: 'Invite code was already used' });
      return;
    }
    logger.error({ err: error, parentId }, '[parent-link] redeem failed');
    res.status(500).json({ error: 'Could not redeem the invite code' });
  }
});

router.post('/links/:linkId/revoke', async (req: Request, res: Response) => {
  const parentId = req.user!.id;
  const linkId = param(req, 'linkId');

  const link = await prisma.parentStudentLink.findFirst({
    where: { id: linkId, parentId },
    select: { id: true, studentId: true, status: true, revokedAt: true },
  });

  if (!link) {
    res.status(404).json({ error: 'Link not found' });
    return;
  }

  if (link.status === 'REVOKED') {
    res.json({ link: { id: link.id, status: 'REVOKED', revokedAt: link.revokedAt } });
    return;
  }

  const revokedAt = new Date();
  const [updated] = await prisma.$transaction([
    prisma.parentStudentLink.update({
      where: { id: link.id },
      data: { status: 'REVOKED', revokedAt, revokedBy: parentId },
      select: { id: true, status: true, revokedAt: true },
    }),
    prisma.consentRecord.updateMany({
      where: { parentId, studentId: link.studentId, revokedAt: null },
      data: { revokedAt },
    }),
  ]);

  await audit(parentId, 'REVOKE', {
    studentId: link.studentId,
    resourceId: link.id,
    req,
  });

  logger.info({ parentId, studentId: link.studentId, linkId: link.id }, '[parent-link] revoked');
  res.json({ link: updated });
});

// ===========================================================================
// 3. Per-child reads (every one resolves an ACTIVE link first)
// ===========================================================================

router.get('/children', async (req: Request, res: Response) => {
  const parentId = req.user!.id;

  const links = await prisma.parentStudentLink.findMany({
    where: { parentId, status: 'ACTIVE' },
    orderBy: { createdAt: 'asc' },
    select: {
      id: true,
      student: { select: safeStudentSelect },
    },
  });

  const snapshots = await loadStatusSnapshots(links.map((link) => link.student.id));

  await audit(parentId, 'VIEW_CHILDREN', { req });

  res.json({
    children: links.map((link) => ({
      linkId: link.id,
      student: link.student,
      ...shapeSnapshot(snapshots.get(link.student.id) ?? computeChildStatus([], [])),
    })),
    asOf: new Date(),
  });
});

router.get('/children/:studentId/status', async (req: Request, res: Response) => {
  const studentId = param(req, 'studentId');
  const policy = await authorizeChild(req, res, studentId);
  if (!policy) {
    return;
  }

  const snapshots = await loadStatusSnapshots([studentId]);
  await audit(req.user!.id, 'VIEW_STATUS', { studentId, req });

  res.json({
    student: policy.student,
    ...shapeSnapshot(snapshots.get(studentId) ?? computeChildStatus([], [])),
    asOf: new Date(),
  });
});

router.get('/children/:studentId/alerts', async (req: Request, res: Response) => {
  const studentId = param(req, 'studentId');
  const policy = await authorizeChild(req, res, studentId);
  if (!policy) {
    return;
  }

  const { page, limit, skip } = pagination(req.query as Record<string, unknown>);
  const scopes = await consentScopes(req.user!.id, studentId);
  const includeLocation = scopes.has('SOS_LOCATION');

  const [rows, total] = await Promise.all([
    prisma.emergencyAlert.findMany({
      where: { studentId },
      orderBy: { createdAt: 'desc' },
      skip,
      take: limit,
      select: {
        id: true,
        type: true,
        status: true,
        createdAt: true,
        acknowledgedAt: true,
        resolvedAt: true,
        latitude: true,
        longitude: true,
      },
    }),
    prisma.emergencyAlert.count({ where: { studentId } }),
  ]);

  await audit(req.user!.id, 'VIEW_ALERTS', { studentId, req });

  res.json({
    data: rows.map((row) => shapeAlert(row, includeLocation)),
    pagination: {
      page,
      limit,
      total,
      totalPages: Math.max(1, Math.ceil(total / limit)),
    },
  });
});

router.get('/children/:studentId/leaves', async (req: Request, res: Response) => {
  const studentId = param(req, 'studentId');
  const policy = await authorizeChild(req, res, studentId);
  if (!policy) {
    return;
  }

  const { page, limit, skip } = pagination(req.query as Record<string, unknown>);

  const [rows, total] = await Promise.all([
    prisma.leaveRequest.findMany({
      where: { studentId },
      orderBy: { createdAt: 'desc' },
      skip,
      take: limit,
      select: {
        id: true,
        type: true,
        status: true,
        destination: true,
        reason: true,
        departureTime: true,
        expectedReturn: true,
        actualDeparture: true,
        actualReturn: true,
        createdAt: true,
        updatedAt: true,
      },
    }),
    prisma.leaveRequest.count({ where: { studentId } }),
  ]);

  await audit(req.user!.id, 'VIEW_LEAVE', { studentId, req });

  res.json({
    data: rows.map((row) => shapeLeave(row, policy.leaveDetailsEnabled)),
    pagination: {
      page,
      limit,
      total,
      totalPages: Math.max(1, Math.ceil(total / limit)),
    },
  });
});

// ===========================================================================
// 4. Notification preferences + device tokens
// ===========================================================================

router.get('/notifications/preferences', async (req: Request, res: Response) => {
  const parent = await prisma.parent.findUniqueOrThrow({
    where: { id: req.user!.id },
    select: {
      notificationsEnabled: true,
      quietHoursStart: true,
      quietHoursEnd: true,
      timezone: true,
    },
  });
  res.json(parent);
});

router.patch('/notifications/preferences', async (req: Request, res: Response) => {
  const body = req.body ?? {};
  const data: {
    notificationsEnabled?: boolean;
    quietHoursStart?: string | null;
    quietHoursEnd?: string | null;
    timezone?: string;
  } = {};

  if (body.notificationsEnabled !== undefined) {
    if (typeof body.notificationsEnabled !== 'boolean') {
      res.status(400).json({ error: 'notificationsEnabled must be a boolean' });
      return;
    }
    data.notificationsEnabled = body.notificationsEnabled;
  }

  for (const key of ['quietHoursStart', 'quietHoursEnd'] as const) {
    if (body[key] !== undefined) {
      if (body[key] === null) {
        data[key] = null;
      } else {
        const parsed = parseQuietHour(body[key]);
        if (!parsed) {
          res.status(400).json({ error: `${key} must be HH:MM (24-hour)` });
          return;
        }
        data[key] = parsed;
      }
    }
  }

  if (body.timezone !== undefined) {
    if (!isValidTimezone(body.timezone)) {
      res.status(400).json({ error: 'timezone must be a valid IANA zone' });
      return;
    }
    data.timezone = body.timezone;
  }

  if (Object.keys(data).length === 0) {
    res.status(400).json({ error: 'no supported preferences supplied' });
    return;
  }

  const updated = await prisma.parent.update({
    where: { id: req.user!.id },
    data,
    select: {
      notificationsEnabled: true,
      quietHoursStart: true,
      quietHoursEnd: true,
      timezone: true,
    },
  });

  res.json(updated);
});

router.post('/devices', async (req: Request, res: Response) => {
  const body = req.body ?? {};
  const token = typeof body.token === 'string' ? body.token.trim() : '';
  const platform =
    typeof body.platform === 'string' ? body.platform.trim().toLowerCase() : 'android';

  if (token.length < 10 || token.length > 4096) {
    res.status(400).json({ error: 'a valid FCM token is required' });
    return;
  }
  if (!['android', 'ios', 'web'].includes(platform)) {
    res.status(400).json({ error: 'platform must be android, ios or web' });
    return;
  }

  const device = await prisma.parentDeviceToken.upsert({
    where: { token },
    // A shared device that logs in as another guardian must follow the new
    // account, otherwise the previous guardian keeps receiving its pushes.
    update: { parentId: req.user!.id, platform, lastSeenAt: new Date() },
    create: { parentId: req.user!.id, token, platform },
    select: { id: true, platform: true, lastSeenAt: true },
  });

  res.status(201).json({ device });
});

router.delete('/devices', async (req: Request, res: Response) => {
  const token =
    typeof req.body?.token === 'string'
      ? req.body.token.trim()
      : typeof req.query.token === 'string'
        ? req.query.token.trim()
        : '';

  if (!token) {
    res.status(400).json({ error: 'token is required' });
    return;
  }

  await prisma.parentDeviceToken.deleteMany({
    where: { token, parentId: req.user!.id },
  });

  res.status(204).end();
});

export default router;

// Exported for the route-level unit tests; the values are part of the public
// consent contract, not an implementation detail.
export const PARENT_CONSENT_SCOPES: readonly ConsentScope[] = CONSENT_SCOPES;
