import { sha256 } from 'js-sha256';

export interface StoredGateDevice {
  deviceId: string;
  /** Base64url HMAC key shown once by POST /gate/devices. */
  deviceSecret: string;
  campusId: string;
  label: string;
  createdAt: string;
}

export interface QueuedGateOverride {
  leaveId: string;
  direction: 'EXIT' | 'RETURN';
  reason: string;
  identityVerified: boolean;
  occurredAt: string;
  clientEventId: string;
}

const deviceKey = (wardenId: string) => `hostel.gateDevice.${wardenId || 'unknown'}`;
const queueKey = (wardenId: string) => `hostel.gateOverrideQueue.${wardenId || 'unknown'}`;

export function loadStoredGateDevice(wardenId: string): StoredGateDevice | null {
  try {
    const raw = localStorage.getItem(deviceKey(wardenId));
    if (!raw) return null;
    const parsed = JSON.parse(raw) as Partial<StoredGateDevice>;
    if (
      typeof parsed.deviceId !== 'string' ||
      typeof parsed.deviceSecret !== 'string' ||
      typeof parsed.campusId !== 'string'
    ) {
      return null;
    }
    return {
      deviceId: parsed.deviceId,
      deviceSecret: parsed.deviceSecret,
      campusId: parsed.campusId,
      label: typeof parsed.label === 'string' ? parsed.label : 'Gate device',
      createdAt: typeof parsed.createdAt === 'string' ? parsed.createdAt : '',
    };
  } catch {
    return null;
  }
}

export function saveStoredGateDevice(wardenId: string, device: StoredGateDevice): void {
  localStorage.setItem(deviceKey(wardenId), JSON.stringify(device));
}

export function clearStoredGateDevice(wardenId: string): void {
  localStorage.removeItem(deviceKey(wardenId));
}

function decodeBase64Url(value: string): Uint8Array {
  const normalized = value.replace(/-/g, '+').replace(/_/g, '/');
  const padded = normalized.padEnd(normalized.length + ((4 - (normalized.length % 4)) % 4), '=');
  const binary = atob(padded);
  const bytes = new Uint8Array(binary.length);
  for (let index = 0; index < binary.length; index += 1) {
    bytes[index] = binary.charCodeAt(index);
  }
  return bytes;
}

function toHex(bytes: ArrayBuffer | Uint8Array): string {
  const view = bytes instanceof Uint8Array ? bytes : new Uint8Array(bytes);
  let hex = '';
  for (const byte of view) hex += byte.toString(16).padStart(2, '0');
  return hex;
}

/**
 * Sign `v1:<challengeId>:<nonce>:<qrPayload>` with the enrolled device key.
 * Prefers WebCrypto HMAC-SHA256; falls back to the pure-JS implementation when
 * the dashboard is served over plain HTTP on a LAN (no secure context, so
 * `crypto.subtle` is unavailable). The backend accepts the same hex digest.
 */
export async function signGateChallenge(input: {
  challengeId: string;
  nonce: string;
  token: string;
  deviceSecret: string;
}): Promise<string> {
  const keyBytes = decodeBase64Url(input.deviceSecret);
  const message = `v1:${input.challengeId}:${input.nonce}:${input.token}`;
  const subtle = globalThis.crypto?.subtle;
  if (subtle) {
    const key = await subtle.importKey(
      'raw',
      keyBytes,
      { name: 'HMAC', hash: 'SHA-256' },
      false,
      ['sign'],
    );
    const signature = await subtle.sign('HMAC', key, new TextEncoder().encode(message));
    return toHex(signature);
  }
  return sha256.hmac(keyBytes, message);
}

export function readOverrideQueue(wardenId: string): QueuedGateOverride[] {
  try {
    const raw = localStorage.getItem(queueKey(wardenId));
    if (!raw) return [];
    const parsed = JSON.parse(raw) as unknown;
    if (!Array.isArray(parsed)) return [];
    return parsed.filter(
      (row): row is QueuedGateOverride =>
        typeof row === 'object' &&
        row !== null &&
        typeof (row as QueuedGateOverride).leaveId === 'string' &&
        ((row as QueuedGateOverride).direction === 'EXIT' ||
          (row as QueuedGateOverride).direction === 'RETURN') &&
        typeof (row as QueuedGateOverride).reason === 'string' &&
        typeof (row as QueuedGateOverride).clientEventId === 'string',
    );
  } catch {
    return [];
  }
}

export function writeOverrideQueue(wardenId: string, queue: QueuedGateOverride[]): void {
  localStorage.setItem(queueKey(wardenId), JSON.stringify(queue));
}

/**
 * Reconcile a flush attempt with the queue as it exists now.
 *
 * `snapshot` was read before any network awaits. Events in `settled` were
 * either synced or permanently rejected and are removed. Everything else is
 * kept: unprocessed/blocked snapshot events, plus any event queued in this
 * browser while the requests were in flight (so a final write can never
 * clobber a newer override).
 */
export function mergeOverrideQueueAfterFlush(
  snapshot: QueuedGateOverride[],
  current: QueuedGateOverride[],
  settled: ReadonlySet<string>,
): QueuedGateOverride[] {
  const merged: QueuedGateOverride[] = [];
  const seen = new Set<string>();
  for (const event of snapshot) {
    if (settled.has(event.clientEventId)) continue;
    if (seen.has(event.clientEventId)) continue;
    seen.add(event.clientEventId);
    merged.push(event);
  }
  for (const event of current) {
    if (settled.has(event.clientEventId)) continue;
    if (seen.has(event.clientEventId)) continue;
    seen.add(event.clientEventId);
    merged.push(event);
  }
  return merged;
}

export function newClientEventId(): string {
  const cryptoObj = globalThis.crypto;
  if (cryptoObj && typeof cryptoObj.randomUUID === 'function') {
    return `gate-${cryptoObj.randomUUID()}`;
  }
  const bytes = new Uint8Array(16);
  if (cryptoObj && typeof cryptoObj.getRandomValues === 'function') {
    cryptoObj.getRandomValues(bytes);
  } else {
    for (let i = 0; i < bytes.length; i += 1) {
      bytes[i] = Math.floor(Math.random() * 256);
    }
  }
  return `gate-${Date.now()}-${toHex(bytes)}`;
}
