// Claude Enterprise directory (members, RBAC groups, group members) and the
// Compliance API Activity Feed, metadata only.
//
// Docs checked 2026-12-07:
//   https://platform.claude.com/docs/en/manage-claude/user-management
//   https://platform.claude.com/docs/en/manage-claude/enterprise-admin-api-key-scopes
//   https://platform.claude.com/docs/en/manage-claude/compliance-activity-feed
//   https://platform.claude.com/docs/en/manage-claude/compliance-org-data
//   https://platform.claude.com/docs/en/manage-claude/compliance-errors
//
// Two keys, because Anthropic does not let one key hold all these scopes
// ("A key set to All organizations can hold only Compliance API, group, and
// audit scopes"):
//   Analytics key  read:analytics + read:members            -> members
//   Compliance key read:compliance_activities, read:rbac_groups,
//                  read:compliance_org_data                  -> groups, group members, activity feed
//
// Decision (2026-12-07): METADATA ONLY. Peek never requests
// read:compliance_user_data, which also opens chats, files and session
// transcripts, so the Compliance users and group-member lists (which need it)
// are replaced by the Admin API equivalents. Activity records are reduced to an
// allowlist of fields before they leave this module: common fields, the actor's
// type, IDs and email, and ID-valued references. Every other field is dropped and
// only its NAME is kept, so new fields can be reviewed without their values ever
// being stored.

import { AnthropicAdminClient, AnthropicApiError } from './client.ts';
import type { AdapterId, Capability } from './sync.ts';

// ---------------------------------------------------------------------------
// API shapes (fields as documented; anything else is ignored)
// ---------------------------------------------------------------------------
export interface ApiMember { type?: string; id: string; email?: string | null; name?: string | null; role?: string | null; added_at?: string | null }
export interface ApiRbacGroup { type?: string; id: string; name?: string | null; source_type?: string | null; role_ids?: string[] | null; created_at?: string | null; updated_at?: string | null }
export interface ApiGroupMember { rbac_group_id?: string; user_id: string; email?: string | null; created_at?: string | null }
export interface ApiComplianceOrg { uuid: string; name?: string | null; organization_type?: string | null; created_at?: string | null }
export type ApiActivity = Record<string, unknown> & { id: string; created_at: string; type: string };

// ---------------------------------------------------------------------------
// Normalised rows sent to connector_ingest_directory
// ---------------------------------------------------------------------------
export interface MemberRow { external_user_id: string; email: string | null; name: string | null; role: string | null; added_at: string | null }
export interface GroupRow { external_group_id: string; name: string | null; source_type: string | null; role_ids: string[]; created_at: string | null; updated_at: string | null }
export interface GroupMemberRow { external_group_id: string; external_user_id: string; email: string | null; added_at: string | null }
export interface ActivityRow {
  activity_id: string;
  occurred_at: string;
  activity_type: string;
  organization_external_id: string | null;
  actor_type: string | null;
  actor_external_id: string | null;
  actor_email: string | null;
  /** ID-valued references only, e.g. { claude_chat_id: "claude_chat_…" }. */
  refs: Record<string, string | string[]>;
  /** Names of fields that were dropped, never their values. */
  dropped_fields: string[];
}

// ---------------------------------------------------------------------------
// Metadata allowlist
// ---------------------------------------------------------------------------
/** Provider identifiers: prefixes and IDs like user_01…, claude_chat_…, wrkspc_…, UUIDs. No spaces, bounded length. */
const ID_VALUE = /^[A-Za-z0-9][A-Za-z0-9_\-:.]{0,199}$/;
const ID_KEY = /^[a-z][a-z0-9_]*_(id|ids|uuid|uuids)$/;
const COMMON = new Set(['id', 'created_at', 'type', 'organization_id', 'organization_uuid', 'actor']);
const ACTOR_KEEP = new Set(['type', 'id', 'user_id', 'api_key_id', 'email_address']);
const EMAIL = /^[^\s@]{1,128}@[^\s@]{1,255}$/;

const isIdArray = (v: unknown): v is string[] => Array.isArray(v) && v.length <= 100 && v.every((x) => typeof x === 'string' && ID_VALUE.test(x));

/**
 * Reduces one Activity Feed record to metadata. Throws if the record lacks the
 * documented common fields, so a changed schema fails loudly instead of loading
 * empty rows.
 */
export function activityMetadata(a: ApiActivity): ActivityRow {
  if (typeof a?.id !== 'string' || typeof a.created_at !== 'string' || typeof a.type !== 'string') {
    throw new Error('Activity record without id, created_at or type');
  }
  if (Number.isNaN(Date.parse(a.created_at))) throw new Error(`Activity ${a.id} has an unreadable created_at`);
  const dropped: string[] = [];
  const refs: Record<string, string | string[]> = {};
  for (const [k, v] of Object.entries(a)) {
    if (COMMON.has(k)) continue;
    if (ID_KEY.test(k) && ((typeof v === 'string' && ID_VALUE.test(v)) || isIdArray(v))) refs[k] = v as string | string[];
    else if (v !== null && v !== undefined) dropped.push(k);
  }
  const actor = (a.actor && typeof a.actor === 'object' ? a.actor : {}) as Record<string, unknown>;
  for (const k of Object.keys(actor)) if (!ACTOR_KEEP.has(k) && actor[k] != null) dropped.push(`actor.${k}`);
  const str = (v: unknown) => (typeof v === 'string' && v.trim() ? v.trim() : null);
  const actorId = str(actor.id) ?? str(actor.user_id) ?? str(actor.api_key_id);
  const email = str(actor.email_address);
  return {
    activity_id: a.id,
    occurred_at: new Date(a.created_at).toISOString(),
    activity_type: a.type,
    organization_external_id: str(a.organization_uuid) ?? str(a.organization_id),
    actor_type: str(actor.type),
    actor_external_id: actorId && ID_VALUE.test(actorId) ? actorId : null,
    actor_email: email && EMAIL.test(email) ? email.toLowerCase() : null,
    refs,
    dropped_fields: [...new Set(dropped)].sort(),
  };
}

const toIso = (v: string | null | undefined) => (v && !Number.isNaN(Date.parse(v)) ? new Date(v).toISOString() : null);

export const memberRow = (m: ApiMember): MemberRow => ({
  external_user_id: m.id, email: m.email ? m.email.trim().toLowerCase() : null, name: m.name ?? null,
  role: m.role ?? null, added_at: toIso(m.added_at),
});
export const groupRow = (g: ApiRbacGroup): GroupRow => ({
  external_group_id: g.id, name: g.name ?? null, source_type: g.source_type ?? null,
  role_ids: Array.isArray(g.role_ids) ? g.role_ids : [], created_at: toIso(g.created_at), updated_at: toIso(g.updated_at),
});
export const groupMemberRow = (groupId: string, m: ApiGroupMember): GroupMemberRow => ({
  external_group_id: groupId, external_user_id: m.user_id, email: m.email ? m.email.trim().toLowerCase() : null,
  added_at: toIso(m.created_at),
});

// ---------------------------------------------------------------------------
// Pulls
// ---------------------------------------------------------------------------
export type DirectoryAdapter = Extract<AdapterId, 'directory_members' | 'directory_groups' | 'directory_group_members' | 'compliance_organizations' | 'compliance_activities'>;

export interface DirectoryRun {
  adapter: DirectoryAdapter;
  status: 'ok' | 'failed';
  pages: number;
  rows_read: number;
  /** True when every page was read, so absent rows can be marked removed. */
  complete: boolean;
  error: { kind: string; status: number | null; message: string } | null;
}

const errInfo = (e: unknown) =>
  e instanceof AnthropicApiError
    ? { kind: e.kind, status: e.status || null, message: e.message.slice(0, 300) }
    : { kind: 'error', status: null, message: e instanceof Error ? e.message.slice(0, 300) : 'Unexpected error' };

async function pull<T>(adapter: DirectoryAdapter, runs: DirectoryRun[], fn: () => Promise<{ rows: T[]; pages: number }>): Promise<T[] | null> {
  try {
    const { rows, pages } = await fn();
    runs.push({ adapter, status: 'ok', pages, rows_read: rows.length, complete: true, error: null });
    return rows;
  } catch (e) {
    if (e instanceof AnthropicApiError && e.kind === 'unauthorized') throw e;
    runs.push({ adapter, status: 'failed', pages: 0, rows_read: 0, complete: false, error: errInfo(e) });
    return null;
  }
}

/** Members, with the analytics key (read:members). */
export async function pullMembers(client: AnthropicAdminClient): Promise<{ members: MemberRow[] | null; runs: DirectoryRun[] }> {
  const runs: DirectoryRun[] = [];
  const rows = await pull('directory_members', runs, () => client.getAll<ApiMember>('/v1/organizations/users', { limit: 1000 }));
  return { members: rows?.map(memberRow) ?? null, runs };
}

export interface ComplianceResult {
  organizations: ApiComplianceOrg[];
  groups: GroupRow[] | null;
  group_members: GroupMemberRow[] | null;
  activities: ActivityRow[];
  /** Activity Feed window actually read: [since, until). */
  activity_window: { since: string; until: string } | null;
  runs: DirectoryRun[];
  warnings: string[];
}

/**
 * Groups, group members and the Activity Feed since `since`, with the
 * Compliance key. The feed is read from `since` (RFC 3339, inclusive) to
 * `until`; callers overlap windows, because some events (e.g.
 * ccr_session_deleted) can appear hours or days after they happened. Records are
 * deduplicated by activity ID at ingest.
 */
export async function pullCompliance(client: AnthropicAdminClient, since: string, until: string): Promise<ComplianceResult> {
  const runs: DirectoryRun[] = [];
  const warnings: string[] = [];

  const orgs = await pull('compliance_organizations', runs, () => client.getAll<ApiComplianceOrg>('/v1/compliance/organizations', { limit: 100 }));

  const groupsRaw = await pull('directory_groups', runs, () => client.getAll<ApiRbacGroup>('/v1/organizations/rbac_groups', { limit: 1000 }));
  let groupMembers: GroupMemberRow[] | null = null;
  if (groupsRaw) {
    groupMembers = [];
    let pages = 0;
    try {
      for (const g of groupsRaw) {
        const res = await client.getAll<ApiGroupMember>(`/v1/organizations/rbac_groups/${encodeURIComponent(g.id)}/members`, { limit: 1000 });
        pages += res.pages;
        groupMembers.push(...res.rows.map((m) => groupMemberRow(g.id, m)));
      }
      runs.push({ adapter: 'directory_group_members', status: 'ok', pages, rows_read: groupMembers.length, complete: true, error: null });
    } catch (e) {
      if (e instanceof AnthropicApiError && e.kind === 'unauthorized') throw e;
      runs.push({ adapter: 'directory_group_members', status: 'failed', pages, rows_read: 0, complete: false, error: errInfo(e) });
      groupMembers = null;
    }
  }

  let activities: ActivityRow[] = [];
  let window: ComplianceResult['activity_window'] = null;
  const raw = await pull('compliance_activities', runs, () =>
    client.getAll<ApiActivity>('/v1/compliance/activities', { 'created_at.gte': since, 'created_at.lt': until, limit: 1000 }));
  if (raw) {
    const seen = new Set<string>();
    for (const a of raw) {
      const row = activityMetadata(a);
      if (!seen.has(row.activity_id)) { seen.add(row.activity_id); activities.push(row); }
    }
    activities = activities.sort((x, y) => x.occurred_at.localeCompare(y.occurred_at) || x.activity_id.localeCompare(y.activity_id));
    window = { since, until };
    const droppedNames = new Set(activities.flatMap((a) => a.dropped_fields));
    if (droppedNames.size) {
      warnings.push(`Activity fields not stored (metadata only): ${[...droppedNames].sort().join(', ')}.`);
    }
  }

  return {
    organizations: orgs ?? [],
    groups: groupsRaw?.map(groupRow) ?? null,
    group_members: groupMembers,
    activities,
    activity_window: window,
    runs,
    warnings,
  };
}

// ---------------------------------------------------------------------------
// Probes
// ---------------------------------------------------------------------------
function capability(adapter: DirectoryAdapter, e: unknown): Capability {
  const status = e instanceof AnthropicApiError ? e.status : null;
  const kind = e instanceof AnthropicApiError ? e.kind : 'error';
  const message = e instanceof AnthropicApiError ? e.message : '';
  return {
    adapter,
    status: kind === 'forbidden' ? 'forbidden' : kind === 'not_found' ? 'not_available'
      : kind === 'bad_request' && /not enabled/i.test(message) ? 'not_available' : 'error',
    http_status: status,
    note: message ? message.slice(0, 200) : null,
  };
}

/** Is the members list readable with the analytics key? */
export async function probeMembers(client: AnthropicAdminClient): Promise<Capability> {
  try {
    await client.get('/v1/organizations/users', { limit: 1 });
    return { adapter: 'directory_members', status: 'ok', http_status: 200, note: null };
  } catch (e) {
    if (e instanceof AnthropicApiError && e.kind === 'unauthorized') throw e;
    return capability('directory_members', e);
  }
}

/** What a Compliance key can read. The key must reach the Activity Feed to be saved. */
export async function probeCompliance(client: AnthropicAdminClient, today: string): Promise<{ capabilities: Capability[]; organization: { id: string | null; name: string | null } }> {
  const caps: Capability[] = [];
  let organization = { id: null as string | null, name: null as string | null };
  const tries: Array<[DirectoryAdapter, () => Promise<unknown>]> = [
    ['compliance_activities', () => client.get('/v1/compliance/activities', { 'created_at.gte': `${today}T00:00:00Z`, limit: 1 })],
    ['directory_groups', () => client.get('/v1/organizations/rbac_groups', { limit: 1 })],
    ['compliance_organizations', async () => {
      const page = await client.get<{ data?: ApiComplianceOrg[] }>('/v1/compliance/organizations', { limit: 100 });
      // The parent organization; children are listed with it.
      const parent = page.data?.find((o) => o.organization_type === 'claude_enterprise') ?? page.data?.[0];
      if (parent) organization = { id: parent.uuid, name: parent.name ?? null };
    }],
  ];
  for (const [adapter, fn] of tries) {
    try {
      await fn();
      caps.push({ adapter, status: 'ok', http_status: 200, note: null });
    } catch (e) {
      if (e instanceof AnthropicApiError && e.kind === 'unauthorized') throw e;
      caps.push(capability(adapter, e));
    }
  }
  return { capabilities: caps, organization };
}
