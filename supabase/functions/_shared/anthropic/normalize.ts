// Turns Anthropic reporting rows into Peek ledger rows.
//
// Rules (see docs/architecture/anthropic-ingestion.md):
//   * Usage and cost rows for the same day and group are merged into ONE
//     batch row: tokens from /analytics/usage, reported_cost and list_cost from
//     /analytics/cost. connector_ingest stores the tokens in consumption and
//     the cost in cost_fact. Reported cost is evidence, not the bill: invoices
//     stay the authority, and on seat-based Enterprise plans it covers usage
//     credits only.
//   * A missing measure stays null ("not reported"); 0 means "reported as zero".
//   * consumed_quantity uses the same basis as the Claude Team spend export
//     (uncached input + output tokens), so seat fees split on one unit.

export type OrgFamily = 'anthropic_console' | 'claude_enterprise';

export interface ApiActor {
  type: 'user_actor' | 'service_account_actor' | 'federated_actor' | 'api_actor';
  user_id?: string;
  email_address?: string | null;
  name?: string | null;
  deleted?: boolean;
  service_account_id?: string;
  api_key_id?: string;
  subject?: string | null;
  provider?: { type?: string } | null;
}

export interface ApiGroup {
  actor?: ApiActor | null;
  model?: string | null;
  product?: string | null;
  workspace_id?: string | null;
  api_key_id?: string | null;
  service_tier?: string | null;
  cost_type?: string | null;
}

export interface UsageRow {
  starting_at: string;
  ending_at: string;
  group: ApiGroup;
  usage: {
    uncached_input_tokens?: number | null;
    output_tokens?: number | null;
    cache_read_input_tokens?: number | null;
    cache_creation?: { ephemeral_5m_input_tokens?: number | null; ephemeral_1h_input_tokens?: number | null } | null;
    requests?: number | null;
    server_tool_use?: { web_search_requests?: number | null } | null;
    total_tokens?: number | null;
  };
}

export interface CostRow {
  starting_at: string;
  ending_at: string;
  group: ApiGroup;
  cost: { amount: string; list_amount?: string | null; currency?: string | null; requests?: number | null };
}

export interface UserActivityRow {
  user: { id: string; email_address: string } | null;
  chat_metrics?: { message_count?: number | null; distinct_conversation_count?: number | null } | null;
  cowork_metrics?: { message_count?: number | null; distinct_session_count?: number | null } | null;
  /** Activity while Chat and Cowork are unified. Separate from chat_metrics and cowork_metrics, never a copy of them. */
  chat_cowork_unified_metrics?: {
    chat?: { message_count?: number | null } | null;
    sessions?: { message_count?: number | null } | null;
  } | null;
  claude_code_metrics?: {
    core_metrics?: {
      commit_count?: number | null;
      pull_request_count?: number | null;
      distinct_session_count?: number | null;
      lines_of_code?: { added_count?: number | null; removed_count?: number | null } | null;
    } | null;
    tool_actions?: Record<string, { accepted_count?: number | null; rejected_count?: number | null } | null> | null;
  } | null;
  web_search_count?: number | null;
  rbac_group_name?: string | null;
  last_activity_date?: string | null;
}

/** Same shape pilot_ingest/connector_ingest read (see _shared/pilot). */
export interface ConsumptionRow {
  usage_date: string;
  vendor: string;
  publisher: string | null;
  tool: string;
  product: string | null;
  model: string | null;
  actor_email: string | null;
  actor_subject: string | null;
  /** Principal kind (target-architecture-v3 §4.3); whether a key is shared is a binding, not a kind. */
  actor_kind: 'user' | 'api_key' | 'service_account' | 'workload_identity' | null;
  input_tokens: number | null;
  output_tokens: number | null;
  cache_read_tokens: number | null;
  cache_write_tokens: number | null;
  /** Cache writes by lifetime; their sum is cache_write_tokens (priced differently). */
  cache_write_5m_tokens: number | null;
  cache_write_1h_tokens: number | null;
  web_search_requests: number | null;
  requests: number | null;
  messages: number | null;
  consumed_quantity: string | null;
  consumed_unit: string | null;
  reported_cost: string | null;
  reported_currency: string | null;
  /** Cost at list price (the API's list_amount), in currency units. reported_cost is post-discount, pre-credit. */
  list_cost: string | null;
  attrs: Record<string, unknown>;
  dedupe_key: string;
  /** Version of this source-to-ledger mapping (consumption.mapping_version). */
  mapping_version: number;
  /** Provider pricing tier (primary pull only). */
  service_tier?: string | null;
}

/**
 * 3: the primary financial pull groups by service_tier (cost also by
 *    cost_type) instead of actor; usage and cost are separate rows; actor-level
 *    rows come from a separate attribution pull.
 * 2: cache writes split by lifetime, web searches and list cost as fields, and
 *    cost stored apart from usage (cost_fact).
 * 1: the first normaliser.
 */
export const MAPPING_VERSION = 3;

/** One reported cost component for one primary group and day (cost_fact). */
export interface CostFactRow {
  usage_date: string;
  model: string | null;
  product: string | null;
  workspace_id: string | null;
  api_key_id: string | null;
  service_tier: string | null;
  cost_type: string;
  /** Post-discount, pre-credit, in currency units. */
  amount: string;
  list_amount: string | null;
  currency: string;
  partial: boolean;
  dedupe_key: string;
  mapping_version: number;
}

const API_PRODUCTS = new Set(['messages_api', 'message_batches_api', 'managed_agents_api', 'claude_console']);
const APP_PRODUCTS = new Set([
  'chat', 'cowork', 'chat_cowork_unified', 'office_agent', 'claude_in_chrome', 'claude_design', 'claude_tag', 'claude-tag',
]);

/**
 * Which tool (offering) the usage belongs to. Claude Code is billed through the
 * API on a Console org but runs on seats in Claude Enterprise.
 */
export function toolForProduct(product: string | null | undefined, family: OrgFamily): string {
  const p = (product ?? '').toLowerCase();
  if (API_PRODUCTS.has(p)) return 'api';
  if (APP_PRODUCTS.has(p)) return 'claude_app';
  return family === 'anthropic_console' ? 'api' : 'claude_app';
}

/** "41280.000000" cents -> "412.8" dollars, exactly (no floats). */
export function centsToDollars(cents: string | null | undefined): string | null {
  if (cents === null || cents === undefined) return null;
  const m = /^(-?)(\d+)(?:\.(\d+))?$/.exec(String(cents).trim());
  if (!m) return null;
  const [, sign, intPart, frac = ''] = m;
  const padded = intPart.padStart(3, '0');
  const dollars = padded.slice(0, -2).replace(/^0+(?=\d)/, '');
  const fraction = (padded.slice(-2) + frac).replace(/0+$/, '');
  const value = fraction ? `${dollars}.${fraction}` : dollars;
  return value === '0' ? '0' : sign + value;
}

function actorKey(actor: ApiActor | null | undefined): string {
  if (!actor) return 'none';
  switch (actor.type) {
    case 'user_actor': return `user:${actor.user_id ?? ''}`;
    case 'service_account_actor': return `svac:${actor.service_account_id ?? ''}`;
    case 'api_actor': return `apikey:${actor.api_key_id ?? ''}`;
    case 'federated_actor': return `fed:${actor.provider?.type ?? ''}:${actor.subject ?? ''}`;
    default: return 'unknown';
  }
}

function actorIdentity(actor: ApiActor | null | undefined): Pick<ConsumptionRow, 'actor_email' | 'actor_subject' | 'actor_kind'> {
  if (!actor) return { actor_email: null, actor_subject: null, actor_kind: null };
  if (actor.type === 'user_actor') {
    const email = actor.email_address ? actor.email_address.trim().toLowerCase() : null;
    return { actor_email: email, actor_subject: email ?? actor.user_id ?? null, actor_kind: 'user' };
  }
  if (actor.type === 'service_account_actor') return { actor_email: null, actor_subject: actor.service_account_id ?? null, actor_kind: 'service_account' };
  if (actor.type === 'api_actor') return { actor_email: null, actor_subject: actor.api_key_id ?? null, actor_kind: 'api_key' };
  // federated_actor: a workload authenticated through workload identity federation.
  return { actor_email: null, actor_subject: actor.subject ?? null, actor_kind: 'workload_identity' };
}

const day = (iso: string) => iso.slice(0, 10);
const num = (v: number | null | undefined) => (typeof v === 'number' && Number.isFinite(v) ? v : null);

function groupKey(start: string, g: ApiGroup): string {
  return [day(start), g.model ?? '', g.product ?? '', g.workspace_id ?? '', actorKey(g.actor), g.api_key_id ?? ''].join('|');
}

export interface MergeOptions {
  family: OrgFamily;
  /** Rows whose bucket ends after this are marked partial. */
  dataRefreshedAt: string | null;
}

/** Adds two measures; one that was not reported adds nothing, and two unreported stay null. */
const plus = (a: number | null | undefined, b: number | null | undefined): number | null => {
  const x = num(a); const y = num(b);
  return x === null ? y : y === null ? x : x + y;
};

function addUsage(a: UsageRow, b: UsageRow): UsageRow {
  const x = a.usage; const y = b.usage;
  return { ...a, usage: {
    uncached_input_tokens: plus(x.uncached_input_tokens, y.uncached_input_tokens),
    output_tokens: plus(x.output_tokens, y.output_tokens),
    cache_read_input_tokens: plus(x.cache_read_input_tokens, y.cache_read_input_tokens),
    cache_creation: x.cache_creation || y.cache_creation ? {
      ephemeral_5m_input_tokens: plus(x.cache_creation?.ephemeral_5m_input_tokens, y.cache_creation?.ephemeral_5m_input_tokens),
      ephemeral_1h_input_tokens: plus(x.cache_creation?.ephemeral_1h_input_tokens, y.cache_creation?.ephemeral_1h_input_tokens),
    } : null,
    requests: plus(x.requests, y.requests),
    server_tool_use: { web_search_requests: plus(x.server_tool_use?.web_search_requests, y.server_tool_use?.web_search_requests) },
    total_tokens: plus(x.total_tokens, y.total_tokens),
  } };
}

function addCost(a: CostRow, b: CostRow): CostRow {
  const sum = (x: string | null | undefined, y: string | null | undefined) => {
    const p = centsToMicro(x); const q = centsToMicro(y);
    return p === null || q === null ? null : microToCents(p + q);
  };
  // A total is known only when both parts are, in one currency. Attribution is
  // supplementary, so an unknown total ('' reads as null) never stops the sync.
  const amount = (a.cost.currency ?? 'USD') === (b.cost.currency ?? 'USD') ? sum(a.cost.amount, b.cost.amount) ?? '' : '';
  return { ...a, cost: { ...a.cost, amount, list_amount: sum(a.cost.list_amount, b.cost.list_amount), requests: plus(a.cost.requests, b.cost.requests) } };
}

/**
 * Merges the actor pull's daily usage and combined cost into one attribution row
 * per day and group. Supplementary data: never loaded as money. Rows that can't
 * be told apart (no actor, or a federated workload with no subject) are added up.
 */
export function mergeUsageAndCost(usage: UsageRow[], cost: CostRow[], opts: MergeOptions): ConsumptionRow[] {
  const byKey = new Map<string, { u?: UsageRow; c?: CostRow }>();
  for (const u of usage) {
    const k = groupKey(u.starting_at, u.group);
    const cur = byKey.get(k);
    byKey.set(k, { ...cur, u: cur?.u ? addUsage(cur.u, u) : u });
  }
  for (const c of cost) {
    // Without cost_type grouping each group has one combined cost row.
    if (c.group.cost_type) continue;
    const k = groupKey(c.starting_at, c.group);
    const cur = byKey.get(k);
    byKey.set(k, { ...cur, c: cur?.c ? addCost(cur.c, c) : c });
  }

  const watermark = opts.dataRefreshedAt ? Date.parse(opts.dataRefreshedAt) : null;
  const rows: ConsumptionRow[] = [];
  for (const [key, { u, c }] of [...byKey.entries()].sort(([a], [b]) => a.localeCompare(b))) {
    const src = (u ?? c)!;
    const g = src.group;
    const usage = u?.usage;
    const input = num(usage?.uncached_input_tokens);
    const output = num(usage?.output_tokens);
    const cw5m = usage?.cache_creation ? num(usage.cache_creation.ephemeral_5m_input_tokens) : null;
    const cw1h = usage?.cache_creation ? num(usage.cache_creation.ephemeral_1h_input_tokens) : null;
    // The total is reported only when both parts are, so it always equals their sum.
    const cacheWrite = cw5m !== null && cw1h !== null ? cw5m + cw1h : null;
    const reported = centsToDollars(c?.cost.amount);
    const attrs: Record<string, unknown> = { source: 'anthropic_actor_attribution' };
    if (g.workspace_id) attrs.workspace_id = g.workspace_id;
    if (g.api_key_id) attrs.api_key_id = g.api_key_id;
    if (g.actor) {
      attrs.actor_type = g.actor.type;
      if (g.actor.type === 'user_actor') {
        if (g.actor.user_id) attrs.user_id = g.actor.user_id;
        if (g.actor.deleted) attrs.actor_deleted = true;
      }
    }
    const list = centsToDollars(c?.cost.list_amount ?? null);
    if (watermark !== null && Date.parse(src.ending_at) > watermark) attrs.partial = true;
    if (!u) attrs.usage_missing = true;

    rows.push({
      usage_date: day(src.starting_at),
      vendor: 'Anthropic',
      publisher: 'Anthropic',
      tool: toolForProduct(g.product, opts.family),
      product: g.product ?? null,
      model: g.model ?? null,
      ...actorIdentity(g.actor),
      input_tokens: input,
      output_tokens: output,
      cache_read_tokens: num(usage?.cache_read_input_tokens),
      cache_write_tokens: cacheWrite,
      cache_write_5m_tokens: cw5m,
      cache_write_1h_tokens: cw1h,
      web_search_requests: usage ? num(usage.server_tool_use?.web_search_requests) : null,
      requests: num(usage?.requests ?? c?.cost.requests),
      messages: null,
      consumed_quantity: input !== null && output !== null ? String(input + output) : null,
      consumed_unit: input !== null && output !== null ? 'tokens' : null,
      reported_cost: reported,
      reported_currency: reported !== null ? (c?.cost.currency ?? 'USD') : null,
      list_cost: reported !== null ? list : null,
      attrs,
      dedupe_key: key,
      mapping_version: MAPPING_VERSION,
    });
  }
  return rows;
}

/** One activity row per user per day from the Enterprise List User Activity endpoint. */
export function activityRows(date: string, rows: UserActivityRow[]): ConsumptionRow[] {
  const out: ConsumptionRow[] = [];
  for (const r of rows) {
    if (!r.user) continue; // aggregate rows
    const email = r.user.email_address?.trim().toLowerCase() || null;
    const chat = num(r.chat_metrics?.message_count);
    const cowork = num(r.cowork_metrics?.message_count);
    const unifiedChat = num(r.chat_cowork_unified_metrics?.chat?.message_count);
    const unifiedSessions = num(r.chat_cowork_unified_metrics?.sessions?.message_count);
    const reported = [chat, cowork, unifiedChat, unifiedSessions].filter((v): v is number => v !== null);
    const core = r.claude_code_metrics?.core_metrics;
    let accepted = 0;
    let rejected = 0;
    for (const t of Object.values(r.claude_code_metrics?.tool_actions ?? {})) {
      accepted += num(t?.accepted_count) ?? 0;
      rejected += num(t?.rejected_count) ?? 0;
    }
    const attrs: Record<string, unknown> = { source: 'anthropic_enterprise_activity', user_id: r.user.id };
    if (core) {
      attrs.claude_code = {
        commits: num(core.commit_count),
        pull_requests: num(core.pull_request_count),
        sessions: num(core.distinct_session_count),
        lines_added: num(core.lines_of_code?.added_count),
        lines_removed: num(core.lines_of_code?.removed_count),
        tool_accepts: accepted,
        tool_rejects: rejected,
      };
    }
    if (num(r.web_search_count)) attrs.web_search_count = r.web_search_count;
    if (r.rbac_group_name) attrs.rbac_group_name = r.rbac_group_name;
    out.push({
      usage_date: date,
      vendor: 'Anthropic',
      publisher: 'Anthropic',
      tool: 'claude_app',
      product: 'all',
      model: null,
      actor_email: email,
      actor_subject: email ?? r.user.id,
      actor_kind: 'user',
      input_tokens: null,
      output_tokens: null,
      cache_read_tokens: null,
      cache_write_tokens: null,
      cache_write_5m_tokens: null,
      cache_write_1h_tokens: null,
      web_search_requests: null,
      requests: null,
      messages: reported.length ? reported.reduce((a, b) => a + b, 0) : null,
      consumed_quantity: null,
      consumed_unit: null,
      reported_cost: null,
      reported_currency: null,
      list_cost: null,
      attrs,
      dedupe_key: `${date}|${r.user.id}`,
      mapping_version: MAPPING_VERSION,
    });
  }
  return out;
}


// ---------------------------------------------------------------------------
// Mapping version 3: the primary financial pull and its reconciliation checks
// ---------------------------------------------------------------------------

/** Primary pull: every pricing dimension the API offers within its 5-dimension limit. */
export const PRIMARY_GROUP_BY = ['model', 'product', 'workspace_id', 'api_key_id', 'service_tier'] as const;
/** cost_type does not count toward the limit (API reference, 2026-12-06). */
export const PRIMARY_COST_GROUP_BY = [...PRIMARY_GROUP_BY, 'cost_type'] as const;
/** Supplementary attribution pull: who, without the tier. Never a financial source. */
export const ATTRIBUTION_GROUP_BY = ['actor', 'model', 'product', 'workspace_id', 'api_key_id'] as const;

const part = (v: string | null | undefined) => v ?? '';
/** Day and the primary group, without cost_type. */
export function primaryKey(start: string, g: ApiGroup): string {
  return [day(start), part(g.model), part(g.product), part(g.workspace_id), part(g.api_key_id), part(g.service_tier)].join('|');
}
/** Day and the dimensions the primary and attribution pulls share. */
export function sharedKey(start: string, g: ApiGroup): string {
  return [day(start), part(g.model), part(g.product), part(g.workspace_id), part(g.api_key_id)].join('|');
}

/** "41280.000000" cents -> 41280000000n micro-cents, exactly. null if not a decimal. */
export function centsToMicro(cents: string | null | undefined): bigint | null {
  if (cents === null || cents === undefined) return null;
  const m = /^(-?)(\d+)(?:\.(\d{1,6}))?$/.exec(String(cents).trim());
  if (!m) return null;
  const v = BigInt(m[2]) * 1_000_000n + BigInt((m[3] ?? '').padEnd(6, '0'));
  return m[1] ? -v : v;
}
const microToCents = (v: bigint) => {
  const neg = v < 0n; const a = neg ? -v : v;
  return `${neg ? '-' : ''}${a / 1_000_000n}.${String(a % 1_000_000n).padStart(6, '0')}`;
};

/** Usage rows of the primary pull: one per day and primary group. The principal is the API key, when there is one. */
export function primaryUsageRows(usage: UsageRow[], opts: MergeOptions): ConsumptionRow[] {
  const watermark = opts.dataRefreshedAt ? Date.parse(opts.dataRefreshedAt) : null;
  const rows = usage.map((u): ConsumptionRow => {
    const g = u.group;
    const input = num(u.usage.uncached_input_tokens);
    const output = num(u.usage.output_tokens);
    const cw5m = u.usage.cache_creation ? num(u.usage.cache_creation.ephemeral_5m_input_tokens) : null;
    const cw1h = u.usage.cache_creation ? num(u.usage.cache_creation.ephemeral_1h_input_tokens) : null;
    const attrs: Record<string, unknown> = { source: 'anthropic_analytics_api' };
    if (g.workspace_id) attrs.workspace_id = g.workspace_id;
    if (g.api_key_id) attrs.api_key_id = g.api_key_id;
    if (watermark !== null && Date.parse(u.ending_at) > watermark) attrs.partial = true;
    return {
      usage_date: day(u.starting_at),
      vendor: 'Anthropic',
      publisher: 'Anthropic',
      tool: toolForProduct(g.product, opts.family),
      product: g.product ?? null,
      model: g.model ?? null,
      actor_email: null,
      actor_subject: g.api_key_id ?? null,
      actor_kind: g.api_key_id ? 'api_key' : null,
      input_tokens: input,
      output_tokens: output,
      cache_read_tokens: num(u.usage.cache_read_input_tokens),
      cache_write_tokens: cw5m !== null && cw1h !== null ? cw5m + cw1h : null,
      cache_write_5m_tokens: cw5m,
      cache_write_1h_tokens: cw1h,
      web_search_requests: num(u.usage.server_tool_use?.web_search_requests),
      requests: num(u.usage.requests),
      messages: null,
      consumed_quantity: input !== null && output !== null ? String(input + output) : null,
      consumed_unit: input !== null && output !== null ? 'tokens' : null,
      reported_cost: null,
      reported_currency: null,
      list_cost: null,
      attrs,
      dedupe_key: primaryKey(u.starting_at, g),
      mapping_version: MAPPING_VERSION,
      service_tier: g.service_tier ?? null,
    };
  });
  return rows.sort((a, b) => a.dedupe_key.localeCompare(b.dedupe_key));
}

/** Cost rows of the primary pull (grouped by cost_type): one per day, primary group and cost component. */
export function primaryCostRows(cost: CostRow[], opts: Pick<MergeOptions, 'dataRefreshedAt'>): CostFactRow[] {
  const watermark = opts.dataRefreshedAt ? Date.parse(opts.dataRefreshedAt) : null;
  return cost
    .map((c): CostFactRow => {
      const g = c.group;
      if (!g.cost_type) throw new Error('primaryCostRows needs rows grouped by cost_type; run reconcileCostTypes first');
      const amount = centsToDollars(c.cost.amount);
      if (amount === null) throw new Error(`Unreadable cost amount: ${c.cost.amount}`);
      return {
        usage_date: day(c.starting_at),
        model: g.model ?? null,
        product: g.product ?? null,
        workspace_id: g.workspace_id ?? null,
        api_key_id: g.api_key_id ?? null,
        service_tier: g.service_tier ?? null,
        cost_type: g.cost_type,
        amount,
        list_amount: centsToDollars(c.cost.list_amount ?? null),
        currency: c.cost.currency ?? 'USD',
        partial: watermark !== null && Date.parse(c.ending_at) > watermark,
        dedupe_key: `${primaryKey(c.starting_at, g)}|${g.cost_type}`,
        mapping_version: MAPPING_VERSION,
      };
    })
    .sort((a, b) => a.dedupe_key.localeCompare(b.dedupe_key));
}

export interface CheckMismatch {
  key: string;
  measure: string;
  expected: string | null;
  actual: string | null;
}

export interface ReconciliationCheck {
  check: 'cost_type_vs_combined' | 'actor_vs_primary';
  window_start: string;
  window_end: string;
  status: 'ok' | 'mismatch' | 'not_run';
  groups_compared: number;
  /** At most 50 examples; mismatch_count has the total. */
  mismatches: CheckMismatch[];
  mismatch_count: number;
  /** Why the check could not run, or what failed. */
  note: string | null;
}

const MAX_EXAMPLES = 50;
function finish(check: ReconciliationCheck['check'], w: [string, string], groups: number, all: CheckMismatch[], note: string | null = null): ReconciliationCheck {
  return {
    check, window_start: w[0], window_end: w[1], status: all.length ? 'mismatch' : 'ok',
    groups_compared: groups, mismatches: all.slice(0, MAX_EXAMPLES), mismatch_count: all.length, note,
  };
}
export function checkNotRun(check: ReconciliationCheck['check'], w: [string, string], note: string): ReconciliationCheck {
  return { check, window_start: w[0], window_end: w[1], status: 'not_run', groups_compared: 0, mismatches: [], mismatch_count: 0, note };
}

/**
 * Do the cost_type components add up to the combined total, exactly, for every
 * primary group? Undocumented in the API reference, so checked on every pull.
 */
export function reconcileCostTypes(typed: CostRow[], combined: CostRow[], w: [string, string]): ReconciliationCheck {
  const out: CheckMismatch[] = [];
  const sums = new Map<string, { amount: bigint; list: bigint | null }>();
  for (const c of typed) {
    const k = primaryKey(c.starting_at, c.group);
    if (!c.group.cost_type) {
      out.push({ key: k, measure: 'cost_type', expected: 'a cost component', actual: null });
      continue;
    }
    const a = centsToMicro(c.cost.amount);
    const l = centsToMicro(c.cost.list_amount ?? null);
    if (a === null) { out.push({ key: k, measure: 'amount', expected: 'a decimal', actual: String(c.cost.amount) }); continue; }
    const cur = sums.get(k) ?? { amount: 0n, list: 0n };
    sums.set(k, { amount: cur.amount + a, list: cur.list === null || l === null ? null : cur.list + l });
  }
  const seen = new Set<string>();
  for (const c of combined) {
    const k = primaryKey(c.starting_at, c.group);
    if (c.group.cost_type) { out.push({ key: k, measure: 'cost_type', expected: null, actual: c.group.cost_type }); continue; }
    if (seen.has(k)) { out.push({ key: k, measure: 'duplicate_group', expected: null, actual: k }); continue; }
    seen.add(k);
    const s = sums.get(k) ?? { amount: 0n, list: 0n };
    const a = centsToMicro(c.cost.amount);
    if (a === null || a !== s.amount) out.push({ key: k, measure: 'amount', expected: String(c.cost.amount), actual: microToCents(s.amount) });
    const l = centsToMicro(c.cost.list_amount ?? null);
    if (l !== null && s.list !== null && l !== s.list) out.push({ key: k, measure: 'list_amount', expected: String(c.cost.list_amount), actual: microToCents(s.list) });
  }
  for (const [k, s] of sums) {
    if (!seen.has(k) && s.amount !== 0n) out.push({ key: k, measure: 'amount', expected: null, actual: microToCents(s.amount) });
  }
  return finish('cost_type_vs_combined', w, new Set([...sums.keys(), ...seen]).size, out);
}

const USAGE_MEASURES: Array<[string, (u: UsageRow['usage']) => number | null]> = [
  ['uncached_input_tokens', (u) => num(u.uncached_input_tokens)],
  ['output_tokens', (u) => num(u.output_tokens)],
  ['cache_read_input_tokens', (u) => num(u.cache_read_input_tokens)],
  ['ephemeral_5m_input_tokens', (u) => num(u.cache_creation?.ephemeral_5m_input_tokens)],
  ['ephemeral_1h_input_tokens', (u) => num(u.cache_creation?.ephemeral_1h_input_tokens)],
  ['web_search_requests', (u) => num(u.server_tool_use?.web_search_requests)],
  ['requests', (u) => num(u.requests)],
];

/**
 * Does the actor pull add up to the primary pull on the dimensions they share
 * (day, model, product, workspace, API key)? Usage measures, and combined cost.
 * Until it does on real data, actor rows are attribution only.
 */
export function reconcileAttribution(
  primary: { usage: UsageRow[]; combinedCost: CostRow[] },
  actor: { usage: UsageRow[]; cost: CostRow[] },
  w: [string, string],
): ReconciliationCheck {
  const sumUsage = (rows: UsageRow[]) => {
    const m = new Map<string, Map<string, bigint>>();
    for (const r of rows) {
      const k = sharedKey(r.starting_at, r.group);
      const acc = m.get(k) ?? new Map<string, bigint>();
      for (const [name, get] of USAGE_MEASURES) acc.set(name, (acc.get(name) ?? 0n) + BigInt(get(r.usage) ?? 0));
      m.set(k, acc);
    }
    return m;
  };
  const sumCost = (rows: CostRow[]) => {
    const m = new Map<string, bigint>();
    for (const r of rows) {
      const k = sharedKey(r.starting_at, r.group);
      m.set(k, (m.get(k) ?? 0n) + (centsToMicro(r.cost.amount) ?? 0n));
    }
    return m;
  };
  const out: CheckMismatch[] = [];
  const pu = sumUsage(primary.usage);
  const au = sumUsage(actor.usage);
  for (const k of new Set([...pu.keys(), ...au.keys()])) {
    for (const [name] of USAGE_MEASURES) {
      const e = pu.get(k)?.get(name) ?? 0n;
      const a = au.get(k)?.get(name) ?? 0n;
      if (e !== a) out.push({ key: k, measure: name, expected: String(e), actual: String(a) });
    }
  }
  const pc = sumCost(primary.combinedCost);
  const ac = sumCost(actor.cost);
  const keys = new Set([...pu.keys(), ...au.keys(), ...pc.keys(), ...ac.keys()]);
  for (const k of new Set([...pc.keys(), ...ac.keys()])) {
    const e = pc.get(k) ?? 0n;
    const a = ac.get(k) ?? 0n;
    if (e !== a) out.push({ key: k, measure: 'amount', expected: microToCents(e), actual: microToCents(a) });
  }
  return finish('actor_vs_primary', w, keys.size, out);
}
