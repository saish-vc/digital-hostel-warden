import { prisma } from '../config/prisma';

/**
 * One-glance child status for the guardian home screen.
 *
 * Priority is deliberate: an active SOS outranks a missed curfew, which
 * outranks "away on an approved leave", which outranks SAFE. The parent app
 * must never show a calm state while an emergency is open.
 */

export type ChildStatus = 'SAFE' | 'ACTIVE_SOS' | 'OVERDUE' | 'AWAY';

export interface StatusAlert {
  id: string;
  type: string;
  status: string;
  createdAt: Date;
  acknowledgedAt: Date | null;
  resolvedAt: Date | null;
}

export interface StatusLeave {
  id: string;
  type: string;
  status: string;
  departureTime: Date;
  expectedReturn: Date;
  actualDeparture: Date | null;
  actualReturn: Date | null;
  updatedAt: Date;
}

export interface ChildSnapshot {
  status: ChildStatus;
  updatedAt: Date;
  activeAlert: StatusAlert | null;
  activeLeave: StatusLeave | null;
}

const ACTIVE_ALERT_STATUSES = new Set(['PENDING', 'ACKNOWLEDGED']);

export function computeChildStatus(
  alerts: readonly StatusAlert[],
  leaves: readonly StatusLeave[],
  now: Date = new Date(),
): ChildSnapshot {
  const activeAlert =
    [...alerts]
      .filter((alert) => ACTIVE_ALERT_STATUSES.has(alert.status))
      .sort((a, b) => b.createdAt.getTime() - a.createdAt.getTime())[0] ?? null;

  const overdueLeave =
    [...leaves]
      .filter(
        (leave) =>
          leave.status === 'OVERDUE' ||
          (leave.status === 'DEPARTED' && leave.expectedReturn.getTime() < now.getTime()),
      )
      .sort((a, b) => b.expectedReturn.getTime() - a.expectedReturn.getTime())[0] ?? null;

  const awayLeave =
    [...leaves]
      .filter((leave) => leave.status === 'DEPARTED')
      .sort((a, b) => b.departureTime.getTime() - a.departureTime.getTime())[0] ?? null;

  if (activeAlert) {
    const updatedAt = activeAlert.acknowledgedAt ?? activeAlert.createdAt;
    return { status: 'ACTIVE_SOS', updatedAt, activeAlert, activeLeave: overdueLeave ?? awayLeave };
  }

  if (overdueLeave) {
    const updatedAt =
      overdueLeave.actualDeparture ??
      (overdueLeave.expectedReturn.getTime() > overdueLeave.updatedAt.getTime()
        ? overdueLeave.expectedReturn
        : overdueLeave.updatedAt);
    return { status: 'OVERDUE', updatedAt, activeAlert: null, activeLeave: overdueLeave };
  }

  if (awayLeave) {
    const updatedAt = awayLeave.actualDeparture ?? awayLeave.departureTime;
    return { status: 'AWAY', updatedAt, activeAlert: null, activeLeave: awayLeave };
  }

  return { status: 'SAFE', updatedAt: now, activeAlert: null, activeLeave: null };
}

const statusAlertSelect = {
  id: true,
  type: true,
  status: true,
  createdAt: true,
  acknowledgedAt: true,
  resolvedAt: true,
} as const;

const statusLeaveSelect = {
  id: true,
  type: true,
  status: true,
  departureTime: true,
  expectedReturn: true,
  actualDeparture: true,
  actualReturn: true,
  updatedAt: true,
} as const;

/**
 * Batch status lookup for GET /parent/children. Two queries total regardless
 * of how many children the guardian has, then grouping in memory.
 */
export async function loadStatusSnapshots(
  studentIds: readonly string[],
  now: Date = new Date(),
): Promise<Map<string, ChildSnapshot>> {
  const result = new Map<string, ChildSnapshot>();
  if (studentIds.length === 0) {
    return result;
  }

  const [alerts, leaves] = await Promise.all([
    prisma.emergencyAlert.findMany({
      where: {
        studentId: { in: [...studentIds] },
        status: { in: [...ACTIVE_ALERT_STATUSES] },
      },
      select: { ...statusAlertSelect, studentId: true },
      orderBy: { createdAt: 'desc' },
    }),
    prisma.leaveRequest.findMany({
      where: {
        studentId: { in: [...studentIds] },
        OR: [{ status: 'DEPARTED' }, { status: 'OVERDUE' }],
      },
      select: { ...statusLeaveSelect, studentId: true },
      orderBy: { expectedReturn: 'desc' },
    }),
  ]);

  const alertsByStudent = new Map<string, StatusAlert[]>();
  for (const alert of alerts) {
    const list = alertsByStudent.get(alert.studentId) ?? [];
    list.push(alert);
    alertsByStudent.set(alert.studentId, list);
  }

  const leavesByStudent = new Map<string, StatusLeave[]>();
  for (const leave of leaves) {
    const list = leavesByStudent.get(leave.studentId) ?? [];
    list.push(leave);
    leavesByStudent.set(leave.studentId, list);
  }

  for (const studentId of studentIds) {
    result.set(
      studentId,
      computeChildStatus(
        alertsByStudent.get(studentId) ?? [],
        leavesByStudent.get(studentId) ?? [],
        now,
      ),
    );
  }

  return result;
}
