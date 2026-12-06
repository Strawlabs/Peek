// Real-organization validation of the normaliser v3 assumptions.
//
// Two assumptions are not documented in the Anthropic API reference (checked
// 2026-12-06), so they are measured, not trusted:
//   1. cost_type components add up, exactly, to the combined cost of each
//      primary group (model, product, workspace_id, api_key_id, service_tier).
//   2. The actor pull (actor, model, product, workspace_id, api_key_id) adds up
//      to the primary pull on the dimensions they share.
// The report also lists every place the data departs from what the
// normaliser assumes, so each can be raised with evidence instead of being
// silently worked around.
//
// Read-only: it uses the same GET requests as a sync and writes nothing.
// The report holds aggregates and provider IDs (workspace, API key, model);
// no email addresses and never the key.

import type { AnthropicAdminClient } from './client.ts';
import {
  type ApiGroup,
  type CostRow,
  type ReconciliationCheck,
  type UsageRow,
  centsToMicro,
} from './normalize.ts';
import { type ProbeResult, type SyncResult, probe, syncRange } from './sync.ts';

/** Values the API reference lists, checked 2026-12-06. */
export const DOCUMENTED = {
  service_tier: ['batch', 'flex', 'flex_discount', 'priority', 'priority_on_demand', 'standard'],
  cost_type: ['code_execution', 'session_usage', 'tokens', 'web_search'],
  actor_type: ['user_actor', 'api_actor', 'service_account_actor', 'workload_identity_actor'],
} as const;

export type Verdict = 'pass' | 'fail' | 'not_run';

export interface Finding {
  /** What we assumed, in one line. */
  assumption: string;
  /** How many rows or groups depart from it. */
  count: number;
  /** Up to 10 examples (keys or values), never personal data. */
  examples: string[];
  /** What it would change if left unhandled. */
  impact: string;
}

export interface ValidationReport {
  generated_at: string;
  range: { from: string; to: string };
  organization: ProbeResult['organization'];
  family: ProbeResult['family'];
  capabilities: ProbeResult['capabilities'];
  complete_through: string | null;
  validation_1_cost_type_reconciles: { verdict: Verdict; windows: ReconciliationCheck[] };
  validation_2_actor_reconciles: { verdict: Verdict; windows: ReconciliationCheck[] };
  totals: {
    /** Exact sums as decimal cent strings, per currency. */
    combined_cents: Record<string, string>;
    by_cost_type_cents: Record<string, string>;
    by_tier_and_cost_type_cents: Record<string, string>;
    actor_pull_cents: Record<string, string>;
  };
  attribution: {
    /** Primary-pull tokens (uncached input + output + cache read + cache writes). */
    primary_tokens: number;
    /** Actor-pull tokens by actor type; 'none' when the row has no actor. */
    actor_tokens_by_type: Record<string, number>;
    /** Primary usage with no API key (signed-in use, e.g. Console or Claude Code login). */
    primary_tokens_without_api_key: number;
    /** ... and how much of it the actor pull puts on a named user. */
    keyless_tokens_attributed_to_users: number;
  };
  findings: Finding[];
  runs: SyncResult['runs'];
  warnings: string[];
}

const fmtCents = (v: bigint) => {
  const neg = v < 0n;
  const a = neg ? -v : v;
  return `${neg ? '-' : ''}${a / 1_000_000n}.${String(a % 1_000_000n).padStart(6, '0')}`;
};

const tokens = (u: UsageRow['usage']) =>
  (u.uncached_input_tokens ?? 0) + (u.output_tokens ?? 0) + (u.cache_read_input_tokens ?? 0) +
  (u.cache_creation?.ephemeral_5m_input_tokens ?? 0) + (u.cache_creation?.ephemeral_1h_input_tokens ?? 0);

const verdictOf = (checks: ReconciliationCheck[]): Verdict =>
  checks.length === 0 || checks.every((c) => c.status === 'not_run')
    ? 'not_run'
    : checks.some((c) => c.status === 'mismatch') ? 'fail' : checks.some((c) => c.status === 'not_run') ? 'not_run' : 'pass';

function finding(assumption: string, impact: string, hits: string[]): Finding | null {
  if (hits.length === 0) return null;
  return { assumption, count: hits.length, examples: [...new Set(hits)].slice(0, 10), impact };
}

const groupLabel = (r: { starting_at: string; group: ApiGroup }) =>
  [r.starting_at.slice(0, 10), r.group.model, r.group.product, r.group.workspace_id, r.group.api_key_id, r.group.service_tier, r.group.cost_type]
    .map((p) => p ?? '-').join('|');

/** Builds the report from a finished sync. Pure, so it is tested against the mock. */
export function buildReport(p: ProbeResult, r: SyncResult, range: { from: string; to: string }, now: Date): ValidationReport {
  const ev = r.evidence;
  const sumBy = (rows: CostRow[], key: (c: CostRow) => string) => {
    const m = new Map<string, bigint>();
    for (const c of rows) m.set(key(c), (m.get(key(c)) ?? 0n) + (centsToMicro(c.cost.amount) ?? 0n));
    return Object.fromEntries([...m].sort().map(([k, v]) => [k, fmtCents(v)]));
  };
  const cur = (c: CostRow) => c.cost.currency ?? 'USD';

  // Attribution coverage.
  const primaryTokens = ev.usage.reduce((s, u) => s + tokens(u.usage), 0);
  const keyless = ev.usage.filter((u) => !u.group.api_key_id).reduce((s, u) => s + tokens(u.usage), 0);
  const byType: Record<string, number> = {};
  let keylessUsers = 0;
  for (const u of ev.actor_usage) {
    const t = u.group.actor?.type ?? 'none';
    byType[t] = (byType[t] ?? 0) + tokens(u.usage);
    if (!u.group.api_key_id && t === 'user_actor') keylessUsers += tokens(u.usage);
  }

  // Departures from what the normaliser assumes.
  const allCost = [...ev.cost, ...ev.cost_combined, ...ev.actor_cost];
  const allGroups = [...ev.usage, ...ev.actor_usage, ...allCost];
  const findings = [
    finding('service_tier is one of the documented values',
      'an undocumented tier would get its own cost cell but no price entry; rating and list-price checks would miss it',
      allGroups.filter((g) => g.group.service_tier != null && !(DOCUMENTED.service_tier as readonly string[]).includes(g.group.service_tier))
        .map((g) => String(g.group.service_tier))),
    finding('every primary row reports a service_tier',
      'rows with no tier share one cell, so differently priced usage could be combined',
      [...ev.usage, ...ev.cost, ...ev.cost_combined].filter((g) => g.group.service_tier == null).map(groupLabel)),
    finding('cost_type is one of the documented values',
      'an undocumented component is loaded as reported but has no pricing rule yet',
      ev.cost.filter((c) => c.group.cost_type != null && !(DOCUMENTED.cost_type as readonly string[]).includes(c.group.cost_type))
        .map((c) => String(c.group.cost_type))),
    finding('actor.type is one of the documented values',
      'an unknown actor type is stored as attribution with no principal kind',
      ev.actor_usage.filter((u) => u.group.actor && !(DOCUMENTED.actor_type as readonly string[]).includes(u.group.actor.type))
        .map((u) => String(u.group.actor!.type))),
    finding('amounts are non-negative (negatives are not documented)',
      'negative amounts are stored but never counted as usage; they need a documented meaning (credit? correction?) before reporting',
      allCost.filter((c) => (centsToMicro(c.cost.amount) ?? 0n) < 0n).map(groupLabel)),
    finding('amounts are decimal strings with at most 6 decimal places',
      'an unreadable amount stops the cost load for that window',
      allCost.filter((c) => centsToMicro(c.cost.amount) === null).map((c) => String(c.cost.amount))),
    finding('every amount is in USD',
      'cells stay in their native currency; reports need an FX source before they can add them',
      allCost.filter((c) => cur(c) !== 'USD').map(cur)),
    finding('list_amount is reported alongside amount',
      'without a list amount the discount cannot be shown for that cell',
      allCost.filter((c) => c.cost.list_amount == null).map(groupLabel)),
    finding('requests is null when grouped by cost_type (documented)',
      'none; recorded to confirm the reference',
      ev.cost.filter((c) => c.cost.requests != null).map(groupLabel)),
    finding('workspace_id is always reported (legacy null replaced by the real ID)',
      'usage with no workspace is keyed to the organization scope instead',
      allGroups.filter((g) => !g.group.workspace_id).map(groupLabel)),
  ].filter((f): f is Finding => f !== null);

  return {
    generated_at: now.toISOString(),
    range,
    organization: p.organization,
    family: p.family,
    capabilities: p.capabilities,
    complete_through: r.complete_through,
    validation_1_cost_type_reconciles: {
      verdict: verdictOf(r.checks.filter((c) => c.check === 'cost_type_vs_combined')),
      windows: r.checks.filter((c) => c.check === 'cost_type_vs_combined'),
    },
    validation_2_actor_reconciles: {
      verdict: verdictOf(r.checks.filter((c) => c.check === 'actor_vs_primary')),
      windows: r.checks.filter((c) => c.check === 'actor_vs_primary'),
    },
    totals: {
      combined_cents: sumBy(ev.cost_combined, cur),
      by_cost_type_cents: sumBy(ev.cost, (c) => `${cur(c)} ${c.group.cost_type ?? '(none)'}`),
      by_tier_and_cost_type_cents: sumBy(ev.cost, (c) => `${cur(c)} ${c.group.service_tier ?? '(none)'} ${c.group.cost_type ?? '(none)'}`),
      actor_pull_cents: sumBy(ev.actor_cost, cur),
    },
    attribution: {
      primary_tokens: primaryTokens,
      actor_tokens_by_type: byType,
      primary_tokens_without_api_key: keyless,
      keyless_tokens_attributed_to_users: keylessUsers,
    },
    findings,
    runs: r.runs,
    warnings: r.warnings,
  };
}

/** Probes, pulls the range (read-only) and builds the report. */
export async function validateOrganization(client: AnthropicAdminClient, from: string, to: string, today: string, now = new Date()): Promise<ValidationReport> {
  const p = await probe(client, today);
  const r = await syncRange(client, p.family, from, to, today);
  return buildReport(p, r, { from, to }, now);
}

/** A short plain-text summary for the terminal. */
export function summarise(v: ValidationReport): string {
  const line = (label: string, s: { verdict: Verdict; windows: ReconciliationCheck[] }) =>
    `${label}: ${s.verdict.toUpperCase()}  (${s.windows.map((w) => `${w.window_start}..${w.window_end} ${w.status}, ${w.groups_compared} groups, ${w.mismatch_count} mismatches`).join('; ')})`;
  const a = v.attribution;
  const pct = (n: number, d: number) => (d === 0 ? 'n/a' : `${((100 * n) / d).toFixed(2)}%`);
  return [
    `Organization: ${v.organization.name ?? '(name not readable)'} [${v.family}], ${v.range.from}..${v.range.to}, data complete through ${v.complete_through ?? 'unknown'}`,
    line('1. cost_type components reconcile with the combined cost', v.validation_1_cost_type_reconciles),
    line('2. actor pull reconciles with the primary pull', v.validation_2_actor_reconciles),
    `Combined cost (cents): ${JSON.stringify(v.totals.combined_cents)}; by tier and component: ${JSON.stringify(v.totals.by_tier_and_cost_type_cents)}`,
    `Attribution: primary tokens ${a.primary_tokens}; actor pull by type ${JSON.stringify(a.actor_tokens_by_type)}; ` +
      `keyless primary tokens ${a.primary_tokens_without_api_key}, of which on a named user ${a.keyless_tokens_attributed_to_users} (${pct(a.keyless_tokens_attributed_to_users, a.primary_tokens_without_api_key)})`,
    v.findings.length === 0
      ? 'No departures from the documented behaviour.'
      : `Departures from our assumptions (${v.findings.length}):\n` + v.findings.map((f) => `  - ${f.assumption}: ${f.count} (e.g. ${f.examples.slice(0, 3).join(', ')}). Impact: ${f.impact}`).join('\n'),
    ...v.warnings.map((w) => `Warning: ${w}`),
  ].join('\n');
}
