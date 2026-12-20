// @vitest-environment node
import { describe, expect, it } from 'vitest';
import { allocateCell, allocateSeat, allocationScale, formatDec, parseDec, type AllocRow, type SeatInput } from '../../../services/ingestion-worker/src/allocation/engine.ts';

const byTarget = (rows: AllocRow[]) => Object.fromEntries(rows.map((r) => [r.targetId ?? 'U', r.amount]));
/** An amount in units of 10^-unit, exactly (dropping only trailing zeros). */
const units = (s: string, unit: number) => {
  const d = parseDec(s);
  if (unit >= d.scale) return d.int * 10n ** BigInt(unit - d.scale);
  const div = 10n ** BigInt(d.scale - unit);
  if (d.int % div !== 0n) throw new RangeError(`${s} is finer than 10^-${unit}`);
  return d.int / div;
};

describe('allocateCell: the spec examples', () => {
  it('v3.1 cell E: telemetry 1.5% over the platform estimate scales down, U = 0, within tolerance', () => {
    const r = allocateCell({ cu: '50.00', ePl: '50.00', weights: [{ targetId: 'P', weight: '30.45' }, { targetId: 'Q', weight: '20.30' }] });
    expect(byTarget(r.rows)).toEqual({ P: '30.00', Q: '20.00' });
    expect(r.flag).toBe('within_tolerance');
    expect(r.rows.every((x) => x.denominatorKind === 'W')).toBe(true);
  });

  it('v3 cell A (pricing-aware, epoch 41): 243 over E_pl 270 gives 116.10 / 80.33 / U 46.57, conserving the cell', () => {
    // Weights are the list-priced token mixes of validate_examples.py: Support 129, Coding 89.25 of E_pl 270.
    const r = allocateCell({ cu: '243.00', ePl: '270', weights: [{ targetId: 'Support', weight: '129' }, { targetId: 'Coding', weight: '89.25' }] });
    expect(byTarget(r.rows)).toEqual({ Coding: '80.33', Support: '116.10', U: '46.57' });
    expect(r.factor).toBe('0.900000000000');
    expect(r.rows.reduce((t, x) => t + units(x.amount, 2), 0n)).toBe(24300n);
  });

  it('v3 cell D: 8.00 over weights that cover E_pl exactly gives 5.00 / 3.00 and no Unattributed', () => {
    const r = allocateCell({ cu: '8.00', ePl: '8.48', weights: [{ targetId: 'P', weight: '5.30' }, { targetId: 'Q', weight: '3.18' }] });
    expect(byTarget(r.rows)).toEqual({ P: '5.00', Q: '3.00' });
  });

  it('v3.2 C3 cell A at epoch 57: 237.60 over E_pl 270 gives 113.52 / 78.54 / U 45.54', () => {
    const r = allocateCell({ cu: '237.60', ePl: '270', weights: [{ targetId: 'Support', weight: '129' }, { targetId: 'Coding', weight: '89.25' }] });
    expect(byTarget(r.rows)).toEqual({ Coding: '78.54', Support: '113.52', U: '45.54' });
    expect(r.factor).toBe('0.880000000000');
    expect(r.flag).toBeNull();
  });

  it('v3.1 §3.3 coarse example: 116.10 / 65.68 (coarse, low) / U 61.22, the extra cent by largest remainder', () => {
    const r = allocateCell({ cu: '243.00', ePl: '270', weights: [
      { targetId: 'Support', weight: '129' }, { targetId: 'Coding', weight: '72.9726', coarse: true }] });
    expect(byTarget(r.rows)).toEqual({ Coding: '65.68', Support: '116.10', U: '61.22' });
    const coding = r.rows.find((x) => x.targetId === 'Coding')!;
    expect([coding.method, coding.confidence]).toEqual(['priced_weight_coarse', 'low']);
  });

  it('over coverage: weights more than 2% over E_pl split the whole cell by weight, U = 0, flagged', () => {
    const r = allocateCell({ cu: '100.00', ePl: '100', weights: [{ targetId: 'a', weight: '60' }, { targetId: 'b', weight: '60' }] });
    expect(byTarget(r.rows)).toEqual({ a: '50.00', b: '50.00' });
    expect(r.flag).toBe('over_coverage');
  });

  it('exactly 2% over is within tolerance, not over coverage', () => {
    expect(allocateCell({ cu: '10', ePl: '100', weights: [{ targetId: 'a', weight: '102' }] }).flag).toBe('within_tolerance');
    expect(allocateCell({ cu: '10', ePl: '100', weights: [{ targetId: 'a', weight: '102.01' }] }).flag).toBe('over_coverage');
  });
});

describe('allocateCell: edge cases (v3.1 §3.2)', () => {
  it('direct 1:1 takes the whole cell through its binding, no prices needed', () => {
    const r = allocateCell({ cu: '4.5', direct: { targetId: 'app', bindingId: 'b1' }, ePl: null });
    expect(r.rows).toEqual([expect.objectContaining({ targetId: 'app', method: 'direct_1to1', bindingId: 'b1', amount: '4.50', confidence: 'high' })]);
  });

  it('no binding and no weights: the whole cell is Unattributed', () => {
    const r = allocateCell({ cu: '1.234567' });
    expect(r.rows).toEqual([expect.objectContaining({ targetId: null, method: 'unattributed', amount: '1.234567' })]);
  });

  it('a price-book gap with cost sends the cell to Unattributed, flagged price_missing', () => {
    for (const ePl of [null, '0']) {
      const r = allocateCell({ cu: '5.00', ePl, weights: [{ targetId: 'a', weight: '1' }] });
      expect([r.flag, byTarget(r.rows)]).toEqual(['price_missing', { U: '5.00' }]);
    }
  });

  it('cost fully credited at source (C_u = 0, E_pl > 0): every row is 0', () => {
    const r = allocateCell({ cu: '0', ePl: '10', weights: [{ targetId: 'a', weight: '4' }] });
    expect(byTarget(r.rows)).toEqual({ a: '0.00', U: '0.00' });
  });

  it('zero-weight targets get no row', () => {
    const r = allocateCell({ cu: '10', ePl: '10', weights: [{ targetId: 'a', weight: '0' }, { targetId: 'b', weight: '5' }] });
    expect(byTarget(r.rows)).toEqual({ b: '5.00', U: '5.00' });
  });

  it('negative or malformed amounts are refused: credits never enter a cell', () => {
    expect(() => allocateCell({ cu: '-1.00' })).toThrow(RangeError);
    expect(() => allocateCell({ cu: '1e3' })).toThrow(RangeError);
    expect(() => allocateCell({ cu: '1', ePl: '1', weights: [{ targetId: 'a', weight: '-2' }] })).toThrow(RangeError);
    expect(() => allocateCell({ cu: '1', ePl: '1', weights: [{ targetId: 'a', weight: '1' }, { targetId: 'a', weight: '2' }] })).toThrow(/twice/);
  });

  it("rounds to the cell's own precision, at least cents", () => {
    expect(allocateCell({ cu: '7' }).rows[0].amount).toBe('7.00');
    expect(byTarget(allocateCell({ cu: '0.000003', ePl: '3', weights: [{ targetId: 'a', weight: '1' }, { targetId: 'b', weight: '1' }] }).rows))
      .toEqual({ a: '0.000001', b: '0.000001', U: '0.000001' });
  });

  it('ties go to the lower target id, then Unattributed', () => {
    // 0.01 over three equal parts: one cent, to "a".
    const r = allocateCell({ cu: '0.01', ePl: '3', weights: [{ targetId: 'b', weight: '1' }, { targetId: 'a', weight: '1' }] });
    expect(byTarget(r.rows)).toEqual({ a: '0.01', b: '0.00', U: '0.00' });
  });
});

// ---------------------------------------------------------------------------
// Properties, over seeded random cells (no extra dependency).
function rng(seed: number) {
  return () => {
    seed = (seed + 0x6d2b79f5) | 0;
    let t = Math.imul(seed ^ (seed >>> 15), 1 | seed);
    t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
    return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
  };
}
const dec = (r: () => number, maxInt: number, places: number) =>
  formatDec(BigInt(Math.floor(r() * maxInt * 10 ** places)), places);

describe('allocateCell: properties (U ≥ 0, Σ = C_u, no negative target)', () => {
  const rand = rng(20261207);
  const cases = Array.from({ length: 3000 }, () => {
    const n = 1 + Math.floor(rand() * 6);
    const cuPlaces = [0, 2, 2, 4, 6][Math.floor(rand() * 5)];
    return {
      cu: dec(rand, rand() < 0.1 ? 0 : 5000, cuPlaces),
      ePl: rand() < 0.05 ? null : dec(rand, 6000, Math.floor(rand() * 6)),
      tau: rand() < 0.5 ? '0.02' : dec(rand, 1, 3),
      weights: Array.from({ length: n }, (_, i) => ({ targetId: `t${(i * 7919) % 97}`, weight: dec(rand, 3000, Math.floor(rand() * 8)),
                                                      coarse: rand() < 0.2 })),
    };
  });

  it('every row is non-negative, and the rows add up to C_u exactly', () => {
    for (const c of cases) {
      const { rows } = allocateCell(c);
      const unit = allocationScale(c.cu);
      const sum = rows.reduce((a, r) => a + units(r.amount, unit), 0n);
      expect(sum).toBe(units(c.cu, unit));
      for (const r of rows) expect(r.amount.startsWith('-')).toBe(false);
      expect(rows.filter((r) => r.targetId === null).length).toBeLessThanOrEqual(1);
    }
  });

  it('each rounded amount is within one unit of its exact share', () => {
    for (const c of cases) {
      const { rows } = allocateCell(c);
      const unit = allocationScale(c.cu);
      for (const r of rows) {
        const diff = Math.abs(Number(r.amount) - Number(r.unroundedAmount));
        expect(diff).toBeLessThanOrEqual(10 ** -unit + 1e-9);
      }
    }
  });

  it('no target ever gets more than its priced weight at the cell rate (A_a ≤ C_u · w_a / E_pl)', () => {
    for (const c of cases) {
      if (!c.ePl || parseDec(c.ePl).int === 0n) continue;
      const { rows } = allocateCell(c);
      for (const r of rows.filter((x) => x.targetId)) {
        const w = Number(c.weights.find((x) => x.targetId === r.targetId)!.weight);
        expect(Number(r.unroundedAmount)).toBeLessThanOrEqual((Number(c.cu) * w) / Number(c.ePl) + 1e-6);
      }
    }
  });

  it('over coverage leaves nothing Unattributed; otherwise Unattributed is f · (E_pl − W)', () => {
    for (const c of cases) {
      const r = allocateCell(c);
      const u = r.rows.find((x) => x.targetId === null);
      if (r.flag === 'over_coverage' || r.flag === 'within_tolerance') expect(u).toBeUndefined();
      if (r.flag === null && u && c.ePl && Number(c.ePl) > 0) {
        const W = c.weights.reduce((a, w) => a + Number(w.weight), 0);
        expect(Number(u.unroundedAmount)).toBeCloseTo((Number(c.cu) * (Number(c.ePl) - W)) / Number(c.ePl), 4);
      }
    }
  });

  it('is deterministic and does not depend on the order of the weights', () => {
    for (const c of cases.slice(0, 500)) {
      const a = allocateCell(c);
      const b = allocateCell({ ...c, weights: [...c.weights].reverse() });
      expect(b).toEqual(a);
    }
  });
});

// ---------------------------------------------------------------------------
// Seat charges → people (S3 method)

const P1 = '00000000-0000-4000-8000-000000000001';
const P2 = '00000000-0000-4000-8000-000000000002';
const P3 = '00000000-0000-4000-8000-000000000003';
const seat = (over: Partial<SeatInput>): SeatInput => ({ amount: '100.00', tool: 'claude', basis: [], ...over });

describe('allocateSeat: the S3 rules', () => {
  it('goes whole to the owner the invoice line names, ahead of any usage', () => {
    const rows = allocateSeat(seat({ ownerPersonId: P1, basis: [{ personId: P2, unit: 'tokens', qty: '10' }] }));
    expect(rows).toEqual([expect.objectContaining({ targetId: P1, method: 'seat_owner', amount: '100.00', confidence: 'high',
                                                    basisQty: null })]);
  });

  it('splits by share of usage, with usage by unmatched identities Unattributed', () => {
    const rows = allocateSeat(seat({ basis: [
      { personId: P2, unit: 'tokens', qty: '600' }, { personId: P1, unit: 'tokens', qty: '300' }, { personId: null, unit: 'tokens', qty: '100' }] }));
    expect(rows.map((r) => [r.targetId, r.method, r.amount, r.basisQty, r.basisUnit, r.confidence])).toEqual([
      [P1, 'seat_usage_share', '30.00', '300', 'tokens', 'medium'],
      [P2, 'seat_usage_share', '60.00', '600', 'tokens', 'medium'],
      [null, 'unattributed', '10.00', '100', 'tokens', 'low'],
    ]);
    expect(rows[0].reason).toBe('seat fee split by share of tokens');
  });

  it('adds up a person\'s usage across sources', () => {
    const rows = allocateSeat(seat({ amount: '90', basis: [
      { personId: P1, unit: 'tokens', qty: '1' }, { personId: P1, unit: 'tokens', qty: '1' }, { personId: P2, unit: 'tokens', qty: '1' }] }));
    expect(byTarget(rows)).toEqual({ [P1]: '60.00', [P2]: '30.00' });
    expect(rows.find((r) => r.targetId === P1)!.basisQty).toBe('2');
  });

  it('rounds by largest remainder: thirds of 100.00, the spare cent to the lowest id', () => {
    const rows = allocateSeat(seat({ basis: [P3, P1, P2].map((personId) => ({ personId, unit: 'tokens', qty: '5' })) }));
    expect(byTarget(rows)).toEqual({ [P1]: '33.34', [P2]: '33.33', [P3]: '33.33' });
    expect(rows.map((r) => r.unroundedAmount)).toEqual(['33.333333333333', '33.333333333333', '33.333333333333']);
  });

  it('keeps the charge\'s own precision, at least cents', () => {
    const rows = allocateSeat(seat({ amount: '10.005', basis: [{ personId: P1, unit: 'messages', qty: '1' }, { personId: P2, unit: 'messages', qty: '1' }] }));
    expect(byTarget(rows)).toEqual({ [P1]: '5.003', [P2]: '5.002' });
  });

  it('leaves a charge Unattributed, with the reason, when no rule applies', () => {
    const one = (over: Partial<SeatInput>) => {
      const rows = allocateSeat(seat(over));
      expect(rows).toHaveLength(1);
      expect(rows[0]).toMatchObject({ targetId: null, method: 'unattributed', amount: '100.00', confidence: 'low', basisQty: null });
      return rows[0].reason;
    };
    expect(one({ ownerTeam: 'Platform', basis: [{ personId: P1, unit: 'tokens', qty: '1' }] }))
      .toBe('invoice line names the team Platform; teams are not an allocation target');
    expect(one({ ownerUnknown: true, basis: [{ personId: P1, unit: 'tokens', qty: '1' }] }))
      .toBe('the owner named on the invoice line is not a known person');
    expect(one({ tool: null })).toBe('the seat charge names no tool');
    expect(one({ basis: [{ personId: P1, unit: 'tokens', qty: '1' }, { personId: P2, unit: 'messages', qty: '1' }] }))
      .toBe('usage for claude is reported in more than one unit');
    expect(one({ basis: [] })).toBe('no usage of claude in the charge period');
    expect(one({ basis: [{ personId: P1, unit: 'tokens', qty: '0' }] })).toBe('no usage of claude in the charge period');
  });

  it('rounds in cents when the amount carries trailing zeros (numeric(20,6) from the database)', () => {
    const rows = allocateSeat(seat({ amount: '100.010000', basis: [P1, P2, P3].map((personId) => ({ personId, unit: 'tokens', qty: '1' })) }));
    expect(byTarget(rows)).toEqual({ [P1]: '33.34', [P2]: '33.34', [P3]: '33.33' });
    expect(allocationScale('100.010000')).toBe(2);
    expect(allocationScale('1.505000')).toBe(3);
    expect(allocationScale('7')).toBe(2);
    const cell = allocateCell({ cu: '4.000000', direct: { targetId: P1, bindingId: 'b' } });
    expect(cell.rows[0].amount).toBe('4.00');
  });

  it('allocates a zero charge as zero and refuses a credit', () => {
    expect(allocateSeat(seat({ amount: '0', basis: [{ personId: P1, unit: 'tokens', qty: '3' }] }))).toEqual([
      expect.objectContaining({ targetId: P1, amount: '0.00' })]);
    expect(() => allocateSeat(seat({ amount: '-5.00' }))).toThrow(RangeError);
  });
});

describe('allocateSeat: properties (Σ = charge, no negative person, within one unit of the exact share)', () => {
  const rand = rng(20261208);
  const people = [P1, P2, P3, null];
  const cases = Array.from({ length: 3000 }, () => ({
    amount: dec(rand, rand() < 0.05 ? 0 : 20000, [0, 2, 2, 3, 6][Math.floor(rand() * 5)]),
    tool: 'claude',
    basis: Array.from({ length: 1 + Math.floor(rand() * 7) }, () => ({
      personId: people[Math.floor(rand() * people.length)], unit: 'tokens', qty: dec(rand, rand() < 0.1 ? 0 : 1e6, Math.floor(rand() * 4)) })),
  }));

  it('holds for 3000 random charges', () => {
    for (const c of cases) {
      const rows = allocateSeat(c);
      const unit = allocationScale(c.amount);
      const total = units(c.amount, unit);
      expect(rows.reduce((a, r) => a + units(r.amount, unit), 0n)).toBe(total);
      expect(rows.every((r) => !r.amount.startsWith('-'))).toBe(true);
      expect(new Set(rows.map((r) => r.targetId)).size).toBe(rows.length);
      if (rows[0].method === 'unattributed' && rows.length === 1 && rows[0].basisQty === null) continue;   // no usage
      for (const r of rows) {
        // |amount − exact| < 1 unit, comparing in units scaled by 10^12
        const exact = units(r.unroundedAmount, unit + 12);
        const diff = units(r.amount, unit) * 10n ** 12n - exact;
        expect(diff < 10n ** 12n && diff > -(10n ** 12n)).toBe(true);
      }
    }
  });

  it('does not depend on the order of the usage rows', () => {
    for (const c of cases.slice(0, 500)) {
      const a = allocateSeat(c);
      const b = allocateSeat({ ...c, basis: [...c.basis].reverse() });
      expect(b.map((r) => [r.targetId, r.amount])).toEqual(a.map((r) => [r.targetId, r.amount]));
    }
  });
});
