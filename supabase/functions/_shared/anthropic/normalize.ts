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
  chat_cowork_unified_metrics?: { message_count?: number | null } | null;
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
}

/**
 * 2: cache writes split by lifetime, web searches and list cost as fields, and
 * cost stored apart from usage (cost_fact). 1 was the first normaliser.
 */
export const MAPPING_VERSION = 2;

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

/** Merges daily usage and cost rows into one consumption row per day and group. */
export function mergeUsageAndCost(usage: UsageRow[], cost: CostRow[], opts: MergeOptions): ConsumptionRow[] {
  const byKey = new Map<string, { u?: UsageRow; c?: CostRow }>();
  for (const u of usage) {
    const k = groupKey(u.starting_at, u.group);
    byKey.set(k, { ...byKey.get(k), u });
  }
  for (const c of cost) {
    // Without cost_type grouping each group has one combined cost row.
    if (c.group.cost_type) continue;
    const k = groupKey(c.starting_at, c.group);
    byKey.set(k, { ...byKey.get(k), c });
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
    const attrs: Record<string, unknown> = { source: 'anthropic_analytics_api' };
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
    const unified = num(r.chat_cowork_unified_metrics?.message_count);
    const reported = [chat, cowork, unified].filter((v): v is number => v !== null);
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
