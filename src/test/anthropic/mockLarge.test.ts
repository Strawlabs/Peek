import { readFileSync } from 'node:fs';
import { describe, expect, it } from 'vitest';
import { AnthropicAdminClient, probe, pullAdminListing, syncRange } from '../../../supabase/functions/_shared/anthropic/index.ts';
import { handleMockRequest } from '../../../supabase/functions/_shared/anthropic/mock.ts';
import { LARGE_IDLE, LARGE_PEOPLE, LARGE_WORKLOADS, largeAtomsForDay, largeMonthCost } from '../../../supabase/functions/_shared/anthropic/mockLarge.ts';

const NOW = new Date('2026-12-26T12:00:00Z');
const TODAY = '2026-12-26';
const impl = (async (url: string | URL | Request, init?: RequestInit) => {
  const r = handleMockRequest(String(url), Object.fromEntries(new Headers(init?.headers)), NOW);
  return new Response(JSON.stringify(r.body), { status: r.status });
}) as typeof fetch;
const client = (key: string) => new AnthropicAdminClient({ credential: { type: 'api_key', value: key }, baseUrl: 'https://mock.anthropic.test', fetchImpl: impl, sleep: async () => {} });
const CONSOLE = 'sk-ant-admin01-demo-console-xl';
const ENTERPRISE = 'sk-ant-api01-demo-enterprise-xl';

const invoiceLine = (month: string, description: string) => {
  const line = readFileSync(`src/test/fixtures/large/invoices_${month}.csv`, 'utf8').split('\n').find((l) => l.includes(`,${description},`))!;
  return Number(line.split(',').at(-3));
};
const micro = (usd: string) => Math.round(Number(usd) * 1e6);

describe('the larger synthetic organization', () => {
  it('has distinct people and gives the same usage every time', () => {
    expect(LARGE_PEOPLE).toHaveLength(120);
    expect(new Set(LARGE_PEOPLE.map((p) => p.email)).size).toBe(120);
    expect(LARGE_IDLE.length).toBeGreaterThan(5);
    expect(largeAtomsForDay('console', '2026-10-07')).toEqual(largeAtomsForDay('console', '2026-10-07'));
    expect(largeAtomsForDay('console', '2026-08-31')).toEqual([]);
  });

  it.each(['2026-10', '2026-11'])('syncs %s through every check, and the cost matches the invoice', async (month) => {
    const last = month === '2026-10' ? '31' : '30';
    for (const [key, family, line] of [[CONSOLE, 'anthropic_console', 'API usage'], [ENTERPRISE, 'claude_enterprise', 'Usage credits']] as const) {
      const c = client(key);
      expect((await probe(c, TODAY)).family).toBe(family);
      const r = await syncRange(c, family, `${month}-01`, `${month}-${last}`, TODAY);
      expect(r.checks.map((x) => x.status)).toEqual(['ok', 'ok']);
      expect(r.runs.filter((x) => x.status !== 'ok')).toEqual([]);
      const total = r.costs.reduce((t, x) => t + micro(x.amount), 0) / 1e6;
      expect(total).toBeCloseTo(invoiceLine(month, line), 1);
      if (family === 'claude_enterprise') {
        expect(r.runs.find((x) => x.adapter === 'actor_usage')!.pages).toBeGreaterThan(1);
        expect(new Set(r.activity.map((a) => a.dedupe_key)).size).toBe(r.activity.length);
      }
    }
  });

  it('lists every key that has usage, with its workspace', async () => {
    const l = await pullAdminListing(client(CONSOLE), { keys: true, workspaces: true });
    expect(l.keys).toHaveLength(LARGE_WORKLOADS.length);
    const workspaces = new Set(l.workspaces!.map((w) => w.id));
    const listed = new Set(l.keys!.map((k) => k.id));
    for (const a of largeAtomsForDay('console', '2026-11-18')) {
      expect(workspaces.has(a.workspace_id!)).toBe(true);
      if (a.api_key_id) expect(listed.has(a.api_key_id)).toBe(true);
    }
  });

  it('plants the November spike', () => {
    const spend = (day: string) => largeAtomsForDay('console', day).find((a) => a.api_key_id === 'apikey_01MRESEARCHSANDBOX')!.costs.tokens[0];
    expect(spend('2026-11-18')).toBeGreaterThan(15 * spend('2026-11-16'));
    expect(largeMonthCost('console', '2026-11').amount).toBeGreaterThan(largeMonthCost('console', '2026-10').amount);
  });
});
