import { useCallback, useEffect, useRef, useState, type ChangeEvent } from 'react';
import jsQR from 'jsqr';
import {
  ApiError,
  createGateChallenge,
  enrollGateDevice,
  getStoredUser,
  revokeGateDevice,
  verifyGateQr,
  type GateVerifyResult,
} from '../api/client';
import {
  clearStoredGateDevice,
  loadStoredGateDevice,
  saveStoredGateDevice,
  signGateChallenge,
  type StoredGateDevice,
} from '../lib/gate';

const GATE_PREFIX = 'hgpass://v1/';

interface GateCheckModalProps {
  onClose: () => void;
  onAccepted: (result: GateVerifyResult) => void;
}

export default function GateCheckModal({ onClose, onAccepted }: GateCheckModalProps) {
  const wardenId = getStoredUser()?.id ?? '';
  const [device, setDevice] = useState<StoredGateDevice | null>(() =>
    loadStoredGateDevice(wardenId),
  );
  const [label, setLabel] = useState('Gate desk browser');
  const [enrolling, setEnrolling] = useState(false);
  const [deviceError, setDeviceError] = useState<string | null>(null);

  const [token, setToken] = useState<string | null>(null);
  const [identityVerified, setIdentityVerified] = useState(false);
  const [payloadInput, setPayloadInput] = useState('');
  const [scanError, setScanError] = useState<string | null>(null);
  const [cameraOn, setCameraOn] = useState(false);
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const [outcome, setOutcome] = useState<GateVerifyResult | null>(null);

  const videoRef = useRef<HTMLVideoElement | null>(null);
  const canvasRef = useRef<HTMLCanvasElement | null>(null);
  const streamRef = useRef<MediaStream | null>(null);
  const rafRef = useRef<number | null>(null);

  const stopCamera = useCallback(() => {
    if (rafRef.current != null) {
      cancelAnimationFrame(rafRef.current);
      rafRef.current = null;
    }
    streamRef.current?.getTracks().forEach((track) => track.stop());
    streamRef.current = null;
    if (videoRef.current) videoRef.current.srcObject = null;
    setCameraOn(false);
  }, []);

  useEffect(() => {
    return () => {
      if (rafRef.current != null) cancelAnimationFrame(rafRef.current);
      streamRef.current?.getTracks().forEach((track) => track.stop());
    };
  }, []);

  const acceptPayload = useCallback(
    (raw: string) => {
      const value = raw.trim();
      if (!value.startsWith(GATE_PREFIX)) {
        setScanError(
          'Not a valid rotating gate pass. Static HG-XXXXXX codes are no longer accepted.',
        );
        return;
      }
      stopCamera();
      setToken(value);
      setScanError(null);
      setError(null);
      setOutcome(null);
      setIdentityVerified(false);
    },
    [stopCamera],
  );

  useEffect(() => {
    if (!cameraOn) return;
    const video = videoRef.current;
    const stream = streamRef.current;
    if (!video || !stream) return;
    video.srcObject = stream;
    void video.play().catch(() => undefined);

    const tick = () => {
      if (!streamRef.current) return;
      const canvas = canvasRef.current;
      if (canvas && video.readyState >= 2 && video.videoWidth > 0) {
        canvas.width = video.videoWidth;
        canvas.height = video.videoHeight;
        const context = canvas.getContext('2d', { willReadFrequently: true });
        if (context) {
          context.drawImage(video, 0, 0, canvas.width, canvas.height);
          const frame = context.getImageData(0, 0, canvas.width, canvas.height);
          const code = jsQR(frame.data, frame.width, frame.height, {
            inversionAttempts: 'attemptBoth',
          });
          const value = code?.data?.trim() ?? '';
          if (value.startsWith(GATE_PREFIX)) {
            acceptPayload(value);
            return;
          }
        }
      }
      rafRef.current = requestAnimationFrame(tick);
    };
    rafRef.current = requestAnimationFrame(tick);
    return () => {
      if (rafRef.current != null) {
        cancelAnimationFrame(rafRef.current);
        rafRef.current = null;
      }
    };
  }, [cameraOn, acceptPayload]);

  async function startCamera() {
    setScanError(null);
    if (!navigator.mediaDevices?.getUserMedia) {
      setScanError(
        'Camera is unavailable in this browser or context. Upload a photo of the QR or paste the payload below.',
      );
      return;
    }
    try {
      const stream = await navigator.mediaDevices.getUserMedia({
        video: { facingMode: { ideal: 'environment' } },
        audio: false,
      });
      streamRef.current = stream;
      setCameraOn(true);
    } catch {
      setScanError(
        'Camera permission was denied or no camera is available. Upload a photo of the QR or paste the payload below.',
      );
    }
  }

  async function decodeImage(event: ChangeEvent<HTMLInputElement>) {
    const file = event.target.files?.[0];
    event.target.value = '';
    if (!file) return;
    setScanError(null);
    const url = URL.createObjectURL(file);
    try {
      const image = new Image();
      await new Promise<void>((resolve, reject) => {
        image.onload = () => resolve();
        image.onerror = () => reject(new Error('image load failed'));
        image.src = url;
      });
      const canvas = canvasRef.current ?? document.createElement('canvas');
      canvas.width = image.naturalWidth;
      canvas.height = image.naturalHeight;
      const context = canvas.getContext('2d', { willReadFrequently: true });
      if (!context) throw new Error('canvas unavailable');
      context.drawImage(image, 0, 0);
      const frame = context.getImageData(0, 0, canvas.width, canvas.height);
      const code = jsQR(frame.data, frame.width, frame.height, {
        inversionAttempts: 'attemptBoth',
      });
      if (!code || !code.data.trim()) {
        setScanError('No QR code was found in that image. Try a clearer, closer photo.');
        return;
      }
      acceptPayload(code.data);
    } catch {
      setScanError('Could not read that image. Try another photo or paste the payload.');
    } finally {
      URL.revokeObjectURL(url);
    }
  }

  function usePastedPayload() {
    const value = payloadInput.trim();
    if (!value) {
      setScanError('Paste the rotating gate pass payload (hgpass://v1/...).');
      return;
    }
    acceptPayload(value);
  }

  async function enroll() {
    if (enrolling) return;
    setEnrolling(true);
    setDeviceError(null);
    try {
      const created = await enrollGateDevice(label.trim() || 'Gate desk browser');
      const stored: StoredGateDevice = {
        deviceId: created.deviceId,
        deviceSecret: created.deviceSecret,
        campusId: created.campusId,
        label: created.label,
        createdAt: created.createdAt,
      };
      saveStoredGateDevice(wardenId, stored);
      setDevice(stored);
      setDeviceError(null);
    } catch (err) {
      setDeviceError(err instanceof Error ? err.message : 'Could not enroll this device.');
    } finally {
      setEnrolling(false);
    }
  }

  async function resetDevice() {
    if (!device || enrolling) return;
    if (
      !window.confirm(
        'Reset this gate device? The signing key is deleted from this browser and gate checks stop working until it is enrolled again.',
      )
    ) {
      return;
    }
    setEnrolling(true);
    setDeviceError(null);
    try {
      await revokeGateDevice(device.deviceId);
    } catch (err) {
      if (!(err instanceof ApiError) || err.status !== 404) {
        setDeviceError(
          err instanceof Error ? err.message : 'Could not revoke the gate device.',
        );
        setEnrolling(false);
        return;
      }
    }
    clearStoredGateDevice(wardenId);
    stopCamera();
    setDevice(null);
    setEnrolling(false);
  }

  async function submitVerification() {
    if (!token || !device || busy) return;
    if (!identityVerified) {
      setError("Check the student's physical ID or photo before recording a movement.");
      return;
    }
    setBusy(true);
    setError(null);
    let stage: 'challenge' | 'verify' = 'challenge';
    try {
      const challenge = await createGateChallenge(device.deviceId);
      stage = 'verify';
      const signature = await signGateChallenge({
        challengeId: challenge.challengeId,
        nonce: challenge.nonce,
        token,
        deviceSecret: device.deviceSecret,
      });
      const result = await verifyGateQr({
        token,
        deviceId: device.deviceId,
        challengeId: challenge.challengeId,
        signature,
        identityVerified: true,
      });
      setOutcome(result);
      setToken(null);
      setIdentityVerified(false);
      onAccepted(result);
    } catch (err) {
      if (err instanceof ApiError) {
        // campus_mismatch at challenge time means this browser's enrolled
        // device belongs to a different campus and needs re-enrollment.
        // campus_mismatch during verify means the *student* is from another
        // campus: reject that scan but keep this device enrolled.
        if (
          err.code === 'device_not_enrolled' ||
          err.code === 'device_revoked' ||
          (stage === 'challenge' && err.code === 'campus_mismatch')
        ) {
          clearStoredGateDevice(wardenId);
          setDevice(null);
          // The enrollment panel renders deviceError, not error.
          setDeviceError(`${err.message}. Enroll this browser again.`);
        }
        setError(err.message);
      } else {
        setError(
          'Could not reach the hostel server. The pass cannot be verified offline — use the audited manual override from the leave row.',
        );
      }
    } finally {
      setBusy(false);
    }
  }

  function scanNext() {
    setOutcome(null);
    setToken(null);
    setIdentityVerified(false);
    setPayloadInput('');
    setError(null);
    setScanError(null);
  }

  const leave = outcome?.leave;

  return (
    <div className="fixed inset-0 z-40 flex items-center justify-center bg-black/70 p-4">
      <div className="max-h-[92vh] w-full max-w-xl overflow-y-auto rounded-2xl border border-slate-700 bg-slate-900 p-6">
        <div className="flex items-start justify-between gap-3">
          <div>
            <h2 className="text-lg font-bold text-white">Gate check</h2>
            <p className="mt-1 text-sm text-slate-400">
              Scan the student&apos;s rotating QR. The server accepts each code once, within
              seconds, from an enrolled campus device.
            </p>
          </div>
          <button
            type="button"
            onClick={() => {
              stopCamera();
              onClose();
            }}
            className="rounded-lg border border-slate-700 px-3 py-1.5 text-sm text-slate-300 hover:bg-slate-800"
          >
            Close
          </button>
        </div>

        {!device ? (
          <div className="mt-5 rounded-xl border border-slate-700 bg-slate-950/60 p-4">
            <h3 className="text-sm font-semibold text-white">Enroll this browser as a gate device</h3>
            <p className="mt-1 text-xs text-slate-400">
              The device is bound to your campus. The server shows the HMAC signing key once;
              this browser stores it locally and signs a single-use challenge for every scan.
            </p>
            <label className="mt-3 block text-sm text-slate-300">
              <span className="mb-1 block text-xs uppercase tracking-wide text-slate-500">
                Device label
              </span>
              <input
                value={label}
                onChange={(event) => setLabel(event.target.value)}
                maxLength={80}
                placeholder="Main gate desk browser"
                className="w-full rounded-lg border border-slate-700 bg-slate-950 px-3 py-2 text-white"
              />
            </label>
            {deviceError && <p className="mt-3 text-sm text-red-300">{deviceError}</p>}
            <div className="mt-4 flex justify-end">
              <button
                type="button"
                disabled={enrolling}
                onClick={() => void enroll()}
                className="rounded-lg bg-emerald-700 px-3 py-2 text-sm font-semibold text-white transition hover:bg-emerald-600 disabled:opacity-50"
              >
                {enrolling ? 'Enrolling…' : 'Enroll this browser'}
              </button>
            </div>
          </div>
        ) : (
          <>
            <div className="mt-4 flex flex-wrap items-center justify-between gap-2 rounded-lg border border-slate-700 bg-slate-950/60 px-3 py-2 text-xs text-slate-300">
              <span>
                Gate device:{' '}
                <span className="font-semibold text-slate-100">{device.label}</span> · campus{' '}
                <span className="font-mono">{device.campusId.slice(0, 8)}…</span>
              </span>
              <button
                type="button"
                onClick={() => void resetDevice()}
                disabled={enrolling}
                className="rounded px-2 py-1 text-xs text-red-300 hover:bg-red-950/60 disabled:opacity-50"
              >
                Reset device
              </button>
            </div>
            {deviceError && <p className="mt-3 text-sm text-red-300">{deviceError}</p>}

            {outcome ? (
              <div className="mt-5 rounded-xl border border-emerald-700 bg-emerald-950/40 p-4">
                <p className="text-sm font-bold text-emerald-200">
                  {outcome.purpose === 'EXIT'
                    ? outcome.leave.status === 'DEPARTED'
                      ? 'Departure recorded'
                      : 'Movement recorded'
                    : outcome.lateReturn
                      ? 'Late return recorded'
                      : 'Return recorded'}
                </p>
                {leave && (
                  <p className="mt-1 text-sm text-slate-200">
                    {leave.student.name} · Room {leave.student.roomNumber}
                  </p>
                )}
                {outcome.lateReturn && (
                  <p className="mt-1 text-xs text-amber-300">
                    Returned after the expected time
                    {outcome.lateReturnMinutes != null
                      ? ` (${outcome.lateReturnMinutes} min late)`
                      : ''}
                    {' '}— flagged as a late return.
                  </p>
                )}
                <button
                  type="button"
                  onClick={scanNext}
                  className="mt-4 w-full rounded-lg bg-slate-700 px-3 py-2 text-sm font-semibold text-white transition hover:bg-slate-600"
                >
                  Scan next student
                </button>
              </div>
            ) : (
              <>
                {token ? (
                  <div className="mt-5 rounded-xl border border-sky-700 bg-sky-950/30 p-4">
                    <div className="flex items-center justify-between gap-2">
                      <p className="text-sm font-semibold text-white">
                        QR captured{' '}
                        <span className="font-mono text-xs text-slate-400">
                          {token.slice(0, 18)}…{token.slice(-4)}
                        </span>
                      </p>
                      <button
                        type="button"
                        onClick={() => {
                          setToken(null);
                          setIdentityVerified(false);
                          setError(null);
                        }}
                        className="text-xs text-sky-300 hover:text-sky-100"
                      >
                        Scan again
                      </button>
                    </div>
                    <label className="mt-3 flex items-start gap-2 text-sm text-slate-200">
                      <input
                        type="checkbox"
                        checked={identityVerified}
                        disabled={busy}
                        onChange={(event) => setIdentityVerified(event.target.checked)}
                        className="mt-0.5 h-4 w-4 accent-emerald-600"
                      />
                      <span>
                        I checked the student&apos;s physical ID or photo
                        <span className="mt-1 block text-xs text-slate-400">
                          Mandatory for every exit and return. A shared screenshot or QR does
                          not prove identity.
                        </span>
                      </span>
                    </label>
                    {error && <p className="mt-3 text-sm text-red-300">{error}</p>}
                    <button
                      type="button"
                      disabled={busy || !identityVerified}
                      onClick={() => void submitVerification()}
                      className="mt-4 w-full rounded-lg bg-emerald-700 px-3 py-2 text-sm font-semibold text-white transition hover:bg-emerald-600 disabled:opacity-50"
                    >
                      {busy ? 'Verifying…' : 'Verify QR & record movement'}
                    </button>
                    <p className="mt-2 text-xs text-slate-500">
                      Expired, reused or superseded codes are rejected and every attempt is
                      audited.
                    </p>
                  </div>
                ) : (
                  <div className="mt-4">
                    <div className="flex flex-wrap gap-2">
                      {!cameraOn ? (
                        <button
                          type="button"
                          onClick={() => void startCamera()}
                          className="rounded-lg bg-sky-700 px-3 py-2 text-sm font-semibold text-white transition hover:bg-sky-600"
                        >
                          Scan with camera
                        </button>
                      ) : (
                        <button
                          type="button"
                          onClick={stopCamera}
                          className="rounded-lg border border-slate-700 px-3 py-2 text-sm text-slate-300 hover:bg-slate-800"
                        >
                          Stop camera
                        </button>
                      )}
                      <label className="cursor-pointer rounded-lg border border-slate-700 px-3 py-2 text-sm text-slate-300 hover:bg-slate-800">
                        Upload QR photo
                        <input
                          type="file"
                          accept="image/*"
                          className="hidden"
                          onChange={(event) => void decodeImage(event)}
                        />
                      </label>
                    </div>

                    {cameraOn && (
                      <div className="relative mt-3 overflow-hidden rounded-xl border border-slate-700 bg-black">
                        <video
                          ref={videoRef}
                          muted
                          playsInline
                          className="h-64 w-full object-cover"
                        />
                        <div className="pointer-events-none absolute inset-6 rounded-lg border-2 border-emerald-400/70" />
                        <p className="absolute inset-x-0 bottom-2 text-center text-xs text-white/90">
                          Point at the student&apos;s rotating QR
                        </p>
                      </div>
                    )}
                    <canvas ref={canvasRef} className="hidden" />

                    {scanError && <p className="mt-3 text-sm text-amber-300">{scanError}</p>}

                    <div className="mt-4 rounded-xl border border-slate-800 bg-slate-950/60 p-3">
                      <label className="block text-xs uppercase tracking-wide text-slate-500">
                        Or paste the QR payload
                        <textarea
                          value={payloadInput}
                          onChange={(event) => setPayloadInput(event.target.value)}
                          rows={2}
                          placeholder="hgpass://v1/…"
                          className="mt-1 w-full rounded-lg border border-slate-700 bg-slate-950 px-3 py-2 font-mono text-xs text-white"
                        />
                      </label>
                      <div className="mt-2 flex justify-end">
                        <button
                          type="button"
                          onClick={usePastedPayload}
                          className="rounded-lg border border-slate-700 px-3 py-1.5 text-xs font-semibold text-slate-200 hover:bg-slate-800"
                        >
                          Use payload
                        </button>
                      </div>
                    </div>
                  </div>
                )}
              </>
            )}
          </>
        )}
      </div>
    </div>
  );
}
