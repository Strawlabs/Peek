// A small, deterministic stand-in for Anthropic's reporting endpoints, used by
// unit tests and the local demo (edge function `anthropic-mock`). It follows
// the documented request and response shapes; the data is made up.
//
// Demo keys (never real):
//   sk-ant-admin01-demo-console-…      a Claude Console org (API usage)
//   sk-ant-api01-demo-enterprise-…     a Claude Enterprise org (seats + activity)
//   sk-ant-admin01-demo-noscope-…      a key without analytics access (403)
//   sk-ant-api01-demo-compliance-…     the Enterprise org's Compliance key (activity feed, groups)
//
// Keys may carry a switch: -mismatch and -actorgap break reconciliation, and
// -lateproduct reports the last 7 days with no product, as Anthropic does for
// Enterprise since 2026-12-22 (a later refresh assigns it). -xl answers for a
// bigger organization with four months of usage (mockLarge.ts).
//
// Fault switches, chosen by the base URL (to rehearse the scheduled path):
//   …/anthropic-mock/revoked/v1/…   every key is rejected (401), as if revoked in Anthropic
//   …/anthropic-mock/outage/v1/…    Anthropic is unavailable (503, retry-after 1)

import { LARGE_MEMBERS, LARGE_PEOPLE, LARGE_WORKSPACES, largeActiveUsers, largeActivity, largeApiKeys, largeAtomsForDay } from './mockLarge.ts';

export interface MockResponse {
  status: number;
  body: unknown;
  headers?: Record<string, string>;
}

type Family = 'console' | 'enterprise';
const DAY_MS = 86_400_000;
const addDays = (d: string, n: number) => new Date(Date.parse(`${d}T00:00:00Z`) + n * DAY_MS).toISOString().slice(0, 10);

const error = (status: number, type: string, message: string): MockResponse => ({
  status,
  body: { type: 'error', error: { type, message } },
});

function familyFor(key: string | null): Family | 'noscope' | 'compliance' | null {
  if (!key) return null;
  if (key.includes('demo-compliance')) return 'compliance';
  if (key.includes('demo-console')) return 'console';
  if (key.includes('demo-enterprise')) return 'enterprise';
  if (key.includes('demo-noscope')) return 'noscope';
  return null;
}

/**
 * One atom of usage at the finest grain the mock knows (every dimension the
 * API can group by that Peek uses), with its cost split by cost_type. Responses
 * aggregate atoms by the requested group_by, as the API does.
 */
export interface Atom {
  day: string;
  actor: Record<string, unknown>;
  model: string;
  product: string | null;
  workspace_id: string | null;
  api_key_id: string | null;
  service_tier: string;
  uncached: number;
  output: number;
  cacheRead: number;
  cache5m: number;
  cache1h?: number;
  webSearch: number;
  requests: number;
  /** cost_type -> [amount, list_amount] in cents. */
  costs: Record<string, [number, number]>;
}

const user = (id: string, email: string, name: string) => ({ type: 'user_actor', user_id: id, email_address: email, name, deleted: false });
const cents = (c: number) => c.toFixed(6);

/** Usage for one day. October 2026 matches the pilot fixtures' invoices. */
function atomsForDay(family: Family, day: string, large = false): Atom[] {
  if (large) return largeAtomsForDay(family, day);
  const d = Number(day.slice(8, 10));
  const atoms: Atom[] = [];
  if (family === 'console') {
    // The Platform team's "search" key: $50.00 a day on the first 20 days of
    // each month (list $62.50) = $1,000.00 in October, the invoice's API line.
    // Split across the standard and batch tiers, with some web search.
    if (d <= 20) {
      const key = { type: 'api_actor', api_key_id: 'apikey_01SEARCHPLATFORM' };
      atoms.push({
        day, actor: key, model: 'claude-sonnet', product: 'messages_api', workspace_id: 'wrkspc_01PLATFORM', api_key_id: 'apikey_01SEARCHPLATFORM',
        service_tier: 'standard', uncached: 6_000_000, output: 1_000_000, cacheRead: 3_000_000, cache5m: 200_000, webSearch: 20, requests: 2_000,
        costs: { tokens: [3000, 3750], web_search: [200, 200] },
      });
      atoms.push({
        day, actor: key, model: 'claude-sonnet', product: 'message_batches_api', workspace_id: 'wrkspc_01PLATFORM', api_key_id: 'apikey_01SEARCHPLATFORM',
        service_tier: 'batch', uncached: 3_000_000, output: 500_000, cacheRead: 1_000_000, cache5m: 50_000, webSearch: 0, requests: 1_000,
        costs: { tokens: [1800, 2300] },
      });
    }
    // Claude Code through the API by a developer signed in as a user (no API key): tokens, cost 0 in this demo org.
    if (d % 3 === 0) {
      atoms.push({
        day, actor: user('user_01BOB', 'bob@acme.test', 'Bob Example'), model: 'claude-sonnet', product: 'claude_code', workspace_id: 'wrkspc_01PLATFORM', api_key_id: null,
        service_tier: 'standard', uncached: 40_000, output: 12_000, cacheRead: 200_000, cache5m: 0, webSearch: 0, requests: 60, costs: { tokens: [0, 0] },
      });
    }
  } else {
    // Enterprise seat users. Seat-covered usage reports zero cost; only the
    // contractor's overage on usage credits has a cost.
    const seat = (who: Record<string, unknown>, product: string, uncached: number, output: number, cacheRead: number, requests: number, model = 'claude-sonnet', cost = 0): Atom => ({
      day, actor: who, model, product, workspace_id: null, api_key_id: null, service_tier: 'standard',
      uncached, output, cacheRead, cache5m: 0, webSearch: 0, requests, costs: { tokens: [cost, cost] },
    });
    if (d % 2 === 1) atoms.push(seat(user('user_01ALICE', 'alice@acme.test', 'Alice Example'), 'chat', 30_000, 9_000, 0, 40));
    if (d % 3 === 0) atoms.push(seat(user('user_01BOB', 'bob@acme.test', 'Bob Example'), 'claude_code', 20_000, 10_000, 50_000, 25));
    if (d === 4) atoms.push(seat(user('user_01DAVE', 'dave@acme.test', 'Dave Example'), 'chat', 1_000, 500, 0, 2));
    if (d === 5) atoms.push(seat(user('user_01CONTRACTOR', 'contractor@other.test', 'Contractor'), 'chat', 50_000, 50_000, 0, 12, 'claude-opus', 275));
  }
  return atoms;
}

const GROUPABLE = ['actor', 'model', 'product', 'workspace_id', 'api_key_id', 'service_tier'] as const;

/** Faults a test key can ask for, to exercise Peek's reconciliation checks. */
interface Faults {
  /** Each day, the combined cost of the first group is one cent higher than its components. */
  costTypeMismatch: boolean;
  /** The actor-grouped pulls leave out user-signed-in usage. */
  actorGap: boolean;
  /** From this day on, usage has no product yet; a later refresh assigns it (Anthropic, 2026-12-22). */
  noProductFrom: string | null;
  /** Answer for the larger organization. */
  large: boolean;
}

/** The analytics rows for one day, aggregated by group_by. */
function analyticsRows(family: Family, day: string, groupBy: string[], kind: 'usage' | 'cost', faults: Faults): unknown[] {
  const dims = GROUPABLE.filter((g) => groupBy.includes(g));
  const byCostType = kind === 'cost' && groupBy.includes('cost_type');
  let atoms = atomsForDay(family, day, faults.large);
  if (faults.noProductFrom && day >= faults.noProductFrom) atoms = atoms.map((a) => ({ ...a, product: null }));
  if (faults.actorGap && groupBy.includes('actor')) atoms = atoms.filter((a) => a.actor.type !== 'user_actor');
  const groups = new Map<string, { group: Record<string, unknown>; atoms: Atom[] }>();
  for (const a of atoms) {
    const group = Object.fromEntries(dims.map((g) => [g, a[g]]));
    const k = JSON.stringify(group);
    const cur = groups.get(k) ?? { group, atoms: [] };
    cur.atoms.push(a);
    groups.set(k, cur);
  }
  const base = { starting_at: `${day}T00:00:00Z`, ending_at: `${addDays(day, 1)}T00:00:00Z` };
  const out: unknown[] = [];
  let first = true;
  for (const { group, atoms: as } of [...groups.values()].sort((x, y) => JSON.stringify(x.group).localeCompare(JSON.stringify(y.group)))) {
    const sum = (f: (a: Atom) => number) => as.reduce((t, a) => t + f(a), 0);
    if (kind === 'usage') {
      out.push({ ...base, group, usage: {
        uncached_input_tokens: sum((a) => a.uncached), output_tokens: sum((a) => a.output),
        cache_read_input_tokens: sum((a) => a.cacheRead),
        cache_creation: { ephemeral_5m_input_tokens: sum((a) => a.cache5m), ephemeral_1h_input_tokens: sum((a) => a.cache1h ?? 0) },
        requests: sum((a) => a.requests), server_tool_use: { web_search_requests: sum((a) => a.webSearch) },
        total_tokens: sum((a) => a.uncached + a.output + a.cacheRead + a.cache5m + (a.cache1h ?? 0)),
      } });
    } else if (byCostType) {
      const types = [...new Set(as.flatMap((a) => Object.keys(a.costs)))].sort();
      for (const t of types) {
        out.push({ ...base, group: { ...group, cost_type: t }, cost: {
          amount: cents(sum((a) => a.costs[t]?.[0] ?? 0)), list_amount: cents(sum((a) => a.costs[t]?.[1] ?? 0)), currency: 'USD', requests: null,
        } });
      }
    } else {
      const extra = faults.costTypeMismatch && first ? 1 : 0;
      first = false;
      out.push({ ...base, group, cost: {
        amount: cents(sum((a) => Object.values(a.costs).reduce((t, c) => t + c[0], 0)) + extra),
        list_amount: cents(sum((a) => Object.values(a.costs).reduce((t, c) => t + c[1], 0))),
        currency: 'USD', requests: sum((a) => a.requests),
      } });
    }
  }
  return out;
}

function parseQuery(url: URL): Record<string, string | string[]> {
  const out: Record<string, string | string[]> = {};
  for (const [k, v] of url.searchParams.entries()) {
    if (k.endsWith('[]')) {
      const key = k.slice(0, -2);
      out[key] = [...((out[key] as string[]) ?? []), v];
    } else out[k] = v;
  }
  return out;
}

function paginate<T>(rows: T[], limit: number, page: string | undefined, refreshed?: string | null): MockResponse {
  const offset = page ? Number(atob(page)) : 0;
  if (!Number.isInteger(offset) || offset < 0) return error(400, 'invalid_request_error', 'Invalid page cursor');
  const slice = rows.slice(offset, offset + limit);
  const more = offset + limit < rows.length;
  return {
    status: 200,
    body: { data: slice, has_more: more, next_page: more ? btoa(String(offset + limit)) : null, ...(refreshed !== undefined ? { data_refreshed_at: refreshed } : {}) },
  };
}

// ---------------------------------------------------------------------------
// Directory and Compliance Activity Feed (Enterprise)
// ---------------------------------------------------------------------------
const MEMBERS = [
  { type: 'user', id: 'user_01ALICE', email: 'alice@acme.test', name: 'Alice', role: 'owner', added_at: '2026-01-05T10:00:00Z' },
  { type: 'user', id: 'user_01BOB', email: 'Bob@Acme.test', name: 'Bob', role: 'user', added_at: '2026-02-01T10:00:00Z' },
  { type: 'user', id: 'user_01DAVE', email: 'dave@acme.test', name: 'Dave', role: 'user', added_at: '2026-03-01T10:00:00Z' },
];
const GROUPS = [
  { type: 'rbac_group', id: 'rbac_grp_01ENG', name: 'Engineering', source_type: 'scim', role_ids: ['rbac_role_01USER'], created_at: '2026-01-02T00:00:00Z', updated_at: '2026-09-01T00:00:00Z' },
  { type: 'rbac_group', id: 'rbac_grp_01FIN', name: 'Finance', source_type: 'direct', role_ids: null, created_at: '2026-01-02T00:00:00Z', updated_at: '2026-01-02T00:00:00Z' },
];
const GROUP_MEMBERS: Record<string, Array<{ rbac_group_id: string; user_id: string; email: string; created_at: string }>> = {
  rbac_grp_01ENG: [
    { rbac_group_id: 'rbac_grp_01ENG', user_id: 'user_01BOB', email: 'bob@acme.test', created_at: '2026-02-02T00:00:00Z' },
    { rbac_group_id: 'rbac_grp_01ENG', user_id: 'user_01DAVE', email: 'dave@acme.test', created_at: '2026-03-02T00:00:00Z' },
  ],
  rbac_grp_01FIN: [{ rbac_group_id: 'rbac_grp_01FIN', user_id: 'user_01ALICE', email: 'alice@acme.test', created_at: '2026-01-06T00:00:00Z' }],
};
const ORG_UUID = '0f0e0d0c-1111-4222-8333-444455556666';

/**
 * Activity Feed records for one day. Some carry fields that are not metadata
 * (a chat title, a file name, an IP address, a user agent) so tests can prove
 * they are dropped.
 */
function activitiesForDay(day: string): Array<Record<string, unknown>> {
  const n = Number(day.slice(8, 10));
  const base = (id: string, hour: number, type: string, actor: Record<string, unknown>, extra: Record<string, unknown>) => ({
    id: `activity_${day.replace(/-/g, '')}_${id}`, created_at: `${day}T${String(hour).padStart(2, '0')}:15:00Z`,
    organization_id: 'org_01DEMOENT', organization_uuid: ORG_UUID, actor, type, ...extra,
  });
  const alice = { type: 'user_actor', id: 'user_01ALICE', email_address: 'Alice@Acme.test', ip_address: '203.0.113.7', user_agent: 'Mozilla/5.0' };
  const out = [
    base('a', 9, 'claude_chat_created', alice, { claude_chat_id: `claude_chat_${n}A`, chat_name: 'Q3 board pack draft' }),
    base('b', 11, 'claude_file_uploaded', alice, { claude_chat_id: `claude_chat_${n}A`, claude_file_id: `claude_file_${n}B`, file_name: 'salaries.xlsx' }),
  ];
  if (n % 5 === 0) {
    out.push(base('c', 15, 'claude_organization_settings_updated', { type: 'admin_api_key_actor', api_key_id: 'apikey_01ADMIN' }, { setting_name: 'web_search', previous_value: 'off', new_value: 'on' }));
  }
  return out;
}

// Claude Console Admin API listings. The search key is the one with usage;
// the batch key has none yet (a suggestion before usage), the old key expired.
const DEFAULT_WORKSPACE = { type: 'workspace', id: 'wrkspc_01DEFAULT', name: 'Default', created_at: '2026-01-01T00:00:00Z', archived_at: null, display_color: '#999999' };
const MOCK_WORKSPACES = [
  { type: 'workspace', id: 'wrkspc_01PLATFORM', name: 'Platform', created_at: '2026-01-05T00:00:00Z', archived_at: null, display_color: '#6C5BB9' },
  { type: 'workspace', id: 'wrkspc_01RESEARCH', name: 'Research', created_at: '2026-03-01T00:00:00Z', archived_at: null, display_color: '#3A7D5C' },
  { type: 'workspace', id: 'wrkspc_01OLD', name: 'Old prototypes', created_at: '2026-01-02T00:00:00Z', archived_at: '2026-06-30T00:00:00Z', display_color: '#888888' },
];
function mockApiKeys(now: Date) {
  // The search key expires 10 days from now, so the reminder shows in the demo.
  const soon = new Date(now.getTime() + 10 * DAY_MS).toISOString().replace(/\.\d{3}Z$/, 'Z');
  return [
    { type: 'api_key', id: 'apikey_01SEARCHPLATFORM', name: 'search-prod', partial_key_hint: 'sk-ant-api03-R2D...igAA', status: 'active',
      created_at: '2026-01-05T00:00:00Z', created_by: { id: 'user_01ADMIN', type: 'user' }, expires_at: soon,
      scope: { type: 'workspace', workspace_id: 'wrkspc_01PLATFORM' } },
    { type: 'api_key', id: 'apikey_01BATCHRESEARCH', name: 'research-batch', partial_key_hint: 'sk-ant-api03-K9x...q1BB', status: 'active',
      created_at: '2026-11-20T00:00:00Z', created_by: { id: 'user_01ADMIN', type: 'user' }, expires_at: null,
      scope: { type: 'workspace', workspace_id: 'wrkspc_01RESEARCH' } },
    { type: 'api_key', id: 'apikey_01OLDPROTO', name: 'prototype', partial_key_hint: null, status: 'expired',
      created_at: '2026-01-02T00:00:00Z', created_by: null, expires_at: '2026-04-01T00:00:00Z',
      scope: { type: 'workspace', workspace_id: 'wrkspc_01OLD' } },
  ];
}

function paginateById<T extends { id?: string; user_id?: string }>(rows: T[], limit: number, afterId: string | undefined): MockResponse {
  const idOf = (r: T) => (r.id ?? r.user_id)!;
  const start = afterId ? rows.findIndex((r) => idOf(r) === afterId) + 1 : 0;
  if (afterId && start === 0) return error(400, 'invalid_request_error', 'Invalid after_id');
  const slice = rows.slice(start, start + limit);
  return { status: 200, body: { data: slice, has_more: start + limit < rows.length, first_id: slice[0] ? idOf(slice[0]) : null, last_id: slice.length ? idOf(slice[slice.length - 1]) : null } };
}

function directoryRequest(path: string, family: Family | 'noscope' | 'compliance', q: Record<string, string | string[]>, large: boolean): MockResponse | null {
  const limit = (dflt: number, max: number) => Math.min(Math.max(Number(q.limit ?? dflt) || dflt, 1), max);
  if (path === '/v1/organizations/users') {
    if (family !== 'enterprise') return error(403, 'permission_error', 'Missing required scopes. Needed one of: [read:members, read:org_audit]');
    return paginateById(large ? LARGE_MEMBERS : MEMBERS, limit(20, 1000), q.after_id as string | undefined);
  }
  const members = /^\/v1\/organizations\/rbac_groups\/([^/]+)\/members$/.exec(path);
  if (path === '/v1/organizations/rbac_groups' || members) {
    if (family !== 'compliance') return error(403, 'permission_error', 'Missing required scopes. Needed one of: [read:rbac_groups, read:org_audit]');
    if (members) {
      const rows = GROUP_MEMBERS[decodeURIComponent(members[1])];
      if (!rows) return error(404, 'not_found_error', 'Not found');
      return paginateById(rows, limit(20, 1000), q.after_id as string | undefined);
    }
    return paginate(GROUPS, limit(20, 1000), q.page as string | undefined);
  }
  if (path.startsWith('/v1/compliance/')) {
    if (family !== 'compliance') return error(403, 'permission_error', 'Missing required scopes. Needed one of: [read:compliance_activities, read:org_audit]');
    if (path === '/v1/compliance/organizations') {
      return paginate([{ uuid: ORG_UUID, name: 'Acme (demo)', organization_type: 'claude_enterprise', created_at: '2026-01-01T00:00:00Z' }], limit(20, 100), q.page as string | undefined);
    }
    if (path === '/v1/compliance/activities') {
      const gte = q['created_at.gte'] ? Date.parse(String(q['created_at.gte'])) : -Infinity;
      const lt = q['created_at.lt'] ? Date.parse(String(q['created_at.lt'])) : Infinity;
      if (Number.isNaN(gte) || Number.isNaN(lt)) return error(400, 'invalid_request_error', 'created_at filters must be RFC 3339');
      const rows: Array<Record<string, unknown>> = [];
      for (let d = '2026-10-01'; d <= '2026-12-06'; d = addDays(d, 1)) rows.push(...activitiesForDay(d));
      const inRange = rows.filter((r) => { const t = Date.parse(String(r.created_at)); return t >= gte && t < lt; })
        .sort((a, b) => String(b.created_at).localeCompare(String(a.created_at))); // newest first
      return paginateById(inRange as Array<{ id: string }>, limit(100, 5000), q.after_id as string | undefined);
    }
    return error(404, 'not_found_error', 'Not found');
  }
  return null;
}

/**
 * Handles one GET. `now` is injectable so tests are deterministic.
 * The data watermark is 3 hours before `now`.
 */
export function handleMockRequest(urlText: string, headers: Record<string, string | null | undefined>, now: Date = new Date()): MockResponse {
  const url = new URL(urlText);
  // Works behind a prefix such as /functions/v1/anthropic-mock.
  const at = Math.max(url.pathname.indexOf('/v1/organizations'), url.pathname.indexOf('/v1/compliance'));
  const path = at >= 0 ? url.pathname.slice(at) : url.pathname;
  const prefix = at >= 0 ? url.pathname.slice(0, at) : '';
  if (prefix.endsWith('/revoked')) return error(401, 'authentication_error', 'invalid x-api-key');
  if (prefix.endsWith('/outage')) return { ...error(503, 'overloaded_error', 'Overloaded'), headers: { 'retry-after': '1' } };
  const key = headers['x-api-key'] ?? headers['authorization']?.replace(/^Bearer\s+/i, '') ?? null;
  const family = familyFor(key);
  if (!family) return error(401, 'authentication_error', 'invalid x-api-key');
  if (!headers['anthropic-version']) return error(400, 'invalid_request_error', 'anthropic-version header is required');

  const large = (key ?? '').includes('-xl');
  const q = parseQuery(url);
  const today = now.toISOString().slice(0, 10);
  const refreshed = new Date(now.getTime() - 3 * 3_600_000).toISOString();

  if (path === '/v1/organizations/api_keys' || path === '/v1/organizations/workspaces') {
    if (family !== 'console') return error(403, 'permission_error', 'This key cannot manage the organization');
    const lim = Math.min(Math.max(Number(q.limit ?? 20) || 20, 1), 1000);
    if (path.endsWith('/workspaces')) {
      const listed = large ? LARGE_WORKSPACES : [DEFAULT_WORKSPACE, ...MOCK_WORKSPACES];
      const all = q.include_default === 'true' ? listed : listed.filter((w) => w.name !== 'Default');
      const rows = all.filter((w) => q.include_archived === 'true' || !w.archived_at);
      return paginateById(rows, lim, q.after_id as string | undefined);
    }
    return paginateById<{ id: string }>(large ? largeApiKeys() : mockApiKeys(now), lim, q.after_id as string | undefined);
  }

  const dir = directoryRequest(path, family, q, large);
  if (dir) return dir;
  if (family === 'compliance') {
    return error(403, 'permission_error', 'Missing required scopes. Got: [read:compliance_activities, read:compliance_org_data, read:rbac_groups] Needed one of: [read:analytics]');
  }

  if (path === '/v1/organizations/me') {
    if (family !== 'console') return error(403, 'permission_error', 'This key cannot read organization info');
    return { status: 200, body: large ? { id: 'org_01MERIDIANCONSOLE', type: 'organization', name: 'Meridian API (synthetic)' }
      : { id: 'org_01DEMOCONSOLE', type: 'organization', name: 'Acme Platform (demo)' } };
  }

  if (path === '/v1/organizations/analytics/usage' || path === '/v1/organizations/analytics/cost') {
    if (family === 'noscope') return error(403, 'permission_error', 'This API key does not have access to analytics. It needs the read:analytics scope.');
    if (!String(headers['anthropic-beta'] ?? '').includes('analytics-usage-cost-2026-08-24')) {
      return error(400, 'invalid_request_error', 'This endpoint requires the analytics-usage-cost-2026-08-24 beta header');
    }
    const start = String(q.starting_at ?? '').slice(0, 10);
    const endExcl = String(q.ending_at ?? '').slice(0, 10) || addDays(start, 31);
    if (!start) return error(400, 'invalid_request_error', 'starting_at is required');
    if (start < '2026-01-01') return error(400, 'invalid_request_error', 'starting_at must be no earlier than 2026-01-01T00:00:00Z');
    if ((Date.parse(endExcl) - Date.parse(start)) / DAY_MS > 31) return error(400, 'invalid_request_error', 'The range may span at most 31 days');

    const watermarkDay = refreshed.slice(0, 10);
    const groupBy = Array.isArray(q.group_by) ? q.group_by : q.group_by ? [String(q.group_by)] : [];
    const counted = groupBy.filter((g) => g !== 'cost_type' && g !== 'token_type');
    if (counted.length > 5) return error(400, 'invalid_request_error', 'group_by accepts at most 5 values, not counting cost_type and token_type');
    if (path.endsWith('/usage') && groupBy.includes('cost_type')) return error(400, 'invalid_request_error', 'cost_type is not a valid group_by value for usage');
    const faults: Faults = { costTypeMismatch: (key ?? '').includes('-mismatch'), actorGap: (key ?? '').includes('-actorgap'),
      noProductFrom: (key ?? '').includes('-lateproduct') ? addDays(today, -7) : null, large };
    const rows: unknown[] = [];
    for (let d = start; d < endExcl && d <= watermarkDay; d = addDays(d, 1)) {
      rows.push(...analyticsRows(family, d, groupBy, path.endsWith('/usage') ? 'usage' : 'cost', faults));
    }
    const limit = Math.min(Math.max(Number(q.limit ?? 20) || 20, 1), 1000);
    return paginate(rows, limit, q.page as string | undefined, rows.length || start <= watermarkDay ? refreshed : null);
  }

  if (path === '/v1/organizations/analytics/summaries' || path === '/v1/organizations/analytics/users') {
    if (family !== 'enterprise') return error(404, 'not_found_error', 'The Claude Enterprise Analytics API is not available for this organization');
    const latest = addDays(today, -2);
    if (path.endsWith('/users')) {
      const date = String(q.date ?? '');
      if (!date) return error(400, 'invalid_request_error', 'date is required');
      if (date > latest) return error(400, 'invalid_request_error', `Data for ${date} is not available yet; the latest available day is ${latest}`);
      const users = large ? largeActivity(date) : atomsForDay('enterprise', date)
        .filter((r) => r.actor.type === 'user_actor')
        .map((r) => {
          const a = r.actor as { user_id: string; email_address: string };
          const code = r.product === 'claude_code';
          return {
            user: { type: 'user', id: a.user_id, email_address: a.email_address },
            chat_metrics: { message_count: code ? 0 : r.requests, distinct_conversation_count: code ? 0 : 3 },
            cowork_metrics: { message_count: 0, distinct_session_count: 0 },
            // Dave has Chat and Cowork unified: his messages are split between the two parts.
            ...(a.user_id === 'user_01DAVE' ? { chat_metrics: { message_count: 0, distinct_conversation_count: 0 },
              chat_cowork_unified_metrics: { chat: { message_count: 1, distinct_conversation_count: 1 }, sessions: { message_count: 1, distinct_session_count: 1 } } } : {}),
            claude_code_metrics: {
              core_metrics: { commit_count: code ? 2 : 0, pull_request_count: code ? 1 : 0, distinct_session_count: code ? 2 : 0, lines_of_code: { added_count: code ? 180 : 0, removed_count: code ? 40 : 0 } },
              tool_actions: { edit_tool: { accepted_count: code ? 12 : 0, rejected_count: code ? 1 : 0 } },
            },
            web_search_count: 0,
          };
        });
      return paginate(users, Math.min(Number(q.limit ?? 100) || 100, 1000), q.page as string | undefined);
    }
    const s = String(q.starting_date ?? '');
    const e = String(q.ending_date ?? '') || addDays(latest, 1);
    if (e > today) return error(400, 'invalid_request_error', 'ending_date must be at most today');
    if (s > latest) return error(400, 'invalid_request_error', `Data for ${s} is not available yet; the latest available day is ${latest}`);
    const out: unknown[] = [];
    for (let d = s; d && d < e && d <= latest; d = addDays(d, 1)) {
      const active = large ? largeActiveUsers(d, 1) : atomsForDay('enterprise', d).length;
      out.push({ starting_at: `${d}T00:00:00Z`, ending_at: `${addDays(d, 1)}T00:00:00Z`, assigned_seat_count: large ? LARGE_PEOPLE.length : 5, pending_invite_count: 0, daily_active_user_count: active, weekly_active_user_count: large ? largeActiveUsers(d, 7) : 4, monthly_active_user_count: large ? largeActiveUsers(d, 30) : 4 });
    }
    return paginate(out, Math.min(Number(q.limit ?? 100) || 100, 1000), q.page as string | undefined);
  }

  return error(404, 'not_found_error', `Unknown path ${path}`);
}
