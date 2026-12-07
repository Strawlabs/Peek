import { describe, expect, it } from 'vitest';
import {
  priceHistory,
  ALLOWED, contractPayload, emptyContract, formFromContract, lineStates, needsOwner,
  type AdjustmentRow, type ChargeRow, type SavedContract,
} from '../lib/reconciliation';

const charge = (o: Partial<ChargeRow> = {}): ChargeRow => ({
  id: 'c1', line_number: 1, description: 'API usage', charge_category: 'Usage', charge_type: 'usage', effective_cost: '1000.00', billing_currency: 'USD', ...o,
});
const adj = (o: Partial<AdjustmentRow> = {}): AdjustmentRow => ({
  id: 'a1', charge_id: 'c2', category: 'discount', treatment: 'org_level', suggested_treatment: 'allocate_with_usage', status: 'proposed',
  amount: '-50.00', currency: 'USD', reason: null, ...o,
});

describe('treatments', () => {
  it('mirror the database rule for each category', () => {
    expect(ALLOWED.tax).toEqual(['excluded', 'org_level']);
    expect(ALLOWED.seat).toEqual(['allocate_with_seats', 'org_level']);
    expect(ALLOWED.refund).toHaveLength(5);
    // Every category offers at least one treatment.
    expect(Object.values(ALLOWED).every((t) => t.length > 0)).toBe(true);
  });
});

describe('needsOwner', () => {
  it('asks for an owner only outside tolerance', () => {
    expect(needsOwner({ reported_usage: 0, adjustments_total: 0, variance: '17.40', tolerance: '25' })).toBe(false);
    expect(needsOwner({ reported_usage: 0, adjustments_total: 0, variance: '-25.01', tolerance: '25' })).toBe(true);
    expect(needsOwner({ reported_usage: 0, adjustments_total: 0, variance: '25', tolerance: '25' })).toBe(false);
    expect(needsOwner(null)).toBe(false);
  });
});

describe('lineStates', () => {
  it('orders lines and reads their state', () => {
    const rows = lineStates([
      charge({ id: 'c3', line_number: 3, charge_category: 'Tax', charge_type: 'tax', effective_cost: '80.00' }),
      charge(),
      charge({ id: 'c2', line_number: 2, charge_category: 'Credit', charge_type: 'discount', effective_cost: '-50.00' }),
      charge({ id: 'c4', line_number: 4, charge_category: 'Purchase', charge_type: 'seat_fee', effective_cost: '600.00' }),
      charge({ id: 'c5', line_number: 5, charge_category: 'Usage', charge_type: null }),
    ], [
      adj(),
      adj({ id: 'a3', charge_id: 'c3', category: 'tax', status: 'confirmed', treatment: 'excluded', amount: '80.00' }),
      adj({ id: 'a4', charge_id: 'c4', category: 'seat', status: 'confirmed', treatment: 'allocate_with_seats', amount: '500.00' }),
    ]);
    expect(rows.map((r) => [r.charge.id, r.state])).toEqual([
      ['c1', 'usage'], ['c2', 'proposed'], ['c3', 'confirmed'], ['c4', 'changed'], ['c5', 'usage'],
    ]);
  });
  it('treats a non-usage line with no adjustment as unproposed', () => {
    expect(lineStates([charge({ charge_type: 'credit', charge_category: 'Credit' })], [])[0].state).toBe('unproposed');
  });
});

describe('contract form', () => {
  const base = { ...emptyContract('2026-11-01'), term_end: '2027-10-31' };

  it('builds the payload for a new order form', () => {
    const { payload, errors } = contractPayload({
      ...base, account_external_id: ' acct_1 ', auto_renew: true, payment_terms: 'arrears', commitment_amount: '120000.00',
      seats: [{ tool: 'claude_app', plan_name: ' Enterprise ', unit_price: '60.00', currency: 'USD', effective_from: '' }],
      usage_discounts: [{ tool: 'api', pct: '5', effective_from: '2027-01-01' }],
    });
    expect(errors).toEqual({});
    expect(payload).toEqual({
      vendor: 'Anthropic', term_start: '2026-11-01', account_external_id: 'acct_1', term_end: '2027-10-31', auto_renew: true,
      payment_terms: 'arrears', commitment: { amount: '120000.00', currency: 'USD' },
      seats: [{ tool: 'claude_app', plan_name: 'Enterprise', unit_price: '60.00', currency: 'USD' }],
      usage_discounts: [{ tool: 'api', pct: '5', effective_from: '2027-01-01' }],
    });
  });

  it('amends by id, keeps the start date, and clears an empty commitment', () => {
    const { payload } = contractPayload({ ...base, contract_id: 'k1', account_external_id: 'ignored-on-amend' });
    expect(payload).toMatchObject({ contract_id: 'k1', term_start: '2026-11-01', commitment: null, payment_terms: null });
    expect(payload).not.toHaveProperty('vendor');
    expect(payload).not.toHaveProperty('account_external_id');
  });

  it('reports each problem without sending anything', () => {
    const { payload, errors } = contractPayload({
      ...base, term_end: '2026-10-01', commitment_amount: '12,000',
      seats: [{ tool: 'claude_app', plan_name: '', unit_price: 'sixty', currency: 'USD', effective_from: '' },
              { tool: 'claude_app', plan_name: '', unit_price: '60', currency: 'USD', effective_from: '2028-01-01' }],
      usage_discounts: [{ tool: 'api', pct: '0', effective_from: '' }],
    });
    expect(payload).toBeNull();
    expect(errors).toMatchObject({
      term_end: 'The term must end after it starts.', commitment: expect.stringContaining('amount'),
      'seats.0': expect.stringContaining('price'), 'seats.1': 'The price must start inside the term.',
      seats: 'Each product and plan once.', 'discounts.0': expect.stringContaining('above 0'),
    });
  });

  it('reads a saved order form back with its latest prices', () => {
    const saved: SavedContract = {
      contract_id: 'k1', vendor: 'Anthropic', account_external_id: 'default', term_start: '2026-11-01', term_end: null,
      auto_renew: null, payment_terms: null, commitment: { amount: 120000, currency: 'USD' },
      prices: [
        { type: 'seat_fee', tool: 'claude_app', plan_name: 'Enterprise', rate: 60, unit: 'seat_month', currency: 'USD', effective_from: '2026-11-01', effective_to: '2026-12-31' },
        { type: 'seat_fee', tool: 'claude_app', plan_name: 'Enterprise', rate: 55, unit: 'seat_month', currency: 'USD', effective_from: '2027-01-01', effective_to: null },
        { type: 'usage_discount', tool: 'api', plan_name: null, rate: 5, unit: 'percent', currency: null, effective_from: '2026-11-01', effective_to: null },
      ],
    };
    const f = formFromContract(saved);
    expect(f).toMatchObject({ contract_id: 'k1', account_external_id: '', term_end: '', auto_renew: false, payment_terms: '', commitment_amount: '120000' });
    expect(f.seats).toEqual([{ tool: 'claude_app', plan_name: 'Enterprise', unit_price: '55', currency: 'USD', effective_from: '2027-01-01' }]);
    expect(f.usage_discounts).toEqual([{ tool: 'api', pct: '5', effective_from: '2026-11-01' }]);
  });
});

describe('priceHistory', () => {
  it('keeps every price, grouped by line and in date order', () => {
    const p = (type: string, tool: string, plan: string | null, rate: string, from: string, to: string | null) =>
      ({ type, tool, plan_name: plan, rate, unit: 'x', currency: 'USD', effective_from: from, effective_to: to });
    const rows = priceHistory({
      contract_id: 'k', vendor: 'Anthropic', account_external_id: 'a', term_start: '2026-10-01', term_end: null, auto_renew: null,
      payment_terms: null, commitment: null,
      prices: [p('seat_fee', 'claude_app', 'Team', '32', '2027-01-01', null), p('usage_discount', 'api', null, '10', '2026-10-01', null),
               p('seat_fee', 'claude_app', 'Team', '30', '2026-10-01', '2026-12-31')],
    });
    expect(rows.map((r) => `${r.type}:${r.rate}:${r.effective_from}`)).toEqual([
      'seat_fee:30:2026-10-01', 'seat_fee:32:2027-01-01', 'usage_discount:10:2026-10-01']);
  });
});
