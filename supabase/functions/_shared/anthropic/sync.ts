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
  ATTRIBUTION_GROUP_BY,
  PRIMARY_COST_GROUP_BY,
  PRIMARY_GROUP_BY,
  activityRows,
  checkNotRun,
  mergeUsageAndCost,
  primaryCostRows,
  primaryUsageRows,
  reconcileAttribution,
  reconcileCostTypes,
  type ConsumptionRow,
  type CostFactRow,
  type CostRow,
  type ReconciliationCheck,
  type OrgFamily,
  type UsageRow,
  type UserActivityRow,
} from './normalize.ts';
import { probeMembers } from './directory.ts';
import { probeAdminListing } from './admin.ts';

export const EARLIEST_DATE = '2026-01-01';
export const MAX_SPAN_DAYS = 31;
export const LOOKBACK_DAYS = 365;
/** At most this many days per sync call, to stay inside one edge-function run. */
export const MAX_SYNC_DAYS = 93;


export type AdapterId =
  | 'analytics_usage' | 'analytics_cost' | 'analytics_cost_combined' | 'actor_usage' | 'actor_cost'
  | 'enterprise_activity' | 'enterprise_summaries' | 'organization_info'
  | 'directory_members' | 'directory_groups' | 'directory_group_members' | 'compliance_organizations' | 'compliance_activities'
  | 'admin_api_keys' | 'admin_workspaces';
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
    // Members (read:members) attribute usage to teams; optional, so a 403 only limits.
    caps.push(await probeMembers(client));
  }

  // Claude Console: API keys and workspaces, to suggest bindings and remind before keys expire.
  if (family === 'anthropic_console') caps.push(...await probeAdminListing(client));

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
  /** Primary pull, usage: one row per day and primary group (consumption). */
  usage: ConsumptionRow[];
  /** Primary pull, cost by component: loaded only for windows whose cost_type check passed (cost_fact). */
  costs: CostFactRow[];
  /** Actor pull: supplementary attribution, never a financial source (actor_attribution). */
  attribution: ConsumptionRow[];
  activity: ConsumptionRow[];
  summaries: Array<{ summary_date: string; metrics: Record<string, unknown> }>;
  /** Reconciliation checks, one of each per window. */
  checks: ReconciliationCheck[];
  runs: AdapterRun[];
  /** Earliest data_refreshed_at across the usage/cost exports read: data after it is partial. */
  complete_through: string | null;
  /** Raw API rows, kept as evidence. */
  evidence: {
    usage: UsageRow[]; cost: CostRow[]; cost_combined: CostRow[]; actor_usage: UsageRow[]; actor_cost: CostRow[];
    activity: Record<string, UserActivityRow[]>; summaries: unknown[];
  };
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
  const ev: SyncResult['evidence'] = { usage: [], cost: [], cost_combined: [], actor_usage: [], actor_cost: [], activity: {}, summaries: [] };
  const verifiedCost: CostRow[] = [];
  const checks: ReconciliationCheck[] = [];
  const runs: AdapterRun[] = [];
  const warnings: string[] = [];
  const watermarks: string[] = [];

  // Five pulls per window. Only the first two feed the ledger: usage, and cost
  // by component once it reconciles with the combined cost.
  const pulls = [
    ['analytics_usage', '/v1/organizations/analytics/usage', PRIMARY_GROUP_BY],
    ['analytics_cost', '/v1/organizations/analytics/cost', PRIMARY_COST_GROUP_BY],
    ['analytics_cost_combined', '/v1/organizations/analytics/cost', PRIMARY_GROUP_BY],
    ['actor_usage', '/v1/organizations/analytics/usage', ATTRIBUTION_GROUP_BY],
    ['actor_cost', '/v1/organizations/analytics/cost', ATTRIBUTION_GROUP_BY],
  ] as const;

  for (const w of windows) {
    const windowEnd = addDays(w.endExclusive, -1);
    const win: [string, string] = [w.start, windowEnd];
    const got: Partial<Record<(typeof pulls)[number][0], Array<UsageRow & CostRow>>> = {};
    const runAt: Partial<Record<string, AdapterRun>> = {};
    for (const [adapter, path, groupBy] of pulls) {
      const query = {
        starting_at: `${w.start}T00:00:00Z`,
        ending_at: `${w.endExclusive}T00:00:00Z`,
        time_bucket_width: '1d',
        group_by: groupBy,
        order_by: 'time',
        order: 'asc',
        limit: 1000,
      };
      try {
        const res = await client.getAll<UsageRow & CostRow>(path, query, ANALYTICS_USAGE_COST_BETA);
        got[adapter] = res.rows;
        if (res.data_refreshed_at) watermarks.push(res.data_refreshed_at);
        else if (res.rows.length === 0) warnings.push(`${adapter}: no export covers ${w.start}..${windowEnd} yet`);
        runAt[adapter] = { adapter, window_start: w.start, window_end: windowEnd, status: 'ok', pages: res.pages, rows_read: res.rows.length, data_refreshed_at: res.data_refreshed_at, error: null };
      } catch (e) {
        if (e instanceof AnthropicApiError && e.kind === 'unauthorized') throw e;
        runAt[adapter] = { adapter, window_start: w.start, window_end: windowEnd, status: 'failed', pages: 0, rows_read: 0, data_refreshed_at: null, error: errInfo(e) };
      }
    }
    ev.usage.push(...(got.analytics_usage ?? []));
    ev.cost.push(...(got.analytics_cost ?? []));
    ev.cost_combined.push(...(got.analytics_cost_combined ?? []));
    ev.actor_usage.push(...(got.actor_usage ?? []));
    ev.actor_cost.push(...(got.actor_cost ?? []));

    // Cost by component is loaded only when it reconciles with the combined total.
    if (got.analytics_cost && got.analytics_cost_combined) {
      const check = reconcileCostTypes(got.analytics_cost, got.analytics_cost_combined, win);
      checks.push(check);
      if (check.status === 'ok') {
        verifiedCost.push(...got.analytics_cost);
      } else {
        runAt.analytics_cost = { ...runAt.analytics_cost!, status: 'failed',
          error: { kind: 'reconciliation_mismatch', status: null,
                   message: `cost_type components do not add up to the combined cost in ${check.mismatch_count} case(s); cost for ${w.start}..${windowEnd} was not loaded` } };
        warnings.push(`Cost for ${w.start}..${windowEnd} was not loaded: the cost_type breakdown does not reconcile with the combined cost (${check.mismatch_count} mismatches). See the reconciliation check.`);
      }
    } else {
      checks.push(checkNotRun('cost_type_vs_combined', win, 'a cost pull failed'));
      if (got.analytics_cost) {
        runAt.analytics_cost = { ...runAt.analytics_cost!, status: 'failed',
          error: { kind: 'unverified', status: null, message: `the combined cost pull failed, so cost for ${w.start}..${windowEnd} could not be verified and was not loaded` } };
        warnings.push(`Cost for ${w.start}..${windowEnd} was not loaded: it could not be checked against the combined cost.`);
      } else {
        warnings.push(`Cost for ${w.start}..${windowEnd} was not loaded: the cost pull failed.`);
      }
    }

    if (got.analytics_usage && got.analytics_cost_combined && got.actor_usage && got.actor_cost) {
      const check = reconcileAttribution(
        { usage: got.analytics_usage, combinedCost: got.analytics_cost_combined },
        { usage: got.actor_usage, cost: got.actor_cost }, win);
      checks.push(check);
      if (check.status === 'mismatch') {
        warnings.push(`Actor attribution for ${w.start}..${windowEnd} does not reconcile with the primary pull (${check.mismatch_count} mismatches); it is kept as supplementary data only.`);
      }
    } else {
      checks.push(checkNotRun('actor_vs_primary', win, 'a pull it needs failed'));
    }
    for (const [adapter] of pulls) if (runAt[adapter]) runs.push(runAt[adapter]!);
  }

  const completeThrough = watermarks.length ? watermarks.sort()[0] : null;
  if (family === 'claude_enterprise') {
    warnings.push('Claude Enterprise: cost covers usage-based plans, or usage credits only on seat-based plans. Seat fees come from invoices.');
  }

  const usage = primaryUsageRows(ev.usage, { family, dataRefreshedAt: completeThrough });
  const costs = primaryCostRows(verifiedCost, { dataRefreshedAt: completeThrough });
  const attribution = mergeUsageAndCost(ev.actor_usage, ev.actor_cost, { family, dataRefreshedAt: completeThrough });

  const activity: ConsumptionRow[] = [];
  const activityEvidence = ev.activity;
  const summaries: Array<{ summary_date: string; metrics: Record<string, unknown> }> = [];
  const summaryEvidence = ev.summaries;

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

    // Summaries end before ending_date, which can be at most today: today has no summary yet.
    const summariesEnd = lastDay < today ? addDays(lastDay, 1) : today;
    const summariesRun = (over: Partial<AdapterRun>): AdapterRun => ({
      adapter: 'enterprise_summaries', window_start: start, window_end: lastDay,
      status: 'ok', pages: 0, rows_read: 0, data_refreshed_at: null, error: null, ...over });
    if (start >= summariesEnd) {
      runs.push(summariesRun({ status: 'skipped' }));
      warnings.push('Enterprise daily summaries for today are available from tomorrow.');
    } else try {
      const res = await client.getAll<Record<string, unknown>>('/v1/organizations/analytics/summaries', {
        starting_date: start, ending_date: summariesEnd, limit: 100,
      });
      for (const s of res.rows) {
        const date = String(s.starting_at ?? '').slice(0, 10);
        if (!date) continue;
        summaryEvidence.push(s);
        const { starting_at: _s, ending_at: _e, ...metrics } = s;
        void _s; void _e;
        summaries.push({ summary_date: date, metrics });
      }
      runs.push(summariesRun({ pages: res.pages, rows_read: res.rows.length }));
    } catch (e) {
      // A start so recent that no day is available yet is not a failure.
      const tooRecent = e instanceof AnthropicApiError && e.kind === 'bad_request' && start >= addDays(today, -3);
      runs.push(summariesRun(tooRecent ? { status: 'skipped' } : { status: 'failed', error: errInfo(e) }));
      if (tooRecent) warnings.push(`Enterprise daily summaries are not available from ${start} yet.`);
    }
  }

  return {
    family,
    window_start: start,
    window_end: lastDay,
    usage,
    costs,
    attribution,
    activity,
    summaries,
    checks,
    runs,
    complete_through: completeThrough,
    evidence: ev,
    warnings,
  };
}

/** Display-safe fingerprint: the key's family prefix and last four characters. */
export function keyFingerprint(value: string): string {
  const prefix = /^(sk-ant-[a-z]+\d*)-/.exec(value)?.[1] ?? value.slice(0, 6);
  return `${prefix}-…${value.slice(-4)}`;
}
