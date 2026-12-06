// Probe and sync for an Anthropic organization (Claude Console or Claude
// Enterprise). Pure orchestration over AnthropicAdminClient: no database, no
// storage, so it is unit-tested with a fake fetch and reused by the edge
// function.

import {
  ANALYTICS_USAGE_COST_BETA,
  AnthropicAdminClient,
  AnthropicApiError,
  type ErrorKind,
} from './client.ts';
import {
  activityRows,
  mergeUsageAndCost,
  type ConsumptionRow,
  type CostRow,
  type OrgFamily,
  type UsageRow,
  type UserActivityRow,
} from './normalize.ts';

export const EARLIEST_DATE = '2026-01-01';
export const MAX_SPAN_DAYS = 31;
export const LOOKBACK_DAYS = 365;
/** At most this many days per sync call, to stay inside one edge-function run. */
export const MAX_SYNC_DAYS = 93;

/** group_by for both endpoints: at most 5 dimensions. */
export const GROUP_BY = ['actor', 'model', 'product', 'workspace_id', 'api_key_id'] as const;

export type AdapterId = 'analytics_usage' | 'analytics_cost' | 'enterprise_activity' | 'enterprise_summaries' | 'organization_info';
export type CapabilityStatus = 'ok' | 'forbidden' | 'not_available' | 'unauthorized' | 'hipaa_unsupported' | 'error';

export interface Capability {
  adapter: AdapterId;
  status: CapabilityStatus;
  http_status: number | null;
  note: string | null;
}

export interface ProbeResult {
  family: OrgFamily;
  capabilities: Capability[];
  organization: { id: string | null; name: string | null };
  data_refreshed_at: string | null;
}

const DAY_MS = 86_400_000;
const isoDay = (d: Date) => d.toISOString().slice(0, 10);
const addDays = (dateStr: string, n: number) => isoDay(new Date(Date.parse(`${dateStr}T00:00:00Z`) + n * DAY_MS));
const daysBetween = (a: string, b: string) => Math.round((Date.parse(`${b}T00:00:00Z`) - Date.parse(`${a}T00:00:00Z`)) / DAY_MS);

export class SyncInputError extends Error {}

/** Validates an inclusive date range and splits it into API-sized windows. */
export function planWindows(start: string, end: string, today: string): Array<{ start: string; endExclusive: string }> {
  const re = /^\d{4}-\d{2}-\d{2}$/;
  if (!re.test(start) || !re.test(end) || Number.isNaN(Date.parse(start)) || Number.isNaN(Date.parse(end))) {
    throw new SyncInputError('Dates must be YYYY-MM-DD');
  }
  if (end < start) throw new SyncInputError('The end date is before the start date');
  if (start < EARLIEST_DATE) throw new SyncInputError(`Anthropic reports usage from ${EARLIEST_DATE} onwards`);
  if (start < addDays(today, -LOOKBACK_DAYS)) throw new SyncInputError(`Anthropic keeps ${LOOKBACK_DAYS} days of reports`);
  if (start > today) throw new SyncInputError('The start date is in the future');
  const lastDay = end > today ? today : end;
  if (daysBetween(start, lastDay) + 1 > MAX_SYNC_DAYS) {
    throw new SyncInputError(`Sync at most ${MAX_SYNC_DAYS} days at a time`);
  }
  const windows: Array<{ start: string; endExclusive: string }> = [];
  for (let s = start; s <= lastDay; s = addDays(s, MAX_SPAN_DAYS)) {
    const e = addDays(s, MAX_SPAN_DAYS - 1) < lastDay ? addDays(s, MAX_SPAN_DAYS - 1) : lastDay;
    windows.push({ start: s, endExclusive: addDays(e, 1) });
  }
  return windows;
}

function capabilityFrom(adapter: AdapterId, e: unknown): Capability {
  if (!(e instanceof AnthropicApiError)) return { adapter, status: 'error', http_status: null, note: 'Unexpected error' };
  const map: Partial<Record<ErrorKind, CapabilityStatus>> = {
    forbidden: 'forbidden',
    not_found: 'not_available',
    unauthorized: 'unauthorized',
    hipaa_unsupported: 'hipaa_unsupported',
  };
  return { adapter, status: map[e.kind] ?? 'error', http_status: e.status || null, note: e.message.slice(0, 300) };
}

/**
 * Detects what this credential can read, with one small request per adapter.
 * Enterprise is recognised by the activity summaries endpoint, which only
 * Claude Enterprise organizations have.
 */
export async function probe(client: AnthropicAdminClient, today: string): Promise<ProbeResult> {
  const caps: Capability[] = [];
  const weekAgo = addDays(today, -7);
  let refreshed: string | null = null;

  for (const [adapter, path] of [
    ['analytics_usage', '/v1/organizations/analytics/usage'],
    ['analytics_cost', '/v1/organizations/analytics/cost'],
  ] as const) {
    try {
      const page = await client.get<{ data_refreshed_at?: string | null }>(
        path,
        { starting_at: `${weekAgo}T00:00:00Z`, ending_at: `${today}T00:00:00Z`, limit: 1 },
        ANALYTICS_USAGE_COST_BETA,
      );
      refreshed = refreshed ?? page.data_refreshed_at ?? null;
      caps.push({ adapter, status: 'ok', http_status: 200, note: null });
    } catch (e) {
      if (e instanceof AnthropicApiError && e.kind === 'unauthorized') throw e;
      caps.push(capabilityFrom(adapter, e));
    }
  }

  let family: OrgFamily = 'anthropic_console';
  try {
    await client.get('/v1/organizations/analytics/summaries', { starting_date: weekAgo, limit: 1 });
    family = 'claude_enterprise';
    caps.push({ adapter: 'enterprise_summaries', status: 'ok', http_status: 200, note: null });
  } catch (e) {
    caps.push(capabilityFrom('enterprise_summaries', e));
  }

  if (family === 'claude_enterprise') {
    try {
      await client.get('/v1/organizations/analytics/users', { date: addDays(today, -3), limit: 1 });
      caps.push({ adapter: 'enterprise_activity', status: 'ok', http_status: 200, note: null });
    } catch (e) {
      // A too-recent date is a 400 that names the latest available day: the endpoint works.
      const recent = e instanceof AnthropicApiError && e.kind === 'bad_request' && /latest|available|recent/i.test(e.message);
      caps.push(recent ? { adapter: 'enterprise_activity', status: 'ok', http_status: 400, note: 'Data lags about a day' } : capabilityFrom('enterprise_activity', e));
    }
  }

  let organization = { id: null as string | null, name: null as string | null };
  try {
    const me = await client.get<{ id?: string; name?: string }>('/v1/organizations/me');
    organization = { id: me.id ?? null, name: me.name ?? null };
    caps.push({ adapter: 'organization_info', status: 'ok', http_status: 200, note: null });
  } catch (e) {
    caps.push(capabilityFrom('organization_info', e));
  }

  return { family, capabilities: caps, organization, data_refreshed_at: refreshed };
}

export interface AdapterRun {
  adapter: AdapterId;
  window_start: string;
  window_end: string; // inclusive
  status: 'ok' | 'failed' | 'skipped';
  pages: number;
  rows_read: number;
  data_refreshed_at: string | null;
  error: { kind: string; status: number | null; message: string } | null;
}

export interface SyncResult {
  family: OrgFamily;
  window_start: string;
  window_end: string;
  consumption: ConsumptionRow[];
  activity: ConsumptionRow[];
  summaries: Array<{ summary_date: string; metrics: Record<string, unknown> }>;
  runs: AdapterRun[];
  /** Earliest data_refreshed_at across the usage/cost exports read: data after it is partial. */
  complete_through: string | null;
  /** Raw API rows, kept as evidence. */
  evidence: { usage: UsageRow[]; cost: CostRow[]; activity: Record<string, UserActivityRow[]>; summaries: unknown[] };
  warnings: string[];
}

const errInfo = (e: unknown) =>
  e instanceof AnthropicApiError
    ? { kind: e.kind, status: e.status || null, message: e.message.slice(0, 300) }
    : { kind: 'error', status: null, message: 'Unexpected error' };

/** Pulls usage + cost (+ Enterprise activity and summaries) for an inclusive date range. */
export async function syncRange(
  client: AnthropicAdminClient,
  family: OrgFamily,
  start: string,
  end: string,
  today: string,
): Promise<SyncResult> {
  const windows = planWindows(start, end, today);
  const lastDay = addDays(windows[windows.length - 1].endExclusive, -1);
  const usage: UsageRow[] = [];
  const cost: CostRow[] = [];
  const runs: AdapterRun[] = [];
  const warnings: string[] = [];
  const watermarks: string[] = [];

  for (const w of windows) {
    const windowEnd = addDays(w.endExclusive, -1);
    const query = {
      starting_at: `${w.start}T00:00:00Z`,
      ending_at: `${w.endExclusive}T00:00:00Z`,
      time_bucket_width: '1d',
      group_by: GROUP_BY,
      order_by: 'time',
      order: 'asc',
      limit: 1000,
    };
    for (const [adapter, path, sink] of [
      ['analytics_usage', '/v1/organizations/analytics/usage', usage],
      ['analytics_cost', '/v1/organizations/analytics/cost', cost],
    ] as const) {
      try {
        const res = await client.getAll<UsageRow & CostRow>(path, query, ANALYTICS_USAGE_COST_BETA);
        (sink as Array<UsageRow & CostRow>).push(...res.rows);
        if (res.data_refreshed_at) watermarks.push(res.data_refreshed_at);
        else if (res.rows.length === 0) warnings.push(`${adapter}: no export covers ${w.start}..${windowEnd} yet`);
        runs.push({ adapter, window_start: w.start, window_end: windowEnd, status: 'ok', pages: res.pages, rows_read: res.rows.length, data_refreshed_at: res.data_refreshed_at, error: null });
      } catch (e) {
        if (e instanceof AnthropicApiError && e.kind === 'unauthorized') throw e;
        runs.push({ adapter, window_start: w.start, window_end: windowEnd, status: 'failed', pages: 0, rows_read: 0, data_refreshed_at: null, error: errInfo(e) });
      }
    }
  }

  const completeThrough = watermarks.length ? watermarks.sort()[0] : null;
  const usageOk = runs.some((r) => r.adapter === 'analytics_usage' && r.status === 'ok');
  const costOk = runs.some((r) => r.adapter === 'analytics_cost' && r.status === 'ok');
  if (usageOk && !costOk) warnings.push('Cost could not be read: consumption has tokens but no reported cost.');
  if (family === 'claude_enterprise') {
    warnings.push('Claude Enterprise: cost covers usage-based plans, or usage credits only on seat-based plans. Seat fees come from invoices.');
  }

  const consumption = mergeUsageAndCost(usage, cost, { family, dataRefreshedAt: completeThrough });

  const activity: ConsumptionRow[] = [];
  const activityEvidence: Record<string, UserActivityRow[]> = {};
  const summaries: Array<{ summary_date: string; metrics: Record<string, unknown> }> = [];
  const summaryEvidence: unknown[] = [];

  if (family === 'claude_enterprise') {
    // List User Activity: one day per call; data lags about a day.
    let read = 0;
    let pages = 0;
    let stoppedAt: string | null = null;
    let failure: AdapterRun['error'] = null;
    for (let d = start; d <= lastDay; d = addDays(d, 1)) {
      try {
        const res = await client.getAll<UserActivityRow>('/v1/organizations/analytics/users', { date: d, limit: 1000 });
        activityEvidence[d] = res.rows;
        activity.push(...activityRows(d, res.rows));
        read += res.rows.length;
        pages += res.pages;
      } catch (e) {
        if (e instanceof AnthropicApiError && e.kind === 'bad_request' && d >= addDays(today, -3)) {
          stoppedAt = d; // not available yet
          break;
        }
        failure = errInfo(e);
        break;
      }
    }
    if (stoppedAt) warnings.push(`Enterprise activity is available up to the day before ${stoppedAt}.`);
    runs.push({
      adapter: 'enterprise_activity', window_start: start, window_end: lastDay,
      status: failure ? 'failed' : 'ok', pages, rows_read: read, data_refreshed_at: null, error: failure,
    });

    try {
      const res = await client.getAll<Record<string, unknown>>('/v1/organizations/analytics/summaries', {
        starting_date: start, ending_date: addDays(lastDay, 1), limit: 100,
      });
      for (const s of res.rows) {
        const date = String(s.starting_at ?? '').slice(0, 10);
        if (!date) continue;
        summaryEvidence.push(s);
        const { starting_at: _s, ending_at: _e, ...metrics } = s;
        void _s; void _e;
        summaries.push({ summary_date: date, metrics });
      }
      runs.push({ adapter: 'enterprise_summaries', window_start: start, window_end: lastDay, status: 'ok', pages: res.pages, rows_read: res.rows.length, data_refreshed_at: null, error: null });
    } catch (e) {
      runs.push({ adapter: 'enterprise_summaries', window_start: start, window_end: lastDay, status: 'failed', pages: 0, rows_read: 0, data_refreshed_at: null, error: errInfo(e) });
    }
  }

  return {
    family,
    window_start: start,
    window_end: lastDay,
    consumption,
    activity,
    summaries,
    runs,
    complete_through: completeThrough,
    evidence: { usage, cost, activity: activityEvidence, summaries: summaryEvidence },
    warnings,
  };
}

/** Display-safe fingerprint: the key's family prefix and last four characters. */
export function keyFingerprint(value: string): string {
  const prefix = /^(sk-ant-[a-z]+\d*)-/.exec(value)?.[1] ?? value.slice(0, 6);
  return `${prefix}-…${value.slice(-4)}`;
}
