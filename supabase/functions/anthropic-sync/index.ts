// Connect and sync an Anthropic organization (Claude Console or Claude Enterprise).
//
// POST application/json
//   { action: 'probe', org_id, credential: { type: 'api_key' | 'oauth_token', value }, name? }
//   { action: 'sync',  org_id, credential, starting_date: 'YYYY-MM-DD', ending_date: 'YYYY-MM-DD' }
//
// Security:
//   * Runs as the caller (their JWT): database writes go through RPCs that
//     require owner/admin, and storage policies scope evidence to the org.
//   * The provider credential is used for this request only. It is never
//     stored, logged or returned; the database keeps a fingerprint and SHA-256.
//   * The Anthropic base URL comes from the environment, never the request.

// @ts-ignore Deno resolves URL imports
import { createClient } from 'https://esm.sh/@supabase/supabase-js@2';
import {
  AnthropicAdminClient,
  AnthropicApiError,
  SyncInputError,
  keyFingerprint,
  probe,
  syncRange,
  type Credential,
  type OrgFamily,
} from '../_shared/anthropic/index.ts';

declare const Deno: {
  serve: (handler: (req: Request) => Promise<Response>) => void;
  env: { get: (key: string) => string | undefined };
};

const BUCKET = 'pilot-files';
const corsHeaders = {
  'Access-Control-Allow-Origin': '*',
  'Access-Control-Allow-Headers': 'authorization, x-client-info, apikey, content-type',
  'Access-Control-Allow-Methods': 'POST, OPTIONS',
};
const json = (body: unknown, status: number) =>
  new Response(JSON.stringify(body), { status, headers: { ...corsHeaders, 'Content-Type': 'application/json' } });

const sha256Hex = async (data: string) => {
  const digest = await crypto.subtle.digest('SHA-256', new TextEncoder().encode(data));
  return Array.from(new Uint8Array(digest), (b) => b.toString(16).padStart(2, '0')).join('');
};

const ERROR_HINTS: Record<string, string> = {
  unauthorized: 'Anthropic rejected the credential. Check that the key is current and was copied in full.',
  forbidden: 'The key cannot read analytics. Claude Enterprise: create a key with the read:analytics scope. Claude Console: use an Admin API key.',
  hipaa_unsupported: 'This organization has HIPAA readiness enabled, so Anthropic does not offer the Usage and Cost Analytics API for it.',
  rate_limited: 'Anthropic is rate-limiting this organization. Try again in a minute.',
  network: 'Could not reach Anthropic.',
};

function parseCredential(raw: unknown): Credential | null {
  const c = raw as { type?: string; value?: string } | null;
  const value = typeof c?.value === 'string' ? c.value.trim() : '';
  if (!value || value.length > 512 || /\s/.test(value)) return null;
  if (c?.type === 'oauth_token') return { type: 'oauth_token', value };
  if (c?.type === 'api_key' || c?.type === undefined) return { type: 'api_key', value };
  return null;
}

Deno.serve(async (req: Request) => {
  if (req.method === 'OPTIONS') return new Response('ok', { headers: corsHeaders });
  if (req.method !== 'POST') return json({ error: 'Method not allowed' }, 405);

  const authorization = req.headers.get('Authorization') ?? '';
  if (!/^Bearer\s+\S+/i.test(authorization)) return json({ error: 'Authentication required' }, 401);

  const supabase = createClient(Deno.env.get('SUPABASE_URL') ?? '', Deno.env.get('SUPABASE_ANON_KEY') ?? '', {
    global: { headers: { Authorization: authorization } },
    auth: { autoRefreshToken: false, persistSession: false },
  });

  let body: Record<string, unknown>;
  try {
    body = (await req.json()) as Record<string, unknown>;
  } catch {
    return json({ error: 'Send a JSON body' }, 400);
  }
  const action = body.action;
  const orgId = typeof body.org_id === 'string' ? body.org_id : '';
  const credential = parseCredential(body.credential);
  if ((action !== 'probe' && action !== 'sync') || !orgId || !credential) {
    return json({ error: 'action (probe | sync), org_id and credential { type, value } are required' }, 400);
  }

  // Only owners and admins may use the org's provider connection; checked
  // before any call to Anthropic so the function is not an open proxy.
  // Server-side clients keep no session: verify the caller's own token.
  const { data: userData } = await supabase.auth.getUser(authorization.replace(/^Bearer\s+/i, ''));
  const userId = userData?.user?.id;
  if (!userId) return json({ error: 'Authentication required' }, 401);
  const { data: membership } = await supabase
    .from('org_members').select('role').eq('org_id', orgId).eq('user_id', userId).maybeSingle();
  if (!membership || !['owner', 'admin'].includes(membership.role)) {
    return json({ error: 'Only an owner or admin of this organization can connect providers' }, 403);
  }

  const baseUrl = Deno.env.get('ANTHROPIC_API_BASE') || undefined;
  const today = new Date().toISOString().slice(0, 10);
  const keySha = await sha256Hex(credential.value);
  const fingerprint = keyFingerprint(credential.value);

  try {
    // ---- probe (also run before a first sync) ------------------------------
    const { data: existing } = await supabase
      .from('connector').select('id, family').eq('org_id', orgId).eq('provider', 'anthropic').eq('key_sha256', keySha).maybeSingle();

    let connectorId: string | null = existing?.id ?? null;
    let family: OrgFamily | null = (existing?.family as OrgFamily) ?? null;
    let probeResult = null;

    if (action === 'probe' || !connectorId) {
      const client = new AnthropicAdminClient({ credential, baseUrl });
      probeResult = await probe(client, today);
      family = probeResult.family;
      // A key that can read neither usage nor cost is diagnosed but not saved.
      const readable = probeResult.capabilities.some((c) => (c.adapter === 'analytics_usage' || c.adapter === 'analytics_cost') && c.status === 'ok');
      if (!readable) {
        const forbidden = probeResult.capabilities.some((c) => c.status === 'forbidden');
        return json({
          error: forbidden ? ERROR_HINTS.forbidden : 'This key cannot read usage or cost for this organization.',
          family, fingerprint, organization: probeResult.organization, capabilities: probeResult.capabilities,
        }, 422);
      }
      const name = (typeof body.name === 'string' && body.name.trim()) || probeResult.organization.name ||
        (family === 'claude_enterprise' ? 'Claude Enterprise' : 'Claude Console');
      const { data: id, error } = await supabase.rpc('connector_register', {
        p_org_id: orgId, p_provider: 'anthropic', p_family: family, p_name: name, p_auth_type: credential.type,
        p_key_fingerprint: fingerprint, p_key_sha256: keySha, p_external_org_id: probeResult.organization.id,
        p_capabilities: probeResult.capabilities,
      });
      if (error) return json({ error: error.code === '42501' ? 'Only an owner or admin can connect providers' : 'Could not save the connection' }, error.code === '42501' ? 403 : 500);
      connectorId = id as string;
      if (action === 'probe') {
        return json({ connector_id: connectorId, family, fingerprint, organization: probeResult.organization,
          capabilities: probeResult.capabilities, data_refreshed_at: probeResult.data_refreshed_at }, 200);
      }
    }

    // ---- sync -------------------------------------------------------------
    const start = String(body.starting_date ?? '');
    const end = String(body.ending_date ?? '');
    const client = new AnthropicAdminClient({
      credential, baseUrl,
      // Claude Enterprise Analytics API: 60 requests a minute per organization.
      minIntervalMs: family === 'claude_enterprise' ? 1100 : 0,
    });

    let result;
    try {
      result = await syncRange(client, family!, start, end, today);
    } catch (e) {
      if (e instanceof AnthropicApiError) {
        await supabase.rpc('connector_record_failure', {
          p_org_id: orgId, p_connector_id: connectorId,
          p_runs: [{ adapter: 'analytics_usage', window_start: start || today, window_end: end || today,
                     error: { kind: e.kind, status: e.status || null, message: e.message.slice(0, 300) } }],
        });
      }
      throw e;
    }

    // Evidence: the raw API rows exactly as received (no credential in them).
    const evidence = JSON.stringify({
      provider: 'anthropic', family: result.family, window_start: result.window_start, window_end: result.window_end,
      fetched_at: new Date().toISOString(), runs: result.runs, rows: result.evidence,
    });
    const bytes = new TextEncoder().encode(evidence);
    // Hash the data only, so re-syncing unchanged data is recognised as unchanged.
    const contentSha = await sha256Hex(JSON.stringify({ family: result.family, window: [result.window_start, result.window_end], rows: result.evidence }));
    const path = `${orgId}/api/anthropic/${connectorId}/${result.window_start}_${result.window_end}_${contentSha.slice(0, 16)}.json`;
    const { error: uploadError } = await supabase.storage.from(BUCKET).upload(path, bytes, { contentType: 'application/json', upsert: false });
    if (uploadError && !/exists|duplicate/i.test(uploadError.message)) {
      return json({ error: 'Could not store the sync evidence' }, 500);
    }

    const syncId = crypto.randomUUID();
    const { data, error } = await supabase.rpc('connector_ingest', {
      p_org_id: orgId,
      p_connector_id: connectorId,
      p_batch: {
        sync_id: syncId,
        family: result.family,
        manifest: {
          schema_version: 'anthropic.analytics.v3',
          file_name: `Anthropic API ${result.window_start} to ${result.window_end}`,
          storage_path: path, sha256: contentSha, byte_size: bytes.byteLength,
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
    if (error) {
      const status = error.code === '42501' ? 403 : ['23514', '23505', '23503', 'P0001', '22023'].includes(error.code ?? '') ? 422 : 500;
      return json({ error: status === 500 ? 'Load failed' : error.message }, status);
    }
    return json({
      ...(data as Record<string, unknown>),
      connector_id: connectorId, family: result.family, window_start: result.window_start, window_end: result.window_end,
      complete_through: result.complete_through, runs: result.runs, warnings: result.warnings,
      rows: { usage: result.usage.length, costs: result.costs.length, attribution: result.attribution.length,
              activity: result.activity.length, summaries: result.summaries.length },
      checks: result.checks.map(({ check, window_start, window_end, status, mismatch_count, note }) =>
        ({ check, window_start, window_end, status, mismatch_count, note })),
    }, 200);
  } catch (e) {
    if (e instanceof SyncInputError) return json({ error: e.message }, 400);
    if (e instanceof AnthropicApiError) {
      return json({ error: ERROR_HINTS[e.kind] ?? `Anthropic returned an error (${e.status || e.kind}).`, kind: e.kind, status: e.status || null, detail: e.message }, e.kind === 'unauthorized' ? 401 : 502);
    }
    console.error('[anthropic-sync] unexpected error');
    return json({ error: 'Sync failed' }, 500);
  }
});
