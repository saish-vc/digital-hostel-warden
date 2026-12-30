import { Router, type Request, type Response } from 'express';
import { logger } from '../config/logger';
import { authenticate, requireRole } from '../middleware/auth';
import { gateQrLimiter } from '../middleware/rateLimiters';
import {
  createGateChallenge,
  enrollGateDevice,
  GateServiceError,
  listGateAudit,
  listGateDevices,
  manualGateOverride,
  revokeGateDevice,
  verifyGateQr,
} from '../services/gate-verification.service';

const router = Router();

function bodyOf(req: Request): Record<string, unknown> {
  return req.body && typeof req.body === 'object' && !Array.isArray(req.body)
    ? (req.body as Record<string, unknown>)
    : {};
}

function param(req: Request, name: string): string {
  const value = req.params[name];
  return Array.isArray(value) ? value[0] ?? '' : value ?? '';
}

function fail(res: Response, error: unknown, context: string): void {
  if (error instanceof GateServiceError) {
    res.status(error.status).json({ error: error.message, code: error.code });
    return;
  }
  logger.error(
    { err: error instanceof Error ? error.message : error },
    `[gate] ${context} failed`,
  );
  res.status(500).json({ error: 'Gate verification failed' });
}

router.use((_req, res, next) => {
  // Gate responses include rotating pass tokens, one-time device secrets and
  // movement audit data: never let a browser/proxy cache them.
  res.setHeader('Cache-Control', 'no-store');
  res.setHeader('Pragma', 'no-cache');
  next();
});

router.use(authenticate, requireRole('WARDEN'));

// ---------------------------------------------------------------------------
// Enrolled gate devices (campus-bound, warden-owned)
// ---------------------------------------------------------------------------

router.post('/devices', async (req: Request, res: Response): Promise<void> => {
  try {
    const body = bodyOf(req);
    const enrolled = await enrollGateDevice(req.user!.id, body.label);
    res.status(201).json(enrolled);
  } catch (error) {
    fail(res, error, 'device enrollment');
  }
});

router.get('/devices', async (req: Request, res: Response): Promise<void> => {
  try {
    res.json(await listGateDevices(req.user!.id));
  } catch (error) {
    fail(res, error, 'device list');
  }
});

router.delete('/devices/:id', async (req: Request, res: Response): Promise<void> => {
  try {
    await revokeGateDevice(req.user!.id, param(req, 'id'));
    res.json({ ok: true });
  } catch (error) {
    fail(res, error, 'device revoke');
  }
});

// ---------------------------------------------------------------------------
// Single-use HMAC device challenge
// ---------------------------------------------------------------------------

router.post('/challenge', gateQrLimiter, async (req: Request, res: Response): Promise<void> => {
  try {
    const body = bodyOf(req);
    res.status(201).json(await createGateChallenge(req.user!.id, body.deviceId));
  } catch (error) {
    fail(res, error, 'challenge');
  }
});

// ---------------------------------------------------------------------------
// Online QR verification
// ---------------------------------------------------------------------------

router.post('/verify', gateQrLimiter, async (req: Request, res: Response): Promise<void> => {
  try {
    const result = await verifyGateQr({
      wardenId: req.user!.id,
      body: bodyOf(req),
      ip: req.ip ?? null,
    });
    res.json(result);
  } catch (error) {
    fail(res, error, 'verification');
  }
});

// ---------------------------------------------------------------------------
// Audited manual override (including offline-return sync)
// ---------------------------------------------------------------------------

router.post('/override', async (req: Request, res: Response): Promise<void> => {
  try {
    const result = await manualGateOverride({
      wardenId: req.user!.id,
      body: bodyOf(req),
      ip: req.ip ?? null,
    });
    res.json(result);
  } catch (error) {
    fail(res, error, 'manual override');
  }
});

// ---------------------------------------------------------------------------
// Audit trail (own actions; never exposes device secrets)
// ---------------------------------------------------------------------------

router.get('/audit', async (req: Request, res: Response): Promise<void> => {
  try {
    const leaveId = typeof req.query.leaveId === 'string' ? req.query.leaveId : undefined;
    res.json(await listGateAudit(req.user!.id, leaveId, req.query.limit));
  } catch (error) {
    fail(res, error, 'audit');
  }
});

export default router;
