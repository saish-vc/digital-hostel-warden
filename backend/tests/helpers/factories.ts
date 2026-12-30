import { randomUUID } from 'node:crypto';
import bcrypt from 'bcryptjs';
import { faker } from '@faker-js/faker';
import { prisma } from '../../src/config/prisma';
import { signToken, type Role } from '../../src/config/jwt';

/**
 * Row factories for tests that need their own isolated data.
 *
 * Emails are UUID-based, so even two tests creating "a student" never collide
 * on the unique email index. Bcrypt cost 4 matches prisma/test-seed.ts: the
 * hash is real, just cheap enough to keep the suite inside its time budget.
 */

export const TEST_PASSWORD = 'TestPass123!';

export interface StudentOverrides {
  name?: string;
  email?: string;
  roomNumber?: string;
  emergencyContact?: string;
  medicalConditions?: string | null;
  passwordHash?: string;
  blockId?: string | null;
}

/** Organization -> Campus -> Block chain used by campus-bound gate devices. */
export async function createCampusBlock(name = 'Test Campus'): Promise<{
  organizationId: string;
  campusId: string;
  blockId: string;
}> {
  const organization = await prisma.organization.create({
    data: {
      name: `${name} Org ${randomUUID()}`,
      slug: `org-${randomUUID()}`,
    },
  });
  const campus = await prisma.campus.create({
    data: { organizationId: organization.id, name },
  });
  const block = await prisma.block.create({
    data: { campusId: campus.id, name: 'A' },
  });
  return { organizationId: organization.id, campusId: campus.id, blockId: block.id };
}

export async function createStudent(overrides: StudentOverrides = {}) {
  const passwordHash =
    overrides.passwordHash ?? (await bcrypt.hash(TEST_PASSWORD, 4));

  return prisma.student.create({
    data: {
      name: overrides.name ?? faker.person.fullName(),
      email: overrides.email ?? `student.${randomUUID()}@test.hostel`,
      passwordHash,
      roomNumber: overrides.roomNumber ?? 'B-201',
      emergencyContact: overrides.emergencyContact ?? '+919876543210',
      medicalConditions: overrides.medicalConditions ?? null,
      ...(overrides.blockId ? { blockId: overrides.blockId } : {}),
    },
  });
}

export interface WardenOverrides {
  name?: string;
  email?: string;
  hostelBlock?: string;
  passwordHash?: string;
  blockId?: string | null;
}

export async function createWarden(overrides: WardenOverrides = {}) {
  const passwordHash =
    overrides.passwordHash ?? (await bcrypt.hash(TEST_PASSWORD, 4));

  return prisma.warden.create({
    data: {
      name: overrides.name ?? faker.person.fullName(),
      email: overrides.email ?? `warden.${randomUUID()}@test.hostel`,
      passwordHash,
      hostelBlock: overrides.hostelBlock ?? 'A',
      ...(overrides.blockId ? { blockId: overrides.blockId } : {}),
    },
  });
}

export interface ParentOverrides {
  name?: string;
  email?: string;
  phone?: string;
  passwordHash?: string;
  phoneVerified?: boolean;
}

export async function createParent(overrides: ParentOverrides = {}) {
  const passwordHash =
    overrides.passwordHash ?? (await bcrypt.hash(TEST_PASSWORD, 4));

  return prisma.parent.create({
    data: {
      name: overrides.name ?? faker.person.fullName(),
      email: overrides.email ?? `parent.${randomUUID()}@test.hostel`,
      phone: overrides.phone ?? `+9198${Math.floor(10_000_000 + Math.random() * 89_999_999)}`,
      passwordHash,
      phoneVerified: overrides.phoneVerified ?? true,
    },
  });
}

/**
 * Create a link directly, bypassing the invite flow. Default ACTIVE +
 * SOS_STATUS/LEAVE_STATUS consent mirrors what the student approval endpoint
 * writes.
 */
export async function createParentLink(
  parentId: string,
  studentId: string,
  status: 'PENDING' | 'ACTIVE' | 'REVOKED' = 'ACTIVE',
  scopes: string[] = ['SOS_STATUS', 'LEAVE_STATUS'],
) {
  const link = await prisma.parentStudentLink.create({
    data: {
      parentId,
      studentId,
      status,
      ...(status === 'ACTIVE' ? { consentAt: new Date() } : {}),
    },
  });

  if (status === 'ACTIVE') {
    await prisma.consentRecord.create({
      data: { parentId, studentId, scopes, actor: 'STUDENT' },
    });
  }

  return link;
}

export interface AlertOverrides {
  type?: string;
  status?: string;
  latitude?: number | null;
  longitude?: number | null;
  locationAccuracy?: number | null;
  acknowledgedAt?: Date | null;
  acknowledgedBy?: string | null;
  createdAt?: Date;
}

export async function createAlert(studentId: string, overrides: AlertOverrides = {}) {
  return prisma.emergencyAlert.create({
    data: {
      studentId,
      type: overrides.type ?? 'MEDICAL',
      status: overrides.status ?? 'PENDING',
      latitude: overrides.latitude ?? null,
      longitude: overrides.longitude ?? null,
      locationAccuracy: overrides.locationAccuracy ?? null,
      acknowledgedAt: overrides.acknowledgedAt ?? null,
      acknowledgedBy: overrides.acknowledgedBy ?? null,
      ...(overrides.createdAt ? { createdAt: overrides.createdAt } : {}),
    },
  });
}

/** Sign the same payload shape the login route returns. */
export function tokenFor(user: { id: string }, role: Role): string {
  return signToken({ id: user.id, role });
}

export function bearer(token: string): string {
  return `Bearer ${token}`;
}
