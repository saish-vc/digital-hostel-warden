import type { Queue } from 'bullmq';
import { prisma } from '../config/prisma';
import { logger } from '../config/logger';
import {
  ESCALATION_DELAY_MS,
  type EscalationJobData,
  escalationJobId,
  escalationQueue,
} from '../queues/escalation.queue';

export const RECONCILE_INTERVAL_MS = 30_000;

export interface ReconcileResult {
  checked: number;
  enqueuedImmediate: number;
  enqueuedDelayed: number;
}

/**
 * Reconcile BullMQ escalation jobs against PostgreSQL (the source of truth).
 *
 * If Redis lost data (restart, failover, eviction, or failed enqueue during an
 * outage), PENDING alerts with `escalatedAt: null` would otherwise never send an
 * SMS. Using the deterministic `escalationJobId(alert.id)` guarantees BullMQ
 * deduplicates against any job that is already scheduled or active.
 */
export async function reconcilePendingEscalations(
  queue: Queue<EscalationJobData> = escalationQueue,
  delayMs: number = ESCALATION_DELAY_MS,
  now: number = Date.now(),
): Promise<ReconcileResult> {
  const pending = await prisma.emergencyAlert.findMany({
    where: { status: 'PENDING', escalatedAt: null },
    select: { id: true, createdAt: true },
  });

  let enqueuedImmediate = 0;
  let enqueuedDelayed = 0;

  for (const alert of pending) {
    const ageMs = Math.max(0, now - alert.createdAt.getTime());
    const remainingMs = Math.max(0, delayMs - ageMs);

    await queue.add(
      'escalation',
      { alertId: alert.id },
      {
        delay: remainingMs,
        jobId: escalationJobId(alert.id),
      },
    );

    if (remainingMs === 0) {
      enqueuedImmediate++;
    } else {
      enqueuedDelayed++;
    }
  }

  if (pending.length > 0) {
    logger.info(
      {
        checked: pending.length,
        enqueuedImmediate,
        enqueuedDelayed,
      },
      '[worker] reconciled pending escalations from Postgres',
    );
  }

  return {
    checked: pending.length,
    enqueuedImmediate,
    enqueuedDelayed,
  };
}
