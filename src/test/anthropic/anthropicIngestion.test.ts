// @vitest-environment node
import { readFileSync } from 'node:fs';
import { describe, expect, it, vi } from 'vitest';
import {
  ANALYTICS_USAGE_COST_BETA,
  ANTHROPIC_VERSION,
  activityRows,
  MAPPING_VERSION,
  AnthropicAdminClient,
  AnthropicApiError,
  SyncInputError,
  buildQuery,
  centsToDollars,
  centsToMicro,
  keyFingerprint,
  mergeUsageAndCost,
  planWindows,
  primaryCostRows,
  primaryUsageRows,
  probe,
  reconcileAttribution,
  reconcileCostTypes,
  summarise,
  validateOrganization,
  redact,
  syncRange,
  toolForProduct,
  type CostRow,
  type UsageRow,
} from '../../../supabase/functions/_shared/anthropic/index.ts';
import { handleMockRequest } from '../../../supabase/functions/_shared/anthropic/mock.ts';

const NOW = new Date('2026-12-06T12:00:00Z');
const TODAY = '2026-12-06';
// Short on purpose: real-looking keys would trip the CI secret scan.
const CONSOLE_KEY = 'sk-ant-admin01-demo-console';
const ENTERPRISE_KEY = 'sk-ant-api01-demo-enterprise';

/** A fetch that answers from the mock and records every request. */
function mockFetch(overrides: Array<(url: string, n: number) => Response | undefined> = []) {
  const calls: Array<{ url: string; headers: Record<string, string> }> = [];
  const impl = vi.fn(async (input: string | URL | Request, init?: RequestInit) => {
    const url = String(input);
    const headers = Object.fromEntries(Object.entries((init?.headers ?? {}) as Record<string, string>).map(([k, v]) => [k.toLowerCase(), v]));
    calls.push({ url, headers });
    for (const o of overrides) {
      const r = o(url, calls.length);
      if (r) return r;
    }
    const res = handleMockRequest(url, headers, NOW);
    return new Response(JSON.stringify(res.body), { status: res.status, headers: { 'content-type': 'application/json', ...(res.headers ?? {}) } });
  });
  return { impl: impl as unknown as typeof fetch, calls };
}

const client = (key: string, f: typeof fetch) =>
  new AnthropicAdminClient({ credential: { type: 'api_key', value: key }, baseUrl: 'https://mock.anthropic.test', fetchImpl: f, sleep: async () => {} });

describe('helpers', () => {
  it('builds array parameters as name[]=value', () => {
    expect(buildQuery({ starting_at: '2026-10-01T00:00:00Z', group_by: ['actor', 'model'], limit: 5, page: undefined }))
      .toBe('starting_at=2026-10-01T00%3A00%3A00Z&group_by[]=actor&group_by[]=model&limit=5');
  });

  it('converts cent strings to dollars exactly', () => {
    expect(centsToDollars('41280.000000')).toBe('412.8');
    expect(centsToDollars('5.000000')).toBe('0.05');
    expect(centsToDollars('0.000000')).toBe('0');
    expect(centsToDollars('123456789.123456')).toBe('1234567.89123456');
    expect(centsToDollars('-250.5')).toBe('-2.505');
    expect(centsToDollars(null)).toBeNull();
    expect(centsToDollars('n/a')).toBeNull();
  });

  it('maps products to tools by org type', () => {
    expect(toolForProduct('messages_api', 'claude_enterprise')).toBe('api');
    expect(toolForProduct('chat', 'anthropic_console')).toBe('claude_app');
    expect(toolForProduct('claude_code', 'anthropic_console')).toBe('api');
    expect(toolForProduct('claude_code', 'claude_enterprise')).toBe('claude_app');
    expect(toolForProduct(null, 'anthropic_console')).toBe('api');
  });

  it('never leaks a key in messages or fingerprints', () => {
    expect(redact(`bad key ${CONSOLE_KEY} and Bearer abc.def`)).toBe('bad key sk-ant-[redacted] and Bearer [redacted]');
    expect(keyFingerprint(CONSOLE_KEY)).toBe('sk-ant-admin01-…sole');
    expect(keyFingerprint(CONSOLE_KEY)).not.toContain('demo-console');
  });
});

describe('planWindows', () => {
  it('splits a range into windows of at most 31 days, inclusive end', () => {
    expect(planWindows('2026-10-01', '2026-11-15', TODAY)).toEqual([
      { start: '2026-10-01', endExclusive: '2026-11-01' },
      { start: '2026-11-01', endExclusive: '2026-11-16' },
    ]);
  });

  it('caps the end at today and rejects invalid ranges', () => {
    expect(planWindows('2026-12-01', '2026-12-31', TODAY)).toEqual([{ start: '2026-12-01', endExclusive: '2026-12-07' }]);
    expect(() => planWindows('2025-12-31', '2026-01-10', TODAY)).toThrow(SyncInputError);
    expect(() => planWindows('2026-10-10', '2026-10-01', TODAY)).toThrow(/before the start/);
    expect(() => planWindows('2026-07-01', '2026-12-01', TODAY)).toThrow(/at most 93 days/);
    expect(() => planWindows('2026-10-1', '2026-10-31', TODAY)).toThrow(/YYYY-MM-DD/);
  });
});

describe('client', () => {
  it('sends the version, beta and key headers', async () => {
    const { impl, calls } = mockFetch();
    await client(CONSOLE_KEY, impl).get('/v1/organizations/analytics/usage', { starting_at: '2026-10-01T00:00:00Z', limit: 1 }, ANALYTICS_USAGE_COST_BETA);
    expect(calls[0].headers['anthropic-version']).toBe(ANTHROPIC_VERSION);
    expect(calls[0].headers['anthropic-beta']).toBe(ANALYTICS_USAGE_COST_BETA);
    expect(calls[0].headers['x-api-key']).toBe(CONSOLE_KEY);
  });

  it('uses a bearer header for OAuth tokens', async () => {
    const { impl, calls } = mockFetch();
    const c = new AnthropicAdminClient({ credential: { type: 'oauth_token', value: 'demo-console-token' }, baseUrl: 'https://mock.anthropic.test', fetchImpl: impl, sleep: async () => {} });
    await c.get('/v1/organizations/me');
    expect(calls[0].headers['authorization']).toBe('Bearer demo-console-token');
    expect(calls[0].headers['x-api-key']).toBeUndefined();
  });

  it('retries 429 using retry-after, then succeeds', async () => {
    const sleeps: number[] = [];
    const { impl, calls } = mockFetch([(_, n) => (n === 1 ? new Response('{}', { status: 429, headers: { 'retry-after': '2' } }) : undefined)]);
    const c = new AnthropicAdminClient({ credential: { type: 'api_key', value: CONSOLE_KEY }, baseUrl: 'https://mock.anthropic.test', fetchImpl: impl, sleep: async (ms) => { sleeps.push(ms); } });
    await c.get('/v1/organizations/me');
    expect(calls).toHaveLength(2);
    expect(sleeps).toEqual([2000]);
  });

  it('restarts pagination from page one when a cursor expires (410)', async () => {
    let expired = false;
    const { impl, calls } = mockFetch([
      (url) => {
        if (!expired && url.includes('page=')) {
          expired = true;
          return new Response(JSON.stringify({ error: { type: 'gone', message: 'cursor expired' } }), { status: 410 });
        }
        return undefined;
      },
    ]);
    const res = await client(CONSOLE_KEY, impl).getAll<unknown>(
      '/v1/organizations/analytics/usage',
      { starting_at: '2026-10-01T00:00:00Z', ending_at: '2026-10-11T00:00:00Z', time_bucket_width: '1d', limit: 3 },
      ANALYTICS_USAGE_COST_BETA,
    );
    // Without group_by each day is one row: 10 days, no duplicates from the abandoned first pass.
    expect(res.rows).toHaveLength(10);
    expect(calls.filter((c) => !c.url.includes('page=')).length).toBe(2);
  });

  it('classifies 403, 401 and HIPAA 400 errors', async () => {
    const { impl } = mockFetch([
      (url) => (url.includes('/cost') ? new Response(JSON.stringify({ error: { type: 'invalid_request_error', message: 'Not available to organizations with HIPAA readiness enabled' } }), { status: 400 }) : undefined),
    ]);
    await expect(client('sk-ant-admin01-demo-noscope-x', impl).get('/v1/organizations/analytics/usage', { starting_at: '2026-10-01T00:00:00Z' }, ANALYTICS_USAGE_COST_BETA))
      .rejects.toMatchObject({ kind: 'forbidden', status: 403 });
    await expect(client('sk-ant-admin01-wrong', impl).get('/v1/organizations/me')).rejects.toMatchObject({ kind: 'unauthorized' });
    await expect(client(CONSOLE_KEY, impl).get('/v1/organizations/analytics/cost', { starting_at: '2026-10-01T00:00:00Z' }, ANALYTICS_USAGE_COST_BETA))
      .rejects.toMatchObject({ kind: 'hipaa_unsupported' });
  });

  it('refuses an empty credential', () => {
    expect(() => new AnthropicAdminClient({ credential: { type: 'api_key', value: '' } })).toThrow(AnthropicApiError);
  });
});

describe('mergeUsageAndCost', () => {
  const g = { actor: { type: 'user_actor' as const, user_id: 'user_1', email_address: 'Alice@Acme.test' }, model: 'claude-sonnet', product: 'chat', workspace_id: null, api_key_id: null };
  const usage: UsageRow[] = [{
    starting_at: '2026-10-03T00:00:00Z', ending_at: '2026-10-04T00:00:00Z', group: g,
    usage: { uncached_input_tokens: 100, output_tokens: 50, cache_read_input_tokens: 10, cache_creation: { ephemeral_5m_input_tokens: 3, ephemeral_1h_input_tokens: 2 }, requests: 4 },
  }];
  const cost: CostRow[] = [
    { starting_at: '2026-10-03T00:00:00Z', ending_at: '2026-10-04T00:00:00Z', group: g, cost: { amount: '125.000000', list_amount: '150.000000', currency: 'USD' } },
    { starting_at: '2026-10-04T00:00:00Z', ending_at: '2026-10-05T00:00:00Z', group: { ...g, product: null, model: null }, cost: { amount: '7.500000', currency: 'USD' } },
  ];

  it('joins usage and cost for the same day and group into one row', () => {
    const rows = mergeUsageAndCost(usage, cost, { family: 'claude_enterprise', dataRefreshedAt: '2026-10-04T12:00:00Z' });
    expect(rows).toHaveLength(2);
    const [a, b] = rows;
    expect(a).toMatchObject({
      usage_date: '2026-10-03', tool: 'claude_app', actor_email: 'alice@acme.test', actor_kind: 'user',
      input_tokens: 100, output_tokens: 50, cache_read_tokens: 10, requests: 4,
      cache_write_tokens: 5, cache_write_5m_tokens: 3, cache_write_1h_tokens: 2,
      consumed_quantity: '150', consumed_unit: 'tokens', reported_cost: '1.25', reported_currency: 'USD',
      list_cost: '1.5', mapping_version: MAPPING_VERSION,
    });
    expect(a.attrs).toMatchObject({ user_id: 'user_1' });
    expect(a.attrs.list_cost).toBeUndefined();
    expect(a.attrs.partial).toBeUndefined();
    // Cost with no usage (e.g. code execution): tokens stay null, never 0.
    expect(b).toMatchObject({
      input_tokens: null, consumed_quantity: null, cache_write_tokens: null, cache_write_5m_tokens: null,
      web_search_requests: null, reported_cost: '0.075', list_cost: null,
    });
    expect(b.attrs).toMatchObject({ usage_missing: true, partial: true });
  });

  it('reports the cache-write total only when both lifetimes are reported', () => {
    const [row] = mergeUsageAndCost(
      [{ ...usage[0], usage: { ...usage[0].usage, cache_creation: { ephemeral_5m_input_tokens: 7, ephemeral_1h_input_tokens: null }, server_tool_use: { web_search_requests: 0 } } }],
      [],
      { family: 'anthropic_console', dataRefreshedAt: null },
    );
    expect(row).toMatchObject({ cache_write_5m_tokens: 7, cache_write_1h_tokens: null, cache_write_tokens: null, web_search_requests: 0 });
  });

  it('maps every actor type to a principal kind, keeping non-user IDs as reported', () => {
    const actors = [
      { type: 'user_actor' as const, user_id: 'user_1', email_address: ' Bob@Acme.test ' },
      { type: 'api_actor' as const, api_key_id: 'apikey_01AbC' },
      { type: 'service_account_actor' as const, service_account_id: 'svac_01XyZ' },
      { type: 'federated_actor' as const, subject: 'repo:acme/app:ref:main', provider: { type: 'github' } },
    ];
    const rows = mergeUsageAndCost(
      actors.map((actor) => ({ ...usage[0], group: { ...g, actor } })),
      [],
      { family: 'anthropic_console', dataRefreshedAt: null },
    );
    const kinds = Object.fromEntries(rows.map((r) => [r.actor_subject, r.actor_kind]));
    expect(kinds).toEqual({
      'bob@acme.test': 'user',
      apikey_01AbC: 'api_key',
      svac_01XyZ: 'service_account',
      'repo:acme/app:ref:main': 'workload_identity',
    });
  });

  it('adds up rows that no actor detail tells apart, instead of keeping the last', () => {
    const fed = { type: 'federated_actor' as const, subject: null, provider: { type: 'azure' } };
    const actors = [null, null, fed, fed];
    const rows = mergeUsageAndCost(
      actors.map((actor) => ({ ...usage[0], group: { ...g, actor } })),
      actors.map((actor) => ({ ...cost[0], group: { ...g, actor } })),
      { family: 'claude_enterprise', dataRefreshedAt: null },
    );
    expect(rows).toHaveLength(2);
    for (const r of rows) {
      expect(r).toMatchObject({ input_tokens: 200, output_tokens: 100, cache_read_tokens: 20, cache_write_tokens: 10, requests: 8,
        consumed_quantity: '300', reported_cost: '2.5', list_cost: '3' });
    }
  });

  it('leaves a combined amount unknown when a part is unreadable or in another currency', () => {
    const none = { ...g, actor: null };
    for (const other of [{ amount: 'n/a', currency: 'USD' }, { amount: '1', currency: 'EUR' }]) {
      const [row] = mergeUsageAndCost([], [{ ...cost[0], group: none }, { ...cost[0], group: none, cost: other }], { family: 'claude_enterprise', dataRefreshedAt: null });
      expect(row).toMatchObject({ reported_cost: null, list_cost: null });
    }
  });

  it('ignores cost_type fan-out rows so cost is never counted twice', () => {
    const fanout: CostRow = { ...cost[0], group: { ...g, cost_type: 'tokens' } };
    const rows = mergeUsageAndCost(usage, [cost[0], fanout], { family: 'claude_enterprise', dataRefreshedAt: null });
    expect(rows).toHaveLength(1);
    expect(rows[0].reported_cost).toBe('1.25');
  });
});

describe('primary pull and reconciliation', () => {
  const at = (d: string) => ({ starting_at: `${d}T00:00:00Z`, ending_at: `${d.slice(0, 8)}${String(Number(d.slice(8)) + 1).padStart(2, '0')}T00:00:00Z` });
  const g = { model: 'claude-x', product: 'messages_api', workspace_id: 'wrkspc_1', api_key_id: 'apikey_1', service_tier: 'standard' };
  const cost = (amount: string, extra: Record<string, unknown> = {}, list?: string): CostRow =>
    ({ ...at('2026-10-03'), group: { ...g, ...extra }, cost: { amount, list_amount: list ?? amount, currency: 'USD' } }) as CostRow;
  const W: [string, string] = ['2026-10-01', '2026-10-31'];

  it('reads cent strings into exact micro-cents', () => {
    expect(centsToMicro('41280.000000')).toBe(41_280_000_000n);
    expect(centsToMicro('-0.5')).toBe(-500_000n);
    expect(centsToMicro('0.000001')).toBe(1n);
    expect(centsToMicro('1.1234567')).toBeNull();
    expect(centsToMicro('1e3')).toBeNull();
    expect(centsToMicro(null)).toBeNull();
  });

  it('accepts components that add up exactly, even where floating point would not', () => {
    const typed = [cost('0.100000', { cost_type: 'tokens' }), cost('0.200000', { cost_type: 'web_search' })];
    expect(0.1 + 0.2).not.toBe(0.3);
    expect(reconcileCostTypes(typed, [cost('0.300000')], W)).toMatchObject({ status: 'ok', groups_compared: 1, mismatch_count: 0 });
  });

  it('flags every way the components and the combined cost can disagree', () => {
    const r = reconcileCostTypes(
      [cost('1', { cost_type: 'tokens' }, '2'), cost('5', {}), cost('7', { cost_type: 'tokens', service_tier: 'batch' })],
      [cost('1', {}, '3'), cost('1', {}, '3'), cost('4', { cost_type: 'tokens', api_key_id: 'apikey_2' })],
      W);
    expect(r.status).toBe('mismatch');
    expect(r.mismatches.map((m) => m.measure).sort()).toEqual(['amount', 'cost_type', 'cost_type', 'duplicate_group', 'list_amount']);
    // The batch group appears only in the typed pull: its amount has nothing to reconcile with.
    expect(r.mismatches.find((m) => m.measure === 'amount')).toMatchObject({ expected: null, actual: '7.000000' });
  });

  it('keeps batch and standard in separate primary rows', () => {
    const rows = primaryCostRows([cost('3', { cost_type: 'tokens' }), cost('2', { cost_type: 'tokens', service_tier: 'batch' })], { dataRefreshedAt: null });
    expect(rows.map((r) => [r.service_tier, r.cost_type, r.amount])).toEqual([['batch', 'tokens', '0.02'], ['standard', 'tokens', '0.03']]);
    expect(new Set(rows.map((r) => r.dedupe_key)).size).toBe(2);
    expect(() => primaryCostRows([cost('3')], { dataRefreshedAt: null })).toThrow(/cost_type/);
  });

  it('makes the API key the principal of primary usage, and no one when there is none', () => {
    const u = (key: string | null) => ({ ...at('2026-10-03'), group: { ...g, api_key_id: key },
      usage: { uncached_input_tokens: 10, output_tokens: 2, cache_read_input_tokens: 0, requests: 1 } }) as unknown as UsageRow;
    const rows = primaryUsageRows([u('apikey_1'), u(null)], { family: 'anthropic_console', dataRefreshedAt: null });
    expect(rows.map((r) => [r.actor_kind, r.actor_subject, r.service_tier])).toEqual(
      expect.arrayContaining([['api_key', 'apikey_1', 'standard'], [null, null, 'standard']]));
    expect(rows.every((r) => r.actor_email === null && r.reported_cost === null)).toBe(true);
  });

  it('compares the actor pull with the primary pull on the dimensions they share', () => {
    const usage = (tokens: number, extra: Record<string, unknown> = {}) => ({ ...at('2026-10-03'), group: { ...g, ...extra },
      usage: { uncached_input_tokens: tokens, output_tokens: 1, requests: 1 } }) as unknown as UsageRow;
    // Primary: standard + batch for one key. Actor: two people whose sums match.
    const primary = { usage: [usage(60), usage(40, { service_tier: 'batch' })], combinedCost: [cost('6'), cost('4', { service_tier: 'batch' })] };
    const people = (a: number, b: number, ca: string) => ({
      usage: [usage(a, { service_tier: undefined, actor: { type: 'user_actor', email_address: 'a@x.test' } }),
              usage(b, { service_tier: undefined, actor: { type: 'user_actor', email_address: 'b@x.test' } })],
      cost: [cost(ca, { service_tier: undefined, actor: { type: 'user_actor', email_address: 'a@x.test' } }),
             cost('5', { service_tier: undefined, actor: { type: 'user_actor', email_address: 'b@x.test' } })],
    });
    expect(reconcileAttribution(primary, people(70, 30, '5'), W)).toMatchObject({ status: 'ok', groups_compared: 1 });
    const gap = reconcileAttribution(primary, people(70, 20, '4'), W);
    expect(gap.status).toBe('mismatch');
    expect(gap.mismatches.map((m) => [m.measure, m.expected, m.actual])).toEqual(
      expect.arrayContaining([['uncached_input_tokens', '100', '90'], ['amount', '10.000000', '9.000000']]));
  });
});

describe('probe and sync against the mock', () => {
  it('detects a Console org and its capabilities', async () => {
    const { impl } = mockFetch();
    const p = await probe(client(CONSOLE_KEY, impl), TODAY);
    expect(p.family).toBe('anthropic_console');
    expect(p.organization).toEqual({ id: 'org_01DEMOCONSOLE', name: 'Acme Platform (demo)' });
    const status = Object.fromEntries(p.capabilities.map((c) => [c.adapter, c.status]));
    expect(status).toMatchObject({ analytics_usage: 'ok', analytics_cost: 'ok', enterprise_summaries: 'not_available', organization_info: 'ok' });
  });

  it('detects a Claude Enterprise org', async () => {
    const { impl } = mockFetch();
    const p = await probe(client(ENTERPRISE_KEY, impl), TODAY);
    expect(p.family).toBe('claude_enterprise');
    const status = Object.fromEntries(p.capabilities.map((c) => [c.adapter, c.status]));
    expect(status).toMatchObject({ analytics_usage: 'ok', enterprise_summaries: 'ok', enterprise_activity: 'ok', organization_info: 'forbidden' });
  });

  it('reports a key without analytics scope as forbidden, not as a crash', async () => {
    const { impl } = mockFetch();
    const p = await probe(client('sk-ant-admin01-demo-noscope-x', impl), TODAY);
    expect(p.capabilities.find((c) => c.adapter === 'analytics_usage')).toMatchObject({ status: 'forbidden', http_status: 403 });
    expect(p.capabilities.find((c) => c.adapter === 'analytics_usage')?.note).toMatch(/read:analytics/);
  });

  it('syncs October for a Console org: $1,000.00 in cost cells that keep every pricing dimension', async () => {
    const { impl, calls } = mockFetch();
    const r = await syncRange(client(CONSOLE_KEY, impl), 'anthropic_console', '2026-10-01', '2026-10-31', TODAY);
    expect(r.runs.every((x) => x.status === 'ok')).toBe(true);
    expect(r.checks.map((c) => `${c.check}:${c.status}`)).toEqual(['cost_type_vs_combined:ok', 'actor_vs_primary:ok']);
    // Five pulls, each grouped within the API's limit of 5 (cost_type not counted).
    const groupings = calls.filter((c) => c.url.includes('/analytics/') && !c.url.includes('page='))
      .map((c) => new URL(c.url).searchParams.getAll('group_by[]').join(','));
    expect(groupings).toEqual([
      'model,product,workspace_id,api_key_id,service_tier',
      'model,product,workspace_id,api_key_id,service_tier,cost_type',
      'model,product,workspace_id,api_key_id,service_tier',
      'actor,model,product,workspace_id,api_key_id',
      'actor,model,product,workspace_id,api_key_id',
    ]);
    // Money: exact, from the cost_type rows, in native currency.
    const total = r.costs.reduce((s, c) => s + (centsToMicro(c.amount) ?? 0n), 0n);
    expect(total).toBe(1_000n * 1_000_000n); // $1,000.00 as micro-dollars
    expect(new Set(r.costs.map((c) => c.currency))).toEqual(new Set(['USD']));
    expect(new Set(r.costs.map((c) => `${c.service_tier}/${c.cost_type}`))).toEqual(new Set(['standard/tokens', 'standard/web_search', 'batch/tokens']));
    // Batch and standard usage on the same day, model and key never share a cell.
    const oct3 = r.costs.filter((c) => c.usage_date === '2026-10-03' && c.cost_type === 'tokens');
    expect(oct3.map((c) => [c.service_tier, c.amount])).toEqual(expect.arrayContaining([['standard', '30'], ['batch', '18']]));
    expect(new Set(r.costs.map((c) => c.dedupe_key)).size).toBe(r.costs.length);
    // Usage: no person in the primary pull; the tier is kept.
    expect(r.usage.every((u) => u.actor_email === null && u.service_tier)).toBe(true);
    expect(r.usage.filter((u) => u.actor_kind === 'api_key')).toHaveLength(40);
    expect(new Set(r.usage.map((u) => u.dedupe_key)).size).toBe(r.usage.length);
    // Attribution: the actor pull, kept apart.
    expect(r.attribution.find((c) => c.actor_email === 'bob@acme.test')).toMatchObject({ product: 'claude_code', tool: 'api' });
    expect(r.attribution.every((a) => a.attrs.source === 'anthropic_actor_attribution')).toBe(true);
    expect(r.complete_through).toBe('2026-12-06T09:00:00.000Z');
    expect(r.activity).toHaveLength(0);
  });

  it('syncs October for an Enterprise org: cost by tier, people only in attribution', async () => {
    const { impl } = mockFetch();
    const r = await syncRange(client(ENTERPRISE_KEY, impl), 'claude_enterprise', '2026-10-01', '2026-10-31', TODAY);
    expect(r.checks.every((c) => c.status === 'ok')).toBe(true);
    expect(r.usage.every((c) => c.tool === 'claude_app' && c.actor_email === null)).toBe(true);
    expect(r.costs.filter((c) => c.amount !== '0').map((c) => c.amount)).toEqual(['2.75']);
    expect(r.attribution.filter((c) => c.reported_cost !== '0').map((c) => [c.actor_email, c.reported_cost])).toEqual([['contractor@other.test', '2.75']]);
    expect(r.activity.length).toBeGreaterThan(0);
    expect(r.activity.find((a) => a.actor_email === 'bob@acme.test')?.attrs.claude_code).toMatchObject({ commits: 2, lines_added: 180 });
    expect(r.summaries).toHaveLength(31);
    expect(r.warnings.join(' ')).toMatch(/Seat fees come from invoices/);
  });

  it('counts messages sent with Chat and Cowork unified, on top of chat and Cowork', () => {
    const [r] = activityRows('2026-12-20', [{ user: { id: 'user_1', email_address: 'a@acme.test' }, chat_metrics: { message_count: 2 }, cowork_metrics: { message_count: 1 },
      chat_cowork_unified_metrics: { chat: { message_count: 30 }, sessions: { message_count: 12 } } }]);
    expect(r.messages).toBe(45);
    const [none] = activityRows('2026-12-20', [{ user: { id: 'user_1', email_address: 'a@acme.test' }, chat_metrics: { message_count: 2 }, chat_cowork_unified_metrics: null }]);
    expect(none.messages).toBe(2);
  });

  it('asks for summaries up to today at most, so a sync ending today keeps them', async () => {
    const run = async (start: string) => {
      const { impl, calls } = mockFetch();
      const r = await syncRange(client(ENTERPRISE_KEY, impl), 'claude_enterprise', start, TODAY, TODAY);
      return { r, asked: calls.filter((c) => c.url.includes('/summaries')), run: r.runs.find((x) => x.adapter === 'enterprise_summaries') };
    };
    const week = await run('2026-12-01');
    expect(week.asked[0].url).toContain(`ending_date=${TODAY}`);
    expect(week.run?.status).toBe('ok');
    expect(week.r.summaries.length).toBeGreaterThan(0);
    const only = await run(TODAY);
    expect(only.asked).toHaveLength(0);
    expect(only.run).toMatchObject({ status: 'skipped', error: null });
  });

  it('gives usage a new key once Anthropic assigns its product, with the same money and tokens', async () => {
    // Anthropic, 2026-12-22: a recent Enterprise row can have no product until a later refresh.
    // The database retires the first key (ingest_replaces_window.test.sql).
    const pull = async (now: Date) => {
      const impl = (async (url: RequestInfo | URL, init?: RequestInit) => {
        const r = handleMockRequest(String(url), Object.fromEntries(new Headers(init?.headers)), now);
        return new Response(JSON.stringify(r.body), { status: r.status });
      }) as typeof fetch;
      return syncRange(client(`${ENTERPRISE_KEY}-lateproduct`, impl), 'claude_enterprise', '2026-11-05', '2026-11-05', now.toISOString().slice(0, 10));
    };
    const early = await pull(new Date('2026-11-07T12:00:00Z'));
    const late = await pull(new Date('2026-11-20T12:00:00Z'));
    expect(new Set(early.usage.map((u) => u.product))).toEqual(new Set([null]));
    expect(new Set(late.usage.map((u) => u.product))).toEqual(new Set(['chat']));
    const tokens = (r: typeof early) => r.usage.reduce((t, u) => t + (u.input_tokens ?? 0) + (u.output_tokens ?? 0), 0);
    const money = (r: typeof early) => r.costs.reduce((t, c) => t + Number(c.amount), 0);
    expect(tokens(early)).toBe(139_000);
    expect(tokens(late)).toBe(139_000);
    expect(money(early)).toBeCloseTo(2.75, 6);
    expect(money(late)).toBeCloseTo(2.75, 6);
    const keys = (r: typeof early) => [...r.usage, ...r.costs, ...r.attribution].map((x) => x.dedupe_key);
    expect(keys(late).filter((k) => keys(early).includes(k))).toEqual([]);
    expect([...early.checks, ...late.checks].every((c) => c.status === 'ok')).toBe(true);
  });

  it('withholds cost, with evidence, when cost_type components do not add up to the combined cost', async () => {
    const { impl } = mockFetch();
    const r = await syncRange(client('sk-ant-admin01-demo-console.fault-mismatch', impl), 'anthropic_console', '2026-10-01', '2026-10-31', TODAY);
    const check = r.checks.find((c) => c.check === 'cost_type_vs_combined')!;
    // The mock adds one cent to one group on each of the 24 days with cost.
    expect(check).toMatchObject({ status: 'mismatch', mismatch_count: 24 });
    for (const m of check.mismatches) {
      expect(m.measure).toBe('amount');
      expect(centsToMicro(m.expected)! - centsToMicro(m.actual)!).toBe(1_000_000n); // one cent, in micro-cents
    }
    expect(r.costs).toHaveLength(0);
    expect(r.usage.length).toBeGreaterThan(0);
    expect(r.runs.find((x) => x.adapter === 'analytics_cost')).toMatchObject({ status: 'failed', error: { kind: 'reconciliation_mismatch' } });
    expect(r.warnings.join(' ')).toMatch(/was not loaded: the cost_type breakdown does not reconcile/);
  });

  it('keeps attribution that does not reconcile, but only as a warning, never touching cost', async () => {
    const { impl } = mockFetch();
    const r = await syncRange(client('sk-ant-admin01-demo-console.fault-actorgap', impl), 'anthropic_console', '2026-10-01', '2026-10-31', TODAY);
    expect(r.checks.find((c) => c.check === 'cost_type_vs_combined')?.status).toBe('ok');
    const check = r.checks.find((c) => c.check === 'actor_vs_primary')!;
    expect(check.status).toBe('mismatch');
    expect(new Set(check.mismatches.map((m) => m.measure))).toContain('uncached_input_tokens');
    expect(r.costs.reduce((s, c) => s + (centsToMicro(c.amount) ?? 0n), 0n)).toBe(1_000n * 1_000_000n);
    expect(r.attribution.some((a) => a.actor_email === 'bob@acme.test')).toBe(false);
    expect(r.runs.every((x) => x.status === 'ok')).toBe(true);
    expect(r.warnings.join(' ')).toMatch(/kept as supplementary data only/);
  });

  it('records a failed adapter but keeps the others', async () => {
    const { impl } = mockFetch([(url) => (url.includes('/analytics/cost') ? new Response('{"error":{"message":"boom"}}', { status: 500 }) : undefined)]);
    const c = new AnthropicAdminClient({ credential: { type: 'api_key', value: CONSOLE_KEY }, baseUrl: 'https://mock.anthropic.test', fetchImpl: impl, sleep: async () => {}, maxRetries: 1 });
    const r = await syncRange(c, 'anthropic_console', '2026-10-01', '2026-10-05', TODAY);
    expect(r.runs.find((x) => x.adapter === 'analytics_cost')).toMatchObject({ status: 'failed', error: { kind: 'server_error' } });
    expect(r.usage.length).toBeGreaterThan(0);
    expect(r.costs).toHaveLength(0);
    expect(r.checks.map((x) => x.status)).toEqual(['not_run', 'not_run']);
    expect(r.warnings.join(' ')).toMatch(/the cost pull failed/);
  });

  it('does not load cost it cannot verify when only the combined pull fails', async () => {
    const { impl } = mockFetch([(url) => (url.includes('/analytics/cost') && !url.includes('cost_type') && url.includes('service_tier')
      ? new Response('{"error":{"message":"boom"}}', { status: 500 }) : undefined)]);
    const c = new AnthropicAdminClient({ credential: { type: 'api_key', value: CONSOLE_KEY }, baseUrl: 'https://mock.anthropic.test', fetchImpl: impl, sleep: async () => {}, maxRetries: 1 });
    const r = await syncRange(c, 'anthropic_console', '2026-10-01', '2026-10-05', TODAY);
    expect(r.runs.find((x) => x.adapter === 'analytics_cost')).toMatchObject({ status: 'failed', error: { kind: 'unverified' } });
    expect(r.costs).toHaveLength(0);
  });

  it('stops on a bad credential instead of recording empty data', async () => {
    const { impl } = mockFetch();
    await expect(syncRange(client('sk-ant-admin01-unknown', impl), 'anthropic_console', '2026-10-01', '2026-10-05', TODAY)).rejects.toMatchObject({ kind: 'unauthorized' });
  });
});

describe('real-organization validation report', () => {
  it('passes both validations on consistent data and reports attribution coverage', async () => {
    const { impl, calls } = mockFetch();
    const v = await validateOrganization(client(CONSOLE_KEY, impl), '2026-10-01', '2026-10-31', TODAY, NOW);
    expect(calls.every((c) => c.headers['x-api-key'] === CONSOLE_KEY)).toBe(true);
    expect(v.validation_1_cost_type_reconciles.verdict).toBe('pass');
    expect(v.validation_2_actor_reconciles.verdict).toBe('pass');
    expect(v.totals.combined_cents).toEqual({ USD: '100000.000000' });
    expect(v.attribution.keyless_tokens_attributed_to_users).toBe(v.attribution.primary_tokens_without_api_key);
    expect(v.findings).toEqual([]);
    const text = summarise(v);
    expect(text).toMatch(/1\. cost_type components reconcile with the combined cost: PASS/);
    expect(JSON.stringify(v)).not.toMatch(/@acme\.test|sk-ant-/);
  });

  it('fails validation 1 with the mismatching groups as evidence', async () => {
    const { impl } = mockFetch();
    const v = await validateOrganization(client('sk-ant-admin01-demo-console.fault-mismatch', impl), '2026-10-01', '2026-10-31', TODAY, NOW);
    expect(v.validation_1_cost_type_reconciles.verdict).toBe('fail');
    expect(v.validation_1_cost_type_reconciles.windows[0].mismatches.length).toBeGreaterThan(0);
  });

  it('raises undocumented values and negative amounts as findings with their impact', async () => {
    const { impl } = mockFetch([(url) => {
      if (!url.includes('/analytics/cost') || !url.includes('cost_type')) return undefined;
      const res = handleMockRequest(url, { 'x-api-key': CONSOLE_KEY, 'anthropic-version': ANTHROPIC_VERSION, 'anthropic-beta': ANALYTICS_USAGE_COST_BETA }, NOW);
      const body = res.body as { data: Array<{ group: Record<string, unknown>; cost: Record<string, unknown> }> };
      body.data[0].group.service_tier = 'priority_reserved';
      body.data[1].cost.amount = '-5.000000';
      return new Response(JSON.stringify(body), { status: res.status });
    }]);
    const v = await validateOrganization(client(CONSOLE_KEY, impl), '2026-10-01', '2026-10-31', TODAY, NOW);
    const names = v.findings.map((f) => f.assumption);
    expect(names).toContain('service_tier is one of the documented values');
    expect(names).toContain('amounts are non-negative (negatives are not documented)');
    expect(v.findings.find((f) => f.assumption.startsWith('service_tier'))?.examples).toEqual(['priority_reserved']);
    // The altered rows no longer add up, so cost is withheld and validation 1 fails.
    expect(v.validation_1_cost_type_reconciles.verdict).toBe('fail');
  });
});

describe('dimension registry', () => {
  // The registry migration is the source of truth for which attrs keys may be written.
  const sql = ['20261224000000_dimension_registry.sql', '20261225000000_normaliser_v3.sql', '20270118000000_ingest_replaces_window.sql']
    .map((f) => readFileSync(new URL(`../../../supabase/migrations/${f}`, import.meta.url), 'utf8')).join('\n');
  const keys = (grain: string) => new Set([...sql.matchAll(new RegExp(`'${grain}', 'attrs:([a-z0-9_]+)`, 'g'))].map((m) => m[1]));
  const registered = { usage: keys('usage_fact'), attribution: keys('actor_attribution') };
  // connector_ingest adds this one to every row.
  const addedByIngest = ['connector_id'];

  it('registers every attrs key the normaliser writes', async () => {
    const { impl } = mockFetch();
    const consoleSync = await syncRange(client(CONSOLE_KEY, impl), 'anthropic_console', '2026-10-01', '2026-10-31', TODAY);
    const enterpriseSync = await syncRange(client(ENTERPRISE_KEY, impl), 'claude_enterprise', '2026-10-01', '2026-10-31', TODAY);
    // Edge cases the mock does not produce: deleted user, partial bucket, cost without usage, full activity.
    const g = { actor: { type: 'user_actor' as const, user_id: 'user_x', email_address: 'x@acme.test', deleted: true }, model: 'm', product: 'chat', workspace_id: 'wrkspc_x', api_key_id: 'apikey_x' };
    const edge = mergeUsageAndCost([], [{ starting_at: '2026-12-05T00:00:00Z', ending_at: '2026-12-06T00:00:00Z', group: g, cost: { amount: '1', currency: 'USD' } }],
      { family: 'claude_enterprise', dataRefreshedAt: '2026-12-05T12:00:00Z' });
    const activity = activityRows('2026-10-03', [{
      user: { id: 'user_x', email_address: 'x@acme.test' }, web_search_count: 3, rbac_group_name: 'Eng',
      claude_code_metrics: { core_metrics: { commit_count: 1 }, tool_actions: { edit: { accepted_count: 1, rejected_count: 0 } } },
    } as never]);
    const usageRows = [...consoleSync.usage, ...enterpriseSync.usage, ...enterpriseSync.activity, ...activity];
    const usageKeys = new Set(usageRows.flatMap((r) => Object.keys(r.attrs)));
    expect([...usageKeys].sort()).toEqual(expect.arrayContaining(['claude_code', 'rbac_group_name', 'web_search_count']));
    expect([...usageKeys, ...addedByIngest].filter((k) => !registered.usage.has(k))).toEqual([]);
    // Attribution rows: workspace_id and api_key_id become columns at ingest.
    const attrKeys = new Set([...consoleSync.attribution, ...enterpriseSync.attribution, ...edge].flatMap((r) => Object.keys(r.attrs)));
    expect([...attrKeys].sort()).toEqual(expect.arrayContaining(['actor_deleted', 'partial', 'usage_missing']));
    expect([...attrKeys].filter((k) => !['workspace_id', 'api_key_id'].includes(k) && !registered.attribution.has(k))).toEqual([]);
  });

  it('stamps the mapping version the registry describes', () => {
    expect(MAPPING_VERSION).toBe(3);
    expect(sql).toContain(`('anthropic_analytics_api', ${MAPPING_VERSION}, 'group.service_tier', 'service_tier'`);
    expect(sql).toContain(`('anthropic_analytics_api', ${MAPPING_VERSION}, 'group.cost_type',    'cost_type'`);
    expect(sql).toContain(`('anthropic_actor_attribution', ${MAPPING_VERSION}, 'group.actor',`);
    // Activity carries version 2 mappings forward to version 3.
    expect(sql).toMatch(/SELECT source_kind, 3, source_path[\s\S]+WHERE mapping_version = 2/);
  });
});

describe('mock fault switches', () => {
  const h = { 'x-api-key': CONSOLE_KEY, 'anthropic-version': ANTHROPIC_VERSION, 'anthropic-beta': ANALYTICS_USAGE_COST_BETA };
  const path = '/v1/organizations/me';
  it('rejects every key under /revoked and is unavailable under /outage', () => {
    expect(handleMockRequest(`https://m.test/functions/v1/anthropic-mock${path}`, h, NOW).status).toBe(200);
    expect(handleMockRequest(`https://m.test/functions/v1/anthropic-mock/revoked${path}`, h, NOW).status).toBe(401);
    const down = handleMockRequest(`https://m.test/functions/v1/anthropic-mock/outage${path}`, h, NOW);
    expect([down.status, down.headers?.['retry-after']]).toEqual([503, '1']);
  });
});
