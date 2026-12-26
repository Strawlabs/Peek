import { describe, expect, it } from 'vitest';
import { breakdownRows, defaultPeriod, headline, monthOptions, pendingReallocation, periodLabel, shownSteps, stepText, type FinopsReport } from '../lib/finopsReport';

const base = (over: Partial<FinopsReport['summary']> = {}): FinopsReport => ({
  version: 'finops-v1', currency: 'USD', generated_at: '', alloc_epoch: 1,
  period: { from: '2026-11-01', to: '2026-11-30', days: 30, previous_from: '2026-10-01', previous_to: '2026-10-31', data_through: '2026-11-30' },
  summary: {
    reported_spend: 10000, reported_usage: 10000, reported_other: 0, previous_spend: 8900, change: 0.123596,
    billed: { reconciled_total: null, invoices: 0, reconciled: 0 }, seat_estimate: null,
    explained: 8100, explained_share: 0.81, unexplained: 1900, unexplained_keys: 2, unexplained_workspaces: 0, ...over,
  },
  trends: { daily: [], weekly: [], monthly: [], run_rate: null }, breakdowns: {},
  tokens: { input: 0, output: 0, cache_read: 0, cache_write_5m: 0, cache_write_1h: 0, cache_write: 0, requests: 0 },
  models: [],
  coverage: { reported_usage: 10000, not_allocated: 0, cells_not_allocated: 0, application: { attributed: 6500, share: 0.65 },
    person: { attributed: 1600, share: 0.16 }, overall: { attributed: 8100, share: 0.81 }, unattributed_keys: [], unattributed_workspaces: [] },
  pricing: { reported_basis: [], models: [] }, reconciliation: [], months_without_invoice: [],
  freshness: { connectors: [], other_currencies: [], gaps: [] }, next_steps: [],
});

describe('periods', () => {
  it('defaults to the last whole month, across a year end', () => {
    expect(defaultPeriod('2026-12-07')).toEqual({ from: '2026-11-01', to: '2026-11-30' });
    expect(defaultPeriod('2027-01-15')).toEqual({ from: '2026-12-01', to: '2026-12-31' });
    expect(defaultPeriod('2028-03-01')).toEqual({ from: '2028-02-01', to: '2028-02-29' });
  });
  it('offers this month to date and the twelve before it', () => {
    const o = monthOptions('2026-12-07');
    expect(o).toHaveLength(13);
    expect(o[0]).toMatchObject({ label: 'December 2026 (to date)', from: '2026-12-01', to: '2026-12-31' });
    expect(o[12]).toMatchObject({ label: 'December 2025', from: '2025-12-01' });
  });
  it('names whole months, else the range', () => {
    expect(periodLabel('2026-11-01', '2026-11-30')).toBe('November 2026');
    expect(periodLabel('2026-09-01', '2026-11-30')).toBe('September – November 2026');
    expect(periodLabel('2026-11-05', '2026-11-18')).toBe('Nov 5 – Nov 18, 2026');
  });
});

describe('headline', () => {
  it('reads like the v3.2.1 sample', () => {
    expect(headline(base())).toBe('Peek can explain $8,100.00 (81%) of your $10,000.00 November 2026 AI spend. $1,900.00 (19%) is not attributed: it is on 2 keys with no owner for those days.');
  });
  it('stops after the first sentence when everything is explained, and says when nothing is reported', () => {
    expect(headline(base({ explained: 10000, explained_share: 1, unexplained: 0, unexplained_keys: 0 }))).toBe('Peek can explain $10,000.00 (100%) of your $10,000.00 November 2026 AI spend.');
    expect(headline(base({ reported_usage: 0 }))).toBe('No AI usage spend is reported for November 2026.');
  });
});

describe('next steps', () => {
  it('bind: keys and a workspace, with the explained share before and after', () => {
    const t = stepText({ rule: 'bind_unbound', amount: 1900, share: 0.19, explained_after: 1, items: [
      { principal_id: 'a', label: '…A1', amount: 1200, share: 0.12, bound_from: null },
      { principal_id: 'c', label: '…C7', amount: 700, share: 0.07, bound_from: null },
    ] }, base());
    expect(t.title).toBe('Bind keys `…A1` and `…C7` ($1,900.00, 19%) to an application');
    expect(t.detail).toBe('Explained spend 81% → 100%.');
    expect(stepText({ rule: 'bind_unbound', amount: 75, share: 0.09, explained_after: 0.9, items: [
      { scope_id: 'w', label: 'Research', amount: 75, share: 0.09, bound_from: null }] }, base()).title)
      .toBe('Bind workspace `Research` ($75.00, 9%) to an application');
  });
  it('upload: names the month and vendor', () => {
    expect(stepText({ rule: 'upload_invoice', amount: 1000, items: [{ month: '2026-11-01', vendor: 'Anthropic', amount: 1000, provider_account_id: 'p' }] }, base()).title)
      .toBe('Upload the invoice to reconcile November 2026 (Anthropic, $1,000.00 reported)');
  });
  it('split and the standing advice, which promise only what Peek does today', () => {
    expect(stepText({ rule: 'split_shared_key', amount: 150, items: [{ principal_id: 'k', label: 'K2', applications: 2, amount: 150 }] }, base()).title)
      .toBe('Split traffic on `K2` ($150.00, 2 applications): one key per application or agent');
    expect(stepText({ rule: 'agent_keys', amount: null }, base()).title).toBe('Give each production agent its own API key');
  });
  it('leaves out the Claude Code telemetry step, in saved reports too', () => {
    const steps = [{ rule: 'claude_code_telemetry' as const, amount: 1600 }, { rule: 'agent_keys' as const, amount: null }];
    expect(shownSteps({ next_steps: steps }).map((s) => s.rule)).toEqual(['agent_keys']);
  });
});

describe('pending re-allocation', () => {
  it('does not say "no owner" while a binding change is being re-allocated', () => {
    expect(headline(base(), true)).toBe('Peek can explain $8,100.00 (81%) of your $10,000.00 November 2026 AI spend. $1,900.00 (19%) is not attributed yet: Peek is re-allocating after a binding change.');
    expect(headline(base({ explained: 10000, explained_share: 1, unexplained: 0, unexplained_keys: 0 }), true)).toBe('Peek can explain $10,000.00 (100%) of your $10,000.00 November 2026 AI spend.');
  });

  it('finds the queued or running allocate tasks that touch the period', () => {
    const t = (window_start: string, window_end: string, status: 'queued' | 'leased') => ({ window_start, window_end, status });
    expect(pendingReallocation([], '2026-11-01', '2026-11-30')).toBeNull();
    expect(pendingReallocation([t('2026-12-01', '2026-12-07', 'queued')], '2026-11-01', '2026-11-30')).toBeNull();
    expect(pendingReallocation([t('2026-11-08', '2026-12-07', 'queued')], '2026-11-01', '2026-11-30'))
      .toEqual(t('2026-11-08', '2026-12-07', 'queued'));
    expect(pendingReallocation([t('2026-11-08', '2026-11-20', 'leased'), t('2026-10-25', '2026-11-01', 'queued')], '2026-11-01', '2026-11-30'))
      .toEqual(t('2026-10-25', '2026-11-20', 'leased'));
  });
});

describe('breakdown rows', () => {
  it('leaves out a line with no spend and no tokens, and nothing else', () => {
    const row = (key: string | null, spend: number, tokens?: number | null) => ({ key, label: key ?? 'Not reported', spend, share: null, tokens });
    const r = { breakdowns: { product: [row('chat', 100, 1500), row('claude_code', 0, 900), row('credit', -5, 0), row(null, 0, 0)],
      person: [row('p1', 0)] } };
    expect(breakdownRows(r, 'product').map((x) => x.key)).toEqual(['chat', 'claude_code', 'credit']);
    expect(breakdownRows(r, 'person')).toHaveLength(1); // no token figure: keep it
    expect(breakdownRows(r, 'model')).toEqual([]);
  });
});
