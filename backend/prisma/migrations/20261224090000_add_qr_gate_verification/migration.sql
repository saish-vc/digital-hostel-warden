-- QR gate-pass verification (docs/QR_GATE_PASS.md).
-- Additive only: legacy gatePassCode/gatePassQr columns remain for history but
-- no longer authorize any gate transition.

-- AlterTable
ALTER TABLE "LeaveRequest"
    ADD COLUMN "lateReturn" BOOLEAN NOT NULL DEFAULT false,
    ADD COLUMN "lateReturnMinutes" INTEGER;

-- CreateTable
CREATE TABLE "GateDevice" (
    "id" TEXT NOT NULL,
    "wardenId" TEXT NOT NULL,
    "campusId" TEXT NOT NULL,
    "label" TEXT NOT NULL,
    "secretCiphertext" TEXT NOT NULL,
    "secretIv" TEXT NOT NULL,
    "secretTag" TEXT NOT NULL,
    "status" TEXT NOT NULL DEFAULT 'ACTIVE',
    "lastSeenAt" TIMESTAMP(3),
    "revokedAt" TIMESTAMP(3),
    "createdAt" TIMESTAMP(3) NOT NULL DEFAULT CURRENT_TIMESTAMP,

    CONSTRAINT "GateDevice_pkey" PRIMARY KEY ("id")
);

-- CreateTable
CREATE TABLE "GateChallenge" (
    "id" TEXT NOT NULL,
    "deviceId" TEXT NOT NULL,
    "nonce" TEXT NOT NULL,
    "expiresAt" TIMESTAMP(3) NOT NULL,
    "usedAt" TIMESTAMP(3),
    "createdAt" TIMESTAMP(3) NOT NULL DEFAULT CURRENT_TIMESTAMP,

    CONSTRAINT "GateChallenge_pkey" PRIMARY KEY ("id")
);

-- CreateTable
CREATE TABLE "GatePassToken" (
    "id" TEXT NOT NULL,
    "leaveRequestId" TEXT NOT NULL,
    "purpose" TEXT NOT NULL,
    "tokenHash" TEXT NOT NULL,
    "expiresAt" TIMESTAMP(3) NOT NULL,
    "usedAt" TIMESTAMP(3),
    "revokedAt" TIMESTAMP(3),
    "consumedByDevice" TEXT,
    "createdAt" TIMESTAMP(3) NOT NULL DEFAULT CURRENT_TIMESTAMP,

    CONSTRAINT "GatePassToken_pkey" PRIMARY KEY ("id")
);

-- CreateTable
CREATE TABLE "GateVerificationAudit" (
    "id" TEXT NOT NULL,
    "leaveRequestId" TEXT,
    "wardenId" TEXT NOT NULL,
    "deviceId" TEXT,
    "campusId" TEXT,
    "studentId" TEXT,
    "purpose" TEXT,
    "method" TEXT NOT NULL,
    "result" TEXT NOT NULL,
    "reason" TEXT,
    "identityVerified" BOOLEAN NOT NULL DEFAULT false,
    "lateReturn" BOOLEAN NOT NULL DEFAULT false,
    "offlineFallback" BOOLEAN NOT NULL DEFAULT false,
    "occurredAt" TIMESTAMP(3),
    "clientEventId" TEXT,
    "ip" TEXT,
    "createdAt" TIMESTAMP(3) NOT NULL DEFAULT CURRENT_TIMESTAMP,

    CONSTRAINT "GateVerificationAudit_pkey" PRIMARY KEY ("id")
);

-- CreateIndex
CREATE INDEX "idx_gate_devices_warden" ON "GateDevice"("wardenId", "status");
CREATE INDEX "idx_gate_devices_campus" ON "GateDevice"("campusId", "status");
CREATE UNIQUE INDEX "GateChallenge_nonce_key" ON "GateChallenge"("nonce");
CREATE INDEX "idx_gate_challenge_device_exp" ON "GateChallenge"("deviceId", "expiresAt");
CREATE UNIQUE INDEX "GatePassToken_tokenHash_key" ON "GatePassToken"("tokenHash");
CREATE INDEX "idx_gate_tokens_leave_purpose" ON "GatePassToken"("leaveRequestId", "purpose", "revokedAt");
CREATE INDEX "idx_gate_tokens_exp" ON "GatePassToken"("expiresAt");
CREATE UNIQUE INDEX "GateVerificationAudit_clientEventId_key" ON "GateVerificationAudit"("clientEventId");
CREATE INDEX "idx_gate_audit_leave" ON "GateVerificationAudit"("leaveRequestId", "createdAt");
CREATE INDEX "idx_gate_audit_warden" ON "GateVerificationAudit"("wardenId", "createdAt");
CREATE INDEX "idx_gate_audit_campus" ON "GateVerificationAudit"("campusId", "createdAt");

-- AddForeignKey
ALTER TABLE "GateDevice" ADD CONSTRAINT "GateDevice_wardenId_fkey"
    FOREIGN KEY ("wardenId") REFERENCES "Warden"("id") ON DELETE CASCADE ON UPDATE CASCADE;
ALTER TABLE "GateDevice" ADD CONSTRAINT "GateDevice_campusId_fkey"
    FOREIGN KEY ("campusId") REFERENCES "Campus"("id") ON DELETE RESTRICT ON UPDATE CASCADE;
ALTER TABLE "GateChallenge" ADD CONSTRAINT "GateChallenge_deviceId_fkey"
    FOREIGN KEY ("deviceId") REFERENCES "GateDevice"("id") ON DELETE CASCADE ON UPDATE CASCADE;
ALTER TABLE "GatePassToken" ADD CONSTRAINT "GatePassToken_leaveRequestId_fkey"
    FOREIGN KEY ("leaveRequestId") REFERENCES "LeaveRequest"("id") ON DELETE CASCADE ON UPDATE CASCADE;
ALTER TABLE "GateVerificationAudit" ADD CONSTRAINT "GateVerificationAudit_leaveRequestId_fkey"
    FOREIGN KEY ("leaveRequestId") REFERENCES "LeaveRequest"("id") ON DELETE SET NULL ON UPDATE CASCADE;
ALTER TABLE "GateVerificationAudit" ADD CONSTRAINT "GateVerificationAudit_wardenId_fkey"
    FOREIGN KEY ("wardenId") REFERENCES "Warden"("id") ON DELETE RESTRICT ON UPDATE CASCADE;
ALTER TABLE "GateVerificationAudit" ADD CONSTRAINT "GateVerificationAudit_deviceId_fkey"
    FOREIGN KEY ("deviceId") REFERENCES "GateDevice"("id") ON DELETE SET NULL ON UPDATE CASCADE;
ALTER TABLE "GateVerificationAudit" ADD CONSTRAINT "GateVerificationAudit_campusId_fkey"
    FOREIGN KEY ("campusId") REFERENCES "Campus"("id") ON DELETE SET NULL ON UPDATE CASCADE;
