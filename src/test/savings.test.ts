import { describe, expect, it } from 'vitest';
import { FINDING_TEXT, doneOn, evidence, perThousand, resultText, savingFindings, savingText, type Savings, type SavingsResult } from '../lib/savings';
import { getNavGroups } from '../lib/navigation';

const item = { label: 'support-prod', spend: 80, requests: 2000, input_per_request: 5000, output_per_request: 200, cache_read_share: 0.123 };

describe('savings wording', () => {
  it('states a saving as a maximum, with the value of a tenth', () => {
    expect(savingText({ max_saving: 40 }, 'USD')).toEqual({ max: 'Up to $40.00', perTenth: '$4.00 for every 10% you change' });
  });
  it('claims no saving for unowned spend', () => {
    expect(savingText({ max_saving: null }, 'USD')).toBeNull();
    const s = { findings: [{ rule: 'batch', spend: 80, max_saving: 40, items: [] }, { rule: 'unowned', spend: 9, max_saving: null, items: [] }] } as unknown as Savings;
    expect(savingFindings(s).map((f) => f.rule)).toEqual(['batch']);
    expect(savingFindings(null)).toEqual([]);
  });
  it('shows the measured facts behind each finding', () => {
    expect(evidence('cache', item)).toBe('5,000 uncached input tokens per request, 12% read from cache');
    expect(evidence('model', item)).toBe('2,000 requests, about 200 output tokens each');
    expect(evidence('batch', item)).toBe('2,000 requests at the standard rate');
    expect(evidence('batch', { ...item, requests: null })).toBe('Paid at the standard rate');
  });
  it('says what each finding cannot know', () => {
    for (const t of Object.values(FINDING_TEXT)) expect(t.limit.length).toBeGreaterThan(20);
    expect(FINDING_TEXT.batch.limit).toContain('fast mode');
  });
  it('is in the menu for every member', () => {
    expect(getNavGroups('Viewer', 'viewer').flatMap((g) => g.items).find((i) => i.id === 'intelligence')?.name).toBe('Savings');
  });
});

describe('results wording', () => {
  const r = (over: Partial<SavingsResult>): SavingsResult => ({
    label: 'support-prod', workspace: 'W', principal_id: 'p1', scope_id: 's1', started_on: '2026-12-06', currency: 'USD',
    actions: [{ id: '1', rule: 'batch', model: 'claude-opus-5', acted_on: '2026-12-06', max_saving: 40 }],
    before: { days: 30, spend: 300, requests: 30000, per_request: 0.01 }, after: { days: 10, spend: 25, requests: 5000, per_request: 0.005 },
    status: 'lower', change: -0.5, saved: 25, ...over,
  });
  it('says what each result means, and claims an amount only when the cost moved', () => {
    expect(resultText(r({}))).toBe("Each request costs 50% less. That's $25.00 saved so far.");
    expect(resultText(r({ status: 'higher', change: 1, saved: -100 }))).toBe("Each request costs 100% more. That's $100.00 extra so far.");
    expect(resultText(r({ status: 'same', change: 0.01, saved: null }))).not.toContain('$');
    expect(resultText(r({ status: 'waiting', change: null, saved: null, after: { days: 3, spend: 1, requests: 1, per_request: 1 } }))).toBe('3 of the 7 days of data needed after the change.');
    expect(resultText(r({ status: 'no_baseline', change: null, saved: null }))).not.toContain('$');
  });
  it('shows the cost of 1,000 requests, or a dash', () => {
    expect(perThousand({ per_request: 0.005 }, 'USD')).toBe('$5.00');
    expect(perThousand({ per_request: null }, 'USD')).toBe('—');
  });
  it('matches a change to its own finding only', () => {
    const i = { label: 'support-prod', principal_id: 'p1', scope_id: 's1', model: 'claude-opus-5', spend: 1 };
    expect(doneOn([r({})], 'batch', i)).toBe('2026-12-06');
    expect(doneOn([r({})], 'cache', i)).toBeNull();
    expect(doneOn([r({})], 'batch', { ...i, model: 'claude-opus-4-8' })).toBeNull();
    expect(doneOn([r({})], 'batch', { ...i, principal_id: 'p2' })).toBeNull();
  });
});
