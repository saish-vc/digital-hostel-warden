import { Router, type NextFunction, type Request, type Response } from 'express';
import { logger } from '../config/logger';
import { isAiVoiceEnabled } from '../config/features';
import { authenticate, requireRole } from '../middleware/auth';
import { leaveDraftLimiter } from '../middleware/rateLimiters';
import {
  LEAVE_DRAFT_LOCALES,
  MAX_LEAVE_DRAFT_TRANSCRIPT_LENGTH,
  buildLeaveDraft,
  type LeaveDraftLocale,
} from '../services/leave-draft.service';

const router = Router();

const REFERENCE_NOW_MAX_SKEW_MS = 10 * 60 * 1000;
const MAX_TIMEZONE_OFFSET_MINUTES = 14 * 60;

// Every /ai response, including 401/403/429/503, must never be cached.
router.use((_req: Request, res: Response, next: NextFunction) => {
  res.setHeader('Cache-Control', 'no-store');
  next();
});

function isValidLocale(value: unknown): value is LeaveDraftLocale {
  return (
    typeof value === 'string' &&
    (LEAVE_DRAFT_LOCALES as readonly string[]).includes(value)
  );
}

function sendVoiceDisabled(res: Response): void {
  res.status(503).json({
    error: 'Voice leave draft is not enabled',
    code: 'ai_voice_disabled',
  });
}

// Reject disabled requests before the per-student limiter so flipping the flag
// off gives a deterministic 503 without consuming a student's voice budget.
function requireVoiceEnabled(_req: Request, res: Response, next: NextFunction): void {
  if (!isAiVoiceEnabled()) {
    sendVoiceDisabled(res);
    return;
  }
  next();
}

/**
 * GET /ai/capabilities
 *
 * Any authenticated client may ask which optional assistive features are
 * enabled. The student app uses this to decide whether to show the mic; a
 * false result or an old server (404) simply leaves the manual form intact.
 */
router.get('/capabilities', authenticate, (_req: Request, res: Response) => {
  res.json({ voiceLeaveDraft: isAiVoiceEnabled() });
});

/**
 * POST /ai/leave-draft
 *
 * Deterministic, zero-cost voice-to-leave draft (M2A). Reads nothing from the
 * database and writes nothing: it validates the request, turns the transcript
 * into a candidate form draft, and returns it. The student still reviews the
 * prefilled form and submits through the normal POST /leaves flow.
 *
 * Requests and responses are untrusted user content; no transcript, reason or
 * destination is logged by default. Only anonymous metadata (outcome, missing
 * field names, locale, duration) is logged.
 */
router.post(
  '/leave-draft',
  authenticate,
  requireRole('STUDENT'),
  requireVoiceEnabled,
  leaveDraftLimiter,
  (req: Request, res: Response): void => {
    const startedAt = Date.now();

    const {
      transcript,
      locale,
      referenceNow,
      timezoneOffsetMinutes,
    } = req.body ?? {};

    if (
      typeof transcript !== 'string' ||
      transcript.trim().length === 0 ||
      transcript.trim().length > MAX_LEAVE_DRAFT_TRANSCRIPT_LENGTH
    ) {
      res.status(400).json({
        error: `transcript must be 1-${MAX_LEAVE_DRAFT_TRANSCRIPT_LENGTH} characters`,
      });
      return;
    }

    if (!isValidLocale(locale)) {
      res.status(400).json({
        error: `locale must be one of: ${LEAVE_DRAFT_LOCALES.join(', ')}`,
      });
      return;
    }

    if (
      typeof timezoneOffsetMinutes !== 'number' ||
      !Number.isInteger(timezoneOffsetMinutes) ||
      Math.abs(timezoneOffsetMinutes) > MAX_TIMEZONE_OFFSET_MINUTES
    ) {
      res.status(400).json({
        error: 'timezoneOffsetMinutes must be an integer between -840 and 840',
      });
      return;
    }

    if (typeof referenceNow !== 'string' || referenceNow.trim() === '') {
      res.status(400).json({ error: 'referenceNow must be an ISO timestamp' });
      return;
    }

    const referenceDate = new Date(referenceNow);
    if (Number.isNaN(referenceDate.getTime())) {
      res.status(400).json({ error: 'referenceNow must be an ISO timestamp' });
      return;
    }

    if (Math.abs(referenceDate.getTime() - Date.now()) > REFERENCE_NOW_MAX_SKEW_MS) {
      res.status(400).json({
        error: 'referenceNow is too far from server time',
      });
      return;
    }

    try {
      const draft = buildLeaveDraft({
        transcript,
        locale,
        referenceNow: referenceDate,
        timezoneOffsetMinutes,
      });

      logger.info(
        {
          studentId: req.user?.id,
          locale,
          provider: 'rule_based',
          outcome: draft.missingFields.length === 0 ? 'complete' : 'partial',
          missingFields: draft.missingFields,
          durationMs: Date.now() - startedAt,
        },
        '[ai] leave draft prepared',
      );

      res.json(draft);
    } catch (error) {
      logger.error(
        { err: error, studentId: req.user?.id },
        '[ai] leave draft failed',
      );
      res.status(500).json({ error: 'Could not prepare the leave draft' });
    }
  },
);

export default router;
