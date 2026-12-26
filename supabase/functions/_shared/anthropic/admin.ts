// Anthropic Admin API listings: API keys and workspaces (Phase 1 W4.2).
// They let the bindings screen suggest keys and workspaces by name before or
// without usage, and remind owners before a bound key expires.
//
// Docs checked 2026-12-07:
//   https://platform.claude.com/docs/en/api/admin/api_keys/list
//     GET /v1/organizations/api_keys   limit 1..1000 (default 20), after_id/before_id,
//     status (active | inactive | archived | expired), workspace_id, created_by_user_id.
//     Object: id, type "api_key", name, partial_key_hint (nullable), status,
//     created_at, created_by {id, type user | service_account} (nullable),
//     expires_at (nullable: never expires), principal (nullable),
//     scope {type workspace, workspace_id} | {type organization}.
//   https://platform.claude.com/docs/en/api/admin/workspaces/list
//     GET /v1/organizations/workspaces limit 1..1000, after_id, include_archived and
//     include_default (both default false). Checked again 2026-12-26: usage reports
//     the default workspace by its real id, so its name is worth listing.
//     Object: id, type "workspace", name, created_at, archived_at (nullable), ...
//   Pages: { data, has_more, first_id, last_id }.
//
// Listed for Claude Console organizations only: the Admin API manages Console
// keys and workspaces. Only these fields are kept; the key itself is never
// returned by the API (partial_key_hint is a short hint, not the secret).

import { AnthropicAdminClient, AnthropicApiError } from './client.ts';
import type { AdapterId, Capability } from './sync.ts';

export type AdminAdapter = Extract<AdapterId, 'admin_api_keys' | 'admin_workspaces'>;

export interface ApiKeyObject {
  id: string; type?: string; name?: string | null; partial_key_hint?: string | null;
  status?: string | null; created_at?: string | null; expires_at?: string | null;
  created_by?: { id?: string; type?: string } | null;
  scope?: { type?: string; workspace_id?: string | null } | null;
}
export interface ApiWorkspace { id: string; type?: string; name?: string | null; archived_at?: string | null }

export interface KeyListingRow {
  id: string; name: string | null; partial_key_hint: string | null;
  status: 'active' | 'inactive' | 'archived' | 'expired';
  workspace_id: string | null; expires_at: string | null; created_at: string | null;
  created_by_type: 'user' | 'service_account' | null;
}
export interface WorkspaceRow { id: string; name: string | null; archived_at: string | null }

export interface AdminRun {
  adapter: AdminAdapter; status: 'ok' | 'failed'; pages: number; rows_read: number;
  error: { kind: string; status: number | null; message: string } | null;
}

const KEY_STATUS = new Set(['active', 'inactive', 'archived', 'expired']);
const toIso = (v: string | null | undefined) => (v && !Number.isNaN(Date.parse(v)) ? new Date(v).toISOString() : null);

/** Keeps the documented fields. Throws on an unknown status, so a schema change fails loudly. */
export function keyRow(k: ApiKeyObject): KeyListingRow {
  if (typeof k?.id !== 'string' || !k.id.trim()) throw new Error('API key without id');
  const status = String(k.status ?? '');
  if (!KEY_STATUS.has(status)) throw new Error(`API key ${k.id} has an unknown status "${status}"`);
  const by = k.created_by?.type;
  return {
    id: k.id.trim(),
    name: k.name?.trim() || null,
    partial_key_hint: k.partial_key_hint?.trim() || null,
    status: status as KeyListingRow['status'],
    workspace_id: k.scope?.type === 'workspace' && k.scope.workspace_id ? k.scope.workspace_id : null,
    expires_at: toIso(k.expires_at),
    created_at: toIso(k.created_at),
    created_by_type: by === 'user' || by === 'service_account' ? by : null,
  };
}

export function workspaceRow(w: ApiWorkspace): WorkspaceRow {
  if (typeof w?.id !== 'string' || !w.id.trim()) throw new Error('Workspace without id');
  return { id: w.id.trim(), name: w.name?.trim() || null, archived_at: toIso(w.archived_at) };
}

const errInfo = (e: unknown) =>
  e instanceof AnthropicApiError
    ? { kind: e.kind, status: e.status || null, message: e.message.slice(0, 300) }
    : { kind: 'error', status: null, message: e instanceof Error ? e.message.slice(0, 300) : 'Unexpected error' };

function capability(adapter: AdminAdapter, e: unknown): Capability {
  const kind = e instanceof AnthropicApiError ? e.kind : 'error';
  return {
    adapter,
    status: kind === 'forbidden' ? 'forbidden' : kind === 'not_found' ? 'not_available' : 'error',
    http_status: e instanceof AnthropicApiError ? e.status || null : null,
    note: e instanceof AnthropicApiError ? e.message.slice(0, 200) : null,
  };
}

/** Can this key list API keys and workspaces? One small request each. */
export async function probeAdminListing(client: AnthropicAdminClient): Promise<Capability[]> {
  const caps: Capability[] = [];
  for (const [adapter, path] of [['admin_api_keys', '/v1/organizations/api_keys'], ['admin_workspaces', '/v1/organizations/workspaces']] as const) {
    try {
      await client.get(path, { limit: 1 });
      caps.push({ adapter, status: 'ok', http_status: 200, note: null });
    } catch (e) {
      if (e instanceof AnthropicApiError && e.kind === 'unauthorized') throw e;
      caps.push(capability(adapter, e));
    }
  }
  return caps;
}

/**
 * Every key (all statuses: archived and expired keys may still carry cost)
 * and every workspace, the default and archived ones included. A list that could not be read is
 * null, so the database leaves the previous listing as it was.
 */
export async function pullAdminListing(client: AnthropicAdminClient, which: { keys: boolean; workspaces: boolean }): Promise<{
  keys: KeyListingRow[] | null; workspaces: WorkspaceRow[] | null; runs: AdminRun[];
}> {
  const runs: AdminRun[] = [];
  let keys: KeyListingRow[] | null = null;
  let workspaces: WorkspaceRow[] | null = null;
  if (which.workspaces) {
    try {
      const r = await client.getAll<ApiWorkspace>('/v1/organizations/workspaces', { limit: 1000, include_archived: 'true', include_default: 'true' });
      workspaces = r.rows.map(workspaceRow);
      runs.push({ adapter: 'admin_workspaces', status: 'ok', pages: r.pages, rows_read: r.rows.length, error: null });
    } catch (e) {
      if (e instanceof AnthropicApiError && e.kind === 'unauthorized') throw e;
      runs.push({ adapter: 'admin_workspaces', status: 'failed', pages: 0, rows_read: 0, error: errInfo(e) });
    }
  }
  if (which.keys) {
    try {
      const r = await client.getAll<ApiKeyObject>('/v1/organizations/api_keys', { limit: 1000 });
      keys = r.rows.map(keyRow);
      runs.push({ adapter: 'admin_api_keys', status: 'ok', pages: r.pages, rows_read: r.rows.length, error: null });
    } catch (e) {
      if (e instanceof AnthropicApiError && e.kind === 'unauthorized') throw e;
      runs.push({ adapter: 'admin_api_keys', status: 'failed', pages: 0, rows_read: 0, error: errInfo(e) });
    }
  }
  return { keys, workspaces, runs };
}
