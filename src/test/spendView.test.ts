import { describe, expect, it } from 'vitest';
import {
  byVendor, classTotals, comparedVariance, freshnessParts, monthBounds, reconciliationGroups, sourceLabel,
  type ReconciliationRow, type SpendViewLine,
} from '../lib/spendView';

const line = (o: Partial<SpendViewLine>): SpendViewLine => ({
  line_no: 1, evidence_class: 'provisional', category: 'usage', vendor_party_id: 'v1', vendor_name: 'Anthropic',
  tool: null, plan_name: null, seat_type: null, quantity: null, unit: null, unit_price: null, amount: '10.000000',
  currency: 'USD', source: 'anthropic_cost_api', price_basis: null, source_ref: {}, data_through: null, as_of: null, note: null, ...o,
});

describe('spend view presentation', () => {
  it('gives the calendar month of any date, leap years included', () => {
    expect(monthBounds('2026-10')).toEqual({ start: '2026-10-01', end: '2026-10-31' });
    expect(monthBounds('2028-02-17')).toEqual({ start: '2028-02-01', end: '2028-02-29' });
    expect(monthBounds('2026-12')).toEqual({ start: '2026-12-01', end: '2026-12-31' });
  });

  it('keeps billed, provisional and estimated totals apart, per currency', () => {
    const t = classTotals([
      line({ evidence_class: 'billed', source: 'invoice', amount: '100' }),
      line({ evidence_class: 'provisional', amount: '40.5' }),
      line({ evidence_class: 'provisional', amount: '9.5' }),
      line({ evidence_class: 'provisional', amount: '7', currency: 'EUR' }),
      line({ evidence_class: 'estimated', category: 'seats', source: 'seat_inventory', amount: null, currency: null }),
    ]);
    expect(t.billed.amounts).toEqual({ USD: 100 });
    expect(t.provisional.amounts).toEqual({ USD: 50, EUR: 7 });
    expect(t.estimated).toEqual({ amounts: {}, unpriced: 1, lines: 1 });
  });

  it('groups lines by vendor with billed lines first', () => {
    const g = byVendor([
      line({ line_no: 2, vendor_party_id: 'v2', vendor_name: 'OpenAI', evidence_class: 'estimated', category: 'seats', source: 'seat_inventory' }),
      line({ line_no: 3, evidence_class: 'estimated', category: 'seats', source: 'seat_inventory' }),
      line({ line_no: 1 }),
    ]);
    expect(g.map((x) => x.vendor)).toEqual(['Anthropic', 'OpenAI']);
    expect(g[0].lines.map((l) => l.evidence_class)).toEqual(['provisional', 'estimated']);
    expect(g[0].invoiced).toBe(false);
  });

  it('names the source of each line', () => {
    expect(sourceLabel({ source: 'invoice', source_ref: { invoices: ['A-1', 'A-2'] } })).toBe('Invoice A-1, A-2');
    expect(sourceLabel({ source: 'anthropic_cost_api', source_ref: { connector: 'Acme Console' } })).toBe('Anthropic cost API · Acme Console');
    expect(sourceLabel({ source: 'anthropic_enterprise_seats', source_ref: {} })).toBe('Claude Enterprise analytics');
  });

  it('says what each timestamp means for each source', () => {
    const fmt = (iso: string, t?: boolean) => (t ? `T(${iso})` : `D(${iso})`);
    expect(freshnessParts({ source: 'anthropic_cost_api', source_ref: { last_sync_at: 's' }, data_through: '2026-10-30', as_of: 'r' }, fmt))
      .toEqual(['Data through D(2026-10-30)', 'Provider data refreshed T(r)', 'Synced T(s)']);
    expect(freshnessParts({ source: 'invoice', source_ref: {}, data_through: null, as_of: 'x' }, fmt)).toEqual(['Invoice loaded T(x)']);
    expect(freshnessParts({ source: 'seat_inventory', source_ref: {}, data_through: null, as_of: 'x' }, fmt)).toEqual(['File loaded T(x)']);
    expect(freshnessParts({ source: 'anthropic_enterprise_seats', source_ref: {}, data_through: null, as_of: null }, fmt)).toEqual([]);
  });

  it('groups reconciliations by comparison, newest first, and nets only compared lines', () => {
    const r = (o: Partial<ReconciliationRow>): ReconciliationRow => ({
      id: Math.random().toString(), early_snapshot_id: 's1', vendor_party_id: 'v1', category: 'usage', currency: 'USD',
      early_class: 'provisional', early_amount: '1000', early_complete: true, billed_amount: '1010', variance: '10',
      variance_pct: '1', invoice_ids: ['i1'], billed_hash: 'h1', created_at: '2026-11-03T10:00:00Z', ...o,
    });
    const rows = [
      r({ category: 'tax', early_class: null, early_amount: null, billed_amount: '50', variance: null, variance_pct: null }),
      r({}),
      r({ category: 'seats', early_class: 'estimated', early_amount: '60', billed_amount: '60', variance: '0' }),
      r({ billed_hash: 'h2', category: 'credits_adjustments', early_class: null, early_amount: null, billed_amount: '-10', variance: null, created_at: '2026-11-20T10:00:00Z' }),
    ];
    const g = reconciliationGroups(rows);
    expect(g.map((x) => x.rows.length)).toEqual([1, 3]);
    expect(g[1].rows.map((x) => x.category)).toEqual(['usage', 'seats', 'tax']);
    expect(comparedVariance(g[1].rows)).toEqual({ USD: 10 });
  });
});
