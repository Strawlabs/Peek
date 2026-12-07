// One allocation run (Phase 1 W3.4), inside a REPEATABLE READ transaction the
// caller opened and bound to its org (worker_begin). Order (v3.2.1 §1.1):
//   begin → coverage per dimension → eligibility → engine → rows → commit
// The database snapshots C_u, checks every row and conserves each cell.
//
// Phase 1 has no runtime telemetry, so there are no priced weights: a cell is
// either direct_1to1 (an eligible exclusive binding) or Unattributed.
// In the person dimension the run also allocates the seat charges the
// database snapshotted (S3 method: owner, else share of usage, else
// Unattributed).

import { allocateCell, allocateSeat, type AllocRow, type SeatRow } from './engine.ts';

export const CALC_VERSION = 'alloc-v1.0';
export const DIMENSIONS = ['application', 'person'] as const;
const BATCH = 1000;

/** The subset of a postgres.js transaction used here. */
export interface AllocTx {
  unsafe(query: string, params?: unknown[]): Promise<Array<Record<string, unknown>>>;
}

export interface AllocationSummary {
  run_id: string;
  epoch: number;
  calc_version: string;
  cells: number;
  rows: number;
  direct_cells: number;
  unattributed_cells: number;
  seat_charges: number;
  seat_rows: number;
}

interface EligibilityRow {
  cell_key: string; cell_day: string; cost_usage: string; dimension: string;
  target_id: string | null; binding_id: string | null;
}

interface SeatBasisRow {
  charge_id: string; amount: string; tool: string | null; owner_person_id: string | null; owner_team: string | null;
  owner_unknown: boolean; basis: Array<{ person_id: string | null; unit: string; qty: string }>;
}

/** The database row for an engine row of a cell. */
export function toDbRow(cellKey: string, dimension: string, r: AllocRow) {
  return {
    source_kind: 'cost_cell', cell_key: cellKey, dimension,
    target_type: r.targetId === null ? 'unattributed' : dimension, target_id: r.targetId,
    method: r.method, flag: r.flag, weight: r.weight, factor: r.factor, denominator_kind: r.denominatorKind,
    binding_id: r.bindingId, amount: r.amount, unrounded_amount: r.unroundedAmount,
    confidence: r.confidence, reason: r.reason,
  };
}

/** The database row for an engine row of a seat charge (person dimension). */
export function toSeatDbRow(chargeId: string, r: SeatRow) {
  return {
    source_kind: 'seat_charge', charge_id: chargeId, dimension: 'person',
    target_type: r.targetId === null ? 'unattributed' : 'person', target_id: r.targetId,
    method: r.method, basis_qty: r.basisQty, basis_unit: r.basisUnit,
    amount: r.amount, unrounded_amount: r.unroundedAmount, confidence: r.confidence, reason: r.reason,
  };
}

export async function runAllocation(tx: AllocTx, org: string, from: string, to: string): Promise<AllocationSummary> {
  const [b] = await tx.unsafe('SELECT public.alloc_run_begin($1::text, $2::date, $3::date, $4::text[], $5::text) AS run',
    [org, from, to, `{${DIMENSIONS.join(',')}}`, CALC_VERSION]);
  const run = String(b.run);
  for (const dim of DIMENSIONS) {
    await tx.unsafe('SELECT public.prepare_scope_day_coverage($1::text, $2::uuid, $3::date, $4::date, $5::text)', [org, run, from, to, dim]);
  }
  const cells = (await tx.unsafe('SELECT * FROM public.alloc_cell_eligibility($1::text, $2::uuid)', [org, run])) as unknown as EligibilityRow[];

  const rows: Array<ReturnType<typeof toDbRow> | ReturnType<typeof toSeatDbRow>> = [];
  const direct = new Set<string>();
  const unattributed = new Set<string>();
  for (const c of cells) {
    const result = allocateCell({
      cu: c.cost_usage,
      direct: c.target_id && c.binding_id ? { targetId: c.target_id, bindingId: c.binding_id } : null,
    });
    for (const r of result.rows) rows.push(toDbRow(c.cell_key, c.dimension, r));
    (c.target_id ? direct : unattributed).add(`${c.dimension}|${c.cell_key}`);
  }
  // Seat charges (the run allocates the person dimension, so it snapshotted them).
  let seatRows = 0;
  const seats = (await tx.unsafe('SELECT * FROM public.alloc_seat_basis($1::text, $2::uuid)', [org, run])) as unknown as SeatBasisRow[];
  for (const sc of seats) {
    const out = allocateSeat({
      amount: sc.amount, tool: sc.tool, ownerPersonId: sc.owner_person_id, ownerTeam: sc.owner_team,
      ownerUnknown: sc.owner_unknown,
      basis: sc.basis.map((b) => ({ personId: b.person_id, unit: b.unit, qty: b.qty })),
    });
    for (const r of out) rows.push(toSeatDbRow(sc.charge_id, r));
    seatRows += out.length;
  }
  for (let i = 0; i < rows.length; i += BATCH) {
    await tx.unsafe('SELECT public.alloc_rows_insert($1::text, $2::uuid, $3::jsonb)', [org, run, rows.slice(i, i + BATCH)]);
  }
  const [c] = await tx.unsafe('SELECT public.alloc_run_commit($1::text, $2::uuid) AS epoch', [org, run]);
  return {
    run_id: run, epoch: Number(c.epoch), calc_version: CALC_VERSION,
    cells: new Set(cells.map((x) => x.cell_key)).size, rows: rows.length,
    direct_cells: direct.size, unattributed_cells: unattributed.size,
    seat_charges: seats.length, seat_rows: seatRows,
  };
}
