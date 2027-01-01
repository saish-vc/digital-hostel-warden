/**
 * Feature flags evaluated per call (not at module load) so a test can flip one
 * in the same process, exactly like RATE_LIMIT_ENABLED in rateLimiters.ts.
 *
 * PARENT_APP_ENABLED:
 *   - "true"/"1"  -> on
 *   - "false"/"0" -> off
 *   - unset       -> ON in dev/test, OFF in production
 *
 * Production default-off is deliberate: the guardian surface touches minors'
 * data and must be enabled by an institution that has signed the data-sharing
 * policy, not by a deploy.
 */
export function isParentAppEnabled(env: NodeJS.ProcessEnv = process.env): boolean {
  const raw = env.PARENT_APP_ENABLED?.trim().toLowerCase();

  if (raw === 'true' || raw === '1') {
    return true;
  }
  if (raw === 'false' || raw === '0') {
    return false;
  }
  return env.NODE_ENV !== 'production';
}

/**
 * AI_VOICE_ENABLED:
 *   - "true"/"1"  -> on
 *   - "false"/"0" -> off
 *   - unset       -> ON in dev/test, OFF in production
 *
 * M2A is deterministic (no external model, no API key, no per-request cost),
 * but it is still an opt-in surface: production deployments enable it
 * deliberately and can flip it off at runtime as a kill switch. The student
 * app hides the mic when GET /ai/capabilities reports false, and POST
 * /ai/leave-draft returns 503 while disabled.
 */
export function isAiVoiceEnabled(env: NodeJS.ProcessEnv = process.env): boolean {
  const raw = env.AI_VOICE_ENABLED?.trim().toLowerCase();

  if (raw === 'true' || raw === '1') {
    return true;
  }
  if (raw === 'false' || raw === '0') {
    return false;
  }
  return env.NODE_ENV !== 'production';
}
