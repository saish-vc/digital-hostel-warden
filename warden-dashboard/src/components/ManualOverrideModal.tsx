import { useState } from 'react';
import {
  ApiError,
  isOfflineOutage,
  manualGateOverride,
  type GateVerifyResult,
  type LeaveRequest,
} from '../api/client';
import {
  newClientEventId,
  readOverrideQueue,
  writeOverrideQueue,
  type QueuedGateOverride,
} from '../lib/gate';

interface ManualOverrideModalProps {
  leave: LeaveRequest;
  wardenId: string;
  onClose: () => void;
  onRecorded: (result: GateVerifyResult | null, queued: boolean) => void;
}

/**
 * Audited manual override used only when the rotating QR cannot be presented
 * (cracked screen, device failure, outage). A stable clientEventId makes an
 * offline retry idempotent on the server.
 */
export default function ManualOverrideModal({
  leave,
  wardenId,
  onClose,
  onRecorded,
}: ManualOverrideModalProps) {
  const direction: 'EXIT' | 'RETURN' = leave.status === 'APPROVED' ? 'EXIT' : 'RETURN';
  const [reason, setReason] = useState('');
  const [identityVerified, setIdentityVerified] = useState(false);
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);

  const canSubmit = identityVerified && reason.trim().length >= 3 && !busy;

  async function submit() {
    if (!canSubmit) return;
    setBusy(true);
    setError(null);
    const request: QueuedGateOverride = {
      leaveId: leave.id,
      direction,
      reason: reason.trim(),
      identityVerified: true,
      occurredAt: new Date().toISOString(),
      clientEventId: newClientEventId(),
    };
    try {
      const result = await manualGateOverride({
        ...request,
        offlineFallback: false,
      });
      onRecorded(result, false);
    } catch (err) {
      if (isOfflineOutage(err)) {
        const queue = readOverrideQueue(wardenId);
        queue.push(request);
        writeOverrideQueue(wardenId, queue);
        onRecorded(null, true);
      } else if (err instanceof ApiError) {
        setError(err.message);
      } else {
        setError(err instanceof Error ? err.message : 'Could not record the override.');
      }
    } finally {
      setBusy(false);
    }
  }

  return (
    <div className="fixed inset-0 z-40 flex items-center justify-center bg-black/70 p-4">
      <div className="w-full max-w-md rounded-2xl border border-slate-700 bg-slate-900 p-6">
        <h2 className="text-lg font-bold text-white">
          Manual override · {direction === 'EXIT' ? 'exit' : 'return'}
        </h2>
        <p className="mt-1 text-sm text-slate-400">
          {leave.student.name} · Room {leave.student.roomNumber}
        </p>
        <p className="mt-2 text-xs text-slate-500">
          Use this only when the student&apos;s rotating QR cannot be presented. The reason,
          identity check, time and warden are written to the gate audit trail.
        </p>

        <label className="mt-4 block text-sm text-slate-300">
          <span className="mb-1 block text-xs uppercase tracking-wide text-slate-500">
            Reason (required, 3–500 characters)
          </span>
          <textarea
            autoFocus
            value={reason}
            onChange={(event) => setReason(event.target.value)}
            rows={3}
            maxLength={500}
            placeholder="e.g. Phone screen cracked; ID checked at desk"
            className="w-full rounded-lg border border-slate-700 bg-slate-950 px-3 py-2 text-white"
          />
        </label>

        <label className="mt-3 flex items-start gap-2 text-sm text-slate-200">
          <input
            type="checkbox"
            checked={identityVerified}
            disabled={busy}
            onChange={(event) => setIdentityVerified(event.target.checked)}
            className="mt-0.5 h-4 w-4 accent-emerald-600"
          />
          <span>I checked the student&apos;s physical ID or photo</span>
        </label>

        {error && <p className="mt-3 text-sm text-red-300">{error}</p>}
        <p className="mt-3 text-xs text-slate-500">
          If the server cannot be reached, the override is saved in this browser with a stable
          event ID and synced automatically when the connection returns. Never block a
          student&apos;s return because of an outage.
        </p>

        <div className="mt-5 flex justify-end gap-2">
          <button
            type="button"
            onClick={onClose}
            disabled={busy}
            className="rounded-lg border border-slate-700 px-3 py-2 text-sm text-slate-300 hover:bg-slate-800 disabled:opacity-50"
          >
            Cancel
          </button>
          <button
            type="button"
            disabled={!canSubmit}
            onClick={() => void submit()}
            className="rounded-lg bg-amber-700 px-3 py-2 text-sm font-semibold text-white transition hover:bg-amber-600 disabled:opacity-50"
          >
            {busy ? 'Recording…' : 'Record override'}
          </button>
        </div>
      </div>
    </div>
  );
}
