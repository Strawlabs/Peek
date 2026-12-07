// Presentation rules for the early spend view (migration 20261227000000).
// Every figure comes from the database; this module only labels and groups.
// Billed, provisional and estimated amounts are never added together here.

import type { Tone } from '../components/ui';

export type EvidenceClass = 'billed' | 'provisional' | 'estimated';

export interface SpendViewLine {
  line_no: number;
  evidence_class: EvidenceClass;
  category: 'usage' | 'seats' | 'tax' | 'credits_adjustments' | 'other';
  vendor_party_id: string;
  vendor_name: string;
  tool: string | null;
  plan_name: string | null;
  seat_type: string | null;
  quantity: number | string | null;
  unit: string | null;
  unit_price: number | string | null;
  amount: number | string | null;
  currency: string | null;
  source: 'invoice' | 'anthropic_cost_api' | 'seat_inventory' | 'anthropic_enterprise_seats';
  price_basis: 'contract' | 'published_list' | 'last_invoice_rate' | null;
  source_ref: Record<string, unknown>;
  data_through: string | null;
  as_of: string | null;
  note: string | null;
}

export interface SpendViewSnapshot {
  id: string;
  period_start: string;
  period_end: string;
  calc_version: string;
  totals: Partial<Record<EvidenceClass, { amounts: Record<string, number | string>; unpriced_lines: number }>>;
  notes: { kind: string; currency?: string; amount?: string | number; rows?: number }[];
  supersedes_id: string | null;
  created_at: string;
}

export interface ReconciliationRow {
  id: string;
  early_snapshot_id: string;
  vendor_party_id: string;
  category: string;
  currency: string | null;
  early_class: 'provisional' | 'estimated' | null;
  early_amount: number | string | null;
  early_complete: boolean;
  billed_amount: number | string | null;
  variance: number | string | null;
  variance_pct: number | string | null;
  invoice_ids: string[];
  billed_hash: string;
  created_at: string;
}

export const CLASS_META: Record<EvidenceClass, { label: string; tone: Tone; short: string; long: string }> = {
  billed: {
    label: 'Billed', tone: 'positive', short: 'From the invoice',
    long: 'Charges on the vendor\'s invoice. The only figures that are actual spend.',
  },
  provisional: {
    label: 'Provisional', tone: 'warning', short: 'Reported by the provider, not billed',
    long: 'Usage cost the provider\'s cost API reports (post-discount, pre-credit). Replaced by the invoice when it arrives.',
  },
  estimated: {
    label: 'Estimated', tone: 'accent', short: 'Seat count × seat price, not billed',
    long: 'Seats counted from your seat list or the provider\'s analytics, times the seat price you recorded. Replaced by the invoice.',
  },
};

export const CATEGORY_LABEL: Record<string, string> = {
  usage: 'Usage', seats: 'Seats', tax: 'Tax', credits_adjustments: 'Credits and adjustments', other: 'Other charges',
};

export const PRICE_BASIS_LABEL: Record<string, string> = {
  contract: 'Contract price', published_list: 'Published list price', last_invoice_rate: 'Last invoiced seat rate',
};

export function sourceLabel(l: Pick<SpendViewLine, 'source' | 'source_ref'>): string {
  const ref = l.source_ref ?? {};
  switch (l.source) {
    case 'invoice': {
      const inv = Array.isArray(ref.invoices) ? (ref.invoices as string[]).join(', ') : '';
      return inv ? `Invoice ${inv}` : 'Invoice';
    }
    case 'anthropic_cost_api':
      return `Anthropic cost API${ref.connector ? ` · ${String(ref.connector)}` : ''}`;
    case 'seat_inventory':
      return 'Seat inventory file';
    case 'anthropic_enterprise_seats':
      return `Claude Enterprise analytics${ref.connector ? ` · ${String(ref.connector)}` : ''}`;
    default:
      return l.source;
  }
}

/**
 * What each timestamp on a line means, which differs by source:
 * - invoice: when the invoice was loaded into Peek;
 * - Anthropic cost API: the provider's own "data refreshed" time, plus when
 *   Peek last synced the connection;
 * - seat inventory: when the file was loaded;
 * - Claude Enterprise analytics: when Peek last stored that day's summary.
 */
export function freshnessParts(
  l: Pick<SpendViewLine, 'source' | 'source_ref' | 'data_through' | 'as_of'>,
  fmt: (iso: string, withTime?: boolean) => string,
): string[] {
  const out: string[] = [];
  if (l.data_through) out.push(`Data through ${fmt(l.data_through)}`);
  const sync = typeof l.source_ref?.last_sync_at === 'string' ? (l.source_ref.last_sync_at as string) : null;
  switch (l.source) {
    case 'invoice':
      if (l.as_of) out.push(`Invoice loaded ${fmt(l.as_of, true)}`);
      break;
    case 'anthropic_cost_api':
      if (l.as_of) out.push(`Provider data refreshed ${fmt(l.as_of, true)}`);
      if (sync) out.push(`Synced ${fmt(sync, true)}`);
      break;
    case 'seat_inventory':
      if (l.as_of) out.push(`File loaded ${fmt(l.as_of, true)}`);
      break;
    default:
      if (l.as_of) out.push(`Synced ${fmt(l.as_of, true)}`);
  }
  return out;
}

/** First and last day of the calendar month of a YYYY-MM or YYYY-MM-DD string. */
export function monthBounds(month: string): { start: string; end: string } {
  const [y, m] = month.slice(0, 7).split('-').map(Number);
  const last = new Date(Date.UTC(y, m, 0)).getUTCDate();
  const mm = String(m).padStart(2, '0');
  return { start: `${y}-${mm}-01`, end: `${y}-${mm}-${String(last).padStart(2, '0')}` };
}

/** Amounts per evidence class and currency. Classes are kept apart on purpose. */
export function classTotals(lines: SpendViewLine[]): Record<EvidenceClass, { amounts: Record<string, number>; unpriced: number; lines: number }> {
  const out = {
    billed: { amounts: {}, unpriced: 0, lines: 0 },
    provisional: { amounts: {}, unpriced: 0, lines: 0 },
    estimated: { amounts: {}, unpriced: 0, lines: 0 },
  } as Record<EvidenceClass, { amounts: Record<string, number>; unpriced: number; lines: number }>;
  for (const l of lines) {
    const t = out[l.evidence_class];
    t.lines += 1;
    if (l.amount === null || l.amount === undefined || !l.currency) { t.unpriced += 1; continue; }
    t.amounts[l.currency] = (t.amounts[l.currency] ?? 0) + Number(l.amount);
  }
  return out;
}

/** Lines grouped by vendor, vendors in name order; within a vendor, billed first. */
export function byVendor(lines: SpendViewLine[]): { vendor: string; vendorId: string; invoiced: boolean; lines: SpendViewLine[] }[] {
  const order: Record<EvidenceClass, number> = { billed: 0, provisional: 1, estimated: 2 };
  const map = new Map<string, { vendor: string; vendorId: string; invoiced: boolean; lines: SpendViewLine[] }>();
  for (const l of lines) {
    const g = map.get(l.vendor_party_id) ?? { vendor: l.vendor_name, vendorId: l.vendor_party_id, invoiced: false, lines: [] };
    g.lines.push(l);
    if (l.evidence_class === 'billed') g.invoiced = true;
    map.set(l.vendor_party_id, g);
  }
  return [...map.values()]
    .map((g) => ({ ...g, lines: [...g.lines].sort((a, b) => order[a.evidence_class] - order[b.evidence_class] || a.line_no - b.line_no) }))
    .sort((a, b) => a.vendor.localeCompare(b.vendor));
}

/** Reconciliations grouped by comparison (early snapshot + invoice set), newest first. */
export function reconciliationGroups(rows: ReconciliationRow[]): { key: string; createdAt: string; earlySnapshotId: string; vendorId: string; invoiceIds: string[]; rows: ReconciliationRow[] }[] {
  const map = new Map<string, { key: string; createdAt: string; earlySnapshotId: string; vendorId: string; invoiceIds: string[]; rows: ReconciliationRow[] }>();
  const catOrder = ['usage', 'seats', 'tax', 'credits_adjustments', 'other'];
  for (const r of rows) {
    const key = `${r.early_snapshot_id}|${r.vendor_party_id}|${r.billed_hash}`;
    const g = map.get(key) ?? { key, createdAt: r.created_at, earlySnapshotId: r.early_snapshot_id, vendorId: r.vendor_party_id, invoiceIds: r.invoice_ids, rows: [] };
    g.rows.push(r);
    if (r.created_at > g.createdAt) g.createdAt = r.created_at;
    map.set(key, g);
  }
  return [...map.values()]
    .map((g) => ({ ...g, rows: [...g.rows].sort((a, b) => catOrder.indexOf(a.category) - catOrder.indexOf(b.category)) }))
    .sort((a, b) => b.createdAt.localeCompare(a.createdAt));
}

/** Net variance of the categories both sides had (billed − early), per currency. */
export function comparedVariance(rows: ReconciliationRow[]): Record<string, number> {
  const out: Record<string, number> = {};
  for (const r of rows) {
    if (r.variance === null || r.variance === undefined || !r.currency) continue;
    out[r.currency] = (out[r.currency] ?? 0) + Number(r.variance);
  }
  return out;
}
