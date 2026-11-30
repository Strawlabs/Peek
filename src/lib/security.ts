// Small, pure helpers for the S1 security changes (see
// docs/architecture/s1-security-implementation.md). Kept free of React and
// Supabase so they can be unit tested directly.

/** Role stored in public.org_members — the database's source of truth. */
export type MemberRole = 'owner' | 'admin' | 'analyst' | 'viewer';

/** Role labels the UI already uses. */
export type UiRole = 'Super Admin' | 'Governance Manager' | 'Viewer';

const MEMBER_ROLES: readonly MemberRole[] = ['owner', 'admin', 'analyst', 'viewer'];

export const isMemberRole = (value: unknown): value is MemberRole =>
  typeof value === 'string' && (MEMBER_ROLES as readonly string[]).includes(value);

/**
 * Maps a membership role to the UI label. Anything unknown, missing or
 * logged-out is the least-privileged label: never default to Super Admin.
 */
export const memberRoleToUiRole = (role: MemberRole | null | undefined): UiRole => {
  if (role === 'owner' || role === 'admin') return 'Super Admin';
  if (role === 'analyst') return 'Governance Manager';
  return 'Viewer';
};

/** True for roles allowed to change org configuration. */
export const canAdminister = (role: MemberRole | null | undefined): boolean =>
  role === 'owner' || role === 'admin';

/**
 * Picks the org to show: the remembered one only if the user is still a
 * member of it, otherwise their first membership, otherwise none.
 */
export const pickCurrentOrg = (memberOrgIds: string[], remembered: string | null): string | null => {
  if (remembered && memberOrgIds.includes(remembered)) return remembered;
  return memberOrgIds[0] ?? null;
};

// Field names that hold credentials. Matching fields are never written to
// browser storage; a server-side credential store replaces this in S6/S7.
const SECRET_FIELD_RE = /(key|token|secret|password|webhook|credential)/i;

export const isSecretField = (fieldName: string): boolean => SECRET_FIELD_RE.test(fieldName);

/** Returns a copy of `record` without any credential-like fields. */
export const stripSecrets = <T extends Record<string, unknown>>(record: T): Partial<T> =>
  Object.fromEntries(Object.entries(record).filter(([k]) => !isSecretField(k))) as Partial<T>;

const HTML_ESCAPES: Record<string, string> = {
  '&': '&amp;',
  '<': '&lt;',
  '>': '&gt;',
  '"': '&quot;',
  "'": '&#39;',
};

/** Escapes a value for safe interpolation into an HTML string. */
export const escapeHtml = (value: unknown): string =>
  String(value ?? '').replace(/[&<>"']/g, ch => HTML_ESCAPES[ch]);
