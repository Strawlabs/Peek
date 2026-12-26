import { describe, expect, it } from 'vitest';
import { FINDING_TEXT, evidence, savingFindings, savingText, type Savings } from '../lib/savings';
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
