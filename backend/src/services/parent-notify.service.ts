import type { MulticastMessage } from 'firebase-admin/messaging';
import { prisma } from '../config/prisma';
import { logger } from '../config/logger';
import { fcmMessaging } from '../config/firebase';
import { getIO } from '../sockets';

/**
 * Guardian fan-out for alert/leave state transitions.
 *
 * Two independent channels, both best-effort:
 *  1. Socket.IO -> each ACTIVE guardian's own `parent:<parentId>` room. The
 *     active link is re-read on every event, so revoking a link stops socket
 *     delivery immediately without waiting for the socket to reconnect.
 *  2. FCM -> ParentDeviceToken rows, DATA-ONLY and PII-free. The device builds
 *     the notification copy locally, so a push never carries a child's name,
 *     room, location or a warden's identity.
 *
 * A failure here must never fail the SOS/leave write. Callers use the
 * fire-and-forget helper at the bottom (same philosophy as sendAlertPush).
 */

export type GuardianEventKind = 'ALERT' | 'LEAVE';
export type GuardianEventAction =
  | 'CREATED'
  | 'ACKNOWLEDGED'
  | 'RESOLVED'
  | 'APPROVED'
  | 'REJECTED'
  | 'DEPARTED'
  | 'RETURNED'
  | 'OVERDUE'
  | 'CANCELLED';

export interface GuardianEvent {
  kind: GuardianEventKind;
  action: GuardianEventAction;
  studentId: string;
  resourceId: string;
  status: string;
  occurredAt?: Date;
  /**
   * Bypasses quiet hours. Set for an open SOS (PENDING/ACKNOWLEDGED) and an
   * overdue return, never for routine leave updates.
   */
  urgent?: boolean;
}

const FATAL_TOKEN_CODES = new Set([
  'messaging/registration-token-not-registered',
  'messaging/invalid-registration-token',
  'messaging/invalid-argument',
  'messaging/sender-id-mismatch',
]);

const MAX_TOKENS_PER_SEND = 500;

function errorCode(error: unknown): string {
  if (error && typeof error === 'object' && 'code' in error) {
    return String((error as { code: unknown }).code);
  }
  return '';
}

/** Minutes since local midnight in an IANA timezone, or null if invalid. */
function localMinutes(now: Date, timezone: string): number | null {
  try {
    const parts = new Intl.DateTimeFormat('en-GB', {
      timeZone: timezone,
      hour: '2-digit',
      minute: '2-digit',
      hour12: false,
    }).formatToParts(now);
    const hour = Number(parts.find((part) => part.type === 'hour')?.value);
    const minute = Number(parts.find((part) => part.type === 'minute')?.value);
    if (!Number.isInteger(hour) || !Number.isInteger(minute)) {
      return null;
    }
    return hour * 60 + minute;
  } catch {
    return null;
  }
}

export function parseQuietHour(value: unknown): string | null {
  if (typeof value !== 'string') {
    return null;
  }
  const match = /^([01]\d|2[0-3]):([0-5]\d)$/.exec(value.trim());
  return match ? `${match[1]}:${match[2]}` : null;
}

export function isValidTimezone(value: unknown): value is string {
  if (typeof value !== 'string' || value.trim() === '') {
    return false;
  }
  try {
    new Intl.DateTimeFormat('en-GB', { timeZone: value });
    return true;
  } catch {
    return false;
  }
}

/**
 * Quiet hours are parent-local and may cross midnight (22:00 -> 07:00).
 * `start === end` means "not configured" rather than "all day".
 */
export function isWithinQuietHours(
  now: Date,
  start: string | null,
  end: string | null,
  timezone: string,
): boolean {
  if (!start || !end || start === end) {
    return false;
  }
  const startMinutes = Number(start.slice(0, 2)) * 60 + Number(start.slice(3, 5));
  const endMinutes = Number(end.slice(0, 2)) * 60 + Number(end.slice(3, 5));
  const current = localMinutes(now, timezone);
  if (current === null) {
    return false;
  }
  return startMinutes < endMinutes
    ? current >= startMinutes && current < endMinutes
    : current >= startMinutes || current < endMinutes;
}

function eventName(event: GuardianEvent): string {
  if (event.kind === 'ALERT') {
    return event.action === 'CREATED' ? 'child:alert:new' : 'child:alert:updated';
  }
  return 'child:leave:updated';
}

function deepLink(event: GuardianEvent): string {
  const base = 'hostelguard-parent://child';
  if (event.kind === 'ALERT') {
    return `${base}/${event.studentId}/alerts/${event.resourceId}`;
  }
  return `${base}/${event.studentId}/leaves/${event.resourceId}`;
}

function buildParentPush(event: GuardianEvent): Omit<MulticastMessage, 'tokens'> {
  const occurredAt = (event.occurredAt ?? new Date()).toISOString();
  return {
    // DATA-ONLY on purpose: no child name, no room, no location, no warden.
    data: {
      type: event.kind,
      action: event.action,
      childId: event.studentId,
      resourceId: event.resourceId,
      status: event.status,
      ts: occurredAt,
      url: deepLink(event),
    },
    android: {
      priority: 'high',
      ttl: 300_000,
    },
    webpush: {
      headers: { Urgency: event.urgent ? 'high' : 'normal', TTL: '300' },
    },
  };
}

async function deleteDeadTokens(tokens: readonly string[]): Promise<void> {
  if (tokens.length === 0) {
    return;
  }
  await prisma.parentDeviceToken
    .deleteMany({ where: { token: { in: [...tokens] } } })
    .catch((error) => {
      logger.error({ err: error }, '[parent-push] failed to delete dead token(s)');
    });
}

async function sendPush(
  tokens: readonly string[],
  event: GuardianEvent,
): Promise<void> {
  const messaging = fcmMessaging;
  if (!messaging || tokens.length === 0) {
    return;
  }

  const base = buildParentPush(event);
  const dead: string[] = [];

  for (let i = 0; i < tokens.length; i += MAX_TOKENS_PER_SEND) {
    const chunk = tokens.slice(i, i + MAX_TOKENS_PER_SEND);
    try {
      const response = await messaging.sendEachForMulticast({ ...base, tokens: chunk });
      response.responses.forEach((result, index) => {
        if (result.success) {
          return;
        }
        const code = errorCode(result.error);
        if (FATAL_TOKEN_CODES.has(code) && chunk[index]) {
          dead.push(chunk[index]!);
        } else {
          logger.warn(
            { code, event: event.action },
            '[parent-push] push failed (token kept)',
          );
        }
      });
    } catch (error) {
      logger.warn(
        {
          code: errorCode(error) || 'network-error',
          err: error instanceof Error ? error.message : String(error),
        },
        '[parent-push] chunk send failed',
      );
    }
  }

  await deleteDeadTokens(dead);
}

/**
 * Resolve every ACTIVE guardian link for a student and deliver the event. All
 * failures are caught by the entry point; this function's own database read
 * is the only thing that can reject.
 */
async function runNotifyGuardians(event: GuardianEvent): Promise<void> {
  const links = await prisma.parentStudentLink.findMany({
    where: { studentId: event.studentId, status: 'ACTIVE' },
    select: {
      parent: {
        select: {
          id: true,
          notificationsEnabled: true,
          quietHoursStart: true,
          quietHoursEnd: true,
          timezone: true,
          deviceTokens: { select: { token: true } },
        },
      },
    },
  });

  if (links.length === 0) {
    return;
  }

  // Emit to the guardian rooms of the ACTIVE links resolved above. A revoked
  // link is absent from `links` on the very next event, so its sockets stop
  // receiving even though they remain connected.
  const parentRooms = [...new Set(links.map((link) => `parent:${link.parent.id}`))];
  try {
    getIO().to(parentRooms).emit(eventName(event), {
      childId: event.studentId,
      resourceId: event.resourceId,
      type: event.kind,
      action: event.action,
      status: event.status,
      occurredAt: (event.occurredAt ?? new Date()).toISOString(),
    });
  } catch (error) {
    // Workers have no Socket.IO server; that is expected and non-fatal.
    logger.debug(
      { err: error instanceof Error ? error.message : error },
      '[parent-socket] emit skipped (no server)',
    );
  }

  const now = event.occurredAt ?? new Date();
  const tokens: string[] = [];
  for (const { parent } of links) {
    if (!parent.notificationsEnabled) {
      continue;
    }
    if (
      !event.urgent &&
      isWithinQuietHours(
        now,
        parent.quietHoursStart,
        parent.quietHoursEnd,
        parent.timezone,
      )
    ) {
      continue;
    }
    for (const token of parent.deviceTokens) {
      tokens.push(token.token);
    }
  }

  await sendPush(tokens, event);
}

/**
 * Fire-and-forget entry point used by the alert/leave routes and the leave
 * overdue worker. Returns immediately; every rejection is logged.
 */
export function notifyGuardians(event: GuardianEvent): void {
  void runNotifyGuardians(event).catch((error) => {
    logger.warn(
      {
        studentId: event.studentId,
        resourceId: event.resourceId,
        err: error instanceof Error ? error.message : error,
      },
      '[parent-notify] guardian fan-out failed (original write unaffected)',
    );
  });
}
