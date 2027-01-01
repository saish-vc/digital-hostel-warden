/**
 * Shared leave request constraints. Both POST /leaves and the deterministic
 * voice-to-leave draft parser validate against these values so a voice draft
 * can never pre-fill a field that the real submit endpoint would reject.
 */
export const VALID_LEAVE_TYPES = [
  'DAY_OUTING',
  'NIGHT_OUT',
  'HOME_VISIT',
  'MEDICAL',
] as const;

export type LeaveType = (typeof VALID_LEAVE_TYPES)[number];

export const LEAVE_REASON_MIN_LENGTH = 3;
export const LEAVE_REASON_MAX_LENGTH = 500;
export const LEAVE_DESTINATION_MIN_LENGTH = 2;
export const LEAVE_DESTINATION_MAX_LENGTH = 200;
export const LEAVE_CONTACT_MAX_LENGTH = 100;
