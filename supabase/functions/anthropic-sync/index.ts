// Connect and sync an Anthropic organization (Claude Console or Claude Enterprise).
//
// POST application/json
//   { action: 'probe', org_id, credential: { type: 'api_key' | 'oauth_token', value }, name?, kind? }
//   { action: 'sync',  org_id, credential, starting_date: 'YYYY-MM-DD', ending_date: 'YYYY-MM-DD', kind? }
//
// kind: 'analytics' (default) is the usage-and-cost key (Console Admin key, or
// Enterprise key with read:analytics; with read:members it also lists members).
// 'compliance' is the Enterprise Compliance key (read:compliance_activities,
// read:rbac_groups, read:compliance_org_data): groups, group members and the
// Activity Feed, metadata only. Its sync reads the feed from starting_date
// (default: 7 days before the newest stored record, or 30 days back), to now.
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
  AnthropicApiError,
  ERROR_HINTS,
  RunFailure,
  SyncInputError,
  probeAndRegister,
  replacementProblem,
  runAnalyticsSync,
  runComplianceSync,
  type Credential,
  type OrgFamily,
} from '../_shared/anthropic/index.ts';
import { supabaseIngestPort } from '../_shared/supabasePort.ts';

declare const Deno: {
  serve: (handler: (req: Request) => Promise<Response>) => void;
  env: { get: (key: string) => string | undefined };
};

const corsHeaders = {
  'Access-Control-Allow-Origin': '*',
  'Access-Control-Allow-Headers': 'authorization, x-client-info, apikey, content-type',
  'Access-Control-Allow-Methods': 'POST, OPTIONS',
};
const json = (body: unknown, status: number) =>
  new Response(JSON.stringify(body), { status, headers: { ...corsHeaders, 'Content-Type': 'application/json' } });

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
  const kind = body.kind === 'compliance' ? 'compliance' : 'analytics';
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

  const port = supabaseIngestPort(supabase);
  const opts = { orgId, credential, baseUrl: Deno.env.get('ANTHROPIC_API_BASE') || undefined,
                 today: new Date().toISOString().slice(0, 10) };

  try {
    // Testing a replacement key: probe only, against the connection it is for.
    if (action === 'probe' && body.connector_id !== undefined) {
      const { data: target } = await supabase.from('connector').select('id, family, external_org_id')
        .eq('org_id', orgId).eq('id', String(body.connector_id)).maybeSingle();
      if (!target) return json({ error: 'Connection not found' }, 404);
      const reg = await probeAndRegister(port, { ...opts, kind, forceProbe: true, register: false });
      const problem = replacementProblem(target, reg);
      return problem ? json({ error: problem }, 422)
        : json({ connector_id: target.id, family: reg.family, fingerprint: reg.fingerprint,
            organization: reg.organization, capabilities: reg.capabilities }, 200);
    }
    // Probe on request, and before the first sync of a key.
    const reg = await probeAndRegister(port, { ...opts, kind, forceProbe: action === 'probe',
      name: typeof body.name === 'string' ? body.name : undefined });
    if (action === 'probe') {
      return json({ connector_id: reg.connectorId, family: reg.family, fingerprint: reg.fingerprint,
        organization: reg.organization, capabilities: reg.capabilities,
        ...(reg.family === 'claude_compliance' ? {} : { data_refreshed_at: reg.dataRefreshedAt }) }, 200);
    }
    if (reg.family === 'claude_compliance') {
      return json(await runComplianceSync(port, { ...opts, connectorId: reg.connectorId,
        startingDate: typeof body.starting_date === 'string' ? body.starting_date : null }), 200);
    }
    return json(await runAnalyticsSync(port, { ...opts, connectorId: reg.connectorId, family: reg.family as OrgFamily,
      capabilities: reg.capabilities, start: String(body.starting_date ?? ''), end: String(body.ending_date ?? '') }), 200);
  } catch (e) {
    if (e instanceof RunFailure) return json(e.body, e.status);
    if (e instanceof SyncInputError) return json({ error: e.message }, 400);
    if (e instanceof AnthropicApiError) {
      return json({ error: ERROR_HINTS[e.kind] ?? `Anthropic returned an error (${e.status || e.kind}).`, kind: e.kind, status: e.status || null, detail: e.message }, e.kind === 'unauthorized' ? 401 : 502);
    }
    console.error('[anthropic-sync] unexpected error');
    return json({ error: 'Sync failed' }, 500);
  }
});
