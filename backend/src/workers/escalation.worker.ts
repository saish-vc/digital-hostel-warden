import http from 'http';
import { Worker } from 'bullmq';
import { createRedisConnection } from '../config/redis';
import { prisma } from '../config/prisma';
import { logger } from '../config/logger';
import { register } from '../config/metrics';
import { assertProductionEnv } from '../config/validateEnv';
import type { EscalationJobData } from '../queues/escalation.queue';
import { processEscalationJob } from './escalation.processor';
import {
  RECONCILE_INTERVAL_MS,
  reconcilePendingEscalations,
} from './escalation.reconciler';

assertProductionEnv(process.env, { jwt: false, gate: false });

/**
 * Escalation worker — an INDEPENDENT process (npm run worker / worker:dev).
 * It must never import from src/index.ts: no Express, no Socket.IO, no
 * getters into the API's runtime. It talks to Postgres (Prisma) and sends
 * SMS. That keeps it independently startable/deployable.
 *
 * Uses its OWN Redis connection — a BullMQ Worker requires a dedicated,
 * separate connection (blocking commands); sharing one with the Queue is
 * undefined behavior.
 *
 * The job body lives in ./escalation.processor.ts so tests can call it
 * directly (see tests/escalation.test.ts).
 *
 * WHY THE WORKER RUNS ITS OWN /metrics HTTP SERVER (WORKER_METRICS_PORT,
 * default 4001):
 * Prometheus scrapes the three API instances (3001-3003). Counters that
 * increment inside THIS process — escalations_fired_total,
 * sms_sent_total{...} — live in this process's registry and would never be
 * scraped without an endpoint of its own. It is protected by the same
 * METRICS_TOKEN scheme as the API's /metrics endpoint (Authorization: Bearer
 * preferred; ?token=... retained for existing local scrapers).
 */
const WORKER_METRICS_PORT = Number(process.env.WORKER_METRICS_PORT ?? 4001);

const metricsServer = http.createServer(async (req, res) => {
  const requestUrl = new URL(req.url ?? '/', 'http://localhost');

  if (requestUrl.pathname === '/health') {
    res.writeHead(200, { 'Content-Type': 'application/json' });
    res.end(JSON.stringify({ status: 'ok' }));
    return;
  }

  if (requestUrl.pathname !== '/metrics') {
    res.writeHead(404).end();
    return;
  }

  const authHeader = req.headers.authorization;
  const bearer =
    typeof authHeader === 'string' && /^Bearer\s+/i.test(authHeader)
      ? authHeader.replace(/^Bearer\s+/i, '').trim()
      : '';
  const provided = bearer || requestUrl.searchParams.get('token') || '';
  const expected = process.env.METRICS_TOKEN;
  if (
    !expected ||
    provided.length === 0 ||
    !timingSafeEqualStrings(provided, expected)
  ) {
    res.writeHead(401, { 'Content-Type': 'application/json' });
    res.end(
      JSON.stringify({
        error: 'METRICS_TOKEN missing or invalid (use Authorization: Bearer <token> or ?token=...)',
      }),
    );
    return;
  }

  logger.info({ port: WORKER_METRICS_PORT }, '[worker] metrics scraped');

  res.setHeader('Content-Type', register.contentType);
  res.end(await register.metrics());
});

/** Length-independent constant-time compare (same scheme as src/app.ts). */
function timingSafeEqualStrings(a: string, b: string): boolean {
  const aBuf = Buffer.from(a, 'utf8');
  const bBuf = Buffer.from(b, 'utf8');
  if (aBuf.length !== bBuf.length) {
    return false;
  }
  return aBuf.equals(bBuf);
}

metricsServer.listen(WORKER_METRICS_PORT, () => {
  logger.info(
    { port: WORKER_METRICS_PORT },
    '[worker] /metrics listening (scrape target for Prometheus)',
  );
});

const workerConnection = createRedisConnection();

const worker = new Worker<EscalationJobData>('escalation', processEscalationJob, {
  connection: workerConnection,
  // Keep the concurrency modest: SMS sends are slow and must not
  // interleave retries in confusing ways during a live demo.
  concurrency: 1,
});

let reconcileTimer: NodeJS.Timeout | undefined;

function runReconciliation(): void {
  reconcilePendingEscalations().catch((error) => {
    logger.error(
      { err: error instanceof Error ? error.message : error },
      '[worker] escalation reconciliation failed',
    );
  });
}

worker.on('ready', () => {
  logger.info({ queue: 'escalation' }, '[worker] Escalation worker ready');
  runReconciliation();
  if (!reconcileTimer) {
    reconcileTimer = setInterval(runReconciliation, RECONCILE_INTERVAL_MS);
    reconcileTimer.unref();
  }
});

worker.on('failed', (job, error) => {
  // THE alarm feeding channel: removeOnFail keeps these jobs and the
  // API-side bullmq_jobs{state="failed"} gauge + EscalationFailuresHigh
  // alert fire from them.
  logger.error(
    { jobId: job?.id ?? '?', err: error.message },
    `[worker] escalation job ${job?.id ?? '?'} failed: ${error.message}`,
  );
});

worker.on('error', (error) => {
  // Failed *attempts* surface as 'failed'; this catches internal worker
  // problems (e.g. a Redis hiccup) without killing the process.
  logger.error({ err: error.message }, '[worker] worker error');
});

async function shutdown(signal: string): Promise<void> {
  logger.info({ signal }, '[worker] signal received, closing worker');
  if (reconcileTimer) {
    clearInterval(reconcileTimer);
    reconcileTimer = undefined;
  }
  metricsServer.close();
  try {
    // Await close() so any in-flight job attempt finishes cleanly and the
    // worker stops itself pulling new jobs before the process exits.
    await worker.close();
  } finally {
    prisma
      .$disconnect()
      .catch(() => undefined)
      .finally(() => process.exit(0));
  }
}

process.on('SIGINT', () => void shutdown('SIGINT'));
process.on('SIGTERM', () => void shutdown('SIGTERM'));
