// @vitest-environment node
import { describe, expect, it } from 'vitest';
import { offboardTenant, type TenantLedger } from '../../supabase/functions/_shared/offboarding';
import { storageTenantFiles, storageTenantLedger } from '../../supabase/functions/_shared/erasurePorts';

function deps(opts: { failLedger?: boolean; failFiles?: boolean; failDb?: boolean; failAccount?: string } = {}) {
  const log: string[] = [];
  const ledger: TenantLedger = {
    async putTenantTombstone(t) { if (opts.failLedger) throw new Error('down'); log.push(`tombstone:${t.org_id}:${JSON.stringify(Object.keys(t).sort())}`); },
    async putTenantCompletion() { log.push('completion'); },
    async removePersonTombstones() { log.push('person-tombstones'); return 2; },
  };
  return {
    log,
    d: {
      ledger,
      files: { async deleteOrgFiles(org: string) { if (opts.failFiles) throw new Error('storage down'); log.push(`files:${org}`); return { 'pilot-files': 3 }; } },
      db: { async offboard(org: string, _t: string, _r: string, storage: Record<string, number>) {
        if (opts.failDb) throw new Error('offboarding incomplete: rows remain in {"x": 1}');
        log.push(`db:${org}:${JSON.stringify(storage)}`);
        return { counts: { cost_fact: 10 }, completed_at: '2026-12-01T10:00:00.000Z', accounts_to_delete: ['u1', 'u2'] };
      } },
      accounts: { async delete(id: string) { if (id === opts.failAccount) throw new Error('no'); log.push(`account:${id}`); } },
      now: () => new Date('2026-12-01T09:00:00Z'), newId: () => 't-1',
    },
  };
}

describe('offboarding a tenant', () => {
  it('tombstone first (org id and time only), then files, rows, accounts, person tombstones, completion', async () => {
    const { log, d } = deps();
    const cert = await offboardTenant(d, 'org_a');
    expect(log).toEqual([
      'tombstone:org_a:["org_id","requested_at","scope","tombstone_id"]', 'files:org_a', 'db:org_a:{"pilot-files":3}',
      'account:u1', 'account:u2', 'person-tombstones', 'completion',
    ]);
    expect(cert).toMatchObject({ kind: 'peek.tenant_deletion_certificate.v1', tombstone_id: 't-1', org_id: 'org_a',
      requested_at: '2026-12-01T09:00:00.000Z', completed_at: '2026-12-01T10:00:00.000Z', backups_expire_by: '2027-01-05T10:00:00.000Z',
      rows_deleted: { cost_fact: 10 }, files_deleted: { 'pilot-files': 3 }, accounts_deleted: 2, accounts_not_deleted: 0, person_tombstones_removed: 2 });
  });
  it('deletes nothing if the tombstone cannot be written', async () => {
    const { log, d } = deps({ failLedger: true });
    await expect(offboardTenant(d, 'org_a')).rejects.toMatchObject({ code: 'ledger' });
    expect(log).toEqual([]);
  });
  it('stops before the database if files cannot be deleted, and says the tombstone is recorded', async () => {
    const { log, d } = deps({ failFiles: true });
    await expect(offboardTenant(d, 'org_a')).rejects.toMatchObject({ code: 'files', message: expect.stringContaining('t-1 is recorded') });
    expect(log.some((l) => l.startsWith('db:'))).toBe(false);
  });
  it('reports a database refusal and leaves the ledger without a completion', async () => {
    const { log, d } = deps({ failDb: true });
    await expect(offboardTenant(d, 'org_a')).rejects.toMatchObject({ code: 'database', message: expect.stringContaining('rows remain') });
    expect(log).not.toContain('completion');
  });
  it('names accounts it could not delete on the certificate', async () => {
    const { d } = deps({ failAccount: 'u2' });
    const cert = await offboardTenant(d, 'org_a');
    expect(cert.accounts_deleted).toBe(1);
    expect(cert.not_covered).toContain('1 sign-in account(s) could not be deleted and need follow-up');
  });
});

describe('storage ports', () => {
  const fakeStorage = (tree: Record<string, Record<string, string[]>>) => {
    const removed: string[] = [];
    const uploads: string[] = [];
    return {
      removed, uploads,
      client: { storage: {
        listBuckets: async () => ({ data: Object.keys(tree).map((id) => ({ id })), error: null }),
        from: (bucket: string) => ({
          list: async (prefix: string) => ({ data: (tree[bucket][prefix] ?? []).map((n) => ({ name: n.replace(/\/$/, ''), id: n.endsWith('/') ? null : 'f' })), error: null }),
          remove: async (paths: string[]) => { removed.push(...paths.map((p) => `${bucket}:${p}`)); return { data: null, error: null }; },
          upload: async (path: string) => { uploads.push(path); return { error: null }; },
        }),
      } },
    };
  };
  it('deletes every file under the org prefix, in folders too, in every bucket but the ledger', async () => {
    const s = fakeStorage({
      'pilot-files': { org_a: ['2026-11-01/', 'top.csv'], 'org_a/2026-11-01': ['a.csv', 'b.json'] },
      'erasure-ledger-dev': { org_a: ['t.tombstone.json'] },
    });
    expect(await storageTenantFiles(s.client, 'erasure-ledger-dev').deleteOrgFiles('org_a')).toEqual({ 'pilot-files': 3 });
    expect(s.removed.sort()).toEqual(['pilot-files:org_a/2026-11-01/a.csv', 'pilot-files:org_a/2026-11-01/b.json', 'pilot-files:org_a/top.csv']);
  });
  it('keeps the tenant tombstone outside the org prefix, and removes the org person tombstones', async () => {
    const s = fakeStorage({ 'erasure-ledger-dev': { org_a: ['t1.tombstone.json', 't1.completed.json'] } });
    const l = storageTenantLedger(s.client, 'erasure-ledger-dev');
    await l.putTenantTombstone({ tombstone_id: 't-9', org_id: 'org_a', requested_at: '', scope: 'tenant' });
    expect(s.uploads).toEqual(['_tenants/org_a.t-9.tombstone.json']);
    expect(await l.removePersonTombstones('org_a')).toBe(1);
    expect(s.removed).toEqual(['erasure-ledger-dev:org_a/t1.tombstone.json', 'erasure-ledger-dev:org_a/t1.completed.json']);
  });
});
