// @vitest-environment node
// The allocation driver (W3.4) against a scripted transaction: the order of
// calls, the rows it sends, batching, and the retry rule of the db adapter.
import { describe, expect, it } from 'vitest';
import { CALC_VERSION, runAllocation, toDbRow, type AllocTx } from '../../../services/ingestion-worker/src/allocation/run.ts';
import { postgresWorkerDb, type Sql } from '../../../services/ingestion-worker/src/db.ts';
import type { EvidenceStore } from '../../../services/ingestion-worker/src/evidence.ts';

const APP = '00000000-0000-4000-8000-0000000000a1';
const BIND = '00000000-0000-4000-8000-0000000000b1';

type Cell = { cell_key: string; cell_day: string; cost_usage: string; dimension: string; target_id: string | null; binding_id: string | null };

type Seat = { charge_id: string; amount: string; tool: string | null; owner_person_id: string | null; owner_team: string | null;
  owner_unknown: boolean; basis: Array<{ person_id: string | null; unit: string; qty: string }> };

function scripted(cells: Cell[], seats: Seat[] = []) {
  const calls: Array<{ q: string; p: unknown[] }> = [];
  const tx: AllocTx = {
    async unsafe(q, p = []) {
      calls.push({ q, p });
      if (q.includes('alloc_run_begin')) return [{ run: 'run-1' }];
      if (q.includes('alloc_cell_eligibility')) return cells as unknown as Array<Record<string, unknown>>;
      if (q.includes('alloc_seat_basis')) return seats as unknown as Array<Record<string, unknown>>;
      if (q.includes('alloc_rows_insert')) return [{ alloc_rows_insert: (p[2] as unknown[]).length }];
      if (q.includes('alloc_run_commit')) return [{ epoch: '7' }];
      return [{}];
    },
  };
  return { tx, calls };
}

describe('allocation driver', () => {
  it('runs begin, coverage per dimension, eligibility, rows and commit, in that order', async () => {
    const { tx, calls } = scripted([
      { cell_key: 'k1', cell_day: '2026-11-02', cost_usage: '12.345678', dimension: 'application', target_id: APP, binding_id: BIND },
      { cell_key: 'k1', cell_day: '2026-11-02', cost_usage: '12.345678', dimension: 'person', target_id: null, binding_id: null },
      { cell_key: 'k2', cell_day: '2026-11-03', cost_usage: '0', dimension: 'application', target_id: null, binding_id: null },
      { cell_key: 'k2', cell_day: '2026-11-03', cost_usage: '0', dimension: 'person', target_id: null, binding_id: null },
    ]);
    const s = await runAllocation(tx, 'org_a', '2026-11-01', '2026-11-30');
    expect(calls.map((c) => c.q.match(/public\.(\w+)/)![1])).toEqual([
      'alloc_run_begin', 'prepare_scope_day_coverage', 'prepare_scope_day_coverage', 'alloc_cell_eligibility', 'alloc_seat_basis',
      'alloc_rows_insert', 'alloc_run_commit']);
    expect(calls[0].p).toEqual(['org_a', '2026-11-01', '2026-11-30', '{application,person}', CALC_VERSION]);
    expect(calls[1].p).toEqual(['org_a', 'run-1', '2026-11-01', '2026-11-30', 'application']);
    expect(calls[2].p[4]).toBe('person');
    const rows = calls[5].p[2] as Array<Record<string, unknown>>;
    expect(rows).toEqual([
      expect.objectContaining({ source_kind: 'cost_cell', cell_key: 'k1', dimension: 'application', target_type: 'application', target_id: APP,
                                method: 'direct_1to1', binding_id: BIND, amount: '12.345678', confidence: 'high' }),
      expect.objectContaining({ cell_key: 'k1', dimension: 'person', target_type: 'unattributed', target_id: null, amount: '12.345678' }),
      expect.objectContaining({ cell_key: 'k2', dimension: 'application', target_type: 'unattributed', amount: '0.00' }),
      expect.objectContaining({ cell_key: 'k2', dimension: 'person', target_type: 'unattributed' }),
    ]);
    expect(s).toEqual({ run_id: 'run-1', epoch: 7, calc_version: CALC_VERSION, cells: 2, rows: 4, direct_cells: 1, unattributed_cells: 3,
                       seat_charges: 0, seat_rows: 0 });
  });

  it('allocates the run\'s seat charges in the person dimension, after the cells', async () => {
    const P = '00000000-0000-4000-8000-0000000000c1';
    const Q = '00000000-0000-4000-8000-0000000000c2';
    const { tx, calls } = scripted(
      [{ cell_key: 'k1', cell_day: '2026-11-02', cost_usage: '1.00', dimension: 'person', target_id: null, binding_id: null }],
      [{ charge_id: 'ch-own', amount: '30.000000', tool: 'claude', owner_person_id: Q, owner_team: null, owner_unknown: false, basis: [] },
       { charge_id: 'ch-use', amount: '90.000000', tool: 'claude', owner_person_id: null, owner_team: null, owner_unknown: false,
         basis: [{ person_id: P, unit: 'tokens', qty: '2' }, { person_id: null, unit: 'tokens', qty: '1' }] }]);
    const s = await runAllocation(tx, 'org_a', '2026-11-01', '2026-11-30');
    const rows = calls.find((c) => c.q.includes('alloc_rows_insert'))!.p[2] as Array<Record<string, unknown>>;
    expect(rows.slice(1)).toEqual([
      { source_kind: 'seat_charge', charge_id: 'ch-own', dimension: 'person', target_type: 'person', target_id: Q, method: 'seat_owner',
        basis_qty: null, basis_unit: null, amount: '30.00', unrounded_amount: '30.00', confidence: 'high', reason: 'invoice line names the owner' },
      expect.objectContaining({ source_kind: 'seat_charge', charge_id: 'ch-use', target_type: 'person', target_id: P, method: 'seat_usage_share',
                                basis_qty: '2', basis_unit: 'tokens', amount: '60.00' }),
      expect.objectContaining({ source_kind: 'seat_charge', charge_id: 'ch-use', target_type: 'unattributed', target_id: null,
                                method: 'unattributed', basis_qty: '1', amount: '30.00' }),
    ]);
    expect(s).toMatchObject({ seat_charges: 2, seat_rows: 3, rows: 4 });
  });

  it('commits an empty run without sending rows', async () => {
    const { tx, calls } = scripted([]);
    const s = await runAllocation(tx, 'org_a', '2026-11-01', '2026-11-01');
    expect(calls.some((c) => c.q.includes('alloc_rows_insert'))).toBe(false);
    expect(s).toMatchObject({ cells: 0, rows: 0, epoch: 7 });
  });

  it('sends rows in batches of 1000', async () => {
    const cells: Cell[] = Array.from({ length: 2500 }, (_, i) => ({
      cell_key: `k${i}`, cell_day: '2026-11-02', cost_usage: '1', dimension: 'application', target_id: null, binding_id: null }));
    const { tx, calls } = scripted(cells);
    await runAllocation(tx, 'org_a', '2026-11-01', '2026-11-30');
    expect(calls.filter((c) => c.q.includes('alloc_rows_insert')).map((c) => (c.p[2] as unknown[]).length)).toEqual([1000, 1000, 500]);
  });

  it('maps an engine row to the database row', () => {
    expect(toDbRow('k', 'person', { targetId: null, method: 'unattributed', flag: null, weight: null, factor: null,
      denominatorKind: null, bindingId: null, amount: '1.00', unroundedAmount: '1.000000000000', confidence: 'low', reason: 'r' }))
      .toEqual({ source_kind: 'cost_cell', cell_key: 'k', dimension: 'person', target_type: 'unattributed', target_id: null, method: 'unattributed', flag: null,
        weight: null, factor: null, denominator_kind: null, binding_id: null, amount: '1.00', unrounded_amount: '1.000000000000',
        confidence: 'low', reason: 'r' });
  });
});

describe('worker db: allocate', () => {
  const evidence = { backend: 'local' } as unknown as EvidenceStore;
  function fakeSql(failures: Array<Record<string, unknown>>) {
    const log: string[] = [];
    let attempt = 0;
    const sql: Sql = {
      unsafe: async () => [],
      begin: (async (a: unknown, b?: unknown) => {
        const options = typeof a === 'string' ? a : null;
        const fn = (b ?? a) as (tx: Sql) => Promise<unknown>;
        log.push(`begin ${options}`);
        const fail = failures[attempt++];
        const tx: Sql = {
          begin: sql.begin,
          async unsafe(q, p = []) {
            log.push(q.match(/public\.(\w+)/)![1]);
            if (q.includes('worker_begin')) { expect(p).toEqual(['t1', 'local']); return [{ org: 'org_a' }]; }
            if (q.includes('alloc_run_begin')) { if (fail) throw Object.assign(new Error('x'), fail); return [{ run: 'r' }]; }
            if (q.includes('alloc_cell_eligibility') || q.includes('alloc_seat_basis')) return [];
            if (q.includes('alloc_run_commit')) return [{ epoch: 1 }];
            return [{}];
          },
        };
        return fn(tx);
      }) as Sql['begin'],
    };
    return { sql, log };
  }

  it('runs in one REPEATABLE READ transaction bound to the task', async () => {
    const { sql, log } = fakeSql([]);
    const s = await postgresWorkerDb(sql, evidence).allocate!('t1', '2026-11-01', '2026-11-30');
    expect(s.epoch).toBe(1);
    expect(log.slice(0, 3)).toEqual(['begin isolation level repeatable read', 'worker_begin', 'alloc_run_begin']);
  });

  it('retries a stale snapshot or a taken epoch, at most three times', async () => {
    const stale = { code: '40001' };
    const epoch = { code: '23505', constraint_name: 'alloc_run_org_id_epoch_key' };
    const a = fakeSql([stale, epoch]);
    await expect(postgresWorkerDb(a.sql, evidence).allocate!('t1', '2026-11-01', '2026-11-30')).resolves.toMatchObject({ epoch: 1 });
    expect(a.log.filter((l) => l.startsWith('begin'))).toHaveLength(3);
    const b = fakeSql([stale, stale, stale]);
    await expect(postgresWorkerDb(b.sql, evidence).allocate!('t1', '2026-11-01', '2026-11-30')).rejects.toMatchObject({ code: '40001' });
    expect(b.log.filter((l) => l.startsWith('begin'))).toHaveLength(3);
  });

  it('does not retry other failures', async () => {
    const c = fakeSql([{ code: '42501' }]);
    await expect(postgresWorkerDb(c.sql, evidence).allocate!('t1', '2026-11-01', '2026-11-30')).rejects.toMatchObject({ code: '42501' });
    expect(c.log.filter((l) => l.startsWith('begin'))).toHaveLength(1);
    const d = fakeSql([{ code: '23505', constraint_name: 'allocation_pkey' }]);
    await expect(postgresWorkerDb(d.sql, evidence).allocate!('t1', '2026-11-01', '2026-11-30')).rejects.toMatchObject({ code: '23505' });
    expect(d.log.filter((l) => l.startsWith('begin'))).toHaveLength(1);
  });
});
