// @vitest-environment node
import { describe, expect, it } from 'vitest';
import { localTombKey, subjectHmacs, type ErasureDb, type Ledger, type Tombstone } from '../../supabase/functions/_shared/erasure';
import { runRestoreGate } from '../../supabase/functions/_shared/restoreGate';
import { storageLedgerIndex } from '../../supabase/functions/_shared/erasurePorts';

const SECRET = btoa('k'.repeat(32));

async function setup(opts: { offboardFails?: boolean; eraseFails?: boolean; parityFails?: string; setupProblems?: Record<string, string[]>; missing?: number } = {}) {
  const key = await localTombKey(SECRET);
  // The restore brought back: org_gone (offboarded later) and org_a, where Pat
  // (erased later) is back under a new id.
  const orgs = new Set(['org_gone', 'org_a']);
  const people: Record<string, Record<string, string[]>> = { org_a: { p9: ['email:pat@a.test'], p2: ['email:sam@a.test'] } };
  const tomb: Tombstone = { tombstone_id: 't-p', org_id: 'org_a', subject_hmacs: await subjectHmacs(key, 'org_a', ['email:pat@a.test']),
    requested_at: '2026-11-20T00:00:00Z', scope: 'person', controller_ref: null };
  const log: string[] = [];
  const personLedger: Ledger = { putTombstone: async () => {}, putCompletion: async () => {}, tombstones: async (o) => (o === 'org_a' ? [tomb] : []) };
  const erasureDb: ErasureDb = {
    identifiers: async (o, p) => Object.entries(people[o] ?? {}).filter(([id]) => p === null || id === p)
      .flatMap(([id, ids]) => ids.map((identifier) => ({ person_id: id, identifier }))),
    erase: async (a) => {
      if (opts.eraseFails) throw new Error('erasure incomplete');
      log.push(`erase:${a.orgId}:${a.personId}:${a.tombstoneId}`);
      delete people[a.orgId][a.personId];
      return { counts: {}, completed_at: '' };
    },
  };
  return {
    log, orgs, people,
    deps: {
      index: {
        tenantTombstones: async () => [{ tombstone_id: 't-g', org_id: 'org_gone', requested_at: '2026-11-25T00:00:00Z', scope: 'tenant' as const }],
        orgsWithPersonTombstones: async () => ['org_a', 'org_gone'],
      },
      restored: {
        orgExists: async (o: string) => orgs.has(o),
        orgIds: async () => [...orgs].sort(),
        parity: async (o: string) => (opts.parityFails === o
          ? { ok: false, checks: [{ check: 'audit_chain', checked: 3, failures: [{ first_bad_seq: 2 }] }, { check: 'invoices_balance', checked: 1, failures: [] }] }
          : { ok: true, checks: [{ check: 'audit_chain', checked: 3, failures: [] }] }),
        setup: async () => ({ ok: !opts.setupProblems, problems: opts.setupProblems ?? {} }),
      },
      files: { deleteOrgFiles: async (o: string) => { log.push(`files:${o}`); return {}; } },
      storedFiles: async (o: string[]) => ({ listed: o.length, missing: opts.missing ?? 0 }),
      tenantDb: { offboard: async (o: string, t: string) => {
        if (opts.offboardFails) throw new Error('offboarding incomplete');
        log.push(`offboard:${o}:${t}`); orgs.delete(o); return { counts: {}, completed_at: '', accounts_to_delete: ['u1'] };
      } },
      accounts: { delete: async (id: string) => { log.push(`account:${id}`); } },
      personLedger, erasureDb, key, now: () => new Date('2026-12-08T00:00:00Z'),
    },
  };
}

describe('the restore gate', () => {
  it('deletes a restored offboarded tenant again, re-erases a restored person, and passes', async () => {
    const s = await setup();
    const r = await runRestoreGate(s.deps);
    expect(s.log).toEqual(['files:org_gone', 'offboard:org_gone:t-g', 'account:u1', 'erase:org_a:p9:t-p']);
    expect(r).toEqual({
      passed: true, checked_at: '2026-12-08T00:00:00.000Z',
      tenants: [{ org_id: 'org_gone', tombstone_id: 't-g', present_after_restore: true, removed: true }],
      persons: [{ org_id: 'org_a', tombstones: 1, re_erased: 1, clean: true }],
      parity: [{ org_id: 'org_a', ok: true, failed_checks: [] }],
      setup: { ok: true, problems: {} }, files: { listed: 1, missing: 0 },
    });
    expect(Object.keys(s.people.org_a)).toEqual(['p2']);
  });
  it('fails when an offboarded tenant cannot be deleted again', async () => {
    const r = await runRestoreGate((await setup({ offboardFails: true })).deps);
    expect(r.passed).toBe(false);
    expect(r.tenants[0]).toMatchObject({ present_after_restore: true, removed: false, error: 'offboarding incomplete' });
  });
  it('fails when an erased person cannot be erased again', async () => {
    const r = await runRestoreGate((await setup({ eraseFails: true })).deps);
    expect(r.passed).toBe(false);
    expect(r.persons[0]).toMatchObject({ org_id: 'org_a', clean: false, error: 'erasure incomplete' });
  });
  it('runs parity after the replay and fails on a broken invariant', async () => {
    const r = await runRestoreGate((await setup({ parityFails: 'org_a' })).deps);
    expect(r.passed).toBe(false);
    expect(r.parity).toEqual([{ org_id: 'org_a', ok: false, failed_checks: [{ check: 'audit_chain', checked: 3, failures: [{ first_bad_seq: 2 }] }] }]);
  });
  it('fails when permissions came back looser, or cannot be checked', async () => {
    const r = await runRestoreGate((await setup({ setupProblems: { visitor_access: ['charge'] } })).deps);
    expect(r.passed).toBe(false);
    const s = await setup();
    s.deps.restored.setup = async () => { throw new Error('no such function'); };
    expect(await runRestoreGate(s.deps)).toMatchObject({ passed: false, setup: { ok: false, error: 'no such function' } });
  });
  it('reports files that did not come back without failing', async () => {
    const r = await runRestoreGate((await setup({ missing: 1 })).deps);
    expect(r).toMatchObject({ passed: true, files: { listed: 1, missing: 1 } });
  });
  it('fails when the restored organizations cannot be listed', async () => {
    const s = await setup();
    s.deps.restored.orgIds = async () => { throw new Error('permission denied'); };
    const r = await runRestoreGate(s.deps);
    expect(r.passed).toBe(false);
    expect(r.parity).toEqual([{ org_id: '*', ok: false, failed_checks: [], error: 'permission denied' }]);
  });
  it('passes on a restore that already matches the ledger', async () => {
    const s = await setup();
    s.orgs.delete('org_gone');
    delete s.people.org_a.p9;
    const r = await runRestoreGate(s.deps);
    expect(r.passed).toBe(true);
    expect(s.log).toEqual([]);
  });
});

describe('ledger index', () => {
  it('reads tenant tombstones and the orgs that have person tombstones', async () => {
    const files: Record<string, Array<{ name: string; id: string | null }>> = {
      '': [{ name: '_tenants', id: null }, { name: 'org_b', id: null }, { name: 'org_a', id: null }],
      _tenants: [{ name: 'org_x.t1.tombstone.json', id: 'f' }, { name: 'org_x.t1.completed.json', id: 'f' }],
    };
    const client = { storage: { from: () => ({
      list: async (p: string) => ({ data: files[p] ?? [], error: null }),
      download: async () => ({ data: new Blob([JSON.stringify({ tombstone_id: 't1', org_id: 'org_x', requested_at: 'x', scope: 'tenant' })]), error: null }),
    }) } };
    const idx = storageLedgerIndex(client, 'b');
    expect(await idx.orgsWithPersonTombstones()).toEqual(['org_a', 'org_b']);
    expect(await idx.tenantTombstones()).toEqual([{ tombstone_id: 't1', org_id: 'org_x', requested_at: 'x', scope: 'tenant' }]);
  });
});
