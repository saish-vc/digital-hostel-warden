import http from 'http';
import { Worker, Queue } from 'bullmq';
import { createRedisConnection } from '../config/redis';
import { logger } from '../config/logger';
import { register } from '../config/metrics';
import { assertProductionEnv } from '../config/validateEnv';
import { markOverdueLeaves } from './leave-overdue.processor';

assertProductionEnv(process.env, { jwt: false, sms: false, gate: false });

/**
 * Leave-overdue worker — scans for DEPARTED leaves whose expectedReturn
 * has passed and marks them OVERDUE every 5 minutes via a BullMQ repeatable job.
 *
 * Independent process, same pattern as escalation.worker.ts.
 */

const WORKER_METRICS_PORT = Number(process.env.LEAVE_WORKER_METRICS_PORT ?? 4002);

// ---------------------------------------------------------------------------
// Metrics HTTP server (same pattern as escalation worker)
// ---------------------------------------------------------------------------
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

  res.setHeader('Content-Type', register.contentType);
  res.end(await register.metrics());
});

/** Length-independent constant-time compare. */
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
    '[leave-worker] /metrics listening',
  );
});

// ---------------------------------------------------------------------------
// Queue + Worker
// ---------------------------------------------------------------------------
const connection = createRedisConnection();

const leaveOverdueQueue = new Queue('leave-overdue', { connection: connection.duplicate() });

// Add a repeatable job that fires every 5 minutes
void leaveOverdueQueue.upsertJobScheduler(
  'scan-overdue-returns',
  { every: 5 * 60 * 1000 },
  {
    name: 'scan-overdue',
    opts: {
      removeOnComplete: { count: 10 },
      removeOnFail: { count: 50 },
    },
  },
).then(() => {
  logger.info('[leave-worker] repeatable overdue scan scheduled (every 5m)');
}).catch((err) => {
  logger.error({ err }, '[leave-worker] failed to register repeatable job');
});

const worker = new Worker(
  'leave-overdue',
  async () => {
    await markOverdueLeaves();
  },
  { connection, concurrency: 1 },
);

worker.on('ready', () => {
  logger.info('[leave-worker] leave-overdue worker ready');
});

worker.on('failed', (job, error) => {
  logger.error(
    { jobId: job?.id ?? '?', err: error.message },
    `[leave-worker] job failed: ${error.message}`,
  );
});

worker.on('error', (error) => {
  logger.error({ err: error.message }, '[leave-worker] worker error');
});
