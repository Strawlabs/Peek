// Probe-and-register and the two sync flows (usage and cost; Compliance
// metadata), shared by the anthropic-sync and credential-intake edge
// functions (as the signed-in owner or admin) and the ingestion worker (as
// its own database role, inside a leased task).
//
// Database access goes through a small port so each caller brings its own
// client: supabase-js with the caller's JWT, or the worker's Postgres
// connection. The provider credential is only ever passed in memory.

import { AnthropicAdminClient, AnthropicApiError, type Credential } from './client.ts';
import { pullCompliance, pullMembers, probeCompliance } from './directory.ts';
import { pullAdminListing } from './admin.ts';
import type { OrgFamily } from './normalize.ts';
import { keyFingerprint, probe, syncRange } from './sync.ts';

export type ConnectorFamily = OrgFamily | 'claude_compliance';

export interface PortError {
  code?: string;
  message: string;
  details?: string | null;
}
export interface ConnectorRow {
  id: string;
  family: ConnectorFamily;
  capabilities: Array<{ adapter: string; status: string }>;
  external_org_id?: string | null;
}
export interface IngestPort {
  /** The org's Anthropic connector for this key hash, if any. */
  findConnector(orgId: string, keySha256: string): Promise<ConnectorRow | null>;
  rpc(fn: string, args: Record<string, unknown>): Promise<{ data: unknown; error: PortError | null }>;
  /** Stores evidence at path; storing identical content twice is not an error. */
  storeEvidence(path: string, bytes: Uint8Array): Promise<void>;
  /** Newest stored Compliance activity time for the connector. */
  newestComplianceAt(orgId: string, connectorId: string): Promise<string | null>;
}

export interface RunOptions {
  orgId: string;
  credential: Credential;
  baseUrl?: string;
  fetchImpl?: typeof fetch;
  /** Wait between HTTP retries; injectable for tests. */
  sleep?: (ms: number) => Promise<void>;
  /** YYYY-MM-DD, UTC. */
  today: string;
}

export const ERROR_HINTS: Record<string, string> = {
  unauthorized: 'Anthropic rejected the credential. Check that the key is current and was copied in full.',
  forbidden: 'The key cannot read analytics. Claude Enterprise: create a key with the read:analytics scope. Claude Console: use an Admin API key.',
  compliance_forbidden: 'The key cannot read the Compliance Activity Feed. Create a key for all organizations with read:compliance_activities, read:rbac_groups and read:compliance_org_data (never read:compliance_user_data: Peek does not read content).',
  hipaa_unsupported: 'This organization has HIPAA readiness enabled, so Anthropic does not offer the Usage and Cost Analytics API for it.',
  rate_limited: 'Anthropic is rate-limiting this organization. Try again in a minute.',
  network: 'Could not reach Anthropic.',
};

export const sha256Hex = async (data: string): Promise<string> => {
  const digest = await crypto.subtle.digest('SHA-256', new TextEncoder().encode(data));
  return Array.from(new Uint8Array(digest), (b) => b.toString(16).padStart(2, '0')).join('');
};

/** A failure to report to the caller: HTTP status and JSON body. */
export class RunFailure extends Error {
  readonly status: number;
  readonly body: Record<string, unknown>;
  constructor(status: number, body: Record<string, unknown>) {
    super(String(body.error ?? 'failed'));
    this.status = status;
    this.body = body;
    this.name = 'RunFailure';
  }
}

/** What Postgres itself writes when a constraint refuses a row, as opposed to a message raised by our functions. */
const CONSTRAINT_TEXT = /violates (unique|foreign key|check|not-null|exclusion) constraint|violates not-null/i;

/** Maps a database error from an RPC to a status, never leaking internals. */
export function rpcFailure(error: PortError, fallback = 'Peek could not load this data. Nothing was added.'): RunFailure {
  const status = error.code === '42501' ? 403
    : error.code === '28000' ? 401
    : ['23514', '23505', '23503', 'P0001', '22023'].includes(error.code ?? '') ? 422 : 500;
  const raw = CONSTRAINT_TEXT.test(error.message);
  if (raw) console.error(`[rpc] constraint refused the change (${error.code ?? 'no code'})`);
  return new RunFailure(status, { error: status === 500 || raw ? fallback : error.message, ...(error.code === '28000' ? { code: 'reauth_required' } : {}) });
}

export interface Registered {
  connectorId: string;
  family: ConnectorFamily;
  fingerprint: string;
  keySha256: string;
  organization: { id: string | null; name: string | null };
  capabilities: Array<{ adapter: string; status: string }>;
  dataRefreshedAt: string | null;
  /** True when the connector already existed for this key (no probe was run). */
  existing: boolean;
}

/**
 * Probes the key and registers (or refreshes) its connector. With
 * forceProbe false, an already-registered key is returned without calling
 * Anthropic. Throws RunFailure for anything the caller should see.
 */
export async function probeAndRegister(
  port: IngestPort,
  opts: RunOptions & { kind: 'analytics' | 'compliance'; name?: string; forceProbe: boolean;
                       /** false: probe only, never create or update a connector (key rotation). */
                       register?: boolean },
): Promise<Registered> {
  const register = opts.register ?? true;
  const keySha256 = await sha256Hex(opts.credential.value);
  const fingerprint = keyFingerprint(opts.credential.value);
  const existing = await port.findConnector(opts.orgId, keySha256);
  const client = new AnthropicAdminClient({ credential: opts.credential, baseUrl: opts.baseUrl, fetchImpl: opts.fetchImpl, sleep: opts.sleep });

  if (opts.kind === 'compliance') {
    if (existing && existing.family !== 'claude_compliance') {
      throw new RunFailure(422, { error: 'This key is already connected as a usage-and-cost key.' });
    }
    if (existing && !opts.forceProbe) {
      return { connectorId: existing.id, family: 'claude_compliance', fingerprint, keySha256, existing: true,
        organization: { id: existing.external_org_id ?? null, name: null }, capabilities: existing.capabilities, dataRefreshedAt: null };
    }
    const p = await probeCompliance(client, opts.today);
    if (!p.capabilities.some((c) => c.adapter === 'compliance_activities' && c.status === 'ok')) {
      throw new RunFailure(422, { error: ERROR_HINTS.compliance_forbidden, fingerprint, capabilities: p.capabilities });
    }
    if (!register) {
      return { connectorId: '', family: 'claude_compliance', fingerprint, keySha256, existing: !!existing,
        organization: p.organization, capabilities: p.capabilities, dataRefreshedAt: null };
    }
    const { data: id, error } = await port.rpc('connector_register', {
      p_org_id: opts.orgId, p_provider: 'anthropic', p_family: 'claude_compliance',
      p_name: opts.name?.trim() || `${p.organization.name ?? 'Claude Enterprise'} (Compliance)`,
      p_auth_type: opts.credential.type, p_key_fingerprint: fingerprint, p_key_sha256: keySha256,
      p_external_org_id: p.organization.id, p_capabilities: p.capabilities,
    });
    if (error) throw registerFailure(error);
    return { connectorId: id as string, family: 'claude_compliance', fingerprint, keySha256, existing: !!existing,
      organization: p.organization, capabilities: p.capabilities, dataRefreshedAt: null };
  }

  if (existing?.family === 'claude_compliance') {
    throw new RunFailure(422, { error: 'This is the Compliance key; send it with kind "compliance".' });
  }
  if (existing && !opts.forceProbe) {
    return { connectorId: existing.id, family: existing.family, fingerprint, keySha256, existing: true,
      organization: { id: existing.external_org_id ?? null, name: null }, capabilities: existing.capabilities, dataRefreshedAt: null };
  }
  const p = await probe(client, opts.today);
  // A key that can read neither usage nor cost is diagnosed but not saved.
  const readable = p.capabilities.some((c) => (c.adapter === 'analytics_usage' || c.adapter === 'analytics_cost') && c.status === 'ok');
  if (!readable) {
    const forbidden = p.capabilities.some((c) => c.status === 'forbidden');
    throw new RunFailure(422, {
      error: forbidden ? ERROR_HINTS.forbidden : 'This key cannot read usage or cost for this organization.',
      family: p.family, fingerprint, organization: p.organization, capabilities: p.capabilities,
    });
  }
  if (!register) {
    return { connectorId: '', family: p.family, fingerprint, keySha256, existing: !!existing,
      organization: p.organization, capabilities: p.capabilities, dataRefreshedAt: p.data_refreshed_at ?? null };
  }
  const name = opts.name?.trim() || p.organization.name || (p.family === 'claude_enterprise' ? 'Claude Enterprise' : 'Claude Console');
  const { data: id, error } = await port.rpc('connector_register', {
    p_org_id: opts.orgId, p_provider: 'anthropic', p_family: p.family, p_name: name, p_auth_type: opts.credential.type,
    p_key_fingerprint: fingerprint, p_key_sha256: keySha256, p_external_org_id: p.organization.id, p_capabilities: p.capabilities,
  });
  if (error) throw registerFailure(error);
  return { connectorId: id as string, family: p.family, fingerprint, keySha256, existing: !!existing,
    organization: p.organization, capabilities: p.capabilities, dataRefreshedAt: p.data_refreshed_at ?? null };
}

/** connector_register refused a new Claude Enterprise key because the workspace has a connection already. */
function existingConnection(error: PortError): RunFailure {
  let c: { id?: string; name?: string; fingerprint?: string; different_organization?: boolean } = {};
  try { c = JSON.parse(error.details ?? '{}'); } catch { /* the message still explains it */ }
  const name = c.name ?? 'Claude Enterprise';
  if (c.different_organization) {
    return new RunFailure(409, { code: 'other_enterprise_connected',
      error: `This key is for a different Claude Enterprise organization than "${name}". A workspace holds one: use another workspace for this key.` });
  }
  return new RunFailure(409, { code: 'enterprise_already_connected', existing: { id: c.id ?? null, name, fingerprint: c.fingerprint ?? null },
    error: `This workspace already has a Claude Enterprise connection, "${name}". If this is a new key for the same organization, replace the key on that connection.` });
}

/** Why a key cannot take over an existing connection, or null when it can. */
export function replacementProblem(target: { family: string; external_org_id?: string | null }, reg: Pick<Registered, 'family' | 'organization'>): string | null {
  if (reg.family !== target.family) return 'The new key is for a different kind of connection.';
  if (target.external_org_id && reg.organization.id !== target.external_org_id) return 'The new key belongs to a different Anthropic organization.';
  return null;
}

function registerFailure(error: PortError): RunFailure {
  if (error.code === 'PK409') return existingConnection(error);
  return error.code === '42501'
    ? new RunFailure(403, { error: 'Only an owner or admin can connect providers' })
    : new RunFailure(500, { error: 'Could not save the connection' });
}

/** Stores a JSON evidence document under the org's prefix; returns its path and size. */
async function storeJsonEvidence(port: IngestPort, path: string, payload: unknown) {
  const bytes = new TextEncoder().encode(JSON.stringify(payload));
  await port.storeEvidence(path, bytes);
  return { path, byte_size: bytes.byteLength };
}

async function ingestDirectory(
  port: IngestPort, orgId: string, connectorId: string, today: string, label: string, schema: string,
  sections: Record<string, unknown>, runs: unknown[], warnings: string[], period: [string, string] | null,
) {
  // Hash the data only, so the same directory twice is recognised.
  const contentSha = await sha256Hex(JSON.stringify(sections));
  const ev = await storeJsonEvidence(port, `${orgId}/api/anthropic/${connectorId}/${label}_${contentSha.slice(0, 16)}.json`,
    { provider: 'anthropic', schema, fetched_at: new Date().toISOString(), runs, ...sections });
  const rows = Object.values(sections).reduce<number>((n, v) => n + (Array.isArray(v) ? v.length : 0), 0);
  return port.rpc('connector_ingest_directory', {
    p_org_id: orgId, p_connector_id: connectorId,
    p_batch: {
      sync_id: crypto.randomUUID(), ...sections, runs, warnings,
      manifest: { schema_version: schema, file_name: `Anthropic ${label} ${today}`, storage_path: ev.path, sha256: contentSha,
                  byte_size: ev.byte_size, row_count: rows, period_start: period?.[0] ?? today, period_end: period?.[1] ?? today },
    },
  });
}

/**
 * Compliance metadata: groups, group members and the Activity Feed from
 * `since` (default: 7 days before the newest stored record, or 30 days back).
 */
export async function runComplianceSync(
  port: IngestPort, opts: RunOptions & { connectorId: string; startingDate?: string | null },
): Promise<Record<string, unknown>> {
  const { orgId, connectorId, today } = opts;
  const client = new AnthropicAdminClient({ credential: opts.credential, baseUrl: opts.baseUrl, fetchImpl: opts.fetchImpl, sleep: opts.sleep });
  const nowIso = new Date().toISOString();
  let since: string;
  if (opts.startingDate && /^\d{4}-\d{2}-\d{2}$/.test(opts.startingDate)) {
    since = `${opts.startingDate}T00:00:00Z`;
  } else {
    // Some events appear hours or days late, so overlap the newest stored one by 7 days.
    const newest = await port.newestComplianceAt(orgId, connectorId);
    const base = newest ? Date.parse(newest) - 7 * 86_400_000 : Date.now() - 30 * 86_400_000;
    since = new Date(base).toISOString();
  }
  const c = await pullCompliance(client, since, nowIso);
  const runs = c.runs.map((r) => ({ ...r, window_start: since.slice(0, 10), window_end: today }));
  const { data, error } = await ingestDirectory(port, orgId, connectorId, today, 'compliance', 'anthropic.compliance.metadata.v1',
    { groups: c.groups, group_members: c.group_members,
      activities: c.runs.some((r) => r.adapter === 'compliance_activities' && r.status === 'ok') ? c.activities : null,
      activity_window: c.activity_window },
    runs, c.warnings, [since.slice(0, 10), today]);
  if (error) throw rpcFailure(error);
  return { ...(data as Record<string, unknown>), connector_id: connectorId, family: 'claude_compliance',
    activity_window: c.activity_window, runs, warnings: c.warnings,
    rows: { groups: c.groups?.length ?? 0, group_members: c.group_members?.length ?? 0, activities: c.activities.length } };
}

/**
 * Usage and cost for [start, end], then (Enterprise keys with read:members)
 * a members snapshot. API errors are recorded on the connector and rethrown.
 */
export async function runAnalyticsSync(
  port: IngestPort,
  opts: RunOptions & { connectorId: string; family: OrgFamily; capabilities: Array<{ adapter: string; status: string }>;
                       start: string; end: string },
): Promise<Record<string, unknown>> {
  const { orgId, connectorId, family, today } = opts;
  const client = new AnthropicAdminClient({
    credential: opts.credential, baseUrl: opts.baseUrl, fetchImpl: opts.fetchImpl, sleep: opts.sleep,
    // Claude Enterprise Analytics API: 60 requests a minute per organization.
    minIntervalMs: family === 'claude_enterprise' ? 1100 : 0,
  });

  let result;
  try {
    result = await syncRange(client, family, opts.start, opts.end, today);
  } catch (e) {
    if (e instanceof AnthropicApiError) {
      await port.rpc('connector_record_failure', {
        p_org_id: orgId, p_connector_id: connectorId,
        p_runs: [{ adapter: 'analytics_usage', window_start: opts.start || today, window_end: opts.end || today,
                   error: { kind: e.kind, status: e.status || null, message: e.message.slice(0, 300) } }],
      });
    }
    throw e;
  }

  // Evidence: the raw API rows exactly as received (no credential in them).
  // Hash the data only, so re-syncing unchanged data is recognised as unchanged.
  const contentSha = await sha256Hex(JSON.stringify({ family: result.family, window: [result.window_start, result.window_end], rows: result.evidence }));
  let ev;
  try {
    ev = await storeJsonEvidence(port,
      `${orgId}/api/anthropic/${connectorId}/${result.window_start}_${result.window_end}_${contentSha.slice(0, 16)}.json`,
      { provider: 'anthropic', family: result.family, window_start: result.window_start, window_end: result.window_end,
        fetched_at: new Date().toISOString(), runs: result.runs, rows: result.evidence });
  } catch {
    throw new RunFailure(500, { error: 'Could not store the sync evidence' });
  }

  const { data, error } = await port.rpc('connector_ingest', {
    p_org_id: orgId,
    p_connector_id: connectorId,
    p_batch: {
      sync_id: crypto.randomUUID(),
      family: result.family,
      manifest: {
        schema_version: 'anthropic.analytics.v3',
        file_name: `Anthropic API ${result.window_start} to ${result.window_end}`,
        storage_path: ev.path, sha256: contentSha, byte_size: ev.byte_size,
        row_count: result.usage.length + result.costs.length + result.attribution.length + result.activity.length + result.summaries.length,
        period_start: result.window_start, period_end: result.window_end,
      },
      usage: result.usage,
      costs: result.costs,
      attribution: result.attribution,
      activity: result.activity,
      summaries: result.summaries,
      checks: result.checks,
      runs: result.runs,
      complete_through: result.complete_through,
      warnings: result.warnings,
    },
  });
  if (error) throw rpcFailure(error);

  // Members (Enterprise key with read:members): a snapshot of who is in the organization.
  let directory: Record<string, unknown> | null = null;
  if (family === 'claude_enterprise' && opts.capabilities.some((c) => c.adapter === 'directory_members' && c.status === 'ok')) {
    const d = await pullMembers(client);
    const res = await ingestDirectory(port, orgId, connectorId, today, 'members', 'anthropic.directory.v1', { members: d.members },
      d.runs.map((r) => ({ ...r, window_start: today, window_end: today })), [], null);
    directory = res.error ? { error: 'Members could not be loaded', code: res.error.code ?? null } : (res.data as Record<string, unknown>);
  }

  // Claude Console: the Admin API's keys and workspaces. A failure here never fails the sync.
  let listing: Record<string, unknown> | null = null;
  const can = (a: string) => opts.capabilities.some((c) => c.adapter === a && c.status === 'ok');
  if (family === 'anthropic_console' && (can('admin_api_keys') || can('admin_workspaces'))) {
    const l = await pullAdminListing(client, { keys: can('admin_api_keys'), workspaces: can('admin_workspaces') });
    const res = await port.rpc('connector_ingest_admin_listing', {
      p_org_id: orgId, p_connector_id: connectorId, p_batch: { keys: l.keys, workspaces: l.workspaces, runs: l.runs },
    });
    listing = res.error ? { error: 'Keys and workspaces could not be loaded', code: res.error.code ?? null } : (res.data as Record<string, unknown>);
  }

  return {
    ...(data as Record<string, unknown>),
    directory,
    listing,
    connector_id: connectorId, family: result.family, window_start: result.window_start, window_end: result.window_end,
    complete_through: result.complete_through, runs: result.runs, warnings: result.warnings,
    rows: { usage: result.usage.length, costs: result.costs.length, attribution: result.attribution.length,
            activity: result.activity.length, summaries: result.summaries.length },
    checks: result.checks.map(({ check, window_start, window_end, status, mismatch_count, note }) =>
      ({ check, window_start, window_end, status, mismatch_count, note })),
  };
}
