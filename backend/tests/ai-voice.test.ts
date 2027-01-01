/**
 * Deterministic voice-to-leave draft (M2A) route + parser.
 *
 * Pins down the safety properties from docs/STUDENT_VOICE_ASSISTANT.md:
 * - POST /ai/leave-draft is student-only, documented validation, no DB writes,
 *   no-store responses, and returns null + missingFields instead of guessing.
 * - The deterministic parser handles English + Hindi phrases, explicit and
 *   relative dates, date/time ranges, and overnight ranges.
 * - AI_VOICE_ENABLED is a real runtime kill switch (503 + capabilities false).
 * - The per-student limiter is configurable and `0` disables only its bucket.
 */
import { inspect } from 'node:util';
import request from 'supertest';
import { afterAll, afterEach, beforeAll, beforeEach, describe, expect, it, vi } from 'vitest';
import { logger } from '../src/config/logger';
import { isAiVoiceEnabled } from '../src/config/features';
import { closeRateLimiter } from '../src/middleware/rateLimiters';
import { prisma } from '../src/config/prisma';
import { buildLeaveDraft } from '../src/services/leave-draft.service';
import { clearAlertsAndQueue, resetDatabaseOnly } from './helpers/db';
import {
  bearer,
  createParent,
  createStudent,
  createWarden,
  tokenFor,
} from './helpers/factories';
import { flushTestRedis } from './helpers/redisCleanup';
import { startTestServer, type TestServer } from './helpers/testServer';

let server!: TestServer;
let studentToken!: string;
let secondStudentToken!: string;
let wardenToken!: string;
let parentToken!: string;

const OFFSET_MINUTES = 330; // IST

interface LocalParts {
  year: number;
  month: number;
  day: number;
}

function localParts(date: Date, offsetMinutes = OFFSET_MINUTES): LocalParts {
  const shifted = new Date(date.getTime() + offsetMinutes * 60_000);
  return {
    year: shifted.getUTCFullYear(),
    month: shifted.getUTCMonth() + 1,
    day: shifted.getUTCDate(),
  };
}

function addDays(parts: LocalParts, days: number): LocalParts {
  const shifted = new Date(Date.UTC(parts.year, parts.month - 1, parts.day + days));
  return {
    year: shifted.getUTCFullYear(),
    month: shifted.getUTCMonth() + 1,
    day: shifted.getUTCDate(),
  };
}

function isoAt(
  parts: LocalParts,
  hour: number,
  minute: number,
  offsetMinutes = OFFSET_MINUTES,
): string {
  const pad = (value: number) => value.toString().padStart(2, '0');
  const sign = offsetMinutes >= 0 ? '+' : '-';
  const abs = Math.abs(offsetMinutes);
  return (
    `${parts.year.toString().padStart(4, '0')}-${pad(parts.month)}-${pad(parts.day)}` +
    `T${pad(hour)}:${pad(minute)}:00${sign}${pad(Math.floor(abs / 60))}:${pad(abs % 60)}`
  );
}

function numericDate(parts: LocalParts): string {
  return `${parts.day.toString().padStart(2, '0')}/${parts.month
    .toString()
    .padStart(2, '0')}/${parts.year}`;
}

function parseDraft(
  transcript: string,
  options: {
    referenceNow?: Date;
    locale?: 'en-IN' | 'hi-IN';
    offsetMinutes?: number;
  } = {},
) {
  return buildLeaveDraft({
    transcript,
    locale: options.locale ?? 'en-IN',
    referenceNow: options.referenceNow ?? new Date('2027-01-01T05:00:00Z'),
    timezoneOffsetMinutes: options.offsetMinutes ?? OFFSET_MINUTES,
  });
}

function draftPayload(transcript: string, overrides: Record<string, unknown> = {}) {
  return {
    transcript,
    locale: 'en-IN',
    referenceNow: new Date().toISOString(),
    timezoneOffsetMinutes: OFFSET_MINUTES,
    ...overrides,
  };
}

function postDraft(token: string, body: Record<string, unknown>) {
  return request(server.app)
    .post('/ai/leave-draft')
    .set('Authorization', bearer(token))
    .send(body);
}

beforeAll(async () => {
  await resetDatabaseOnly();
  server = await startTestServer();

  const student = await createStudent();
  const secondStudent = await createStudent();
  const warden = await createWarden();
  const parent = await createParent();
  studentToken = tokenFor(student, 'STUDENT');
  secondStudentToken = tokenFor(secondStudent, 'STUDENT');
  wardenToken = tokenFor(warden, 'WARDEN');
  parentToken = tokenFor(parent, 'PARENT');
}, 60_000);

beforeEach(async () => {
  process.env.AI_VOICE_ENABLED = 'true';
  process.env.RATE_LIMIT_ENABLED = '0';
  process.env.AI_DRAFT_RATE_LIMIT_PER_MINUTE = '10';
  await prisma.leaveRequest.deleteMany();
  await clearAlertsAndQueue();
  await flushTestRedis();
});

afterEach(async () => {
  process.env.AI_VOICE_ENABLED = 'true';
  process.env.RATE_LIMIT_ENABLED = '0';
  process.env.AI_DRAFT_RATE_LIMIT_PER_MINUTE = '10';
  await flushTestRedis();
});

afterAll(async () => {
  process.env.AI_VOICE_ENABLED = 'true';
  process.env.RATE_LIMIT_ENABLED = '0';
  await flushTestRedis();
  await server.close();
  await closeRateLimiter();
});

describe('deterministic leave draft parser', () => {
  it('parses the documented example with explicit dates and two date/time pairs', () => {
    // Local IST time: 2027-01-01 10:30.
    const referenceNow = new Date('2027-01-01T05:00:00Z');

    const draft = buildLeaveDraft({
      transcript:
        'Book medical leave from 3 January 9 am to 4 January 6 pm, going home to Pune, fever.',
      locale: 'en-IN',
      referenceNow,
      timezoneOffsetMinutes: OFFSET_MINUTES,
    });

    expect(draft).toEqual({
      type: 'MEDICAL',
      reason: 'fever',
      destination: 'Pune',
      emergencyContact: null,
      departureTime: '2027-01-03T09:00:00+05:30',
      expectedReturn: '2027-01-04T18:00:00+05:30',
      missingFields: [],
      clarification: null,
    });
  });

  it('parses Hindi keywords, Devanagari time words, and infers 9-to-6 as daytime', () => {
    const referenceNow = new Date('2027-01-01T05:00:00Z');

    const draft = buildLeaveDraft({
      transcript: 'कल मेडिकल छुट्टी 9 बजे से 6 बजे तक, घर जाना, बुखार',
      locale: 'hi-IN',
      referenceNow,
      timezoneOffsetMinutes: OFFSET_MINUTES,
    });

    expect(draft.type).toBe('MEDICAL');
    expect(draft.reason).toBe('बुखार');
    expect(draft.destination).toBe('Home');
    expect(draft.departureTime).toBe('2027-01-02T09:00:00+05:30');
    expect(draft.expectedReturn).toBe('2027-01-02T18:00:00+05:30');
    expect(draft.missingFields).toEqual([]);
  });

  it('turns an explicit same-day range into the next day when it crosses midnight', () => {
    const referenceNow = new Date('2027-01-01T05:00:00Z');

    const draft = buildLeaveDraft({
      transcript: 'Night out tomorrow from 9 pm to 6 am',
      locale: 'en-IN',
      referenceNow,
      timezoneOffsetMinutes: OFFSET_MINUTES,
    });

    expect(draft.type).toBe('NIGHT_OUT');
    expect(draft.departureTime).toBe('2027-01-02T21:00:00+05:30');
    expect(draft.expectedReturn).toBe('2027-01-03T06:00:00+05:30');
    expect(draft.missingFields).toEqual(['reason', 'destination']);
  });

  it('does not guess missing dates/times or false-capture durations as reasons', () => {
    const referenceNow = new Date('2027-01-01T05:00:00Z');

    const draft = buildLeaveDraft({
      transcript: 'Medical leave for 2 days',
      locale: 'en-IN',
      referenceNow,
      timezoneOffsetMinutes: OFFSET_MINUTES,
    });

    expect(draft.type).toBe('MEDICAL');
    expect(draft.reason).toBeNull();
    expect(draft.destination).toBeNull();
    expect(draft.departureTime).toBeNull();
    expect(draft.expectedReturn).toBeNull();
    expect(draft.missingFields).toEqual([
      'reason',
      'destination',
      'departureTime',
      'expectedReturn',
    ]);
    expect(draft.clarification).toBeTruthy();
  });
});

describe('deterministic leave draft parser edge cases', () => {
  it('handles meridiem variants, dot times, noon/midnight, and overnight rollover', () => {
    const nightOclock = parseDraft(
      "Night out tomorrow 9 o'clock at night to 6 in the morning going to Pune for work",
    );
    expect(nightOclock).toMatchObject({
      type: 'NIGHT_OUT',
      reason: 'work',
      destination: 'Pune',
      departureTime: '2027-01-02T21:00:00+05:30',
      expectedReturn: '2027-01-03T06:00:00+05:30',
      missingFields: [],
    });

    const midnightStart = parseDraft(
      'Day outing tomorrow 12 am to 6 am going to Pune for work',
    );
    expect(midnightStart.departureTime).toBe('2027-01-02T00:00:00+05:30');
    expect(midnightStart.expectedReturn).toBe('2027-01-02T06:00:00+05:30');

    const noonStart = parseDraft(
      'Day outing tomorrow 12 pm to 6 pm going to Pune for work',
    );
    expect(noonStart.departureTime).toBe('2027-01-02T12:00:00+05:30');
    expect(noonStart.expectedReturn).toBe('2027-01-02T18:00:00+05:30');

    const dotTimes = parseDraft(
      'Day outing tomorrow 9.30 am to 6.45 pm going to Pune for work',
    );
    expect(dotTimes.departureTime).toBe('2027-01-02T09:30:00+05:30');
    expect(dotTimes.expectedReturn).toBe('2027-01-02T18:45:00+05:30');

    const elevenToTwelve = parseDraft(
      'Night out tomorrow 11 pm to 12 going to Pune for work',
    );
    expect(elevenToTwelve.departureTime).toBe('2027-01-02T23:00:00+05:30');
    expect(elevenToTwelve.expectedReturn).toBe('2027-01-03T00:00:00+05:30');

    const hindiMidnight = parseDraft(
      'कल 12 बजे रात से 6 बजे सुबह, घर जाना, काम',
      { locale: 'hi-IN' },
    );
    expect(hindiMidnight.type).toBe('HOME_VISIT');
    expect(hindiMidnight.destination).toBe('Home');
    expect(hindiMidnight.departureTime).toBe('2027-01-02T00:00:00+05:30');
    expect(hindiMidnight.expectedReturn).toBe('2027-01-02T06:00:00+05:30');
  });

  it('rejects invalid clock values instead of silently wrapping them', () => {
    for (const transcript of [
      'Day outing tomorrow 13 pm to 14 pm going to Pune for work',
      'Day outing tomorrow 25:00 to 26:00 going to Pune for work',
    ]) {
      const draft = parseDraft(transcript);
      expect(draft.departureTime).toBeNull();
      expect(draft.expectedReturn).toBeNull();
      expect(draft.missingFields).toEqual(
        expect.arrayContaining(['departureTime', 'expectedReturn']),
      );
      expect(draft.reason).toBe('work');
      expect(draft.destination).toBe('Pune');
    }
  });

  it('parses bare-hour and Hindi/Hinglish ranges without stealing durations or counts', () => {
    const ranges: Array<[string, string | null, string | null]> = [
      ['Day outing tomorrow from 9 to 6 going to Pune for work', '2027-01-02T09:00:00+05:30', '2027-01-02T18:00:00+05:30'],
      ['Day outing tomorrow 9 pm to 6 going to Pune for work', '2027-01-02T21:00:00+05:30', '2027-01-03T06:00:00+05:30'],
      ['Night out tomorrow 9 to 6 am going to Pune for work', '2027-01-02T21:00:00+05:30', '2027-01-03T06:00:00+05:30'],
      ['Night out tomorrow 12 to 6 am going to Pune for work', '2027-01-02T00:00:00+05:30', '2027-01-02T06:00:00+05:30'],
      ['Day outing tomorrow 9 se 6 going to Pune for work', '2027-01-02T09:00:00+05:30', '2027-01-02T18:00:00+05:30'],
      ['Day outing tomorrow 9-6 going to Pune for work', '2027-01-02T09:00:00+05:30', '2027-01-02T18:00:00+05:30'],
      ['Day outing tomorrow between 9 and 6 going to Pune for work', '2027-01-02T09:00:00+05:30', '2027-01-02T18:00:00+05:30'],
      ['Day outing tomorrow 9 am to 6 pm for 2 to 3 days going to Pune for work', '2027-01-02T09:00:00+05:30', '2027-01-02T18:00:00+05:30'],
    ];
    for (const [transcript, departure, expectedReturn] of ranges) {
      const draft = parseDraft(transcript);
      expect(draft.departureTime, transcript).toBe(departure);
      expect(draft.expectedReturn, transcript).toBe(expectedReturn);
      expect(draft.reason, transcript).toBe('work');
    }

    const countPhrase = parseDraft(
      'Day outing tomorrow at 9 am for 2 to 3 people going to Pune for work',
    );
    expect(countPhrase.departureTime).toBe('2027-01-02T09:00:00+05:30');
    // "2 to 3 people" must not invent a 14:00 return.
    expect(countPhrase.expectedReturn).toBeNull();
    expect(countPhrase.missingFields).toEqual(['expectedReturn']);
    expect(countPhrase.reason).toBe('work');
    expect(countPhrase.destination).toBe('Pune');

    for (const transcript of [
      'Day outing tomorrow at 9 am going to Pune for work, booking 2 to 3 tickets',
      'Day outing tomorrow at 9 am going to Pune for work, between 2 and 3 tickets',
      'Day outing tomorrow at 9 am going to Pune for work, booking 2 to 3 seats',
    ]) {
      const count = parseDraft(transcript);
      expect(count.departureTime, transcript).toBe('2027-01-02T09:00:00+05:30');
      expect(count.expectedReturn, transcript).toBeNull();
      expect(count.missingFields, transcript).toEqual(['expectedReturn']);
    }
  });

  it('parses Hindi, Hinglish, and Devanagari combining-mark boundaries', () => {
    const hindi = parseDraft(
      'कल मेडिकल छुट्टी 9 बजे से 6 बजे तक, घर जाना, बुखार',
      { locale: 'hi-IN' },
    );
    expect(hindi).toMatchObject({
      type: 'MEDICAL',
      reason: 'बुखार',
      destination: 'Home',
      departureTime: '2027-01-02T09:00:00+05:30',
      expectedReturn: '2027-01-02T18:00:00+05:30',
      missingFields: [],
    });

    const hinglish = parseDraft(
      'kal subah 9 baje medical leave, ghar jaana, bukhar',
      { locale: 'hi-IN' },
    );
    expect(hinglish).toMatchObject({
      type: 'MEDICAL',
      reason: 'bukhar',
      destination: 'Home',
      departureTime: '2027-01-02T09:00:00+05:30',
      expectedReturn: null,
      missingFields: ['expectedReturn'],
    });

    // "कल" inside "मेडिकल" is not a relative-day token (combining mark before
    // it must count as part of the word), so no date is guessed.
    const boundary = parseDraft('मेडिकल छुट्टी 9 बजे से 6 बजे, घर जाना, बुखार', {
      locale: 'hi-IN',
    });
    expect(boundary.type).toBe('MEDICAL');
    expect(boundary.reason).toBe('बुखार');
    expect(boundary.destination).toBe('Home');
    expect(boundary.departureTime).toBeNull();
    expect(boundary.expectedReturn).toBeNull();

    const afternoon = parseDraft(
      'कल दोपहर 2 बजे से शाम 5 बजे, मेडिकल छुट्टी, दवा',
      { locale: 'hi-IN' },
    );
    expect(afternoon.type).toBe('MEDICAL');
    expect(afternoon.departureTime).toBe('2027-01-02T14:00:00+05:30');
    expect(afternoon.expectedReturn).toBe('2027-01-02T17:00:00+05:30');

    // "बीमारी" (with a combining vowel mark) is both the medical type keyword
    // and the captured symptom reason.
    const bimari = parseDraft(
      'कल 9 बजे से 6 बजे तक, बीमारी',
      { locale: 'hi-IN' },
    );
    expect(bimari).toMatchObject({
      type: 'MEDICAL',
      reason: 'बीमारी',
      destination: null,
      departureTime: '2027-01-02T09:00:00+05:30',
      expectedReturn: '2027-01-02T18:00:00+05:30',
      missingFields: ['destination'],
      clarification: 'Where are you going?',
    });
  });

  it('cleans destination/reason clauses, phone contacts, and duration phrases', () => {
    const meetParents = parseDraft(
      'Medical leave tomorrow 9 am to 6 pm going to Pune to meet my parents',
    );
    expect(meetParents.destination).toBe('Pune');
    expect(meetParents.reason).toBeNull();
    expect(meetParents.missingFields).toEqual(['reason']);

    const becauseFever = parseDraft(
      'Medical leave tomorrow 9 am to 6 pm going to Pune because of fever',
    );
    expect(becauseFever.destination).toBe('Pune');
    expect(becauseFever.reason).toBe('fever');

    const labelled = parseDraft(
      'Medical leave tomorrow 9 am to 6 pm destination Pune reason fever emergency contact 9876543210',
    );
    expect(labelled.destination).toBe('Pune');
    expect(labelled.reason).toBe('fever');
    expect(labelled.emergencyContact).toBe('9876543210');

    const withCall = parseDraft(
      'Medical leave tomorrow 9 am to 6 pm going to Pune for fever, call 9876543210',
    );
    expect(withCall.destination).toBe('Pune');
    expect(withCall.reason).toBe('fever');
    expect(withCall.emergencyContact).toBe('9876543210');

    const withIntl = parseDraft(
      'Medical leave tomorrow 9 am to 6 pm going to Pune for fever, emergency contact +91 98765 43210',
    );
    expect(withIntl.emergencyContact).toBe('+91 98765 43210');

    const withAndCall = parseDraft(
      'Medical leave tomorrow 9 am to 6 pm going to Pune for fever and call 9876543210',
    );
    expect(withAndCall.reason).toBe('fever');
    expect(withAndCall.emergencyContact).toBe('9876543210');

    const shortPhone = parseDraft(
      'Medical leave tomorrow 9 am to 6 pm going to Pune for fever, call 12345',
    );
    expect(shortPhone.emergencyContact).toBeNull();

    const longPhone = parseDraft(
      'Medical leave tomorrow 9 am to 6 pm going to Pune for fever, call 1234567890123456',
    );
    expect(longPhone.emergencyContact).toBeNull();

    const jammu = parseDraft(
      'Day outing tomorrow 9 to 6 going to Jammu and Kashmir for work',
    );
    expect(jammu.destination).toBe('Jammu and Kashmir');
    expect(jammu.reason).toBe('work');

    const clauseAnd = parseDraft(
      'Day outing tomorrow 9 to 6 going to Pune and I have fever',
    );
    expect(clauseAnd.destination).toBe('Pune');

    const trailingDuration = parseDraft(
      'Medical leave tomorrow 9 am to 6 pm going to Pune because of fever for 2 days',
    );
    expect(trailingDuration.reason).toBe('fever');

    const hindiDuration = parseDraft(
      'Medical leave tomorrow 9 am to 6 pm going to Pune for fever 3 दिन',
      { locale: 'hi-IN' },
    );
    expect(hindiDuration.reason).toBe('fever');

    const onlyDuration = parseDraft(
      'Medical leave tomorrow 9 am to 6 pm going to Pune for 2-3 days',
    );
    expect(onlyDuration.reason).toBeNull();
    expect(onlyDuration.missingFields).toEqual(['reason']);

    const tooLongReason = parseDraft(
      `Medical leave tomorrow 9 am to 6 pm going to Pune because ${'x'.repeat(600)}`,
    );
    expect(tooLongReason.reason).toBeNull();
    expect(tooLongReason.missingFields).toContain('reason');

    const tooLongDestination = parseDraft(
      `Medical leave tomorrow 9 am to 6 pm going to ${'P'.repeat(220)} for fever`,
    );
    expect(tooLongDestination.destination).toBeNull();
    expect(tooLongDestination.missingFields).toContain('destination');
  });

  it('handles date edge cases: invalid dates, leap days, relative days, and offsets', () => {
    const invalidDate = parseDraft(
      'Medical leave on 31/02/2027 9 am to 6 pm going to Pune for fever',
    );
    expect(invalidDate.type).toBe('MEDICAL');
    expect(invalidDate.reason).toBe('fever');
    expect(invalidDate.destination).toBe('Pune');
    expect(invalidDate.departureTime).toBeNull();
    expect(invalidDate.expectedReturn).toBeNull();
    expect(invalidDate.missingFields).toEqual(
      expect.arrayContaining(['departureTime', 'expectedReturn']),
    );

    const leapDay = parseDraft(
      'Medical leave on 29/02/2028 9 am to 6 pm going to Pune for fever',
    );
    expect(leapDay.departureTime).toBe('2028-02-29T09:00:00+05:30');
    expect(leapDay.expectedReturn).toBe('2028-02-29T18:00:00+05:30');

    const dayFirst = parseDraft(
      'Medical leave on 05/01/2027 9 am to 6 pm going to Pune for fever',
    );
    expect(dayFirst.departureTime).toBe('2027-01-05T09:00:00+05:30');

    const twoDigitYear = parseDraft(
      'Medical leave on 5/1/27 9 am to 6 pm going to Pune for fever',
    );
    expect(twoDigitYear.departureTime).toBe('2027-01-05T09:00:00+05:30');

    const twoDates = parseDraft(
      'Medical leave from 3 Jan 2027 9 am to 4 Jan 2027 6 pm going to Pune for fever',
    );
    expect(twoDates.departureTime).toBe('2027-01-03T09:00:00+05:30');
    expect(twoDates.expectedReturn).toBe('2027-01-04T18:00:00+05:30');

    const dayAfter = parseDraft(
      'Medical leave day after tomorrow 9 am to 6 pm going to Pune for fever',
    );
    expect(dayAfter.departureTime).toBe('2027-01-03T09:00:00+05:30');

    const parso = parseDraft(
      'Medical leave परसों 9 am to 6 pm going to Pune for fever',
      { locale: 'hi-IN' },
    );
    expect(parso.departureTime).toBe('2027-01-03T09:00:00+05:30');

    const nextMonday = parseDraft(
      'Medical leave next monday 9 am to 6 pm going to Pune for fever',
    );
    expect(nextMonday.departureTime).toBe('2027-01-04T09:00:00+05:30');

    const pastToday = parseDraft(
      'Medical leave today 9 am to 6 pm going to Pune for fever',
    );
    expect(pastToday.departureTime).toBeNull();
    expect(pastToday.expectedReturn).toBeNull();

    const yearRollover = parseDraft(
      'Medical leave tomorrow 9 am to 6 pm going to Pune for fever',
      { referenceNow: new Date('2026-12-31T05:00:00Z') },
    );
    expect(yearRollover.departureTime).toBe('2027-01-01T09:00:00+05:30');
    expect(yearRollover.expectedReturn).toBe('2027-01-01T18:00:00+05:30');

    const negativeOffset = parseDraft(
      'Medical leave tomorrow 9 am to 6 pm going to Pune for fever',
      { referenceNow: new Date('2027-01-01T05:00:00Z'), offsetMinutes: -300 },
    );
    expect(negativeOffset.departureTime).toBe('2027-01-02T09:00:00-05:00');
    expect(negativeOffset.expectedReturn).toBe('2027-01-02T18:00:00-05:00');
  });

  it('returns nulls, missing fields, and targeted clarification questions', () => {
    const empty = parseDraft('');
    expect(empty).toEqual({
      type: null,
      reason: null,
      destination: null,
      emergencyContact: null,
      departureTime: null,
      expectedReturn: null,
      missingFields: ['type', 'reason', 'destination', 'departureTime', 'expectedReturn'],
      clarification: 'When will you leave and return? Please include both the date and time.',
    });

    const missingType = parseDraft('Tomorrow 9 am to 6 pm going to Pune for work');
    expect(missingType.type).toBeNull();
    expect(missingType.missingFields).toEqual(['type']);
    expect(missingType.clarification).toBe('What type of leave is this?');

    const missingDestination = parseDraft(
      'Medical leave tomorrow 9 am to 6 pm for fever',
    );
    expect(missingDestination.missingFields).toEqual(['destination']);
    expect(missingDestination.clarification).toBe('Where are you going?');

    const missingReason = parseDraft(
      'Medical leave tomorrow 9 am to 6 pm going to Pune',
    );
    expect(missingReason.missingFields).toEqual(['reason']);
    expect(missingReason.clarification).toBe('Why do you need this leave?');

    const missingReturn = parseDraft(
      'Medical leave tomorrow 9 am going to Pune for fever',
    );
    expect(missingReturn.missingFields).toEqual(['expectedReturn']);
    expect(missingReturn.clarification).toBe(
      'When will you return? Please include the date and time.',
    );
  });
});

describe('isAiVoiceEnabled', () => {
  it('defaults on outside production and off in production', () => {
    expect(isAiVoiceEnabled({ NODE_ENV: 'production' })).toBe(false);
    expect(isAiVoiceEnabled({ NODE_ENV: 'development' })).toBe(true);
    expect(isAiVoiceEnabled({ NODE_ENV: 'test' })).toBe(true);
    expect(isAiVoiceEnabled({ NODE_ENV: 'production', AI_VOICE_ENABLED: 'true' })).toBe(true);
    expect(isAiVoiceEnabled({ NODE_ENV: 'production', AI_VOICE_ENABLED: '1' })).toBe(true);
    expect(isAiVoiceEnabled({ NODE_ENV: 'development', AI_VOICE_ENABLED: 'false' })).toBe(false);
    expect(isAiVoiceEnabled({ NODE_ENV: 'development', AI_VOICE_ENABLED: '0' })).toBe(false);
    expect(isAiVoiceEnabled({ NODE_ENV: 'production', AI_VOICE_ENABLED: ' TRUE ' })).toBe(true);
  });
});

describe('GET /ai/capabilities', () => {
  it('requires authentication and never caches the 401', async () => {
    const response = await request(server.app).get('/ai/capabilities');
    expect(response.status).toBe(401);
    expect(response.headers['cache-control']).toContain('no-store');
  });

  it('is available to every authenticated role', async () => {
    for (const token of [studentToken, wardenToken, parentToken]) {
      const response = await request(server.app)
        .get('/ai/capabilities')
        .set('Authorization', bearer(token));
      expect(response.status).toBe(200);
      expect(response.headers['cache-control']).toContain('no-store');
    }
  });

  it('reports the runtime feature flag with no-store', async () => {
    const enabled = await request(server.app)
      .get('/ai/capabilities')
      .set('Authorization', bearer(studentToken));
    expect(enabled.status).toBe(200);
    expect(enabled.headers['cache-control']).toContain('no-store');
    expect(enabled.body).toEqual({ voiceLeaveDraft: true });

    process.env.AI_VOICE_ENABLED = 'false';
    const disabled = await request(server.app)
      .get('/ai/capabilities')
      .set('Authorization', bearer(studentToken));
    expect(disabled.status).toBe(200);
    expect(disabled.body).toEqual({ voiceLeaveDraft: false });
  });
});

describe('POST /ai/leave-draft', () => {
  it('requires authentication and the STUDENT role', async () => {
    const unauthenticated = await request(server.app)
      .post('/ai/leave-draft')
      .send(draftPayload('medical leave tomorrow 9 am to 6 pm to Pune for fever'));
    expect(unauthenticated.status).toBe(401);

    const warden = await postDraft(wardenToken, draftPayload('medical leave tomorrow'));
    expect(warden.status).toBe(403);

    const parent = await postDraft(parentToken, draftPayload('medical leave tomorrow'));
    expect(parent.status).toBe(403);
  });

  it('returns a complete draft and writes zero database rows', async () => {
    const now = new Date();
    const tomorrow = addDays(localParts(now), 1);

    const response = await postDraft(
      studentToken,
      draftPayload(
        'Medical leave tomorrow from 9 am to 6 pm, going home to Pune for fever.',
        { referenceNow: now.toISOString() },
      ),
    );

    expect(response.status).toBe(200);
    expect(response.headers['cache-control']).toContain('no-store');
    expect(response.body).toEqual({
      type: 'MEDICAL',
      reason: 'fever',
      destination: 'Pune',
      emergencyContact: null,
      departureTime: isoAt(tomorrow, 9, 0),
      expectedReturn: isoAt(tomorrow, 18, 0),
      missingFields: [],
      clarification: null,
    });

    expect(await prisma.leaveRequest.count()).toBe(0);
    expect(await prisma.emergencyAlert.count()).toBe(0);
  });

  it('handles explicit future dates, two date/time pairs, and a phone contact', async () => {
    const now = new Date();
    const first = addDays(localParts(now), 5);
    const second = addDays(localParts(now), 6);

    const response = await postDraft(
      studentToken,
      draftPayload(
        `Home visit from ${numericDate(first)} 9 am to ${numericDate(second)} 6 pm, ` +
          'going to New Delhi for a family function, emergency contact 9876543210',
        { referenceNow: now.toISOString(), locale: 'hi-IN' },
      ),
    );

    expect(response.status).toBe(200);
    expect(response.body.type).toBe('HOME_VISIT');
    expect(response.body.destination).toBe('New Delhi');
    expect(response.body.reason).toBe('a family function');
    expect(response.body.emergencyContact).toBe('9876543210');
    expect(response.body.departureTime).toBe(isoAt(first, 9, 0));
    expect(response.body.expectedReturn).toBe(isoAt(second, 18, 0));
    expect(response.body.missingFields).toEqual([]);
  });

  it('returns partial drafts for missing details and past departures instead of guessing', async () => {
    const now = new Date();
    const partial = await postDraft(
      studentToken,
      draftPayload('Medical leave tomorrow', { referenceNow: now.toISOString() }),
    );
    expect(partial.status).toBe(200);
    expect(partial.body).toMatchObject({
      type: 'MEDICAL',
      reason: null,
      destination: null,
      departureTime: null,
      expectedReturn: null,
      missingFields: ['reason', 'destination', 'departureTime', 'expectedReturn'],
    });
    expect(partial.body.clarification).toMatch(/leave and return/i);

    const yesterday = addDays(localParts(now), -1);
    const past = await postDraft(
      studentToken,
      draftPayload(
        `Medical leave from ${numericDate(yesterday)} 9 am to ${numericDate(yesterday)} 6 pm, ` +
          'going to Pune for fever',
        { referenceNow: now.toISOString() },
      ),
    );
    expect(past.status).toBe(200);
    expect(past.body.departureTime).toBeNull();
    expect(past.body.expectedReturn).toBeNull();
    expect(past.body.missingFields).toEqual(
      expect.arrayContaining(['departureTime', 'expectedReturn']),
    );
  });

  it('returns 503 while AI_VOICE_ENABLED is off', async () => {
    process.env.AI_VOICE_ENABLED = 'false';

    const response = await postDraft(
      studentToken,
      draftPayload('Medical leave tomorrow 9 am to 6 pm going to Pune for fever'),
    );

    expect(response.status).toBe(503);
    expect(response.body).toMatchObject({
      error: 'Voice leave draft is not enabled',
      code: 'ai_voice_disabled',
    });
    expect(response.headers['cache-control']).toContain('no-store');
    expect(await prisma.leaveRequest.count()).toBe(0);
  });

  it('adds no-store to every /ai error, including auth, validation, and malformed JSON', async () => {
    const unauthenticatedGet = await request(server.app).get('/ai/capabilities');
    expect(unauthenticatedGet.status).toBe(401);
    expect(unauthenticatedGet.headers['cache-control']).toContain('no-store');

    const unauthenticatedPost = await request(server.app)
      .post('/ai/leave-draft')
      .send(draftPayload('Medical leave tomorrow'));
    expect(unauthenticatedPost.status).toBe(401);
    expect(unauthenticatedPost.headers['cache-control']).toContain('no-store');

    const forbidden = await postDraft(
      wardenToken,
      draftPayload('Medical leave tomorrow'),
    );
    expect(forbidden.status).toBe(403);
    expect(forbidden.headers['cache-control']).toContain('no-store');

    const invalid = await postDraft(studentToken, draftPayload(''));
    expect(invalid.status).toBe(400);
    expect(invalid.headers['cache-control']).toContain('no-store');

    const malformed = await request(server.app)
      .post('/ai/leave-draft')
      .set('Authorization', bearer(studentToken))
      .set('Content-Type', 'application/json')
      .send('{"transcript":');
    expect(malformed.status).toBe(400);
    expect(malformed.headers['cache-control']).toContain('no-store');
  });

  it('does not consume the per-student limiter quota while the feature is disabled', async () => {
    process.env.RATE_LIMIT_ENABLED = '1';
    process.env.AI_DRAFT_RATE_LIMIT_PER_MINUTE = '1';
    process.env.AI_VOICE_ENABLED = 'false';
    await flushTestRedis();

    const body = draftPayload('Medical leave tomorrow 9 am to 6 pm going to Pune for fever');
    const disabled = await postDraft(studentToken, body);
    expect(disabled.status).toBe(503);
    expect(disabled.headers['cache-control']).toContain('no-store');

    process.env.AI_VOICE_ENABLED = 'true';
    const first = await postDraft(studentToken, body);
    expect(first.status).toBe(200);

    const second = await postDraft(studentToken, body);
    expect(second.status).toBe(429);
    expect(second.headers['cache-control']).toContain('no-store');
  });

  it('does not log transcript, reason, destination, or emergency contact by default', async () => {
    const loggerInfo = vi.spyOn(logger, 'info').mockImplementation(() => undefined);
    try {
      const response = await postDraft(
        studentToken,
        draftPayload(
          'Medical leave tomorrow 9 am to 6 pm going to SecretPune for SecretFever, ' +
            'emergency contact 9876543210 going to SecretPune',
        ),
      );
      expect(response.status).toBe(200);
      expect(response.body.destination).toBe('SecretPune');
      expect(response.body.reason).toBe('SecretFever');
      expect(response.body.emergencyContact).toBe('9876543210');

      // pino-http shares the base logger and its raw request object (which has
      // .body before serialization) can be seen through the spy; inspect only
      // the route's own structured metadata log line.
      const draftLogCalls = loggerInfo.mock.calls.filter(
        (args) =>
          typeof args[0] === 'object' &&
          args[0] !== null &&
          (args[0] as Record<string, unknown>).provider === 'rule_based',
      );
      expect(draftLogCalls).toHaveLength(1);
      const logged = draftLogCalls
        .map((args) =>
          args
            .map((arg) => (typeof arg === 'string' ? arg : inspect(arg, { depth: 4 })))
            .join(' '),
        )
        .join('\n');
      expect(logged).toContain('rule_based');
      expect(logged).toContain('missingFields');
      expect(logged).not.toContain('SecretPune');
      expect(logged).not.toContain('SecretFever');
      expect(logged).not.toContain('9876543210');
      expect(logged).not.toContain('Medical leave tomorrow');
    } finally {
      loggerInfo.mockRestore();
    }
  });

  it('validates the request body', async () => {
    const now = new Date().toISOString();
    const cases: Array<{ body: Record<string, unknown>; pattern: RegExp }> = [
      { body: draftPayload(''), pattern: /transcript must be 1-1500/ },
      { body: draftPayload('   '), pattern: /transcript must be 1-1500/ },
      { body: draftPayload('x'.repeat(1501)), pattern: /transcript must be 1-1500/ },
      { body: draftPayload('medical leave', { locale: 'fr-FR' }), pattern: /locale must be one of/ },
      {
        body: draftPayload('medical leave', { timezoneOffsetMinutes: 841 }),
        pattern: /timezoneOffsetMinutes/,
      },
      {
        body: draftPayload('medical leave', { timezoneOffsetMinutes: 10.5 }),
        pattern: /timezoneOffsetMinutes/,
      },
      {
        body: draftPayload('medical leave', { referenceNow: 'not-a-date' }),
        pattern: /referenceNow must be an ISO timestamp/,
      },
      {
        body: draftPayload('medical leave', {
          referenceNow: new Date(Date.parse(now) - 11 * 60 * 1000).toISOString(),
        }),
        pattern: /referenceNow is too far from server time/,
      },
      {
        body: draftPayload('medical leave', {
          referenceNow: new Date(Date.parse(now) + 11 * 60 * 1000).toISOString(),
        }),
        pattern: /referenceNow is too far from server time/,
      },
    ];

    for (const testCase of cases) {
      const response = await postDraft(studentToken, testCase.body);
      expect(response.status).toBe(400);
      expect(response.headers['cache-control']).toContain('no-store');
      expect(response.body.error).toMatch(testCase.pattern);
    }

    const maxLength = await postDraft(studentToken, draftPayload('a'.repeat(1500)));
    expect(maxLength.status).toBe(200);
  });

  it('rate-limits per student when enabled and allows disabling only this bucket with 0', async () => {
    process.env.RATE_LIMIT_ENABLED = '1';
    process.env.AI_DRAFT_RATE_LIMIT_PER_MINUTE = '1';
    await flushTestRedis();

    const body = draftPayload('Medical leave tomorrow 9 am to 6 pm going to Pune for fever');
    const first = await postDraft(studentToken, body);
    expect(first.status).toBe(200);

    const second = await postDraft(studentToken, body);
    expect(second.status).toBe(429);
    expect(second.headers['retry-after']).toBe('60');
    expect(second.headers['cache-control']).toContain('no-store');
    expect(second.body).toMatchObject({
      error: 'Too many voice draft requests. Please type the form instead.',
      code: 'rate_limited',
      retryAfter: 60,
    });

    // A different student has an independent bucket.
    const otherFirst = await postDraft(secondStudentToken, body);
    expect(otherFirst.status).toBe(200);
    const otherSecond = await postDraft(secondStudentToken, body);
    expect(otherSecond.status).toBe(429);

    await flushTestRedis();
    process.env.AI_DRAFT_RATE_LIMIT_PER_MINUTE = '0';
    const third = await postDraft(studentToken, body);
    const fourth = await postDraft(studentToken, body);
    expect(third.status).toBe(200);
    expect(fourth.status).toBe(200);
  });
});
