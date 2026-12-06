// A small, deterministic stand-in for Anthropic's reporting endpoints, used by
// unit tests and the local demo (edge function `anthropic-mock`). It follows
// the documented request and response shapes; the data is made up.
//
// Demo keys (never real):
//   sk-ant-admin01-demo-console-…      a Claude Console org (API usage)
//   sk-ant-api01-demo-enterprise-…     a Claude Enterprise org (seats + activity)
//   sk-ant-admin01-demo-noscope-…      a key without analytics access (403)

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

function familyFor(key: string | null): Family | 'noscope' | null {
  if (!key) return null;
  if (key.includes('demo-console')) return 'console';
  if (key.includes('demo-enterprise')) return 'enterprise';
  if (key.includes('demo-noscope')) return 'noscope';
  return null;
}

interface DayRow {
  day: string;
  group: Record<string, unknown>;
  uncached: number;
  output: number;
  cacheRead: number;
  cache5m: number;
  requests: number;
  costCents: string; // fractional cents, 6 dp
  listCents: string;
}

const user = (id: string, email: string, name: string) => ({ type: 'user_actor', user_id: id, email_address: email, name, deleted: false });
const cents = (c: number) => c.toFixed(6);

/** Usage for one day. October 2026 matches the pilot fixtures' invoices. */
function rowsForDay(family: Family, day: string): DayRow[] {
  const d = Number(day.slice(8, 10));
  const rows: DayRow[] = [];
  if (family === 'console') {
    // The Platform team's "search" key: $50.00 a day on the first 20 days of
    // each month (list $62.50) = $1,000.00 in October, the invoice's API line.
    if (d <= 20) {
      rows.push({
        day,
        group: { actor: { type: 'api_actor', api_key_id: 'apikey_01SEARCHPLATFORM' }, model: 'claude-sonnet', product: 'messages_api', workspace_id: 'wrkspc_01PLATFORM', api_key_id: 'apikey_01SEARCHPLATFORM' },
        uncached: 9_000_000, output: 1_500_000, cacheRead: 4_000_000, cache5m: 250_000, requests: 3_000,
        costCents: cents(5000), listCents: cents(6250),
      });
    }
    // Claude Code through the API by a developer, billed on usage: tokens only, cost reported at 0 in this demo org.
    if (d % 3 === 0) {
      rows.push({
        day,
        group: { actor: user('user_01BOB', 'bob@acme.test', 'Bob Example'), model: 'claude-sonnet', product: 'claude_code', workspace_id: 'wrkspc_01PLATFORM', api_key_id: null },
        uncached: 40_000, output: 12_000, cacheRead: 200_000, cache5m: 0, requests: 60,
        costCents: cents(0), listCents: cents(0),
      });
    }
  } else {
    // Enterprise seat users. Seat-covered usage reports zero cost; only the
    // contractor's overage on usage credits has a cost.
    if (d % 2 === 1) {
      rows.push({ day, group: { actor: user('user_01ALICE', 'alice@acme.test', 'Alice Example'), model: 'claude-sonnet', product: 'chat', workspace_id: null, api_key_id: null },
        uncached: 30_000, output: 9_000, cacheRead: 0, cache5m: 0, requests: 40, costCents: cents(0), listCents: cents(0) });
    }
    if (d % 3 === 0) {
      rows.push({ day, group: { actor: user('user_01BOB', 'bob@acme.test', 'Bob Example'), model: 'claude-sonnet', product: 'claude_code', workspace_id: null, api_key_id: null },
        uncached: 20_000, output: 10_000, cacheRead: 50_000, cache5m: 0, requests: 25, costCents: cents(0), listCents: cents(0) });
    }
    if (d === 4) {
      rows.push({ day, group: { actor: user('user_01DAVE', 'dave@acme.test', 'Dave Example'), model: 'claude-sonnet', product: 'chat', workspace_id: null, api_key_id: null },
        uncached: 1_000, output: 500, cacheRead: 0, cache5m: 0, requests: 2, costCents: cents(0), listCents: cents(0) });
    }
    if (d === 5) {
      rows.push({ day, group: { actor: user('user_01CONTRACTOR', 'contractor@other.test', 'Contractor'), model: 'claude-opus', product: 'chat', workspace_id: null, api_key_id: null },
        uncached: 50_000, output: 50_000, cacheRead: 0, cache5m: 0, requests: 12, costCents: cents(275), listCents: cents(275) });
    }
  }
  return rows;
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

/**
 * Handles one GET. `now` is injectable so tests are deterministic.
 * The data watermark is 3 hours before `now`.
 */
export function handleMockRequest(urlText: string, headers: Record<string, string | null | undefined>, now: Date = new Date()): MockResponse {
  const url = new URL(urlText);
  // Works behind a prefix such as /functions/v1/anthropic-mock.
  const at = url.pathname.indexOf('/v1/organizations');
  const path = at >= 0 ? url.pathname.slice(at) : url.pathname;
  const key = headers['x-api-key'] ?? headers['authorization']?.replace(/^Bearer\s+/i, '') ?? null;
  const family = familyFor(key);
  if (!family) return error(401, 'authentication_error', 'invalid x-api-key');
  if (!headers['anthropic-version']) return error(400, 'invalid_request_error', 'anthropic-version header is required');

  const q = parseQuery(url);
  const today = now.toISOString().slice(0, 10);
  const refreshed = new Date(now.getTime() - 3 * 3_600_000).toISOString();

  if (path === '/v1/organizations/me') {
    if (family !== 'console') return error(403, 'permission_error', 'This key cannot read organization info');
    return { status: 200, body: { id: 'org_01DEMOCONSOLE', type: 'organization', name: 'Acme Platform (demo)' } };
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
    const rows: unknown[] = [];
    for (let d = start; d < endExcl && d <= watermarkDay; d = addDays(d, 1)) {
      for (const r of rowsForDay(family, d)) {
        const base = { starting_at: `${d}T00:00:00Z`, ending_at: `${addDays(d, 1)}T00:00:00Z`, group: r.group };
        if (path.endsWith('/usage')) {
          rows.push({
            ...base,
            usage: {
              uncached_input_tokens: r.uncached,
              output_tokens: r.output,
              cache_read_input_tokens: r.cacheRead,
              cache_creation: { ephemeral_5m_input_tokens: r.cache5m, ephemeral_1h_input_tokens: 0 },
              requests: r.requests,
              server_tool_use: { web_search_requests: 0 },
              total_tokens: r.uncached + r.output + r.cacheRead + r.cache5m,
            },
          });
        } else {
          rows.push({ ...base, cost: { amount: r.costCents, list_amount: r.listCents, currency: 'USD', requests: r.requests } });
        }
      }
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
      const users = rowsForDay('enterprise', date)
        .filter((r) => (r.group.actor as { type: string }).type === 'user_actor')
        .map((r) => {
          const a = r.group.actor as { user_id: string; email_address: string };
          const code = r.group.product === 'claude_code';
          return {
            user: { type: 'user', id: a.user_id, email_address: a.email_address },
            chat_metrics: { message_count: code ? 0 : r.requests, distinct_conversation_count: code ? 0 : 3 },
            cowork_metrics: { message_count: 0, distinct_session_count: 0 },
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
    const out: unknown[] = [];
    for (let d = s; d && d < e && d <= latest; d = addDays(d, 1)) {
      const active = rowsForDay('enterprise', d).length;
      out.push({ starting_at: `${d}T00:00:00Z`, ending_at: `${addDays(d, 1)}T00:00:00Z`, assigned_seat_count: 5, pending_invite_count: 0, daily_active_user_count: active, weekly_active_user_count: 4, monthly_active_user_count: 4 });
    }
    return paginate(out, Math.min(Number(q.limit ?? 100) || 100, 1000), q.page as string | undefined);
  }

  return error(404, 'not_found_error', `Unknown path ${path}`);
}
