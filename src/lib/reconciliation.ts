// The invoice reconciliation review and the contract-terms form (Phase 1 W4.3).
// Pure, so it is unit-tested. The database is the authority: these tables
// mirror recon_treatment_ok and contract_terms_save only to offer valid
// choices and explain them; every write is checked again there.
// Spec: docs/architecture/reconciliation.md, contract-terms.md.
import type { Tone } from '../components/ui';

export type Category =
  | 'revision' | 'discount' | 'commitment_drawdown' | 'commitment_shortfall' | 'seat' | 'credit_promotional'
  | 'credit_service' | 'refund' | 'contract_adjustment' | 'tax' | 'fx';
export type Treatment = 'in_reported' | 'allocate_with_usage' | 'allocate_with_seats' | 'org_level' | 'excluded';
export type ReconStatus = 'not_linked' | 'needs_review' | 'ready' | 'stale' | 'reconciled' | 'reconciled_with_variance';

/** Mirrors recon_treatment_ok (20270105000000_financial_adjustments.sql). */
export const ALLOWED: Record<Category, Treatment[]> = {
  revision: ['in_reported'],
  discount: ['allocate_with_usage', 'in_reported', 'org_level'],
  commitment_drawdown: ['in_reported'],
  commitment_shortfall: ['org_level'],
  seat: ['allocate_with_seats', 'org_level'],
  credit_promotional: ['org_level'],
  credit_service: ['org_level'],
  refund: ['allocate_with_usage', 'allocate_with_seats', 'in_reported', 'org_level', 'excluded'],
  contract_adjustment: ['org_level', 'allocate_with_usage'],
  tax: ['excluded', 'org_level'],
  fx: ['org_level'],
};

export const CATEGORY_LABEL: Record<Category | 'unexplained_variance' | 'usage', string> = {
  usage: 'Usage', revision: 'Revision of reported usage', discount: 'Discount', commitment_drawdown: 'Commitment drawdown',
  commitment_shortfall: 'Commitment shortfall', seat: 'Seat fee', credit_promotional: 'Promotional credit',
  credit_service: 'Service credit', refund: 'Refund', contract_adjustment: 'Contract adjustment', tax: 'Tax', fx: 'Currency (FX)',
  unexplained_variance: 'Unexplained variance',
};

export const TREATMENT_LABEL: Record<Treatment, { text: string; hint: string }> = {
  in_reported: { text: 'Already in reported usage', hint: 'Listed, not added again: the provider reports usage net of it.' },
  allocate_with_usage: { text: 'Spread with usage', hint: 'Shared across applications and people by their usage cost in scope.' },
  allocate_with_seats: { text: 'Spread with seats', hint: 'Allocated to the people holding the seats.' },
  org_level: { text: 'Organization level', hint: 'Kept as one organization-level line; never pushed to teams.' },
  excluded: { text: 'Excluded from AI spend', hint: 'Counted in the invoice total, not in AI spend (recoverable tax).' },
};

export const STATUS_BADGE: Record<ReconStatus, { text: string; tone: Tone; next: string }> = {
  not_linked: { text: 'Not linked', tone: 'warning', next: 'Choose the connected provider account this invoice bills.' },
  needs_review: { text: 'Needs review', tone: 'warning', next: 'Confirm or reclassify each line that is not usage.' },
  ready: { text: 'Ready to close', tone: 'accent', next: 'Every line is confirmed. Close to record the reconciliation.' },
  stale: { text: 'Out of date', tone: 'warning', next: 'Reported usage, adjustments or settings changed since it was closed. Close again to restate it.' },
  reconciled: { text: 'Reconciled', tone: 'positive', next: 'Within tolerance.' },
  reconciled_with_variance: { text: 'Reconciled with variance', tone: 'warning', next: 'Outside tolerance; the variance has an owner.' },
};

export interface CurrentTerms { reported_usage: number | string; variance: number | string; tolerance: number | string; adjustments_total: number | string }

/** Whether closing needs a variance owner: |variance| above the tolerance. */
export function needsOwner(c: CurrentTerms | null | undefined): boolean {
  if (!c) return false;
  return Math.abs(Number(c.variance)) > Number(c.tolerance);
}

export interface AdjustmentRow {
  id: string; charge_id: string | null; category: string; treatment: Treatment; suggested_treatment: Treatment | null;
  status: 'proposed' | 'confirmed'; amount: number | string; currency: string; reason: string | null;
}
export interface ChargeRow {
  id: string; line_number: number | null; description: string | null; charge_category: string; charge_type: string | null;
  effective_cost: number | string; billing_currency: string;
}
export type LineState = 'usage' | 'unproposed' | 'proposed' | 'confirmed' | 'changed';

/**
 * Each invoice line with its current adjustment. A usage line needs nothing.
 * A confirmed adjustment whose amount no longer matches the line is "changed"
 * (the invoice was re-uploaded): it must be proposed and confirmed again.
 */
export function lineStates(charges: ChargeRow[], adjustments: AdjustmentRow[]): Array<{ charge: ChargeRow; adjustment: AdjustmentRow | null; state: LineState }> {
  const byCharge = new Map(adjustments.filter((a) => a.charge_id).map((a) => [a.charge_id!, a]));
  return [...charges]
    .sort((a, b) => (a.line_number ?? 1e9) - (b.line_number ?? 1e9))
    .map((charge) => {
      const adjustment = byCharge.get(charge.id) ?? null;
      const usage = (charge.charge_type ?? '').toLowerCase() === 'usage' || (!charge.charge_type && charge.charge_category === 'Usage');
      let state: LineState;
      if (usage && !adjustment) state = 'usage';
      else if (!adjustment) state = 'unproposed';
      else if (adjustment.status === 'proposed') state = 'proposed';
      else if (Number(adjustment.amount) !== Number(charge.effective_cost) || adjustment.currency !== charge.billing_currency) state = 'changed';
      else state = 'confirmed';
      return { charge, adjustment, state };
    });
}

// ---------------------------------------------------------------------------
// Contract-terms form
// ---------------------------------------------------------------------------
export interface SeatLine { tool: string; plan_name: string; unit_price: string; currency: string; effective_from: string }
export interface DiscountLine { tool: string; pct: string; effective_from: string }
export interface ContractForm {
  contract_id: string | null; vendor: string; account_external_id: string; term_start: string; term_end: string;
  auto_renew: boolean; payment_terms: '' | 'prepaid' | 'arrears' | 'annual_upfront';
  commitment_amount: string; commitment_currency: string;
  seats: SeatLine[]; usage_discounts: DiscountLine[];
}
export interface SavedContract {
  contract_id: string; vendor: string; account_external_id: string; term_start: string; term_end: string | null;
  auto_renew: boolean | null; payment_terms: ContractForm['payment_terms'] | null; commitment: { amount: number | string; currency: string } | null;
  prices: Array<{ type: string; tool: string; plan_name: string | null; rate: number | string; unit: string; currency: string | null; effective_from: string; effective_to: string | null }>;
}

export const emptyContract = (today: string): ContractForm => ({
  contract_id: null, vendor: 'Anthropic', account_external_id: '', term_start: today, term_end: '', auto_renew: false,
  payment_terms: '', commitment_amount: '', commitment_currency: 'USD', seats: [], usage_discounts: [],
});

/** The form for a saved order form: its current prices (the latest per line). */
export function formFromContract(c: SavedContract): ContractForm {
  const latest = <T extends { effective_from: string }>(rows: T[], key: (r: T) => string) => {
    const m = new Map<string, T>();
    for (const r of rows) { const k = key(r); const cur = m.get(k); if (!cur || r.effective_from > cur.effective_from) m.set(k, r); }
    return [...m.values()];
  };
  const seats = latest(c.prices.filter((p) => p.type === 'seat_fee'), (p) => `${p.tool}|${p.plan_name ?? ''}`);
  const discounts = latest(c.prices.filter((p) => p.type === 'usage_discount'), (p) => p.tool);
  return {
    contract_id: c.contract_id, vendor: c.vendor, account_external_id: c.account_external_id === 'default' ? '' : c.account_external_id,
    term_start: c.term_start, term_end: c.term_end ?? '', auto_renew: !!c.auto_renew, payment_terms: c.payment_terms ?? '',
    commitment_amount: c.commitment ? String(c.commitment.amount) : '', commitment_currency: c.commitment?.currency ?? 'USD',
    seats: seats.map((p) => ({ tool: p.tool, plan_name: p.plan_name ?? '', unit_price: String(p.rate), currency: p.currency ?? 'USD', effective_from: p.effective_from })),
    usage_discounts: discounts.map((p) => ({ tool: p.tool, pct: String(p.rate), effective_from: p.effective_from })),
  };
}

/**
 * Every price of an order form, in order: by product and plan, then by the
 * day it starts. An amendment adds a row (the old price ends the day before),
 * so the list is the price history, not only today's price.
 */
export function priceHistory(c: SavedContract): SavedContract['prices'] {
  const key = (p: SavedContract['prices'][number]) => `${p.type}|${p.tool}|${p.plan_name ?? ''}`;
  return [...c.prices].sort((x, y) => key(x).localeCompare(key(y)) || x.effective_from.localeCompare(y.effective_from));
}

const MONEY = /^\d+(\.\d{1,6})?$/;
const TOOL = /^[a-z0-9_]+$/;
const DAY = /^\d{4}-\d{2}-\d{2}$/;

/**
 * Checks the form and builds contract_terms_save's payload. Errors are
 * returned (field → message), never thrown; the database checks again.
 */
export function contractPayload(f: ContractForm): { payload: Record<string, unknown> | null; errors: Record<string, string> } {
  const errors: Record<string, string> = {};
  if (!f.contract_id && !f.vendor.trim()) errors.vendor = 'Choose the vendor.';
  if (!DAY.test(f.term_start)) errors.term_start = 'Enter the term start.';
  if (f.term_end && (!DAY.test(f.term_end) || f.term_end < f.term_start)) errors.term_end = 'The term must end after it starts.';
  const commit = f.commitment_amount.trim();
  if (commit && !MONEY.test(commit)) errors.commitment = 'Enter the commitment as an amount, e.g. 120000.00.';
  if (commit && !/^[A-Z]{3}$/.test(f.commitment_currency)) errors.commitment = 'Use a three-letter currency code.';
  f.seats.forEach((s, i) => {
    if (!TOOL.test(s.tool)) errors[`seats.${i}`] = 'Choose the product.';
    else if (!MONEY.test(s.unit_price.trim())) errors[`seats.${i}`] = 'Enter the monthly price per seat, e.g. 60.00.';
    else if (!/^[A-Z]{3}$/.test(s.currency)) errors[`seats.${i}`] = 'Use a three-letter currency code.';
    else if (s.effective_from && (s.effective_from < f.term_start || (f.term_end && s.effective_from > f.term_end))) errors[`seats.${i}`] = 'The price must start inside the term.';
  });
  f.usage_discounts.forEach((d, i) => {
    const pct = Number(d.pct);
    if (!TOOL.test(d.tool)) errors[`discounts.${i}`] = 'Choose the product.';
    else if (!/^\d+(\.\d+)?$/.test(d.pct.trim()) || !(pct > 0 && pct <= 100)) errors[`discounts.${i}`] = 'Enter a discount above 0 and up to 100 percent.';
    else if (d.effective_from && (d.effective_from < f.term_start || (f.term_end && d.effective_from > f.term_end))) errors[`discounts.${i}`] = 'The discount must start inside the term.';
  });
  const seatKeys = f.seats.map((s) => `${s.tool}|${s.plan_name.trim().toLowerCase()}`);
  if (new Set(seatKeys).size !== seatKeys.length) errors.seats = 'Each product and plan once.';
  const dKeys = f.usage_discounts.map((d) => d.tool);
  if (new Set(dKeys).size !== dKeys.length) errors.discounts = 'Each product once.';
  if (Object.keys(errors).length) return { payload: null, errors };

  const payload: Record<string, unknown> = {
    // term_start is required on an amendment too: the database checks it has not changed.
    ...(f.contract_id ? { contract_id: f.contract_id } : { vendor: f.vendor.trim() }),
    term_start: f.term_start,
    ...(f.account_external_id.trim() && !f.contract_id ? { account_external_id: f.account_external_id.trim() } : {}),
    term_end: f.term_end || null,
    auto_renew: f.auto_renew,
    payment_terms: f.payment_terms || null,
    commitment: commit ? { amount: commit, currency: f.commitment_currency } : null,
    seats: f.seats.map((s) => ({ tool: s.tool, plan_name: s.plan_name.trim(), unit_price: s.unit_price.trim(), currency: s.currency,
      ...(s.effective_from ? { effective_from: s.effective_from } : {}) })),
    usage_discounts: f.usage_discounts.map((d) => ({ tool: d.tool, pct: d.pct.trim(), ...(d.effective_from ? { effective_from: d.effective_from } : {}) })),
  };
  return { payload, errors };
}
