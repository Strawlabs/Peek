import { describe, expect, it } from 'vitest';
import type { TelemetryRequest } from '../context/StateContext';
import { coverage, csvCell, GATEWAY_REPORTS, reportCsv, reportHtml, type GatewayData } from '../lib/gatewayReports';
import { REPORT_TITLES } from '../../supabase/functions/_shared/scheduledNotice';

const req = (over: Partial<TelemetryRequest>): TelemetryRequest => ({
  id: 'r1', provider: 'openai', model: 'gpt-6-luna', tokens_in: 100, tokens_out: 50, cost: 0.5, latency: 1,
  timestamp: Date.UTC(2026, 10, 3, 12), team: 'Engineering', project: '', department: '', workflow: 'ci', customer: '',
  prompt: null, response: null, status: 'Optimal', ...over,
});
const data: GatewayData = {
  requests: [
    req({}),
    req({ id: 'r2', cost: 0.25, latency: 3, timestamp: Date.UTC(2026, 10, 9, 12), status: 'PII Leak Flagged' }),
    req({ id: 'r3', cost: 0, latency: 0.01, timestamp: Date.UTC(2026, 10, 5, 12), status: 'Policy Blocked', team: 'Marketing' }),
  ],
  budgets: { Engineering: { limit: 10, spent: 0.75 }, Research: { limit: 0, spent: 0 } },
  policies: [{ id: 'p1', name: 'PII', description: 'd', type: 'data_leakage', active: true, action: 'flag' }],
  truncated: false,
};
const empty: GatewayData = { requests: [], budgets: {}, policies: [], truncated: false };

describe('gateway reports', () => {
  it('keeps the same report ids and titles as the email function', () => {
    expect(Object.fromEntries(GATEWAY_REPORTS.map((r) => [r.id, r.title]))).toEqual(REPORT_TITLES);
  });

  it('says which requests the figures cover', () => {
    expect(coverage(data)).toBe('All 3 recorded gateway requests, 2026-11-03 to 2026-11-09 (UTC).');
    expect(coverage({ ...data, truncated: true })).toContain('The newest 3 gateway requests');
    expect(coverage(empty)).toBe('No gateway requests recorded.');
  });

  it('adds up only recorded figures, and leaves blocked requests out of the latency', () => {
    const html = reportHtml('exec', data, 'Acme');
    expect(html).toContain('$0.75');
    expect(html).toContain('2.00s');
    expect(html).toContain('7.5%');
  });

  it('never projects, estimates savings or scores', () => {
    for (const { id } of GATEWAY_REPORTS) {
      for (const d of [data, empty]) {
        const out = reportHtml(id, d, 'Acme') + reportCsv(id, d);
        expect(out).not.toMatch(/forecast|projected|savings|score/i);
        expect(out).not.toMatch(/7,500|NaN|Infinity|undefined/);
      }
    }
  });

  it('escapes every value from the database in the printed report', () => {
    const x = '<img src=x onerror=alert(1)>';
    const evil: GatewayData = {
      requests: [req({ team: x, model: x, provider: x, status: `${x} Flagged` })],
      budgets: { [x]: { limit: 1, spent: 1 } },
      policies: [{ id: 'p', name: x, description: x, type: x, active: true, action: 'flag' }],
      truncated: false,
    };
    for (const { id } of GATEWAY_REPORTS) expect(reportHtml(id, evil, x)).not.toContain('<img');
  });

  it('quotes CSV values and stops formulas', () => {
    expect(csvCell('a "b", c')).toBe('"a ""b"", c"');
    expect(csvCell('=HYPERLINK("x")')).toBe('"\'=HYPERLINK(""x"")"');
    expect(csvCell(-1.5)).toBe('-1.5');
    expect(reportCsv('spend', data).trim().split('\n')).toHaveLength(4);
    expect(reportCsv('exec', data)).toContain('"Research",0,0,""');
  });
});
