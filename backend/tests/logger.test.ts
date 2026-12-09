import { PassThrough } from 'stream';
import { describe, expect, it } from 'vitest';
import { createLogger } from '../src/config/logger';

describe('Pino logger PII and secret redaction', () => {
  it('redacts phone numbers, names, GPS coordinates, authorization headers, and JWTs', () => {
    const chunks: string[] = [];
    const stream = new PassThrough();
    stream.on('data', (chunk: Buffer) => {
      chunks.push(chunk.toString('utf8'));
    });

    const testLogger = createLogger(stream, 'info');

    const sampleJwt = ['eyJhbGciOiJIUzI1NiJ9', 'eyJpZCI6InN0dWRlbnQtMSJ9', 'sig123'].join('.');
    testLogger.info(
      {
        req: {
          method: 'POST',
          url: '/alerts',
          headers: {
            authorization: `Bearer ${sampleJwt}`,
          },
          body: {
            name: 'Aarav Sharma',
            emergencyContact: '+919876543210',
            latitude: 12.9715987,
            longitude: 77.5945627,
          },
        },
        jwt: sampleJwt,
        token: sampleJwt,
        phone: '+919876500000',
        student: {
          name: 'Diya Patel',
          phoneNumber: '+919876511111',
          latitude: 13.001,
          longitude: 77.602,
        },
      },
      'sample SOS request',
    );

    const output = chunks.join('');
    expect(output).toContain('[redacted]');
    expect(output).not.toContain(sampleJwt);
    expect(output).not.toContain('Aarav Sharma');
    expect(output).not.toContain('Diya Patel');
    expect(output).not.toContain('+919876543210');
    expect(output).not.toContain('+919876500000');
    expect(output).not.toContain('+919876511111');
    expect(output).not.toContain('12.9715987');
    expect(output).not.toContain('77.5945627');
    expect(output).not.toContain('13.001');
    expect(output).not.toContain('77.602');
  });
});
