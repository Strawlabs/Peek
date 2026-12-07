// Allocation engine v1 (Phase 1 W3.4): one reconciliation cell, one dimension.
// Pure and exact (integer arithmetic on decimal strings), so it runs anywhere
// and is property-tested.
//
// Spec: v3.1 §3.1 (f = C_u / max(E_pl, W); U ≥ 0 by construction; flags),
// §3.2 (edge cases), v3 §8.2 step 7 (largest-remainder rounding with a
// deterministic tie-break: target id order, then Unattributed).
//
//   C_u   the cell's usage cost (never negative: credits are not usage)
//   E_pl  platform quantities × list prices; null when a price is missing
//   w_a   a target's priced weight; W = Σ w_a
//   D     max(E_pl, W)
//   f     C_u / D;  A_a = f · w_a;  U = C_u − Σ A_a = f · (D − W) ≥ 0
//
// Rounding is to the cell's own precision, at least cents (the S3 pilot's
// rule: scale = max(2, scale(C_u))), so Σ rows = C_u exactly.

export type Method = 'direct_1to1' | 'priced_weight' | 'priced_weight_coarse' | 'unattributed';
export type Flag = 'within_tolerance' | 'over_coverage' | 'price_missing' | 'category_conflict';
export type Confidence = 'high' | 'medium' | 'low';

export interface Weight {
  targetId: string;
  /** Priced weight w_a, a non-negative decimal string. */
  weight: string;
  /** Priced at the cell's platform mix for a coarse category (v3.1 §3.3). */
  coarse?: boolean;
}

export interface CellInput {
  /** C_u, a non-negative decimal string. */
  cu: string;
  /** The eligible direct target (direct_target_for_cell) and the binding behind it. */
  direct?: { targetId: string; bindingId: string } | null;
  /** Priced weights. Phase 1 has none (no runtime telemetry yet). */
  weights?: Weight[];
  /** E_pl as a decimal string, or null when the price book has a gap. */
  ePl?: string | null;
  /** Over-coverage tolerance τ (default 2%). */
  tau?: string;
}

export interface AllocRow {
  targetId: string | null;           // null: Unattributed
  method: Method;
  flag: Flag | null;
  weight: string | null;
  factor: string | null;
  denominatorKind: 'E_pl' | 'W' | null;
  bindingId: string | null;
  amount: string;
  unroundedAmount: string;
  confidence: Confidence;
  reason: string | null;
}

export interface CellResult {
  rows: AllocRow[];
  flag: Flag | null;
  /** f as a decimal string (12 places), when weights were used. */
  factor: string | null;
}

// ---------------------------------------------------------------------------
// Exact decimals: a value is int × 10^-scale.

interface Dec { int: bigint; scale: number }

const DEC = /^(\d+)(?:\.(\d+))?$/;

export function parseDec(s: string, what = 'value'): Dec {
  const m = DEC.exec(String(s).trim());
  if (!m) throw new RangeError(`${what} must be a non-negative decimal, got ${JSON.stringify(s)}`);
  const frac = m[2] ?? '';
  return { int: BigInt(m[1] + frac), scale: frac.length };
}

const pow10 = (n: number) => 10n ** BigInt(n);
const rescale = (d: Dec, scale: number) => d.int * pow10(scale - d.scale);   // scale ≥ d.scale

export function formatDec(int: bigint, scale: number): string {
  const neg = int < 0n;
  const s = (neg ? -int : int).toString().padStart(scale + 1, '0');
  const out = scale === 0 ? s : `${s.slice(0, -scale)}.${s.slice(-scale)}`;
  return neg ? `-${out}` : out;
}

/** num / den rounded half up to `scale` places, as a decimal string (num, den ≥ 0, den > 0). */
function divToString(num: bigint, den: bigint, scale: number): string {
  const q = (num * pow10(scale) * 2n + den) / (den * 2n);
  return formatDec(q, scale);
}

const UNROUNDED_PLACES = 12;

// ---------------------------------------------------------------------------

function single(cuStr: string, row: Omit<AllocRow, 'amount' | 'unroundedAmount'>): AllocRow {
  return { ...row, amount: cuStr, unroundedAmount: cuStr };
}

const unattributedAll = (cu: string, reason: string, flag: Flag | null = null): CellResult => ({
  rows: [single(cu, { targetId: null, method: 'unattributed', flag, weight: null, factor: null, denominatorKind: null,
                      bindingId: null, confidence: 'low', reason })],
  flag, factor: null,
});

/** Allocates one cell in one dimension. Rows always add up to C_u exactly. */
export function allocateCell(input: CellInput): CellResult {
  const cuDec = parseDec(input.cu, 'C_u');
  const unit = Math.max(2, cuDec.scale);
  const CU = rescale(cuDec, unit);
  const cu = formatDec(CU, unit);

  // Direct 1:1: the whole cell; no prices needed (v3.1 §3.2).
  if (input.direct) {
    return {
      rows: [single(cu, { targetId: input.direct.targetId, method: 'direct_1to1', flag: null, weight: null, factor: null,
                          denominatorKind: null, bindingId: input.direct.bindingId, confidence: 'high',
                          reason: 'exclusive binding' })],
      flag: null, factor: null,
    };
  }

  const ids = new Set<string>();
  const parsed = (input.weights ?? []).map((w) => {
    if (ids.has(w.targetId)) throw new RangeError(`target ${w.targetId} appears twice`);
    ids.add(w.targetId);
    return { ...w, dec: parseDec(w.weight, `weight of ${w.targetId}`) };
  }).filter((w) => w.dec.int > 0n);

  if (parsed.length === 0) return unattributedAll(cu, 'no eligible binding and no usage weights');

  // Price book gap: no guessing (v3.1 §3.2).
  if (input.ePl === null || input.ePl === undefined) {
    return CU === 0n ? unattributedAll(cu, 'no cost') : unattributedAll(cu, 'price missing', 'price_missing');
  }
  const ePlDec = parseDec(input.ePl, 'E_pl');
  if (ePlDec.int === 0n && CU > 0n) return unattributedAll(cu, 'price missing', 'price_missing');

  const tauDec = parseDec(input.tau ?? '0.02', 'tau');
  const s = Math.max(ePlDec.scale, tauDec.scale, ...parsed.map((w) => w.dec.scale));
  const E = rescale(ePlDec, s);
  const Ws = parsed.map((w) => rescale(w.dec, s));
  const W = Ws.reduce((a, b) => a + b, 0n);
  const D = E > W ? E : W;
  // W > E·(1+τ)  ⇔  W·10^st > E·(10^st + τ_int)
  const tauOne = pow10(tauDec.scale);
  const over = W * tauOne > E * (tauOne + tauDec.int);
  const flag: Flag | null = over ? 'over_coverage' : W > E ? 'within_tolerance' : null;
  const denominatorKind = W > E ? 'W' : 'E_pl';
  const factor = divToString(CU, D === 0n ? 1n : D, 12);

  // Largest remainder in units of 10^-unit.
  type Part = { key: string; targetId: string | null; num: bigint; base: bigint; rem: bigint; w?: (typeof parsed)[number] };
  const parts: Part[] = parsed.map((w, i) => {
    const num = CU * Ws[i];
    return { key: w.targetId, targetId: w.targetId, num, base: num / D, rem: num % D, w };
  });
  if (D > W) {
    const num = CU * (D - W);
    parts.push({ key: '￿', targetId: null, num, base: num / D, rem: num % D });   // Unattributed sorts last
  }
  let left = CU - parts.reduce((a, p) => a + p.base, 0n);
  const order = [...parts].sort((a, b) => (a.rem === b.rem ? (a.key < b.key ? -1 : a.key > b.key ? 1 : 0) : a.rem > b.rem ? -1 : 1));
  const extra = new Map<Part, bigint>();
  for (const p of order) {
    if (left <= 0n) break;
    extra.set(p, 1n);
    left -= 1n;
  }

  const rows: AllocRow[] = parts.map((p) => {
    const amount = formatDec(p.base + (extra.get(p) ?? 0n), unit);
    const unroundedAmount = divToString(p.num, D * pow10(unit), UNROUNDED_PLACES);
    if (p.targetId === null) {
      return { targetId: null, method: 'unattributed', flag, weight: null, factor, denominatorKind, bindingId: null,
               amount, unroundedAmount, confidence: 'low', reason: 'usage not covered by weights' };
    }
    return { targetId: p.targetId, method: p.w!.coarse ? 'priced_weight_coarse' : 'priced_weight', flag,
             weight: formatDec(rescale(p.w!.dec, s), s), factor, denominatorKind, bindingId: null,
             amount, unroundedAmount, confidence: p.w!.coarse ? 'low' : 'medium', reason: null };
  });
  // Stable output order: targets by id, Unattributed last.
  rows.sort((a, b) => (a.targetId === null ? 1 : b.targetId === null ? -1 : a.targetId < b.targetId ? -1 : a.targetId > b.targetId ? 1 : 0));
  return { rows, flag, factor };
}
