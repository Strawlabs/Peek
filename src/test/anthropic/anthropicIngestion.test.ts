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
  keyFingerprint,
  mergeUsageAndCost,
  planWindows,
  probe,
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
    // 10 key days + 3 Claude Code days, no duplicates from the abandoned first pass.
    expect(res.rows).toHaveLength(13);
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

  it('ignores cost_type fan-out rows so cost is never counted twice', () => {
    const fanout: CostRow = { ...cost[0], group: { ...g, cost_type: 'tokens' } };
    const rows = mergeUsageAndCost(usage, [cost[0], fanout], { family: 'claude_enterprise', dataRefreshedAt: null });
    expect(rows).toHaveLength(1);
    expect(rows[0].reported_cost).toBe('1.25');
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

  it('syncs October for a Console org: $1,000.00 reported, matching the invoice API line', async () => {
    const { impl } = mockFetch();
    const r = await syncRange(client(CONSOLE_KEY, impl), 'anthropic_console', '2026-10-01', '2026-10-31', TODAY);
    expect(r.runs.every((x) => x.status === 'ok')).toBe(true);
    const keyRows = r.consumption.filter((c) => c.actor_kind === 'api_key');
    expect(keyRows).toHaveLength(20);
    const totalCents = r.consumption.reduce((s, c) => s + Math.round(Number(c.reported_cost ?? 0) * 100), 0);
    expect(totalCents).toBe(100_000);
    expect(new Set(r.consumption.map((c) => c.tool))).toEqual(new Set(['api']));
    expect(r.consumption.find((c) => c.actor_email === 'bob@acme.test')).toMatchObject({ product: 'claude_code', tool: 'api' });
    expect(new Set(r.consumption.map((c) => c.dedupe_key)).size).toBe(r.consumption.length);
    expect(r.complete_through).toBe('2026-12-06T09:00:00.000Z');
    expect(r.activity).toHaveLength(0);
  });

  it('syncs October for an Enterprise org with activity and summaries', async () => {
    const { impl } = mockFetch();
    const r = await syncRange(client(ENTERPRISE_KEY, impl), 'claude_enterprise', '2026-10-01', '2026-10-31', TODAY);
    expect(r.consumption.every((c) => c.tool === 'claude_app')).toBe(true);
    expect(r.consumption.filter((c) => c.reported_cost !== '0').map((c) => [c.actor_email, c.reported_cost])).toEqual([['contractor@other.test', '2.75']]);
    expect(r.activity.length).toBeGreaterThan(0);
    expect(r.activity.find((a) => a.actor_email === 'bob@acme.test')?.attrs.claude_code).toMatchObject({ commits: 2, lines_added: 180 });
    expect(r.summaries).toHaveLength(31);
    expect(r.warnings.join(' ')).toMatch(/Seat fees come from invoices/);
  });

  it('records a failed adapter but keeps the others', async () => {
    const { impl } = mockFetch([(url) => (url.includes('/analytics/cost') ? new Response('{"error":{"message":"boom"}}', { status: 500 }) : undefined)]);
    const c = new AnthropicAdminClient({ credential: { type: 'api_key', value: CONSOLE_KEY }, baseUrl: 'https://mock.anthropic.test', fetchImpl: impl, sleep: async () => {}, maxRetries: 1 });
    const r = await syncRange(c, 'anthropic_console', '2026-10-01', '2026-10-05', TODAY);
    expect(r.runs.find((x) => x.adapter === 'analytics_cost')).toMatchObject({ status: 'failed', error: { kind: 'server_error' } });
    expect(r.consumption.length).toBeGreaterThan(0);
    expect(r.consumption.every((x) => x.reported_cost === null)).toBe(true);
    expect(r.warnings.join(' ')).toMatch(/no reported cost/);
  });

  it('stops on a bad credential instead of recording empty data', async () => {
    const { impl } = mockFetch();
    await expect(syncRange(client('sk-ant-admin01-unknown', impl), 'anthropic_console', '2026-10-01', '2026-10-05', TODAY)).rejects.toMatchObject({ kind: 'unauthorized' });
  });
});

describe('dimension registry', () => {
  // The registry migration is the source of truth for which attrs keys may be written.
  const sql = readFileSync(new URL('../../../supabase/migrations/20261224000000_dimension_registry.sql', import.meta.url), 'utf8');
  const registered = new Set([...sql.matchAll(/'usage_fact', 'attrs:([a-z0-9_]+)/g)].map((m) => m[1]));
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
    const rows = [...consoleSync.consumption, ...enterpriseSync.consumption, ...enterpriseSync.activity, ...edge, ...activity];
    const written = new Set(rows.flatMap((r) => Object.keys(r.attrs)));
    expect([...written].sort()).toEqual(expect.arrayContaining(['actor_deleted', 'claude_code', 'partial', 'rbac_group_name', 'usage_missing', 'web_search_count']));
    const missing = [...written, ...addedByIngest].filter((k) => !registered.has(k));
    expect(missing).toEqual([]);
  });

  it('stamps the mapping version the registry describes', () => {
    expect(sql).toContain(`'anthropic_analytics_api', ${MAPPING_VERSION},`);
    expect(sql).toContain(`'anthropic_enterprise_activity', ${MAPPING_VERSION},`);
  });
});
