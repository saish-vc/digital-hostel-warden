import crypto from 'node:crypto';
import { Router, type Request, type Response } from 'express';
import { prisma } from '../config/prisma';
import { logger } from '../config/logger';
import { authenticate, requireRole } from '../middleware/auth';

const router = Router();

/**
 * Student-side consent controls for the parent app.
 *
 * The flow keeps the student in control:
 *   1. student generates a one-time invite (POST /students/me/parent-invites)
 *   2. guardian redeems it (POST /parent/links/redeem) -> link PENDING
 *   3. student approves (here) -> link ACTIVE + ConsentRecord
 *
 * A guardian can never move a link to ACTIVE on their own.
 */

const CONSENT_SCOPES = ['SOS_STATUS', 'LEAVE_STATUS', 'SOS_LOCATION'] as const;
const DEFAULT_SCOPES = ['SOS_STATUS', 'LEAVE_STATUS'] as const;
const INVITE_TTL_HOURS = 24;
const MAX_ACTIVE_INVITES = 5;

function param(req: Request, name: string): string {
  const value = req.params[name];
  return Array.isArray(value) ? (value[0] ?? '') : (value ?? '');
}

function normalizeInviteCode(value: string): string {
  return value.replace(/[^a-z0-9]/gi, '').toUpperCase();
}

function hashInviteCode(code: string): string {
  return crypto.createHash('sha256').update(normalizeInviteCode(code)).digest('hex');
}

function clientMeta(req: Request): { ip: string | null; userAgent: string | null } {
  return {
    ip: req.ip ?? null,
    userAgent: req.get('user-agent') ?? null,
  };
}

async function auditParent(
  parentId: string,
  action: string,
  options: {
    studentId?: string | null;
    resourceId?: string | null;
    req?: Request;
  } = {},
): Promise<void> {
  try {
    await prisma.parentAuditLog.create({
      data: {
        parentId,
        studentId: options.studentId ?? null,
        action,
        resourceId: options.resourceId ?? null,
        ip: options.req?.ip ?? null,
      },
    });
  } catch (error) {
    logger.error({ err: error, parentId, action }, '[parent-audit] write failed');
  }
}

router.use(authenticate, requireRole('STUDENT'));

// ---------------------------------------------------------------------------
// 1. Generate a one-time guardian invite
// ---------------------------------------------------------------------------
router.post('/me/parent-invites', async (req: Request, res: Response) => {
  const studentId = req.user!.id;

  const activeInvites = await prisma.parentInvite.count({
    where: { studentId, usedAt: null, expiresAt: { gt: new Date() } },
  });
  if (activeInvites >= MAX_ACTIVE_INVITES) {
    res.status(429).json({
      error: 'too_many_active_invites',
      message: `At most ${MAX_ACTIVE_INVITES} unused invites may exist at once`,
    });
    return;
  }

  // 64 bits of entropy, shown once as HGP-XXXX-XXXX-XXXX-XXXX. Only the
  // SHA-256 of the normalised code is stored.
  const raw = crypto.randomBytes(8).toString('hex').toUpperCase();
  const code = `HGP-${raw.slice(0, 4)}-${raw.slice(4, 8)}-${raw.slice(8, 12)}-${raw.slice(12, 16)}`;
  const expiresAt = new Date(Date.now() + INVITE_TTL_HOURS * 60 * 60 * 1000);

  const invite = await prisma.parentInvite.create({
    data: {
      studentId,
      codeHash: hashInviteCode(code),
      expiresAt,
    },
    select: { id: true, expiresAt: true },
  });

  logger.info({ studentId, inviteId: invite.id }, '[parent-invite] generated');

  res.status(201).json({
    invite: {
      id: invite.id,
      code,
      expiresAt: invite.expiresAt,
      qrPayload: `hostelguard-parent://invite/${code}`,
    },
  });
});

// ---------------------------------------------------------------------------
// 2. List links so the student can approve / revoke
// ---------------------------------------------------------------------------
router.get('/me/parent-links', async (req: Request, res: Response) => {
  const links = await prisma.parentStudentLink.findMany({
    where: { studentId: req.user!.id },
    orderBy: { createdAt: 'desc' },
    select: {
      id: true,
      status: true,
      consentAt: true,
      revokedAt: true,
      createdAt: true,
      parent: { select: { id: true, name: true, email: true } },
    },
  });

  res.json({ links });
});

// ---------------------------------------------------------------------------
// 3. Approve a pending link (the consent act)
// ---------------------------------------------------------------------------
router.post('/me/parent-links/:linkId/approve', async (req: Request, res: Response) => {
  const studentId = req.user!.id;
  const linkId = param(req, 'linkId');

  const link = await prisma.parentStudentLink.findFirst({
    where: { id: linkId, studentId },
    select: { id: true, parentId: true, status: true },
  });

  if (!link) {
    res.status(404).json({ error: 'Link not found' });
    return;
  }
  if (link.status === 'ACTIVE') {
    res.status(409).json({ error: 'already_active' });
    return;
  }
  if (link.status === 'REVOKED') {
    res.status(409).json({ error: 'link_revoked' });
    return;
  }

  // Institution kill switch. A student cannot approve access on behalf of a
  // campus that has not signed up for guardian sharing.
  const student = await prisma.student.findUnique({
    where: { id: studentId },
    select: {
      block: {
        select: {
          campus: {
            select: {
              organization: { select: { parentAccessEnabled: true } },
            },
          },
        },
      },
    },
  });
  const organization = student?.block?.campus.organization ?? null;
  if (organization && !organization.parentAccessEnabled) {
    res.status(403).json({ error: 'parent_access_disabled' });
    return;
  }

  let scopes: string[] = [...DEFAULT_SCOPES];
  if (req.body?.scopes !== undefined) {
    if (!Array.isArray(req.body.scopes)) {
      res.status(400).json({ error: 'scopes must be an array' });
      return;
    }
    const requested = new Set<string>();
    for (const scope of req.body.scopes) {
      if (typeof scope !== 'string' || !(CONSENT_SCOPES as readonly string[]).includes(scope)) {
        res.status(400).json({
          error: `scopes must be a subset of: ${CONSENT_SCOPES.join(', ')}`,
        });
        return;
      }
      requested.add(scope);
    }
    // SOS_LOCATION is opt-in only: never grant it implicitly.
    scopes = [...requested];
  }

  const meta = clientMeta(req);
  const consentAt = new Date();

  try {
    const updated = await prisma.$transaction(async (tx) => {
      const approved = await tx.parentStudentLink.updateMany({
        where: { id: link.id, studentId, status: 'PENDING' },
        data: { status: 'ACTIVE', consentAt },
      });
      if (approved.count === 0) {
        throw new Error('link_state_changed');
      }

      await tx.consentRecord.create({
        data: {
          parentId: link.parentId,
          studentId,
          scopes,
          actor: 'STUDENT',
          grantedAt: consentAt,
          ip: meta.ip,
          userAgent: meta.userAgent,
        },
      });

      return tx.parentStudentLink.findUniqueOrThrow({
        where: { id: link.id },
        select: {
          id: true,
          status: true,
          consentAt: true,
          parent: { select: { id: true, name: true, email: true } },
        },
      });
    });

    await auditParent(link.parentId, 'LINK_APPROVED', {
      studentId,
      resourceId: link.id,
      req,
    });

    logger.info(
      { studentId, parentId: link.parentId, linkId: link.id, scopes },
      '[parent-link] approved by student',
    );
    res.json({ link: updated, scopes });
  } catch (error) {
    if (error instanceof Error && error.message === 'link_state_changed') {
      res.status(409).json({ error: 'link_state_changed' });
      return;
    }
    logger.error({ err: error, studentId, linkId }, '[parent-link] approve failed');
    res.status(500).json({ error: 'Could not approve the link' });
  }
});

// ---------------------------------------------------------------------------
// 4. Student revokes a link (or cancels a pending request)
// ---------------------------------------------------------------------------
router.post('/me/parent-links/:linkId/revoke', async (req: Request, res: Response) => {
  const studentId = req.user!.id;
  const linkId = param(req, 'linkId');

  const link = await prisma.parentStudentLink.findFirst({
    where: { id: linkId, studentId },
    select: { id: true, parentId: true, status: true, revokedAt: true },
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
      data: { status: 'REVOKED', revokedAt, revokedBy: studentId },
      select: { id: true, status: true, revokedAt: true },
    }),
    prisma.consentRecord.updateMany({
      where: { parentId: link.parentId, studentId, revokedAt: null },
      data: { revokedAt },
    }),
  ]);

  await auditParent(link.parentId, 'REVOKE', {
    studentId,
    resourceId: link.id,
    req,
  });

  logger.info(
    { studentId, parentId: link.parentId, linkId: link.id },
    '[parent-link] revoked by student',
  );
  res.json({ link: updated });
});

export default router;
