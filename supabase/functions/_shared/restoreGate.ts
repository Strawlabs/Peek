// W5.3: the restore gate (v3.2 C5 step 5, v3.1 §6.1 DR drills).
//
// A restored database must not serve traffic until the erasure ledger has
// been replayed into it:
//   1. tenant tombstones: an offboarded organization that the restore brought
//      back is deleted again (files, rows, orphaned accounts), under its
//      original tombstone;
//   2. person tombstones: for every organization in the ledger, every
//      identifier in the restored database is HMAC'd with k_tomb and each
//      match erased again (replayLedger), under the restored database's ids;
//   3. parity: every organization left in the restored database must still
//      satisfy the invariants the live system enforces on write (audit chain,
//      invoices balance, assignments conserve, snapshot hashes, person
//      totals; restore_parity in 20270113000000_restore_parity.sql);
//   4. setup: permissions, row security and file rules match the migrations
//      (restore_setup). A restore can lose these without losing a row;
//   5. files the database lists but storage no longer has are reported.
//      Database backups never contain them, so this does not fail the gate;
//   6. the gate passes only if no offboarded org exists, no identifier
//      matches any tombstone, every org passes parity and the setup is right. Anything else,
//      including any error, fails the gate.
import { replayLedger, type ErasureDb, type Ledger, type TombKey } from './erasure.ts';
import type { Accounts, TenantDb, TenantFiles, TenantTombstone } from './offboarding.ts';

export interface LedgerIndex {
  tenantTombstones(): Promise<TenantTombstone[]>;
  /** Organizations that have person tombstones. */
  orgsWithPersonTombstones(): Promise<string[]>;
}
export interface ParityCheck { check: string; checked: number; failures: unknown[] }
export interface RestoredDb {
  orgExists(orgId: string): Promise<boolean>;
  orgIds(): Promise<string[]>;
  parity(orgId: string): Promise<{ ok: boolean; checks: ParityCheck[] }>;
  setup(): Promise<{ ok: boolean; problems: Record<string, string[]> }>;
}

export interface GateReport {
  passed: boolean;
  checked_at: string;
  tenants: Array<{ org_id: string; tombstone_id: string; present_after_restore: boolean; removed: boolean; error?: string }>;
  persons: Array<{ org_id: string; tombstones: number; re_erased: number; clean: boolean; error?: string }>;
  parity: Array<{ org_id: string; ok: boolean; failed_checks: ParityCheck[]; error?: string }>;
  setup: { ok: boolean; problems: Record<string, string[]>; error?: string };
  files: { listed: number; missing: number; error?: string };
}

export async function runRestoreGate(deps: {
  index: LedgerIndex; restored: RestoredDb; files: TenantFiles; tenantDb: TenantDb; accounts: Accounts;
  /** Files the restored database lists for these organizations, and how many can't be opened. */
  storedFiles(orgIds: string[]): Promise<{ listed: number; missing: number }>;
  personLedger: Ledger; erasureDb: ErasureDb; key: TombKey; now?: () => Date;
}): Promise<GateReport> {
  const report: GateReport = { passed: false, checked_at: (deps.now ?? (() => new Date()))().toISOString(), tenants: [], persons: [], parity: [],
    setup: { ok: false, problems: {} }, files: { listed: 0, missing: 0 } };
  const offboarded = new Set<string>();

  for (const t of await deps.index.tenantTombstones()) {
    offboarded.add(t.org_id);
    const entry: GateReport['tenants'][number] = { org_id: t.org_id, tombstone_id: t.tombstone_id, present_after_restore: false, removed: false };
    try {
      entry.present_after_restore = await deps.restored.orgExists(t.org_id);
      if (entry.present_after_restore) {
        const files = await deps.files.deleteOrgFiles(t.org_id);
        const done = await deps.tenantDb.offboard(t.org_id, t.tombstone_id, t.requested_at, files);
        for (const id of done.accounts_to_delete) await deps.accounts.delete(id);
        entry.removed = !(await deps.restored.orgExists(t.org_id));
      }
    } catch (e) {
      entry.error = errorText(e);
    }
    report.tenants.push(entry);
  }

  for (const orgId of await deps.index.orgsWithPersonTombstones()) {
    if (offboarded.has(orgId)) continue;
    try {
      if (!(await deps.restored.orgExists(orgId))) continue;
      const r = await replayLedger({ db: deps.erasureDb, key: deps.key, ledger: deps.personLedger }, orgId);
      report.persons.push({ org_id: orgId, tombstones: r.tombstones, re_erased: r.matched.length, clean: r.clean });
    } catch (e) {
      report.persons.push({ org_id: orgId, tombstones: 0, re_erased: 0, clean: false, error: errorText(e) });
    }
  }

  // Parity runs after the replay, on what will serve traffic.
  let orgIds: string[] = [];
  try {
    orgIds = await deps.restored.orgIds();
  } catch (e) {
    report.parity.push({ org_id: '*', ok: false, failed_checks: [], error: errorText(e) });
  }
  for (const orgId of orgIds) {
    try {
      const r = await deps.restored.parity(orgId);
      report.parity.push({ org_id: orgId, ok: r.ok, failed_checks: r.checks.filter((c) => c.failures.length > 0) });
    } catch (e) {
      report.parity.push({ org_id: orgId, ok: false, failed_checks: [], error: errorText(e) });
    }
  }

  try {
    report.setup = await deps.restored.setup();
  } catch (e) {
    report.setup.error = errorText(e);
  }
  try {
    report.files = await deps.storedFiles(orgIds);
  } catch (e) {
    report.files.error = errorText(e);
  }

  report.passed = report.tenants.every((t) => !t.error && (!t.present_after_restore || t.removed))
    && report.persons.every((p) => !p.error && p.clean)
    && report.parity.every((p) => !p.error && p.ok)
    && !report.setup.error && report.setup.ok;
  return report;
}

function errorText(e: unknown): string {
  const m = e instanceof Error ? e.message : String(e);
  return m || 'unknown error';
}
