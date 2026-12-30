/**
 * Production startup guard.
 *
 * A deployment that copies .env.production.example and forgets to replace the
 * placeholders boots "successfully" while signing JWTs with a public secret or
 * 401-ing every Prometheus scrape. This guard turns both mistakes into a
 * failed revision instead of a silent security hole.
 *
 * Only enforced when NODE_ENV === "production": dev and the test suite use
 * throwaway values on purpose. Each entrypoint declares which settings it
 * actually consumes (the leave worker needs neither JWT nor SMS).
 */

const PLACEHOLDER = 'CHANGE-ME';

export interface GuardOptions {
  jwt?: boolean;
  metrics?: boolean;
  sms?: boolean;
  gate?: boolean;
}

export function productionEnvProblems(
  env: NodeJS.ProcessEnv,
  options: GuardOptions = { jwt: true, metrics: true, sms: true },
): string[] {
  if (env.NODE_ENV !== 'production') {
    return [];
  }

  // The local PM2 demo (`ecosystem.config.js`) runs with NODE_ENV=production
  // to match the deployed runtime, but deliberately uses the repository's
  // demo credentials. Only that runner sets this flag; the Dockerfile and the
  // Azure revision never do, so their guards still fail on placeholders.
  if (env.ALLOW_DEMO_SECRETS === '1') {
    return [];
  }

  const problems: string[] = [];

  if (options.jwt !== false) {
    if (!env.JWT_SECRET || env.JWT_SECRET.includes(PLACEHOLDER)) {
      problems.push('JWT_SECRET is missing or still contains CHANGE-ME');
    } else if (env.JWT_SECRET.length < 32) {
      problems.push('JWT_SECRET must be at least 32 characters');
    }
  }

  if (options.metrics !== false) {
    if (!env.METRICS_TOKEN || env.METRICS_TOKEN.includes(PLACEHOLDER)) {
      problems.push('METRICS_TOKEN is missing or still contains CHANGE-ME');
    }
  }

  if (options.gate !== false) {
    if (!env.GATE_DEVICE_KEY || env.GATE_DEVICE_KEY.includes(PLACEHOLDER)) {
      problems.push('GATE_DEVICE_KEY is missing or still contains CHANGE-ME');
    } else if (env.GATE_DEVICE_KEY.trim().length < 32) {
      problems.push('GATE_DEVICE_KEY must be at least 32 characters');
    }
  }

  if (options.sms !== false) {
    if (env.SMS_PROVIDER === 'mock') {
      problems.push('SMS_PROVIDER=mock is development-only; configure twilio');
    } else {
      const twilioVars = [
        'TWILIO_ACCOUNT_SID',
        'TWILIO_AUTH_TOKEN',
        'TWILIO_FROM_NUMBER',
        'WARDEN_ONCALL_PHONE',
      ] as const;
      for (const key of twilioVars) {
        const val = env[key];
        if (!val || val.includes(PLACEHOLDER)) {
          problems.push(`${key} is missing or still contains CHANGE-ME`);
        }
      }
      if (
        env.WARDEN_ONCALL_PHONE &&
        !env.WARDEN_ONCALL_PHONE.includes(PLACEHOLDER) &&
        !/^\+\d{7,15}$/.test(env.WARDEN_ONCALL_PHONE)
      ) {
        problems.push(
          'WARDEN_ONCALL_PHONE must be in E.164 format (+ followed by 7-15 digits)',
        );
      }
    }
  }

  return problems;
}

export function assertProductionEnv(
  env: NodeJS.ProcessEnv = process.env,
  options?: GuardOptions,
): void {
  const problems = productionEnvProblems(env, options);
  if (problems.length === 0) {
    return;
  }
  for (const problem of problems) {
    console.error(`[startup-guard] ${problem}`);
  }
  console.error('[startup-guard] refusing to boot with an unsafe configuration');
  process.exit(1);
}
