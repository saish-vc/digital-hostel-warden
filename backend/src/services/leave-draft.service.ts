import {
  LEAVE_CONTACT_MAX_LENGTH,
  LEAVE_DESTINATION_MAX_LENGTH,
  LEAVE_DESTINATION_MIN_LENGTH,
  LEAVE_REASON_MAX_LENGTH,
  LEAVE_REASON_MIN_LENGTH,
  type LeaveType,
} from '../config/leave';

/**
 * Deterministic, zero-cost voice-to-leave draft parser (M2A).
 *
 * The phone's on-device speech recognizer (TinyASR, with the Android OS speech
 * recognizer as fallback) produces a transcript; this module turns that
 * transcript into a *draft* for the existing leave form. It intentionally
 * uses rules instead of an LLM:
 *   - no external service, no API key, no per-request cost;
 *   - predictable, testable date/time handling;
 *   - missing or unconvincing fields are returned as null + missingFields so
 *     the student confirms or fills them instead of trusting a guess.
 *
 * It performs NO database reads or writes and never calls POST /leaves. The
 * student still reviews the prefilled form and taps Submit themselves.
 */

export const LEAVE_DRAFT_LOCALES = ['en-IN', 'hi-IN'] as const;
export type LeaveDraftLocale = (typeof LEAVE_DRAFT_LOCALES)[number];

export type LeaveDraftField =
  | 'type'
  | 'reason'
  | 'destination'
  | 'departureTime'
  | 'expectedReturn';

export interface LeaveDraftInput {
  transcript: string;
  locale: LeaveDraftLocale;
  referenceNow: Date;
  timezoneOffsetMinutes: number;
}

export interface LeaveDraftResult {
  type: LeaveType | null;
  reason: string | null;
  destination: string | null;
  emergencyContact: string | null;
  departureTime: string | null;
  expectedReturn: string | null;
  missingFields: LeaveDraftField[];
  clarification: string | null;
}

export const MAX_LEAVE_DRAFT_TRANSCRIPT_LENGTH = 1500;

const FIELD_ORDER: LeaveDraftField[] = [
  'type',
  'reason',
  'destination',
  'departureTime',
  'expectedReturn',
];

const WORD_START = String.raw`(?<![\p{L}\p{M}\p{N}])`;
const WORD_END = String.raw`(?![\p{L}\p{M}\p{N}])`;

interface Span {
  start: number;
  end: number;
}

interface DateToken extends Span {
  year: number;
  month: number;
  day: number;
}

interface TimeToken extends Span {
  /** Hour already converted to 24h when explicitMeridiem is true. */
  hour: number;
  minute: number;
  explicitMeridiem: boolean;
}

interface LocalDateParts {
  year: number;
  month: number;
  day: number;
}

interface LocalDateTimeParts extends LocalDateParts {
  hour: number;
  minute: number;
}

const MONTHS: Record<string, number> = {
  jan: 1,
  january: 1,
  feb: 2,
  february: 2,
  mar: 3,
  march: 3,
  apr: 4,
  april: 4,
  may: 5,
  jun: 6,
  june: 6,
  jul: 7,
  july: 7,
  aug: 8,
  august: 8,
  sep: 9,
  sept: 9,
  september: 9,
  oct: 10,
  october: 10,
  nov: 11,
  november: 11,
  dec: 12,
  december: 12,
  जनवरी: 1,
  फरवरी: 2,
  'फ़रवरी': 2,
  मार्च: 3,
  अप्रैल: 4,
  मई: 5,
  जून: 6,
  जुलाई: 7,
  अगस्त: 8,
  सितंबर: 9,
  सितम्बर: 9,
  अक्टूबर: 10,
  नवंबर: 11,
  दिसंबर: 12,
  दिसम्बर: 12,
};

const MONTH_PATTERN =
  'jan(?:uary)?|feb(?:ruary)?|mar(?:ch)?|apr(?:il)?|may|jun(?:e)?|jul(?:y)?|aug(?:ust)?|sep(?:t|tember)?|oct(?:ober)?|nov(?:ember)?|dec(?:ember)?|जनवरी|फरवरी|फ़रवरी|मार्च|अप्रैल|मई|जून|जुलाई|अगस्त|सितंबर|सितम्बर|अक्टूबर|नवंबर|दिसंबर|दिसम्बर';

const WEEKDAYS: Record<string, number> = {
  sunday: 0,
  sun: 0,
  monday: 1,
  mon: 1,
  tuesday: 2,
  tue: 2,
  tues: 2,
  wednesday: 3,
  wed: 3,
  thursday: 4,
  thu: 4,
  thur: 4,
  thurs: 4,
  friday: 5,
  fri: 5,
  saturday: 6,
  sat: 6,
  रविवार: 0,
  सोमवार: 1,
  मंगलवार: 2,
  बुधवार: 3,
  गुरुवार: 4,
  शुक्रवार: 5,
  शनिवार: 6,
};

function overlaps(a: Span, b: Span): boolean {
  return a.start < b.end && a.end > b.start;
}

function isOccupied(spans: Span[], start: number, end: number): boolean {
  const candidate = { start, end };
  return spans.some((span) => overlaps(span, candidate));
}

function pad2(value: number): string {
  return value.toString().padStart(2, '0');
}

function isValidDate(year: number, month: number, day: number): boolean {
  if (month < 1 || month > 12 || day < 1 || day > 31) return false;
  const date = new Date(Date.UTC(year, month - 1, day));
  return (
    date.getUTCFullYear() === year &&
    date.getUTCMonth() === month - 1 &&
    date.getUTCDate() === day
  );
}

function localParts(date: Date, offsetMinutes: number): LocalDateTimeParts {
  const shifted = new Date(date.getTime() + offsetMinutes * 60_000);
  return {
    year: shifted.getUTCFullYear(),
    month: shifted.getUTCMonth() + 1,
    day: shifted.getUTCDate(),
    hour: shifted.getUTCHours(),
    minute: shifted.getUTCMinutes(),
  };
}

function addDays(parts: LocalDateParts, days: number): LocalDateParts {
  const shifted = new Date(Date.UTC(parts.year, parts.month - 1, parts.day + days));
  return {
    year: shifted.getUTCFullYear(),
    month: shifted.getUTCMonth() + 1,
    day: shifted.getUTCDate(),
  };
}

function weekdayOf(parts: LocalDateParts): number {
  return new Date(Date.UTC(parts.year, parts.month - 1, parts.day)).getUTCDay();
}

function localDateTimeToInstant(parts: LocalDateTimeParts, offsetMinutes: number): Date {
  return new Date(
    Date.UTC(parts.year, parts.month - 1, parts.day, parts.hour, parts.minute, 0, 0) -
      offsetMinutes * 60_000,
  );
}

function formatLocalIso(parts: LocalDateTimeParts, offsetMinutes: number): string {
  const sign = offsetMinutes >= 0 ? '+' : '-';
  const absolute = Math.abs(offsetMinutes);
  const offsetHours = pin2(Math.floor(absolute / 60));
  const offsetMinutesPart = pin2(absolute % 60);
  return (
    `${parts.year.toString().padStart(4, '0')}-${pin2(parts.month)}-${pin2(parts.day)}` +
    `T${pin2(parts.hour)}:${pin2(parts.minute)}:00${sign}${offsetHours}:${offsetMinutesPart}`
  );
}

function pin2(value: number): string {
  return pad2(value);
}

function monthNumber(token: string): number | null {
  const normalized = token.toLowerCase().replace(/\./g, '').trim();
  return MONTHS[normalized] ?? null;
}

function cleanText(raw: string): string {
  return raw
    .replace(/[\u0000-\u001f]/g, ' ')
    .replace(/\s+/g, ' ')
    .replace(/^[\s:,\-–—]+/, '')
    .replace(/[\s,.;:!?।\-–—]+$/, '')
    .trim();
}

function escapeRegExp(value: string): string {
  return value.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');
}

function resolveYear(month: number, day: number, explicitYear: string | undefined, ref: LocalDateParts): number {
  if (explicitYear) {
    const parsed = Number(explicitYear);
    if (explicitYear.length === 2) {
      return parsed <= 69 ? 2000 + parsed : 1900 + parsed;
    }
    return parsed;
  }
  if (month < ref.month || (month === ref.month && day < ref.day)) {
    return ref.year + 1;
  }
  return ref.year;
}

function collectDateTokens(
  text: string,
  ref: LocalDateTimeParts,
  occupied: Span[],
): DateToken[] {
  const tokens: DateToken[] = [];
  const refDate: LocalDateParts = { year: ref.year, month: ref.month, day: ref.day };

  const addIfValid = (
    span: Span,
    year: number,
    month: number,
    day: number,
  ): void => {
    if (isOccupied(occupied, span.start, span.end)) return;
    if (!isValidDate(year, month, day)) return;
    tokens.push({ ...span, year, month, day });
    occupied.push(span);
  };

  const runPattern = (
    pattern: RegExp,
    onMatch: (match: RegExpExecArray, span: Span) => void,
  ): void => {
    const regex = new RegExp(
      pattern.source,
      pattern.flags.includes('g') ? pattern.flags : `${pattern.flags}g`,
    );
    for (const match of text.matchAll(regex)) {
      const start = match.index ?? 0;
      const end = start + match[0].length;
      if (isOccupied(occupied, start, end)) continue;
      onMatch(match as RegExpExecArray, { start, end });
    }
  };

  // YYYY-MM-DD
  runPattern(
    new RegExp(`${WORD_START}(\\d{4})-(\\d{1,2})-(\\d{1,2})${WORD_END}`, 'gu'),
    (match, span) =>
      addIfValid(span, Number(match[1]), Number(match[2]), Number(match[3])),
  );

  // DD/MM/YYYY or DD-MM-YYYY (Indian day-first order).
  runPattern(
    new RegExp(`${WORD_START}(\\d{1,2})[\\/-](\\d{1,2})[\\/-](\\d{2,4})${WORD_END}`, 'gu'),
    (match, span) => {
      const day = Number(match[1]);
      const month = Number(match[2]);
      const year = resolveYear(month, day, match[3], refDate);
      addIfValid(span, year, month, day);
    },
  );

  // 5 Jan [2027] / 5 January 2027
  runPattern(
    new RegExp(
      `${WORD_START}(\\d{1,2})(?:st|nd|rd|th)?\\s+(${MONTH_PATTERN})(?:\\s*,?\\s*(\\d{4}))?${WORD_END}`,
      'giu',
    ),
    (match, span) => {
      const day = Number(match[1]);
      const month = monthNumber(match[2]);
      if (month === null) return;
      const year = resolveYear(month, day, match[3], refDate);
      addIfValid(span, year, month, day);
    },
  );

  // Jan 5 [2027] / January 5, 2027
  runPattern(
    new RegExp(
      `${WORD_START}(${MONTH_PATTERN})\\s+(\\d{1,2})(?:st|nd|rd|th)?(?:\\s*,?\\s*(\\d{4}))?${WORD_END}`,
      'giu',
    ),
    (match, span) => {
      const month = monthNumber(match[1]);
      const day = Number(match[2]);
      if (month === null) return;
      const year = resolveYear(month, day, match[3], refDate);
      addIfValid(span, year, month, day);
    },
  );

  // Relative day words (longest phrase first). Hindi words are listed without
  // \b because JavaScript's ASCII word boundary does not work on Devanagari.
  runPattern(
    new RegExp(
      `${WORD_START}(?:day\\s+after\\s+tomorrow|day\\s+after|tomorrow|today|tonight|parso|aaj|kal)${WORD_END}|(?<![\\p{L}\\p{M}\\p{N}])(?:परसों|कल|आज)(?![\\p{L}\\p{M}\\p{N}])`,
      'giu',
    ),
    (match, span) => {
      const raw = match[0].toLowerCase();
      const offset =
        raw === 'day after tomorrow' || raw === 'day after' || raw === 'parso' || raw === 'परसों'
          ? 2
          : raw === 'tomorrow' || raw === 'kal' || raw === 'कल'
            ? 1
            : 0;
      const date = addDays(refDate, offset);
      addIfValid(span, date.year, date.month, date.day);
    },
  );

  // Weekday names, with optional next/this prefix.
  runPattern(
    new RegExp(
      `${WORD_START}(?:(next|this)\\s+)?(sunday|monday|tuesday|wednesday|thursday|friday|saturday|sun|mon|tue|tues|wed|thu|thur|thurs|fri|sat|रविवार|सोमवार|मंगलवार|बुधवार|गुरुवार|शुक्रवार|शनिवार)${WORD_END}`,
      'giu',
    ),
    (match, span) => {
      const prefix = match[1]?.toLowerCase();
      const target = WEEKDAYS[match[2].toLowerCase()];
      if (target === undefined) return;
      let days = (target - weekdayOf(refDate) + 7) % 7;
      if (prefix === 'next' && days === 0) days = 7;
      const date = addDays(refDate, days);
      addIfValid(span, date.year, date.month, date.day);
    },
  );

  tokens.sort((a, b) => a.start - b.start);
  return tokens;
}

const TIME_OF_DAY_PATTERN =
  'सुबह|subah|morning|दोपहर|dopahar|afternoon|शाम|shaam|sham|evening|रात|raat|night';

function markerMeridiem(marker: string): 'am' | 'pm' | null {
  const normalized = marker.toLowerCase().replace(/\./g, '').trim();
  if (
    normalized === 'am' ||
    normalized === 'morning' ||
    normalized === 'subah' ||
    normalized === 'सुबह'
  ) {
    return 'am';
  }
  if (
    normalized === 'pm' ||
    normalized === 'afternoon' ||
    normalized === 'dopahar' ||
    normalized === 'दोपहर' ||
    normalized === 'evening' ||
    normalized === 'shaam' ||
    normalized === 'sham' ||
    normalized === 'शाम' ||
    normalized === 'night' ||
    normalized === 'raat' ||
    normalized === 'रात'
  ) {
    return 'pm';
  }
  return null;
}

function to24Hour(hour: number, marker: string): number | null {
  const meridiem = markerMeridiem(marker);
  if (!meridiem) return null;
  if (hour < 1 || hour > 12) return null;
  if (meridiem === 'pm') {
    if (hour === 12) {
      const lower = marker.toLowerCase();
      // "12 बजे रात" / "12 at night" is midnight, not noon.
      return lower.includes('raat') || lower.includes('night') || lower.includes('रात')
        ? 0
        : 12;
    }
    return hour + 12;
  }
  return hour === 12 ? 0 : hour;
}

function collectTimeTokens(occupied: Span[], text: string): TimeToken[] {
  const tokens: TimeToken[] = [];

  const addIfValid = (span: Span, hour: number, minute: number, explicitMeridiem: boolean): void => {
    if (isOccupied(occupied, span.start, span.end)) return;
    if (hour < 0 || hour > 23 || minute < 0 || minute > 59) return;
    tokens.push({ ...span, hour, minute, explicitMeridiem });
    occupied.push(span);
  };

  const runPattern = (
    pattern: RegExp,
    onMatch: (match: RegExpExecArray, span: Span) => void,
  ): void => {
    const regex = new RegExp(
      pattern.source,
      pattern.flags.includes('g') ? pattern.flags : `${pattern.flags}g`,
    );
    for (const match of text.matchAll(regex)) {
      const start = match.index ?? 0;
      const end = start + match[0].length;
      if (isOccupied(occupied, start, end)) continue;
      onMatch(match as RegExpExecArray, { start, end });
    }
  };

  // 9 am, 9:30 pm, 9.30 am, 9 a.m.
  runPattern(
    new RegExp(
      `${WORD_START}(\\d{1,2})(?:[:.](\\d{2}))?\\s*(a\\.?m\\.?|p\\.?m\\.?)${WORD_END}`,
      'giu',
    ),
    (match, span) => {
      const hour = to24Hour(Number(match[1]), match[3]);
      const minute = match[2] === undefined ? 0 : Number(match[2]);
      if (hour === null) return;
      addIfValid(span, hour, minute, true);
    },
  );

  // 21:00 / 9:30 / 9.30 (24-hour / clock notation)
  runPattern(
    new RegExp(`${WORD_START}(\\d{1,2})[:.](\\d{2})${WORD_END}`, 'gu'),
    (match, span) => {
      addIfValid(span, Number(match[1]), Number(match[2]), false);
    },
  );

  const DURATION_UNITS =
    'days?|nights?|hours?|weeks?|months?|years?|din|raat|ghante|दिन|रात|घंटे|महीने|साल';
  const MONTH_GUARD =
    'jan(?:uary)?|feb(?:ruary)?|mar(?:ch)?|apr(?:il)?|may|jun(?:e)?|jul(?:y)?|aug(?:ust)?|sep(?:t|tember)?|oct(?:ober)?|nov(?:ember)?|dec(?:ember)?|जनवरी|फरवरी|फ़रवरी|मार्च|अप्रैल|मई|जून|जुलाई|अगस्त|सितंबर|सितम्बर|अक्टूबर|नवंबर|दिसंबर|दिसम्बर';

  // "night out" / "night stay" must keep its "night" even right after a time
  // such as "6 baje night out".
  const TYPE_PHRASE_GUARD = `(?!\\s+(?:out|stay|outing)${WORD_END})`;

  const WEEKDAY_PATTERN =
    'sunday|monday|tuesday|wednesday|thursday|friday|saturday|sun|mon|tue|tues|wed|thu|thur|thurs|fri|sat|रविवार|सोमवार|मंगलवार|बुधवार|गुरुवार|शुक्रवार|शनिवार';
  const RELATIVE_DAY_PATTERN =
    'day\\s+after\\s+tomorrow|day\\s+after|tomorrow|today|tonight|parso|aaj|kal|परसों|कल|आज';
  // A bare right endpoint is only a clock time when the next word is a
  // time-of-day marker, a date word, punctuation/end, or a clause/field word.
  // Anything else (a count noun such as "tickets", "people", "seats") means
  // the two numbers were a count, not a time range.
  const RANGE_TRAILING_WORD = [
    TIME_OF_DAY_PATTERN,
    'am|pm|a\\.?m\\.?|p\\.?m\\.?',
    "o['’]?clock|oclock|baje|बजे",
    MONTH_GUARD,
    WEEKDAY_PATTERN,
    RELATIVE_DAY_PATTERN,
    'to|till|until|se|से|for|from|because|due|since|reason|going|go|goes|heading|' +
      'leaving|travelling|traveling|travel|return|returning|coming|back|and|or|' +
      'with|at|in|on|by|near|around|via|then|please|emergency|contact|call|phone|' +
      'mobile|number|destination|dest|trip|outing|visit|visiting|leave|i|we|my|our|' +
      'me|us|he|she|they|it|will|would|shall|should|can|could|have|has|had|am|is|are|' +
      'was|were|do|does|did|need|want|wanted|plan|planned|next|this',
  ].join('|');
  const RANGE_TRAILING_OK = `(?:(?:${RANGE_TRAILING_WORD})${WORD_END})`;

  // 9 o'clock / 9 oclock / 9 baje / 9 बजे, with an optional time-of-day word
  // before or after: "subah 9 baje", "9 बजे रात", "9 o'clock in the morning",
  // "9 o'clock at night".
  runPattern(
    new RegExp(
      `${WORD_START}(?:(${TIME_OF_DAY_PATTERN})\\s+)?(\\d{1,2})(?:[:.](\\d{2}))?\\s*` +
        `(?:o['’]?clock|oclock|baje|बजे)(?:\\s+(?:(?:in\\s+the|at)\\s+)?(${TIME_OF_DAY_PATTERN})${TYPE_PHRASE_GUARD})?${WORD_END}`,
      'giu',
    ),
    (match, span) => {
      const marker = (match[1] ?? match[4] ?? '').trim();
      const minute = match[3] === undefined ? 0 : Number(match[3]);
      if (marker) {
        const hour = to24Hour(Number(match[2]), marker);
        if (hour === null) return;
        addIfValid(span, hour, minute, true);
      } else {
        addIfValid(span, Number(match[2]), minute, false);
      }
    },
  );

  // "subah 9", "morning 9:30", "रात 9" (time-of-day word before the hour).
  runPattern(
    new RegExp(
      `${WORD_START}(${TIME_OF_DAY_PATTERN})\\s+(\\d{1,2})(?:[:.](\\d{2}))?${WORD_END}(?!\\s*(?:${DURATION_UNITS}))`,
      'giu',
    ),
    (match, span) => {
      const hour = to24Hour(Number(match[2]), match[1]);
      if (hour === null) return;
      const minute = match[3] === undefined ? 0 : Number(match[3]);
      addIfValid(span, hour, minute, true);
    },
  );

  // "9 in the morning", "9 in the evening", "6 at night".
  runPattern(
    new RegExp(
      `${WORD_START}(\\d{1,2})(?:[:.](\\d{2}))?\\s+(?:in\\s+the\\s+|at\\s+)?(${TIME_OF_DAY_PATTERN})${TYPE_PHRASE_GUARD}${WORD_END}`,
      'giu',
    ),
    (match, span) => {
      const hour = to24Hour(Number(match[1]), match[3]);
      if (hour === null) return;
      const minute = match[2] === undefined ? 0 : Number(match[2]);
      addIfValid(span, hour, minute, true);
    },
  );

  // "at 9" as a last resort, but not "at 2 days".
  runPattern(
    new RegExp(
      `${WORD_START}at\\s+(\\d{1,2})${WORD_END}(?!\\s*(?:${DURATION_UNITS}))`,
      'giu',
    ),
    (match, span) => {
      addIfValid(span, Number(match[1]), 0, false);
    },
  );

  // Bare-hour ranges: "from 9 to 6", "9 to 6", "9 pm to 6", "9 to 6 pm",
  // "9 se 6", "9 से 6 तक", "9-6". Each endpoint is captured on its own span
  // so an explicit endpoint that was already parsed (for example "6 pm") is
  // left untouched and only the bare side is added. Durations ("2 to 3 days")
  // and date ranges ("3 to 4 January") are rejected.
  const NON_TIME_NOUNS =
    'people|persons|friends|guests|students|boys|girls|members|kids|children|' +
    'km|kms|kilometers?|kilometres?|metres?|meters?|minutes?|mins?';
  const bareRightGuard =
    `(?![:.]\\d{2})(?!\\s*(?:${DURATION_UNITS})${WORD_END})` +
    `(?!\\s*(?:${MONTH_GUARD}))(?!\\s*(?:${NON_TIME_NOUNS})${WORD_END})` +
    `(?!\\s+(?!${RANGE_TRAILING_OK})[\\p{L}\\p{M}\\p{N}])`;
  const rangeConnector = `(?:to|till|until|se|से|[-–—])`;

  const addBareSpan = (start: number, end: number, rawHour: string): void => {
    // If am/pm follows, the explicit pattern above owns this endpoint: it
    // either parsed it or rejected it as invalid (for example "14 pm").
    const trailing = text.slice(end, end + 8);
    if (/^\s*[ap]\.?m\.?(?![\p{L}\p{M}\p{N}])/iu.test(trailing)) return;
    const hour = Number(rawHour);
    addIfValid({ start, end }, hour, 0, false);
  };

  const leftRangeRegex = new RegExp(
    `${WORD_START}(\\d{1,2})(?=\\s*${rangeConnector}\\s*\\d{1,2}${WORD_END}${bareRightGuard})`,
    'giu',
  );
  for (const match of text.matchAll(leftRangeRegex)) {
    const start = match.index ?? 0;
    addBareSpan(start, start + match[0].length, match[1]);
  }

  const rightRangeRegex = new RegExp(
    `${rangeConnector}\\s*(\\d{1,2})${WORD_END}${bareRightGuard}`,
    'giu',
  );
  for (const match of text.matchAll(rightRangeRegex)) {
    const start = (match.index ?? 0) + match[0].lastIndexOf(match[1]);
    addBareSpan(start, start + match[1].length, match[1]);
  }

  // "between 9 and 6" (only with both keywords, so "2 and 3 days" is safe).
  const betweenRangeRegex = new RegExp(
    `${WORD_START}between\\s+(\\d{1,2})\\s+and\\s+(\\d{1,2})${WORD_END}${bareRightGuard}`,
    'giu',
  );
  for (const match of text.matchAll(betweenRangeRegex)) {
    const fullStart = match.index ?? 0;
    const firstStart = fullStart + match[0].indexOf(match[1]);
    const secondStart = fullStart + match[0].lastIndexOf(match[2]);
    addBareSpan(firstStart, firstStart + match[1].length, match[1]);
    addBareSpan(secondStart, secondStart + match[2].length, match[2]);
  }

  tokens.sort((a, b) => a.start - b.start);
  return tokens;
}

interface PhoneResult {
  contact: string | null;
  span: Span | null;
}

function extractPhone(text: string, occupied: Span[]): PhoneResult {
  const regex = /(?<!\d)(\+?\d(?:[\d\s\-().]{7,}\d))(?!\d)/g;
  for (const match of text.matchAll(regex)) {
    const start = match.index ?? 0;
    const end = start + match[0].length;
    if (isOccupied(occupied, start, end)) continue;
    const digits = match[0].replace(/\D/g, '');
    if (digits.length < 10 || digits.length > 15) continue;
    const contact = cleanText(match[0]);
    if (!contact || contact.length > LEAVE_CONTACT_MAX_LENGTH) continue;
    const span = { start, end };
    occupied.push(span);
    return { contact, span };
  }
  return { contact: null, span: null };
}

function maskSpans(text: string, spans: Span[]): string {
  let masked = text;
  const sorted = [...spans].sort((a, b) => a.start - b.start);
  for (const span of sorted) {
    masked = `${masked.slice(0, span.start)}${' '.repeat(span.end - span.start)}${masked.slice(span.end)}`;
  }
  return masked;
}

/**
 * Range connector words ("9 am **to** 6 pm", "9 **se** 6", "9-6") sit between
 * two parsed times. Masking them alongside the times prevents destination
 * extraction from reading "day outing ... to ... trip to Goa" as one phrase.
 */
function rangeConnectorSpans(text: string, times: TimeToken[]): Span[] {
  const sorted = [...times].sort((a, b) => a.start - b.start);
  const spans: Span[] = [];
  for (let index = 0; index + 1 < sorted.length; index += 1) {
    const start = sorted[index].end;
    const end = sorted[index + 1].start;
    if (end <= start) continue;
    const between = text.slice(start, end);
    if (!/^\s*(?:to|till|until|se|से|[-–—])\s*$/iu.test(between)) continue;
    const leading = between.match(/^\s*/)?.[0].length ?? 0;
    const trailing = between.match(/\s*$/)?.[0].length ?? 0;
    const connectorStart = start + leading;
    const connectorEnd = end - trailing;
    if (connectorEnd > connectorStart) {
      spans.push({ start: connectorStart, end: connectorEnd });
    }
  }
  return spans;
}

function normalizePair(
  a: TimeToken,
  b: TimeToken,
): { start: { hour: number; minute: number }; end: { hour: number; minute: number } } {
  let start = a.hour;
  let end = b.hour;

  // "11 pm to 12" -> midnight (the next day), not noon.
  if (a.explicitMeridiem && !b.explicitMeridiem && end === 12 && start >= 18) {
    end = 0;
  }

  // "9 to 6" / "9 pm to 6" -> infer PM for the return when it makes the
  // pair chronological later the same day. Overnight ranges (9 pm to 6 am,
  // 21:00 to 06:00) stay early-morning and get +1 day during date assembly.
  if (!b.explicitMeridiem && end <= start && end < 12 && end + 12 > start) {
    end += 12;
  }

  // "9 to 6 am" -> departure is 9 pm; "12 to 6 am" -> departure is midnight.
  if (!a.explicitMeridiem && b.explicitMeridiem && end <= start) {
    if (start === 12 && end < 12) {
      start = 0;
    } else if (start < 12 && start + 12 <= 23) {
      start += 12;
    }
  }

  return {
    start: { hour: start, minute: a.minute },
    end: { hour: end, minute: b.minute },
  };
}

interface ParsedWindow {
  departureTime: string | null;
  expectedReturn: string | null;
}

function parseSchedule(
  dates: DateToken[],
  times: TimeToken[],
  referenceNow: Date,
  timezoneOffsetMinutes: number,
): ParsedWindow {
  const empty: ParsedWindow = { departureTime: null, expectedReturn: null };
  if (dates.length === 0 || times.length === 0) return empty;

  const firstDate = dates[0];
  const depTime = times[0];
  let depParts: LocalDateTimeParts = {
    year: firstDate.year,
    month: firstDate.month,
    day: firstDate.day,
    hour: depTime.hour,
    minute: depTime.minute,
  };

  let retParts: LocalDateTimeParts | null = null;
  if (times.length >= 2) {
    const normalized = normalizePair(times[0], times[1]);
    depParts = {
      ...depParts,
      hour: normalized.start.hour,
      minute: normalized.start.minute,
    };

    const returnDate = dates.length >= 2 ? dates[1] : firstDate;
    retParts = {
      year: returnDate.year,
      month: returnDate.month,
      day: returnDate.day,
      hour: normalized.end.hour,
      minute: normalized.end.minute,
    };

    if (dates.length < 2) {
      const depInstant = localDateTimeToInstant(depParts, timezoneOffsetMinutes);
      const retInstant = localDateTimeToInstant(retParts, timezoneOffsetMinutes);
      if (retInstant.getTime() <= depInstant.getTime()) {
        const nextDate = addDays(returnDate, 1);
        retParts = { ...retParts, ...nextDate };
      }
    }
  }

  const depInstant = localDateTimeToInstant(depParts, timezoneOffsetMinutes);
  // Same 60s clock-skew tolerance as POST /leaves.
  if (depInstant.getTime() < referenceNow.getTime() - 60_000) {
    return empty;
  }

  const departureTime = formatLocalIso(depParts, timezoneOffsetMinutes);
  let expectedReturn: string | null = null;

  if (retParts) {
    const retInstant = localDateTimeToInstant(retParts, timezoneOffsetMinutes);
    if (retInstant.getTime() > depInstant.getTime()) {
      expectedReturn = formatLocalIso(retParts, timezoneOffsetMinutes);
    }
  }

  return { departureTime, expectedReturn };
}

// ---------------------------------------------------------------------------
// Entity extraction
// ---------------------------------------------------------------------------

const EXPLICIT_TYPE_PATTERNS: Array<{ type: LeaveType; regex: RegExp }> = [
  {
    type: 'MEDICAL',
    regex: /(?<![\p{L}\p{M}\p{N}])(?:medical\s+leave|मेडिकल\s*(?:छुट्टी|छुट्टी|leave|लीव))(?![\p{L}\p{M}\p{N}])/iu,
  },
  {
    type: 'NIGHT_OUT',
    regex: /(?<![\p{L}\p{M}\p{N}])(?:night\s*out|night\s+stay|overnight|रात\s*(?:भर|बाहर|रुकना|रुकने))(?![\p{L}\p{M}\p{N}])/iu,
  },
  {
    type: 'HOME_VISIT',
    regex: /(?<![\p{L}\p{M}\p{N}])(?:home\s+visit|घर\s*(?:जाना|जाने|visit))(?![\p{L}\p{M}\p{N}])/iu,
  },
  {
    type: 'DAY_OUTING',
    regex: /(?<![\p{L}\p{M}\p{N}])(?:day\s*outing|day\s*out|day\s+trip)(?![\p{L}\p{M}\p{N}])/iu,
  },
];

const MEDICAL_KEYWORD_REGEX =
  /(?<![\p{L}\p{M}\p{N}])(?:medical|hospital|clinic|doctor|physician|sick|illness|fever|cough|cold|headache|migraine|stomach|injury|pain|medicine|tablet|checkup|check-up|treatment|surgery|dental|dialysis|therapy|bukhar|khansi|sardi|dard|bimar|beemar|ilaaj|dawa|jaanch|बुखार|खांसी|सर्दी|दर्द|बीमार|बीमारी|अस्पताल|डॉक्टर|मेडिकल|इलाज|दवा|जांच)(?![\p{L}\p{M}\p{N}])/iu;

const NIGHT_OUT_KEYWORD_REGEX =
  /(?<![\p{L}\p{M}\p{N}])(?:night\s*out|night\s+stay|overnight|रात\s*भर|रात\s*(?:बाहर|रुकना|रुकने))(?![\p{L}\p{M}\p{N}])/iu;

const DAY_OUTING_KEYWORD_REGEX =
  /(?<![\p{L}\p{M}\p{N}])(?:day\s*outing|day\s*out|outing|day\s+trip)(?![\p{L}\p{M}\p{N}])/iu;

const HOME_KEYWORD_REGEX =
  /(?<![\p{L}\p{M}\p{N}])(?:home|ghar|घर|hometown|native\s+place)(?![\p{L}\p{M}\p{N}])/iu;

const HOME_ROUTE_REGEX =
  /(?<![\p{L}\p{M}\p{N}])(?:(?:going|go|heading|leaving|travelling|traveling|travel|visiting)\s+(?:home|ghar|घर)|घर\s+(?:जाना|जाने|जा\s+रहा|जा\s+रही)|ghar\s+(?:jaana|jana|ja\s+raha|ja\s+rahi|ja\s+rahe))(?![\p{L}\p{M}\p{N}])/iu;

function extractType(masked: string): LeaveType | null {
  // An explicitly spoken type phrase wins over incidental keywords.
  let earliest: { type: LeaveType; index: number } | null = null;
  for (const rule of EXPLICIT_TYPE_PATTERNS) {
    const match = rule.regex.exec(masked);
    if (match && (earliest === null || match.index < earliest.index)) {
      earliest = { type: rule.type, index: match.index };
    }
  }
  if (earliest) return earliest.type;

  if (MEDICAL_KEYWORD_REGEX.test(masked)) return 'MEDICAL';
  if (NIGHT_OUT_KEYWORD_REGEX.test(masked)) return 'NIGHT_OUT';
  if (DAY_OUTING_KEYWORD_REGEX.test(masked)) return 'DAY_OUTING';
  if (HOME_KEYWORD_REGEX.test(masked)) return 'HOME_VISIT';
  return null;
}

function cleanDestination(raw: string): string | null {
  let value = raw;
  const stopIndex = value.search(
    /(?<![\p{L}\p{M}\p{N}])(?:for|because|due|since|from|until|till|return|returning|coming|back|please|with|at|on|in|by|around|near|via|then|to|reason|emergency|contact|phone|mobile|number|call)(?![\p{L}\p{M}\p{N}])/iu,
  );
  if (stopIndex >= 0) value = value.slice(0, stopIndex);

  // "and" is only a clause break when a clause/reason follows, so multi-word
  // places such as "Jammu and Kashmir" survive while "Pune and I have fever"
  // stops at Pune.
  const andClauseWords =
    'i|we|my|our|me|us|he|she|they|it|will|would|shall|should|can|could|' +
    'have|has|had|am|is|are|was|were|do|does|did|need|want|wanted|plan|planned|' +
    'going|go|coming|come|return|returning|leave|leaving|stay|staying|visit|visiting|' +
    'because|for|due|since|from|until|till|then|please|reason|emergency|contact|call|' +
    'phone|mobile|number|fever|cough|cold|headache|pain|sick|illness|injury|medical|' +
    'hospital|doctor|medicine|tablet|treatment|surgery|dental|therapy|checkup|check-up';
  const andClause = value.search(
    new RegExp(
      `(?<![\\p{L}\\p{M}\\p{N}])and\\s+(?:${andClauseWords})(?![\\p{L}\\p{M}\\p{N}])`,
      'iu',
    ),
  );
  if (andClause >= 0) value = value.slice(0, andClause);

  value = cleanText(value).replace(/\s+and$/i, '').trim();

  if (/^(?:my\s+)?(?:home|ghar|घर|home\s*town|hometown|native\s+place)$/iu.test(value)) {
    return 'Home';
  }
  if (value.length < LEAVE_DESTINATION_MIN_LENGTH) return null;
  if (value.length > LEAVE_DESTINATION_MAX_LENGTH) return null;
  if (!/\p{L}/u.test(value)) return null;
  return value;
}

function extractDestination(masked: string, type: LeaveType | null): string | null {
  const candidates: RegExp[] = [
    /(?<![\p{L}\p{M}\p{N}])(?:destination|dest)(?:\s+is)?\s*[:\-–—]?\s*([^\n,.;!?।]{2,240})/iu,
    /(?<![\p{L}\p{M}\p{N}])(?:going|go|goes|heading|leaving|travelling|traveling|travel)\s+(?:home\s+)?to\s+([^\n,.;!?।]{2,240})/iu,
    /(?<![\p{L}\p{M}\p{N}])(?:outing|trip|tour|picnic|excursion|visit)\s+to\s+([^\n,.;!?।]{2,240})/iu,
  ];

  for (const regex of candidates) {
    const match = regex.exec(masked);
    if (!match) continue;
    const value = cleanDestination(match[1]);
    if (value) return value;
  }

  if (HOME_ROUTE_REGEX.test(masked)) return 'Home';

  // Capitalised fallbacks help when the transcript preserves casing, e.g.
  // "leave for Pune" or "to New Delhi".
  const capitalizedCandidates: RegExp[] = [
    /(?<![\p{L}\p{M}\p{N}])(?:to|towards)\s+([A-Z][a-zA-Z]+(?:\s+[A-Z][a-zA-Z]+)?)/u,
    /(?<![\p{L}\p{M}\p{N}])(?:leave|leaving|trip|outing)\s+for\s+([A-Z][a-zA-Z]+(?:\s+[A-Z][a-zA-Z]+)?)/u,
  ];
  for (const regex of capitalizedCandidates) {
    const match = regex.exec(masked);
    if (!match) continue;
    const value = cleanDestination(match[1]);
    if (value) return value;
  }

  if (type === 'HOME_VISIT' && HOME_KEYWORD_REGEX.test(masked)) return 'Home';
  return null;
}

function stripDestinationFromReason(value: string, destination: string): string {
  const escaped = escapeRegExp(destination);
  const prefix = new RegExp(
    `^(?:(?:to|in|at|from|towards)\\s+)?${escaped}(?![\\p{L}\\p{M}\\p{N}])\\s*(?:for\\s+)?`,
    'iu',
  );
  let updated = value;
  if (prefix.test(updated)) {
    const remainder = updated.replace(prefix, '');
    updated = remainder.trim() ? remainder : '';
  }
  if (!updated) return '';
  const tail = new RegExp(
    `\\s+(?:to|in|at|from|towards)\\s+${escaped}\\s*$`,
    'iu',
  );
  return updated.replace(tail, '');
}

function cleanReasonCapture(raw: string, destination: string | null): string | null {
  let value = raw;

  if (destination) {
    value = stripDestinationFromReason(value, destination);
  }

  const contactStop = value.search(
    /(?<![\p{L}\p{M}\p{N}])(?:emergency\s+(?:contact|number)|(?:contact|phone|mobile)\s+number|contact\s*$|call\s*$)(?![\p{L}\p{M}\p{N}])/iu,
  );
  if (contactStop >= 0) value = value.slice(0, contactStop);

  const clauseStop = value.search(
    /(?<![\p{L}\p{M}\p{N}])(?:going|go|goes|leaving|heading|travelling|traveling|return|returning|coming|destination|from|until|till|please)(?![\p{L}\p{M}\p{N}])/iu,
  );
  if (clauseStop >= 0) value = value.slice(0, clauseStop);

  value = cleanText(value);
  const durationWord =
    '(?:\\d+|a|an|one|two|three|four|five|six|seven|eight|nine|ten)' +
    '(?:\\s*(?:to|or|se|-|–|—)\\s*' +
    '(?:\\d+|a|an|one|two|three|four|five|six|seven|eight|nine|ten))?\\s*' +
    '(?:days?|nights?|hours?|weeks?|din|raat|ghante|दिन|रात|घंटे|महीने|साल)' +
    '(?![\\p{L}\\p{M}\\p{N}])';
  value = value.replace(new RegExp(`^${durationWord}[\\s,]*`, 'iu'), '');
  value = value.replace(new RegExp(`\\s+(?:for\\s+)?${durationWord}[\\s,]*$`, 'iu'), '');
  value = cleanText(value);

  if (destination) {
    value = cleanText(stripDestinationFromReason(value, destination));
  }
  value = value.replace(/\s+(?:and|or|with|at|on|to|for|from|by)$/iu, '').trim();

  if (!value) return null;
  // A group/distance count is not a reason ("for 2 to 3 people", "for 5 km").
  const countPhrase = new RegExp(
    `^(?:\\d+|a|an|one|two|three|four|five|six|seven|eight|nine|ten)` +
      `(?:\\s*(?:to|or|-|–|—)\\s*` +
      `(?:\\d+|a|an|one|two|three|four|five|six|seven|eight|nine|ten))?\\s*` +
      `(?:people|persons|friends|guests|students|boys|girls|members|kids|children|` +
      `km|kms|kilometers?|kilometres?|metres?|meters?|minutes?|mins?)(?![\\p{L}\\p{M}\\p{N}])$`,
    'iu',
  );
  if (countPhrase.test(value)) return null;
  if (destination && value.toLowerCase() === destination.toLowerCase()) return null;
  if (value.length < LEAVE_REASON_MIN_LENGTH) return null;
  if (value.length > LEAVE_REASON_MAX_LENGTH) return null;
  if (!/\p{L}/u.test(value)) return null;
  return value;
}

function extractReason(
  masked: string,
  destination: string | null,
  type: LeaveType | null,
): string | null {
  // Scan marker positions independently instead of letting one greedy match
  // swallow a later marker: in "for 2 to 3 people ... for work", the first
  // "for" is a count, so the later "for work" must still be considered.
  const reasonAfterMarker = (markerRegex: RegExp): string | null => {
    for (const marker of masked.matchAll(markerRegex)) {
      const start = (marker.index ?? 0) + marker[0].length;
      const capture = /^[^\n,.;!?।]{2,520}/u.exec(masked.slice(start));
      if (!capture) continue;
      const value = cleanReasonCapture(capture[0], destination);
      if (value) return value;
    }
    return null;
  };

  const explicit = reasonAfterMarker(
    /(?<![\p{L}\p{M}\p{N}])(?:because\s+of|because|due\s+to|reason(?:\s+is)?|क्योंकि|वजह\s*से|कारण)(?![\p{L}\p{M}\p{N}])[\s:,\-–—]*/giu,
  );
  if (explicit) return explicit;

  const forReason = reasonAfterMarker(
    /(?<![\p{L}\p{M}\p{N}])for(?![\p{L}\p{M}\p{N}])[\s:,\-–—]*/giu,
  );
  if (forReason) return forReason;

  if (type === 'MEDICAL') {
    const symptomRegex =
      /(?<![\p{L}\p{M}\p{N}])(?:fever|cough|headache|migraine|stomach(?:\s*(?:ache|pain))?|injury|pain|sick|illness|checkup|check-up|dental|surgery|dialysis|therapy|bukhar|khansi|sardi|dard|bimar|beemar|ilaaj|dawa|jaanch|बुखार|खांसी|सर्दी|दर्द|बीमारी|जांच)(?![\p{L}\p{M}\p{N}])/iu;
    const match = symptomRegex.exec(masked);
    if (match) {
      const value = cleanText(match[0]);
      if (value.length >= LEAVE_REASON_MIN_LENGTH && value.length <= LEAVE_REASON_MAX_LENGTH) {
        return value;
      }
    }
  }

  return null;
}

function buildClarification(missing: LeaveDraftField[]): string | null {
  if (missing.length === 0) return null;

  const prompts: Record<LeaveDraftField, string> = {
    type: 'What type of leave is this?',
    reason: 'Why do you need this leave?',
    destination: 'Where are you going?',
    departureTime: 'When will you leave? Please include the date and time.',
    expectedReturn: 'When will you return? Please include the date and time.',
  };

  if (missing.includes('departureTime') && missing.includes('expectedReturn')) {
    return 'When will you leave and return? Please include both the date and time.';
  }
  if (missing.includes('departureTime')) return prompts.departureTime;
  if (missing.includes('expectedReturn')) return prompts.expectedReturn;
  return prompts[missing[0]];
}

export function buildLeaveDraft(input: LeaveDraftInput): LeaveDraftResult {
  const transcript = input.transcript.trim();
  const offset = input.timezoneOffsetMinutes;
  const ref = localParts(input.referenceNow, offset);

  const occupied: Span[] = [];
  const dates = collectDateTokens(transcript, ref, occupied);
  const times = collectTimeTokens(occupied, transcript);
  const phone = extractPhone(transcript, occupied);

  const masked = maskSpans(transcript, [
    ...occupied,
    ...rangeConnectorSpans(transcript, times),
  ]);

  let type = extractType(masked);
  const destination = extractDestination(masked, type);
  if (type === null && destination === 'Home') type = 'HOME_VISIT';
  const reason = extractReason(masked, destination, type);

  const schedule = parseSchedule(dates, times, input.referenceNow, offset);

  const result: LeaveDraftResult = {
    type,
    reason,
    destination,
    emergencyContact: phone.contact,
    departureTime: schedule.departureTime,
    expectedReturn: schedule.expectedReturn,
    missingFields: [],
    clarification: null,
  };

  result.missingFields = FIELD_ORDER.filter((field) => result[field] === null);
  result.clarification = buildClarification(result.missingFields);
  return result;
}
