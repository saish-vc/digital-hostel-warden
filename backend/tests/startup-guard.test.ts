/**
 * WHY THIS FILE EXISTS
 * A production revision that keeps CHANGE-ME placeholders, or ships
 * SMS_PROVIDER=mock, must fail to boot instead of silently signing tokens
 * with a public secret. TRUST_PROXY_HOPS is also validated here because a bad
 * value makes express-rate-limit refuse the app at runtime.
 */
import { describe, expect, it } from 'vitest';
import { resolveTrustProxyHops } from '../src/app';
import { productionEnvProblems } from '../src/config/validateEnv';

const base: NodeJS.ProcessEnv = {
  NODE_ENV: 'production',
  JWT_SECRET: 'a'.repeat(48),
  METRICS_TOKEN: 'm'.repeat(32),
  GATE_DEVICE_KEY: 'g'.repeat(48),
  SMS_PROVIDER: 'twilio',
  TWILIO_ACCOUNT_SID: 'AC00000000000000000000000000000000',
  TWILIO_AUTH_TOKEN: 'test-auth-token-placeholder',
  TWILIO_FROM_NUMBER: '+15550000001',
  WARDEN_ONCALL_PHONE: '+15550000002',
};

describe('productionEnvProblems', () => {
  it('passes a complete production environment', () => {
    expect(productionEnvProblems(base)).toEqual([]);
  });

  it('ignores non-production environments', () => {
    expect(
      productionEnvProblems({
        NODE_ENV: 'test',
        JWT_SECRET: 'CHANGE-ME',
        SMS_PROVIDER: 'mock',
      }),
    ).toEqual([]);
  });

  it('can be skipped only by the explicit local-demo flag', () => {
    expect(
      productionEnvProblems({
        NODE_ENV: 'production',
        ALLOW_DEMO_SECRETS: '1',
        JWT_SECRET: 'CHANGE-ME',
      }),
    ).toEqual([]);

    expect(
      productionEnvProblems({
        NODE_ENV: 'production',
        ALLOW_DEMO_SECRETS: 'true',
        JWT_SECRET: 'CHANGE-ME',
      }),
    ).not.toEqual([]);
  });

  it('rejects CHANGE-ME placeholders and a short JWT secret', () => {
    expect(
      productionEnvProblems({ ...base, JWT_SECRET: 'CHANGE-ME-jwt' }),
    ).toContain('JWT_SECRET is missing or still contains CHANGE-ME');

    expect(productionEnvProblems({ ...base, JWT_SECRET: 'short' })).toContain(
      'JWT_SECRET must be at least 32 characters',
    );

    expect(
      productionEnvProblems({ ...base, METRICS_TOKEN: 'CHANGE-ME-metrics' }),
    ).toContain('METRICS_TOKEN is missing or still contains CHANGE-ME');
  });

  it('rejects missing, placeholder or short GATE_DEVICE_KEY', () => {
    expect(
      productionEnvProblems({ ...base, GATE_DEVICE_KEY: '' }),
    ).toContain('GATE_DEVICE_KEY is missing or still contains CHANGE-ME');
    expect(
      productionEnvProblems({ ...base, GATE_DEVICE_KEY: 'CHANGE-ME-gate-key' }),
    ).toContain('GATE_DEVICE_KEY is missing or still contains CHANGE-ME');
    expect(
      productionEnvProblems({ ...base, GATE_DEVICE_KEY: 'too-short' }),
    ).toContain('GATE_DEVICE_KEY must be at least 32 characters');
  });

  it('rejects SMS_PROVIDER=mock', () => {
    expect(productionEnvProblems({ ...base, SMS_PROVIDER: 'mock' })).toContain(
      'SMS_PROVIDER=mock is development-only; configure twilio',
    );
  });

  it('rejects missing Twilio credentials and invalid WARDEN_ONCALL_PHONE', () => {
    expect(
      productionEnvProblems({ ...base, TWILIO_ACCOUNT_SID: '' }),
    ).toContain('TWILIO_ACCOUNT_SID is missing or still contains CHANGE-ME');
    expect(
      productionEnvProblems({ ...base, WARDEN_ONCALL_PHONE: '9999999999' }),
    ).toContain(
      'WARDEN_ONCALL_PHONE must be in E.164 format (+ followed by 7-15 digits)',
    );
  });

  it('only enforces the settings a worker actually consumes', () => {
    expect(
      productionEnvProblems(
        { NODE_ENV: 'production', METRICS_TOKEN: 'm'.repeat(32) },
        { jwt: false, sms: false, gate: false },
      ),
    ).toEqual([]);
  });
});

describe('resolveTrustProxyHops', () => {
  it('defaults to one hop', () => {
    expect(resolveTrustProxyHops({})).toBe(1);
  });

  it('accepts zero and positive integers', () => {
    expect(resolveTrustProxyHops({ TRUST_PROXY_HOPS: '0' })).toBe(0);
    expect(resolveTrustProxyHops({ TRUST_PROXY_HOPS: '2' })).toBe(2);
  });

  it('rejects booleans and fractions so rate-limit validation stays happy', () => {
    expect(() => resolveTrustProxyHops({ TRUST_PROXY_HOPS: 'true' })).toThrow();
    expect(() => resolveTrustProxyHops({ TRUST_PROXY_HOPS: '1.5' })).toThrow();
    expect(() => resolveTrustProxyHops({ TRUST_PROXY_HOPS: '-1' })).toThrow();
  });
});
