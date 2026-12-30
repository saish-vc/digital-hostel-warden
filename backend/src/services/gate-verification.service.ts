import crypto from 'node:crypto';
import type { Prisma } from '@prisma/client';
import { prisma } from '../config/prisma';
import { logger } from '../config/logger';
import {
  decryptGateDeviceSecret,
  encryptGateDeviceSecret,
  gateChallengeMessage,
  generateGateDeviceSecret,
  getGateConfig,
  hashGateQrPayload,
  parseGateQrPayload,
  parseStrictIsoDateTime,
  sha256Hex,
  verifyGateChallengeSignature,
} from '../config/gate';
import {
  gateVerificationsTotal,
  leaveCurrentlyAway,
} from '../config/metrics';
import { getIO } from '../sockets';
import { notifyGuardians } from './parent-notify.service';

export type GatePurpose = 'EXIT' | 'RETURN';

export class GateServiceError extends Error {
  constructor(
    public readonly status: number,
    public readonly code: string,
    message: string,
  ) {
    super(message);
    this.name = 'GateServiceError';
  }
}

export const leaveStudentSelect = {
  id: true,
  name: true,
  email: true,
  roomNumber: true,
  emergencyContact: true,
  medicalConditions: true,
} satisfies Prisma.StudentSelect;

export interface IssuedGatePass {
  passToken: string;
  purpose: GatePurpose;
  issuedAt: string;
  expiresAt: string;
  ttlSeconds: number;
  rotateAfterSeconds: number;
  passId: string;
  status: string;
  type: string;
  destination: string;
  studentName: string;
  studentRoom: string;
  departureTime: Date;
  expectedReturn: Date;
  actualDeparture: Date | null;
  lateReturn: boolean;
}

/** Resolve a warden's campus from the tenancy chain Warden -> Block -> Campus. */
async function wardenCampusId(wardenId: string): Promise<string | null> {
  const warden = await prisma.warden.findUnique({
    where: { id: wardenId },
    select: { block: { select: { campusId: true } } },
  });
  return warden?.block?.campusId ?? null;
}

function purposeForStatus(status: string): GatePurpose | null {
  if (status === 'APPROVED') return 'EXIT';
  if (status === 'DEPARTED' || status === 'OVERDUE') return 'RETURN';
  return null;
}

/**
 * Issue a fresh rotating token for a leave. Called on every student pass poll;
 * the previous active token is revoked in the same transaction so a captured
 * screenshot stops working as soon as the student's screen rotates.
 */
export async function issueGatePass(
  studentId: string,
  leaveId: string,
): Promise<IssuedGatePass> {
  const opaque = crypto.randomBytes(32).toString('base64url');
  const passToken = `hgpass://v1/${opaque}`;
  const tokenHash = hashGateQrPayload(passToken);
  const config = getGateConfig();

  return prisma.$transaction(async (tx) => {
    // Serialize issuance, QR verification and manual overrides for one leave
    // so a rotation can never mint a token for a phase that just ended.
    // $executeRaw: pg_advisory_xact_lock returns PostgreSQL `void`, which
    // Prisma's typed raw-query deserializer cannot map back to a JS value.
    await tx.$executeRaw`SELECT pg_advisory_xact_lock(hashtext(${`gate-pass:${leaveId}`}))`;

    const leave = await tx.leaveRequest.findUnique({
      where: { id: leaveId },
      include: { student: { select: leaveStudentSelect } },
    });
    if (!leave) {
      throw new GateServiceError(404, 'leave_not_found', 'Leave request not found');
    }
    if (leave.studentId !== studentId) {
      throw new GateServiceError(
        403,
        'forbidden',
        'Forbidden: access denied to this leave pass',
      );
    }

    const purpose = purposeForStatus(leave.status);
    if (!purpose) {
      throw new GateServiceError(
        409,
        'pass_closed',
        `Gate pass not active for status: ${leave.status}.`,
      );
    }

    const now = new Date();
    if (purpose === 'EXIT') {
      const earliest = new Date(
        leave.departureTime.getTime() - config.exitWindowBeforeMinutes * 60_000,
      );
      const latestByDeparture = new Date(
        leave.departureTime.getTime() + config.exitWindowAfterMinutes * 60_000,
      );
      const latest =
        latestByDeparture.getTime() < leave.expectedReturn.getTime()
          ? latestByDeparture
          : leave.expectedReturn;
      if (now.getTime() < earliest.getTime() || now.getTime() > latest.getTime()) {
        throw new GateServiceError(
          409,
          'pass_closed',
          `Gate pass not active outside the exit window (${earliest.toISOString()} to ${latest.toISOString()}).`,
        );
      }
    }
    const expiresAt = new Date(now.getTime() + config.tokenTtlSeconds * 1000);

    await tx.gatePassToken.updateMany({
      where: { leaveRequestId: leaveId, usedAt: null, revokedAt: null },
      data: { revokedAt: now },
    });
    await tx.gatePassToken.create({
      data: {
        leaveRequestId: leaveId,
        purpose,
        tokenHash,
        expiresAt,
      },
    });

    return {
      passToken,
      purpose,
      issuedAt: now.toISOString(),
      expiresAt: expiresAt.toISOString(),
      ttlSeconds: config.tokenTtlSeconds,
      rotateAfterSeconds: config.rotateAfterSeconds,
      passId: leave.id,
      status: leave.status,
      type: leave.type,
      destination: leave.destination,
      studentName: leave.student.name,
      studentRoom: leave.student.roomNumber,
      departureTime: leave.departureTime,
      expectedReturn: leave.expectedReturn,
      actualDeparture: leave.actualDeparture,
      lateReturn: leave.lateReturn,
    };
  });
}

/** Enroll a warden's device, bound to the warden's campus. */
export async function enrollGateDevice(
  wardenId: string,
  labelInput: unknown,
): Promise<{
  deviceId: string;
  deviceSecret: string;
  campusId: string;
  label: string;
  algorithm: string;
  createdAt: Date;
}> {
  const campusId = await wardenCampusId(wardenId);
  if (!campusId) {
    throw new GateServiceError(
      409,
      'campus_assignment_required',
      'A warden must be assigned to a campus block before enrolling a gate device.',
    );
  }

  const label =
    typeof labelInput === 'string' && labelInput.trim().length > 0
      ? labelInput.trim().slice(0, 80)
      : 'Gate device';

  const secret = generateGateDeviceSecret();
  const encrypted = encryptGateDeviceSecret(secret.raw);
  const device = await prisma.gateDevice.create({
    data: {
      wardenId,
      campusId,
      label,
      ...encrypted,
    },
  });

  return {
    deviceId: device.id,
    // Shown once at enrollment; only encrypted-at-rest + never returned again.
    deviceSecret: secret.encoded,
    campusId: device.campusId,
    label: device.label,
    algorithm: 'HMAC-SHA256',
    createdAt: device.createdAt,
  };
}

export async function listGateDevices(wardenId: string) {
  return prisma.gateDevice.findMany({
    where: { wardenId },
    orderBy: { createdAt: 'desc' },
    select: {
      id: true,
      campusId: true,
      label: true,
      status: true,
      lastSeenAt: true,
      revokedAt: true,
      createdAt: true,
    },
  });
}

export async function revokeGateDevice(
  wardenId: string,
  deviceId: string,
): Promise<void> {
  const result = await prisma.gateDevice.updateMany({
    where: { id: deviceId, wardenId, status: 'ACTIVE' },
    data: { status: 'REVOKED', revokedAt: new Date() },
  });
  if (result.count === 0) {
    throw new GateServiceError(404, 'device_not_found', 'Gate device not found');
  }
}

async function activeOwnedDevice(wardenId: string, deviceId: string) {
  const device = await prisma.gateDevice.findUnique({ where: { id: deviceId } });
  if (!device || device.wardenId !== wardenId) {
    throw new GateServiceError(403, 'device_not_enrolled', 'Gate device is not enrolled for this warden');
  }
  if (device.status !== 'ACTIVE') {
    throw new GateServiceError(403, 'device_revoked', 'Gate device has been revoked');
  }
  const campusId = await wardenCampusId(wardenId);
  if (!campusId || campusId !== device.campusId) {
    throw new GateServiceError(403, 'campus_mismatch', 'Gate device is bound to another campus');
  }
  return device;
}

/** Mint a single-use challenge nonce for an enrolled gate device. */
export async function createGateChallenge(
  wardenId: string,
  deviceIdInput: unknown,
): Promise<{
  challengeId: string;
  nonce: string;
  expiresAt: Date;
  algorithm: string;
  messageTemplate: string;
}> {
  if (typeof deviceIdInput !== 'string' || deviceIdInput.trim().length === 0) {
    throw new GateServiceError(400, 'invalid_request', 'deviceId is required');
  }
  const device = await activeOwnedDevice(wardenId, deviceIdInput.trim());
  const config = getGateConfig();
  const now = new Date();
  const expiresAt = new Date(now.getTime() + config.challengeTtlSeconds * 1000);
  const nonce = crypto.randomBytes(32).toString('base64url');

  // Opportunistic cleanup of stale challenges for this device.
  await prisma.gateChallenge.deleteMany({
    where: {
      deviceId: device.id,
      expiresAt: { lt: new Date(now.getTime() - 5 * 60_000) },
    },
  });

  const challenge = await prisma.gateChallenge.create({
    data: { deviceId: device.id, nonce, expiresAt },
  });

  return {
    challengeId: challenge.id,
    nonce: challenge.nonce,
    expiresAt: challenge.expiresAt,
    algorithm: 'HMAC-SHA256',
    messageTemplate: `v1:${challenge.id}:${challenge.nonce}:<qrPayload>`,
  };
}

interface DenyAuditInput {
  wardenId: string;
  deviceId?: string | null;
  campusId?: string | null;
  leaveRequestId?: string | null;
  studentId?: string | null;
  purpose?: string | null;
  method: 'QR' | 'MANUAL_OVERRIDE';
  reason: string;
  identityVerified: boolean;
  lateReturn?: boolean;
  offlineFallback?: boolean;
  occurredAt?: Date | null;
  clientEventId?: string | null;
  ip?: string | null;
}

async function writeAudit(input: DenyAuditInput, result: 'ACCEPTED' | 'DENIED') {
  try {
    await prisma.gateVerificationAudit.create({
      data: {
        wardenId: input.wardenId,
        deviceId: input.deviceId ?? null,
        campusId: input.campusId ?? null,
        leaveRequestId: input.leaveRequestId ?? null,
        studentId: input.studentId ?? null,
        purpose: input.purpose ?? null,
        method: input.method,
        result,
        reason: input.reason,
        identityVerified: input.identityVerified,
        lateReturn: input.lateReturn ?? false,
        offlineFallback: input.offlineFallback ?? false,
        occurredAt: input.occurredAt ?? null,
        clientEventId: input.clientEventId ?? null,
        ip: input.ip ?? null,
      },
    });
  } catch (error) {
    logger.warn(
      { err: error instanceof Error ? error.message : error, reason: input.reason },
      '[gate] could not write verification audit',
    );
  }
}

async function deny(
  status: number,
  code: string,
  message: string,
  audit: DenyAuditInput,
  purposeForMetric: string = 'UNKNOWN',
): Promise<GateServiceError> {
  await writeAudit(audit, 'DENIED');
  gateVerificationsTotal.inc({
    purpose: purposeForMetric,
    method: audit.method,
    result: 'DENIED',
  });
  return new GateServiceError(status, code, message);
}

function presentLeave(
  leave: Prisma.LeaveRequestGetPayload<{
    include: { student: { select: typeof leaveStudentSelect } };
  }>,
) {
  return leave;
}

async function announceTransition(
  action: 'DEPARTED' | 'RETURNED',
  leave: Prisma.LeaveRequestGetPayload<{
    include: { student: { select: typeof leaveStudentSelect } };
  }>,
): Promise<void> {
  const event = action === 'DEPARTED' ? 'leave:departed' : 'leave:returned';
  try {
    const io = getIO();
    io.to('wardens').emit(event, leave);
    io.to(`student:${leave.studentId}`).emit(event, leave);
  } catch (ioErr) {
    logger.warn({ err: ioErr }, `[socket] could not emit ${event}`);
  }

  notifyGuardians({
    kind: 'LEAVE',
    action,
    studentId: leave.studentId,
    resourceId: leave.id,
    status: leave.status,
  });
}

/**
 * Online QR verification. Atomically consumes a single-use challenge, a
 * single-use pass token and the leave transition. Caller must be a WARDEN;
 * device must be active and campus-bound; identity check must be confirmed.
 */
export async function verifyGateQr(input: {
  wardenId: string;
  body: Record<string, unknown>;
  ip?: string | null;
}): Promise<{
  result: 'ACCEPTED';
  purpose: GatePurpose;
  lateReturn: boolean;
  lateReturnMinutes: number | null;
  leave: ReturnType<typeof presentLeave>;
}> {
  const { wardenId, body } = input;
  const tokenRaw = typeof body.token === 'string' ? body.token.trim() : '';
  const deviceId = typeof body.deviceId === 'string' ? body.deviceId.trim() : '';
  const challengeId =
    typeof body.challengeId === 'string' ? body.challengeId.trim() : '';
  const signature =
    typeof body.signature === 'string' ? body.signature.trim() : '';
  const identityVerified = body.identityVerified === true;
  const ip = input.ip ?? null;

  const earlyAudit: Omit<DenyAuditInput, 'reason'> = {
    wardenId,
    method: 'QR',
    identityVerified,
    ip,
  };
  if (!tokenRaw || tokenRaw.length > 512 || !deviceId || !challengeId || !signature) {
    throw await deny(
      400,
      'invalid_request',
      'token, deviceId, challengeId and signature are required',
      { ...earlyAudit, reason: 'invalid_request' },
    );
  }
  if (!identityVerified) {
    throw await deny(
      400,
      'identity_verification_required',
      'Physical ID or photo check must be confirmed before recording a gate movement.',
      { ...earlyAudit, reason: 'identity_verification_required' },
    );
  }

  const device = await prisma.gateDevice.findUnique({
    where: { id: deviceId },
    include: { warden: { select: { block: { select: { campusId: true } } } } },
  });
  if (!device || device.wardenId !== wardenId || device.status !== 'ACTIVE') {
    throw await deny(
      403,
      device?.status === 'REVOKED' ? 'device_revoked' : 'device_not_enrolled',
      device?.status === 'REVOKED'
        ? 'Gate device has been revoked'
        : 'Gate device is not enrolled for this warden',
      {
        wardenId,
        deviceId: device?.id ?? null,
        // Never expose another warden's campus id through this warden's audit.
        campusId:
          device && device.wardenId === wardenId ? device.campusId : null,
        method: 'QR',
        reason: device?.status === 'REVOKED' ? 'device_revoked' : 'device_not_enrolled',
        identityVerified,
        ip,
      },
    );
  }

  const wardenCampus = device.warden.block?.campusId ?? null;
  if (!wardenCampus || wardenCampus !== device.campusId) {
    throw await deny(
      403,
      'campus_mismatch',
      'Gate device is bound to another campus',
      {
        wardenId,
        deviceId: device.id,
        campusId: device.campusId,
        method: 'QR',
        reason: 'campus_mismatch',
        identityVerified,
        ip,
      },
    );
  }

  const now = new Date();
  const challenge = await prisma.gateChallenge.findUnique({
    where: { id: challengeId },
  });
  if (
    !challenge ||
    challenge.deviceId !== device.id ||
    challenge.usedAt !== null ||
    challenge.expiresAt.getTime() <= now.getTime()
  ) {
    const challengeReason =
      !challenge || challenge.deviceId !== device.id
        ? 'challenge_invalid'
        : challenge.usedAt !== null
          ? 'challenge_used'
          : 'challenge_expired';
    throw await deny(
      409,
      challengeReason,
      'Gate challenge is invalid, expired or already used. Request a new challenge.',
      {
        wardenId,
        deviceId: device.id,
        campusId: device.campusId,
        method: 'QR',
        reason: challengeReason,
        identityVerified,
        ip,
      },
    );
  }

  // Burn the challenge before checking the signature so a failed guess can
  // never reuse the same nonce.
  const challengeConsumed = await prisma.gateChallenge.updateMany({
    where: {
      id: challenge.id,
      deviceId: device.id,
      usedAt: null,
      expiresAt: { gt: now },
    },
    data: { usedAt: now },
  });
  if (challengeConsumed.count !== 1) {
    throw await deny(
      409,
      'challenge_used',
      'Gate challenge is invalid, expired or already used. Request a new challenge.',
      {
        wardenId,
        deviceId: device.id,
        campusId: device.campusId,
        method: 'QR',
        reason: 'challenge_used',
        identityVerified,
        ip,
      },
    );
  }

  let deviceSecret: Buffer;
  try {
    deviceSecret = decryptGateDeviceSecret(device);
  } catch (error) {
    logger.error(
      { err: error instanceof Error ? error.message : error, deviceId: device.id },
      '[gate] device secret decryption failed',
    );
    throw await deny(
      403,
      'device_not_enrolled',
      'Gate device enrollment could not be verified',
      {
        wardenId,
        deviceId: device.id,
        campusId: device.campusId,
        method: 'QR',
        reason: 'device_secret_unreadable',
        identityVerified,
        ip,
      },
    );
  }

  const message = gateChallengeMessage(challenge.id, challenge.nonce, tokenRaw);
  if (!verifyGateChallengeSignature(deviceSecret, message, signature)) {
    throw await deny(
      401,
      'invalid_device_signature',
      'Gate device signature is invalid',
      {
        wardenId,
        deviceId: device.id,
        campusId: device.campusId,
        method: 'QR',
        reason: 'invalid_device_signature',
        identityVerified,
        ip,
      },
    );
  }

  await prisma.gateDevice.update({
    where: { id: device.id },
    data: { lastSeenAt: now },
  });

  const opaque = parseGateQrPayload(tokenRaw);
  if (!opaque) {
    throw await deny(
      400,
      'invalid_pass',
      'Invalid gate pass QR payload',
      {
        wardenId,
        deviceId: device.id,
        campusId: device.campusId,
        method: 'QR',
        reason: 'invalid_token_format',
        identityVerified,
        ip,
      },
    );
  }

  const tokenHash = hashGateQrPayload(tokenRaw);
  const token = await prisma.gatePassToken.findUnique({
    where: { tokenHash },
    include: {
      leaveRequest: {
        include: {
          student: {
            select: {
              ...leaveStudentSelect,
              block: { select: { campusId: true } },
            },
          },
        },
      },
    },
  });

  if (!token) {
    throw await deny(
      400,
      'invalid_pass',
      'Invalid gate pass QR payload',
      {
        wardenId,
        deviceId: device.id,
        campusId: device.campusId,
        method: 'QR',
        reason: 'token_not_found',
        identityVerified,
        ip,
      },
    );
  }

  const leave = token.leaveRequest;
  const purpose = token.purpose === 'RETURN' ? 'RETURN' : 'EXIT';
  const studentCampus = leave.student.block?.campusId ?? null;

  if (token.usedAt !== null || token.revokedAt !== null) {
    throw await deny(
      409,
      token.usedAt !== null ? 'pass_already_used' : 'pass_superseded',
      token.usedAt !== null
        ? 'Gate pass has already been used'
        : 'Gate pass was superseded by a newer pass. Ask the student to refresh.',
      {
        wardenId,
        deviceId: device.id,
        campusId: device.campusId,
        leaveRequestId: leave.id,
        studentId: leave.studentId,
        purpose,
        method: 'QR',
        reason: token.usedAt !== null ? 'pass_already_used' : 'pass_superseded',
        identityVerified,
        ip,
      },
      purpose,
    );
  }

  if (token.expiresAt.getTime() <= now.getTime()) {
    throw await deny(
      410,
      'pass_expired',
      'Gate pass has expired. Ask the student to refresh their pass.',
      {
        wardenId,
        deviceId: device.id,
        campusId: device.campusId,
        leaveRequestId: leave.id,
        studentId: leave.studentId,
        purpose,
        method: 'QR',
        reason: 'pass_expired',
        identityVerified,
        ip,
      },
      purpose,
    );
  }

  if (!studentCampus || studentCampus !== device.campusId) {
    throw await deny(
      403,
      'campus_mismatch',
      'Student and gate device are not on the same campus',
      {
        wardenId,
        deviceId: device.id,
        campusId: device.campusId,
        leaveRequestId: leave.id,
        studentId: leave.studentId,
        purpose,
        method: 'QR',
        reason: 'campus_mismatch',
        identityVerified,
        ip,
      },
      purpose,
    );
  }

  const config = getGateConfig();
  if (purpose === 'EXIT') {
    if (leave.status !== 'APPROVED') {
      throw await deny(
        409,
        'invalid_transition',
        `Cannot record gate departure for leave in ${leave.status} status. Must be APPROVED.`,
        {
          wardenId,
          deviceId: device.id,
          campusId: device.campusId,
          leaveRequestId: leave.id,
          studentId: leave.studentId,
          purpose,
          method: 'QR',
          reason: 'invalid_transition',
          identityVerified,
          ip,
        },
        purpose,
      );
    }
    const earliest = new Date(
      leave.departureTime.getTime() - config.exitWindowBeforeMinutes * 60_000,
    );
    const latestByDeparture = new Date(
      leave.departureTime.getTime() + config.exitWindowAfterMinutes * 60_000,
    );
    const latest =
      latestByDeparture.getTime() < leave.expectedReturn.getTime()
        ? latestByDeparture.toISOString()
        : leave.expectedReturn.toISOString();
    if (now.getTime() < earliest.getTime() || now.getTime() > new Date(latest).getTime()) {
      throw await deny(
        409,
        'outside_exit_window',
        `Exit is only allowed between ${earliest.toISOString()} and ${latest}.`,
        {
          wardenId,
          deviceId: device.id,
          campusId: device.campusId,
          leaveRequestId: leave.id,
          studentId: leave.studentId,
          purpose,
          method: 'QR',
          reason: 'outside_exit_window',
          identityVerified,
          ip,
        },
        purpose,
      );
    }
  } else if (leave.status !== 'DEPARTED' && leave.status !== 'OVERDUE') {
    throw await deny(
      409,
      'invalid_transition',
      `Cannot record gate return for leave in ${leave.status} status. Must be DEPARTED or OVERDUE.`,
      {
        wardenId,
        deviceId: device.id,
        campusId: device.campusId,
        leaveRequestId: leave.id,
        studentId: leave.studentId,
        purpose,
        method: 'QR',
        reason: 'invalid_transition',
        identityVerified,
        ip,
      },
      purpose,
    );
  }

  const lateReturn =
    purpose === 'RETURN' && now.getTime() > leave.expectedReturn.getTime();
  const lateReturnMinutes =
    purpose === 'RETURN' && lateReturn
      ? Math.max(
          1,
          Math.ceil((now.getTime() - leave.expectedReturn.getTime()) / 60_000),
        )
      : null;

  let updated: Prisma.LeaveRequestGetPayload<{
    include: { student: { select: typeof leaveStudentSelect } };
  }>;
  try {
    updated = await prisma.$transaction(async (tx) => {
      // Serialize with pass rotation / manual override for this leave so the
      // token, leave phase and audit row move together.
      await tx.$executeRaw`SELECT pg_advisory_xact_lock(hashtext(${`gate-pass:${leave.id}`}))`;

      // Re-check the device inside the transaction so a revocation or campus
      // reassignment committed after the pre-check cannot sneak an accept in.
      const activeDevice = await tx.gateDevice.findUnique({
        where: { id: device.id },
        include: { warden: { select: { block: { select: { campusId: true } } } } },
      });
      if (
        !activeDevice ||
        activeDevice.wardenId !== wardenId ||
        activeDevice.status !== 'ACTIVE'
      ) {
        throw new GateServiceError(
          403,
          activeDevice?.status === 'REVOKED'
            ? 'device_revoked'
            : 'device_not_enrolled',
          activeDevice?.status === 'REVOKED'
            ? 'Gate device has been revoked'
            : 'Gate device is not enrolled for this warden',
        );
      }
      if ((activeDevice.warden.block?.campusId ?? null) !== activeDevice.campusId) {
        throw new GateServiceError(
          403,
          'campus_mismatch',
          'Gate device is bound to another campus',
        );
      }

      const consumed = await tx.gatePassToken.updateMany({
        where: {
          id: token.id,
          usedAt: null,
          revokedAt: null,
          expiresAt: { gt: now },
        },
        data: { usedAt: now, consumedByDevice: device.id },
      });
      if (consumed.count !== 1) {
        const currentToken = await tx.gatePassToken.findUnique({
          where: { id: token.id },
          select: { usedAt: true, revokedAt: true, expiresAt: true },
        });
        if (!currentToken) {
          throw new GateServiceError(
            400,
            'invalid_pass',
            'Invalid gate pass QR payload',
          );
        }
        if (currentToken.usedAt !== null) {
          throw new GateServiceError(
            409,
            'pass_already_used',
            'Gate pass has already been used',
          );
        }
        if (currentToken.revokedAt !== null) {
          throw new GateServiceError(
            409,
            'pass_superseded',
            'Gate pass was superseded by a newer pass. Ask the student to refresh.',
          );
        }
        if (currentToken.expiresAt.getTime() <= now.getTime()) {
          throw new GateServiceError(
            410,
            'pass_expired',
            'Gate pass has expired. Ask the student to refresh their pass.',
          );
        }
        throw new GateServiceError(
          409,
          'pass_already_used',
          'Gate pass has already been used or superseded',
        );
      }

      await tx.gatePassToken.updateMany({
        where: {
          leaveRequestId: leave.id,
          purpose,
          id: { not: token.id },
          usedAt: null,
          revokedAt: null,
        },
        data: { revokedAt: now },
      });

      const moved =
        purpose === 'EXIT'
          ? await tx.leaveRequest.updateMany({
              where: { id: leave.id, status: 'APPROVED' },
              data: {
                status: 'DEPARTED',
                actualDeparture: now,
                departedGateBy: wardenId,
              },
            })
          : await tx.leaveRequest.updateMany({
              where: { id: leave.id, status: { in: ['DEPARTED', 'OVERDUE'] } },
              data: {
                status: 'RETURNED',
                actualReturn: now,
                returnedGateBy: wardenId,
                lateReturn,
                lateReturnMinutes,
              },
            });
      if (moved.count !== 1) {
        throw new GateServiceError(
          409,
          'invalid_transition',
          'Leave status changed before the gate action could be recorded',
        );
      }

      const after = await tx.leaveRequest.findUniqueOrThrow({
        where: { id: leave.id },
        include: { student: { select: leaveStudentSelect } },
      });

      await tx.gateVerificationAudit.create({
        data: {
          leaveRequestId: after.id,
          wardenId,
          deviceId: device.id,
          campusId: device.campusId,
          studentId: after.studentId,
          purpose,
          method: 'QR',
          result: 'ACCEPTED',
          identityVerified: true,
          lateReturn,
          occurredAt: now,
          ip,
        },
      });

      return after;
    });
  } catch (error) {
    if (error instanceof GateServiceError) {
      await writeAudit(
        {
          wardenId,
          deviceId: device.id,
          campusId: device.campusId,
          leaveRequestId: leave.id,
          studentId: leave.studentId,
          purpose,
          method: 'QR',
          reason: error.code,
          identityVerified,
          ip,
        },
        'DENIED',
      );
      gateVerificationsTotal.inc({ purpose, method: 'QR', result: 'DENIED' });
    }
    throw error;
  }

  gateVerificationsTotal.inc({ purpose, method: 'QR', result: 'ACCEPTED' });
  if (purpose === 'EXIT') {
    leaveCurrentlyAway.inc();
    await announceTransition('DEPARTED', updated);
    logger.info(
      { leaveId: leave.id, wardenId, deviceId: device.id },
      '[gate] QR departure accepted',
    );
  } else {
    leaveCurrentlyAway.dec();
    await announceTransition('RETURNED', updated);
    logger.info(
      { leaveId: leave.id, wardenId, deviceId: device.id, lateReturn },
      '[gate] QR return accepted',
    );
  }

  return {
    result: 'ACCEPTED',
    purpose,
    lateReturn,
    lateReturnMinutes,
    leave: presentLeave(updated),
  };
}

/**
 * Audited manual override. Used when a QR cannot be presented (device failure,
 * screen cracked, outage fallback). Mandatory reason + identity confirmation
 * are recorded in the append-only audit trail.
 */
export async function manualGateOverride(input: {
  wardenId: string;
  body: Record<string, unknown>;
  ip?: string | null;
}): Promise<{
  result: 'ACCEPTED';
  purpose: GatePurpose;
  lateReturn: boolean;
  lateReturnMinutes: number | null;
  offlineFallback: boolean;
  leave: ReturnType<typeof presentLeave>;
}> {
  const { wardenId, body } = input;
  const leaveId = typeof body.leaveId === 'string' ? body.leaveId.trim() : '';
  const direction =
    body.direction === 'EXIT' || body.direction === 'RETURN'
      ? (body.direction as GatePurpose)
      : null;
  const reason = typeof body.reason === 'string' ? body.reason.trim() : '';
  const identityVerified = body.identityVerified === true;
  const offlineFallback = body.offlineFallback === true;
  const hasClientEventId =
    body.clientEventId !== undefined && body.clientEventId !== null;
  const clientEventIdRaw =
    typeof body.clientEventId === 'string' ? body.clientEventId.trim() : '';
  const clientEventId =
    clientEventIdRaw.length > 0 && clientEventIdRaw.length <= 128
      ? clientEventIdRaw
      : null;
  const ip = input.ip ?? null;
  const earlyAudit: Omit<DenyAuditInput, 'reason'> = {
    wardenId,
    method: 'MANUAL_OVERRIDE',
    identityVerified,
    offlineFallback,
    ip,
  };

  if (!leaveId || !direction) {
    throw await deny(
      400,
      'invalid_request',
      'leaveId and direction (EXIT or RETURN) are required',
      { ...earlyAudit, reason: 'invalid_request' },
    );
  }
  if (!identityVerified) {
    throw await deny(
      400,
      'identity_verification_required',
      'Physical ID or photo check must be confirmed before recording a gate movement.',
      { ...earlyAudit, purpose: direction, reason: 'identity_verification_required' },
      direction,
    );
  }
  if (reason.length < 3 || reason.length > 500) {
    throw await deny(
      400,
      'override_reason_required',
      'A manual override reason between 3 and 500 characters is required',
      { ...earlyAudit, purpose: direction, reason: 'override_reason_required' },
      direction,
    );
  }
  if (hasClientEventId && typeof body.clientEventId !== 'string') {
    throw await deny(
      400,
      'invalid_request',
      'clientEventId must be a string',
      { ...earlyAudit, purpose: direction, reason: 'invalid_request' },
      direction,
    );
  }
  if (clientEventIdRaw.length > 128) {
    throw await deny(
      400,
      'invalid_request',
      'clientEventId must be at most 128 characters',
      { ...earlyAudit, purpose: direction, reason: 'invalid_request' },
      direction,
    );
  }

  const now = new Date();
  let occurredAt = now;
  if (body.occurredAt !== undefined && body.occurredAt !== null) {
    if (typeof body.occurredAt !== 'string') {
      throw await deny(
        400,
        'invalid_request',
        'occurredAt must be an ISO date',
        { ...earlyAudit, purpose: direction, reason: 'invalid_request' },
        direction,
      );
    }
    const parsed = parseStrictIsoDateTime(body.occurredAt);
    if (!parsed) {
      throw await deny(
        400,
        'invalid_request',
        'occurredAt must be a valid ISO-8601 date-time with timezone',
        { ...earlyAudit, purpose: direction, reason: 'invalid_request' },
        direction,
      );
    }
    const maxFuture = now.getTime() + 5 * 60_000;
    const minPast = now.getTime() - 7 * 24 * 60 * 60_000;
    if (parsed.getTime() > maxFuture || parsed.getTime() < minPast) {
      throw await deny(
        400,
        'invalid_occurred_at',
        'occurredAt must be within the last 7 days and not in the future',
        { ...earlyAudit, purpose: direction, reason: 'invalid_occurred_at' },
        direction,
      );
    }
    occurredAt = parsed;
  }

  if (clientEventId) {
    const existing = await prisma.gateVerificationAudit.findUnique({
      where: { clientEventId },
    });
    if (existing) {
      if (
        existing.result !== 'ACCEPTED' ||
        existing.leaveRequestId !== leaveId ||
        existing.wardenId !== wardenId ||
        existing.purpose !== direction
      ) {
        throw await deny(
          409,
          'duplicate_client_event',
          'clientEventId was already used for a different gate action',
          {
            wardenId,
            method: 'MANUAL_OVERRIDE',
            leaveRequestId: existing.leaveRequestId,
            campusId: existing.campusId,
            studentId: existing.studentId,
            purpose: direction,
            reason: 'duplicate_client_event',
            identityVerified,
            offlineFallback,
            ip,
          },
          direction,
        );
      }
      const leave = await prisma.leaveRequest.findUnique({
        where: { id: leaveId },
        include: { student: { select: leaveStudentSelect } },
      });
      if (leave) {
        return {
          result: 'ACCEPTED',
          purpose: existing.purpose as GatePurpose,
          lateReturn: existing.lateReturn,
          lateReturnMinutes: existing.lateReturn ? leave.lateReturnMinutes : null,
          offlineFallback: existing.offlineFallback,
          leave,
        };
      }
    }
  }

  const leave = await prisma.leaveRequest.findUnique({
    where: { id: leaveId },
    include: {
      student: {
        select: {
          ...leaveStudentSelect,
          block: { select: { campusId: true } },
        },
      },
    },
  });
  if (!leave) {
    throw await deny(
      404,
      'leave_not_found',
      'Leave request not found',
      {
        ...earlyAudit,
        purpose: direction,
        reason: 'leave_not_found',
      },
      direction,
    );
  }

  const wardenCampus = await wardenCampusId(wardenId);
  const studentCampus = leave.student.block?.campusId ?? null;
  const auditBase: DenyAuditInput = {
    wardenId,
    campusId: wardenCampus,
    leaveRequestId: leave.id,
    studentId: leave.studentId,
    purpose: direction,
    method: 'MANUAL_OVERRIDE',
    reason,
    identityVerified,
    offlineFallback,
    occurredAt,
    clientEventId,
    ip,
  };

  if (!wardenCampus) {
    throw await deny(
      403,
      'campus_assignment_required',
      'A warden must be assigned to a campus block to record a gate override.',
      auditBase,
      direction,
    );
  }
  if (!studentCampus || studentCampus !== wardenCampus) {
    throw await deny(
      403,
      'campus_mismatch',
      'Student and warden are not on the same campus',
      auditBase,
      direction,
    );
  }

  // Judge lateness from the occurrence time, not the sync time. An offline
  // return stored before expectedReturn but uploaded after the overdue worker
  // fired must still be recorded as on time.
  const lateReturn =
    direction === 'RETURN' &&
    occurredAt.getTime() > leave.expectedReturn.getTime();
  const lateReturnMinutes =
    direction === 'RETURN' && lateReturn
      ? Math.max(
          1,
          Math.ceil(
            (occurredAt.getTime() - leave.expectedReturn.getTime()) / 60_000,
          ),
        )
      : null;

  let outcome: {
    leave: Prisma.LeaveRequestGetPayload<{
      include: { student: { select: typeof leaveStudentSelect } };
    }>;
    replayed: boolean;
    purpose: GatePurpose;
    offlineFallback: boolean;
    lateReturn: boolean;
  };
  try {
    outcome = await prisma.$transaction(async (tx) => {
      // Same per-leave lock as QR issuance/verification so a token cannot be
      // minted for a phase this override is about to end.
      await tx.$executeRaw`SELECT pg_advisory_xact_lock(hashtext(${`gate-pass:${leaveId}`}))`;
      if (clientEventId) {
        // Serialize duplicate offline sync attempts for the same client event.
        await tx.$executeRaw`SELECT pg_advisory_xact_lock(hashtext(${`gate-override:${clientEventId}`}))`;
        const duplicate = await tx.gateVerificationAudit.findUnique({
          where: { clientEventId },
        });
        if (duplicate) {
          if (
            duplicate.result === 'ACCEPTED' &&
            duplicate.leaveRequestId === leaveId &&
            duplicate.wardenId === wardenId &&
            duplicate.purpose === direction
          ) {
            return {
              leave: await tx.leaveRequest.findUniqueOrThrow({
                where: { id: leaveId },
                include: { student: { select: leaveStudentSelect } },
              }),
              replayed: true,
              purpose: direction,
              offlineFallback: duplicate.offlineFallback,
              lateReturn: duplicate.lateReturn,
            };
          }
          throw new GateServiceError(
            409,
            'duplicate_client_event',
            'clientEventId was already used for a different gate action',
          );
        }
      }

      const moved =
        direction === 'EXIT'
          ? await tx.leaveRequest.updateMany({
              where: { id: leave.id, status: 'APPROVED' },
              data: {
                status: 'DEPARTED',
                actualDeparture: occurredAt,
                departedGateBy: wardenId,
              },
            })
          : await tx.leaveRequest.updateMany({
              where: { id: leave.id, status: { in: ['DEPARTED', 'OVERDUE'] } },
              data: {
                status: 'RETURNED',
                actualReturn: occurredAt,
                returnedGateBy: wardenId,
                lateReturn,
                lateReturnMinutes,
              },
            });
      if (moved.count !== 1) {
        throw new GateServiceError(
          409,
          'invalid_transition',
          `Leave in ${leave.status} status cannot be moved by a ${direction} override`,
        );
      }

      await tx.gatePassToken.updateMany({
        where: {
          leaveRequestId: leaveId,
          purpose: direction,
          usedAt: null,
          revokedAt: null,
        },
        data: { revokedAt: now },
      });

      const after = await tx.leaveRequest.findUniqueOrThrow({
        where: { id: leaveId },
        include: { student: { select: leaveStudentSelect } },
      });

      await tx.gateVerificationAudit.create({
        data: {
          leaveRequestId: after.id,
          wardenId,
          campusId: wardenCampus,
          studentId: after.studentId,
          purpose: direction,
          method: 'MANUAL_OVERRIDE',
          result: 'ACCEPTED',
          reason,
          identityVerified: true,
          lateReturn,
          offlineFallback,
          occurredAt,
          clientEventId,
          ip,
        },
      });

      return {
        leave: after,
        replayed: false,
        purpose: direction,
        offlineFallback,
        lateReturn,
      };
    });
  } catch (error) {
    if (error instanceof GateServiceError) {
      await writeAudit(
        {
          ...auditBase,
          reason: error.code,
          // Never burn/reuse the unique clientEventId on a denied duplicate.
          clientEventId:
            error.code === 'duplicate_client_event' ? null : auditBase.clientEventId,
        },
        'DENIED',
      );
      gateVerificationsTotal.inc({
        purpose: direction,
        method: 'MANUAL_OVERRIDE',
        result: 'DENIED',
      });
      throw error;
    }
    throw error;
  }

  if (outcome.replayed) {
    return {
      result: 'ACCEPTED',
      purpose: outcome.purpose,
      lateReturn: outcome.lateReturn,
      lateReturnMinutes: outcome.lateReturn ? outcome.leave.lateReturnMinutes : null,
      offlineFallback: outcome.offlineFallback,
      leave: presentLeave(outcome.leave),
    };
  }

  const updated = outcome.leave;
  gateVerificationsTotal.inc({
    purpose: direction,
    method: 'MANUAL_OVERRIDE',
    result: 'ACCEPTED',
  });
  if (direction === 'EXIT') {
    leaveCurrentlyAway.inc();
    await announceTransition('DEPARTED', updated);
    logger.warn(
      { leaveId, wardenId, reason, offlineFallback },
      '[gate] manual override departure accepted',
    );
  } else {
    leaveCurrentlyAway.dec();
    await announceTransition('RETURNED', updated);
    logger.warn(
      { leaveId, wardenId, reason, offlineFallback, lateReturn },
      '[gate] manual override return accepted',
    );
  }

  return {
    result: 'ACCEPTED',
    purpose: direction,
    lateReturn,
    lateReturnMinutes,
    offlineFallback,
    leave: presentLeave(updated),
  };
}

export async function listGateAudit(
  wardenId: string,
  leaveId?: string,
  limitInput?: unknown,
) {
  const limitNum = Math.min(
    200,
    Math.max(1, Number.isInteger(Number(limitInput)) ? Number(limitInput) : 100),
  );
  return prisma.gateVerificationAudit.findMany({
    where: {
      wardenId,
      ...(leaveId && leaveId.trim() ? { leaveRequestId: leaveId.trim() } : {}),
    },
    orderBy: { createdAt: 'desc' },
    take: limitNum,
    select: {
      id: true,
      leaveRequestId: true,
      wardenId: true,
      deviceId: true,
      campusId: true,
      studentId: true,
      purpose: true,
      method: true,
      result: true,
      reason: true,
      identityVerified: true,
      lateReturn: true,
      offlineFallback: true,
      occurredAt: true,
      clientEventId: true,
      ip: true,
      createdAt: true,
    },
  });
}

export const gateInternal = {
  wardenCampusId,
  sha256Hex,
};
