// W5.4: tenant offboarding outside the database (v3.1 §6.2, v3.2 C5).
//
//   1. tenant tombstone to the ledger first: org id and timestamp only;
//   2. every stored file under the org's prefix, in every bucket but the
//      ledger, is deleted through the storage API;
//   3. tenant_offboard deletes every org row in one transaction and checks
//      none is left (connector credentials go with it: crypto-shred);
//   4. sign-in accounts that belonged to no other org are deleted;
//   5. the org's person tombstones are removed from the ledger (their keyed
//      hashes are personal data kept only while the org's instruction stood);
//   6. completion to the ledger; the certificate is returned.
import { BACKUP_RETENTION_DAYS } from './erasure.ts';

export interface TenantTombstone { tombstone_id: string; org_id: string; requested_at: string; scope: 'tenant' }
export interface TenantLedger {
  putTenantTombstone(t: TenantTombstone): Promise<void>;
  putTenantCompletion(c: { tombstone_id: string; org_id: string; completed_at: string }): Promise<void>;
  /** Person tombstones of the org; returns how many were removed. */
  removePersonTombstones(orgId: string): Promise<number>;
}
export interface TenantFiles { deleteOrgFiles(orgId: string): Promise<Record<string, number>> }
export interface TenantDb {
  offboard(orgId: string, tombstoneId: string, requestedAt: string, storage: Record<string, number>):
    Promise<{ counts: Record<string, number>; completed_at: string; accounts_to_delete: string[] }>;
}
export interface Accounts { delete(userId: string): Promise<void> }

export class OffboardingError extends Error {
  readonly code: 'ledger' | 'files' | 'database';
  constructor(code: 'ledger' | 'files' | 'database', message: string) {
    super(message);
    this.code = code;
  }
}

export interface TenantCertificate {
  kind: 'peek.tenant_deletion_certificate.v1';
  tombstone_id: string;
  org_id: string;
  requested_at: string;
  completed_at: string;
  covered: string[];
  not_covered: string[];
  backups_expire_by: string;
  rows_deleted: Record<string, number>;
  files_deleted: Record<string, number>;
  accounts_deleted: number;
  accounts_not_deleted: number;
  person_tombstones_removed: number;
}

export async function offboardTenant(
  deps: { ledger: TenantLedger; files: TenantFiles; db: TenantDb; accounts: Accounts; now?: () => Date; newId?: () => string },
  orgId: string,
): Promise<TenantCertificate> {
  const now = deps.now ?? (() => new Date());
  const t: TenantTombstone = { tombstone_id: (deps.newId ?? (() => crypto.randomUUID()))(), org_id: orgId, requested_at: now().toISOString(), scope: 'tenant' };
  try {
    await deps.ledger.putTenantTombstone(t);
  } catch {
    throw new OffboardingError('ledger', 'could not write the tenant tombstone; nothing was deleted');
  }
  let files: Record<string, number>;
  try {
    files = await deps.files.deleteOrgFiles(orgId);
  } catch (e) {
    throw new OffboardingError('files', `the tenant tombstone ${t.tombstone_id} is recorded but deleting stored files failed: ${(e as Error).message}`);
  }
  let done: Awaited<ReturnType<TenantDb['offboard']>>;
  try {
    done = await deps.db.offboard(orgId, t.tombstone_id, t.requested_at, files);
  } catch (e) {
    throw new OffboardingError('database', `the tenant tombstone ${t.tombstone_id} is recorded but the database deletion failed: ${(e as Error).message}`);
  }
  let deleted = 0;
  let failed = 0;
  for (const id of done.accounts_to_delete) {
    try { await deps.accounts.delete(id); deleted += 1; } catch { failed += 1; }
  }
  const removed = await deps.ledger.removePersonTombstones(orgId);
  await deps.ledger.putTenantCompletion({ tombstone_id: t.tombstone_id, org_id: orgId, completed_at: done.completed_at });
  return {
    kind: 'peek.tenant_deletion_certificate.v1', tombstone_id: t.tombstone_id, org_id: orgId,
    requested_at: t.requested_at, completed_at: done.completed_at,
    covered: [
      'Every database row of the organization, in every table (checked after deletion)',
      'Connector credentials (ciphertext and wrapped data keys): crypto-shredded',
      'Every stored file under the organization\'s prefix',
      'Sign-in accounts that belonged to no other organization',
      'Person-erasure tombstones of the organization (their keyed hashes)',
    ],
    not_covered: [
      'Database backups hold the organization until they expire; any restore replays the ledger first, which removes it again',
      'Per-tenant storage keys and the tenant\'s tombstone key are not yet separate KMS keys, so they cannot be destroyed on their own',
      ...(failed ? [`${failed} sign-in account(s) could not be deleted and need follow-up`] : []),
    ],
    backups_expire_by: new Date(Date.parse(done.completed_at) + BACKUP_RETENTION_DAYS * 86_400_000).toISOString(),
    rows_deleted: done.counts, files_deleted: files, accounts_deleted: deleted, accounts_not_deleted: failed, person_tombstones_removed: removed,
  };
}
