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
