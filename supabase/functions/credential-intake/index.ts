// Connect once: store a provider key encrypted, so Peek can refresh on a
// schedule (Phase 1 W2.2).
//
// POST application/json
//   { action: 'store',  org_id, kind?: 'analytics' | 'compliance', credential: { type, value },
//     name?, expires_at?: ISO date-time, connector_id?: uuid }
//       Probes the key, registers its connector (or, with connector_id, checks
//       the new key belongs to the same Anthropic organization: a rotation),
//       seals it and stores the envelope.
//   { action: 'revoke', org_id, connector_id }
//       Shreds every stored version. Data already loaded stays.
//
// Security:
//   * The caller's JWT is verified; owner/admin membership comes from the
//     database, never token metadata.
//   * Storing needs a sign-in in the last 5 minutes (the token's amr time);
//     the database checks it again.
//   * This function can encrypt but not decrypt: it holds only the public
//     half of the key-encryption key (Cloud KMS RSA-OAEP-3072). The key is
//     never logged, stored in plaintext or returned.
//   * A local KEK (local:...) is refused unless PEEK_ALLOW_LOCAL_KEK=1,
//     which only local development sets.

// @ts-ignore Deno resolves URL imports
import { createClient } from 'https://esm.sh/@supabase/supabase-js@2';
import {
  AnthropicApiError,
  ERROR_HINTS,
  RunFailure,
  probeAndRegister,
  rpcFailure,
  type Credential,
} from '../_shared/anthropic/index.ts';
import { importKekPublicKey, kekKind, sealSecret } from '../_shared/crypto/envelope.ts';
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

const REAUTH_SECONDS = 300;
const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

function parseCredential(raw: unknown): Credential | null {
  const c = raw as { type?: string; value?: string } | null;
  const value = typeof c?.value === 'string' ? c.value.trim() : '';
  if (!value || value.length > 512 || /\s/.test(value)) return null;
  if (c?.type === 'oauth_token') return { type: 'oauth_token', value };
  if (c?.type === 'api_key' || c?.type === undefined) return { type: 'api_key', value };
  return null;
}

/** Seconds since the session was authenticated, from the (already verified) access token. */
function secondsSinceSignIn(token: string): number | null {
  try {
    const part = token.split('.')[1].replace(/-/g, '+').replace(/_/g, '/');
    const claims = JSON.parse(atob(part + '='.repeat((4 - (part.length % 4)) % 4))) as { amr?: Array<{ timestamp?: number }> };
    const times = (claims.amr ?? []).map((a) => a.timestamp).filter((t): t is number => typeof t === 'number');
    return times.length ? Math.floor(Date.now() / 1000) - Math.max(...times) : null;
  } catch {
    return null;
  }
}

let kekCache: { ref: string; key: CryptoKey } | null = null;
async function kek(): Promise<{ ref: string; key: CryptoKey }> {
  if (kekCache) return kekCache;
  const ref = Deno.env.get('PEEK_CREDENTIAL_KEK_REF') ?? '';
  const pem = (Deno.env.get('PEEK_CREDENTIAL_PUBLIC_KEY') ?? '').replace(/\\n/g, '\n');
  const kind = kekKind(ref);
  if (!kind || !pem) throw new Error('kek_not_configured');
  if (kind === 'local' && Deno.env.get('PEEK_ALLOW_LOCAL_KEK') !== '1') throw new Error('kek_not_configured');
  kekCache = { ref, key: await importKekPublicKey(pem) };
  return kekCache;
}

Deno.serve(async (req: Request) => {
  if (req.method === 'OPTIONS') return new Response('ok', { headers: corsHeaders });
  if (req.method !== 'POST') return json({ error: 'Method not allowed' }, 405);

  const authorization = req.headers.get('Authorization') ?? '';
  if (!/^Bearer\s+\S+/i.test(authorization)) return json({ error: 'Authentication required' }, 401);
  const token = authorization.replace(/^Bearer\s+/i, '');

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
  const connectorId = typeof body.connector_id === 'string' && UUID.test(body.connector_id) ? body.connector_id : null;
  if ((action !== 'store' && action !== 'revoke') || !orgId) {
    return json({ error: 'action (store | revoke) and org_id are required' }, 400);
  }

  const { data: userData } = await supabase.auth.getUser(token);
  const userId = userData?.user?.id;
  if (!userId) return json({ error: 'Authentication required' }, 401);
  const { data: membership } = await supabase
    .from('org_members').select('role').eq('org_id', orgId).eq('user_id', userId).maybeSingle();
  if (!membership || !['owner', 'admin'].includes(membership.role)) {
    return json({ error: 'Only an owner or admin of this organization can connect providers' }, 403);
  }

  if (action === 'revoke') {
    if (!connectorId) return json({ error: 'connector_id is required' }, 400);
    const { data, error } = await supabase.rpc('credential_revoke', { p_org_id: orgId, p_connector_id: connectorId });
    if (error) {
      const f = rpcFailure(error, 'Could not revoke the key');
      return json(f.body, f.status);
    }
    return json({ connector_id: connectorId, versions_shredded: data }, 200);
  }

  // ---- store ---------------------------------------------------------------
  const credential = parseCredential(body.credential);
  if (!credential) return json({ error: 'credential { type, value } is required' }, 400);
  const kind = body.kind === 'compliance' ? 'compliance' : 'analytics';
  let expiresAt: string | null = null;
  if (body.expires_at !== undefined && body.expires_at !== null && body.expires_at !== '') {
    const t = Date.parse(String(body.expires_at));
    if (Number.isNaN(t)) return json({ error: 'expires_at must be a date' }, 400);
    expiresAt = new Date(t).toISOString();
  }

  // Checked before calling Anthropic; the database checks it again.
  const since = secondsSinceSignIn(token);
  if (since === null || since > REAUTH_SECONDS) {
    return json({ error: 'Sign in again to store a provider key.', code: 'reauth_required' }, 401);
  }

  let kekInfo;
  try {
    kekInfo = await kek();
  } catch {
    console.error('[credential-intake] key-encryption key is not configured');
    return json({ error: 'Storing keys is not configured on this server' }, 503);
  }

  const port = supabaseIngestPort(supabase);
  const opts = { orgId, credential, baseUrl: Deno.env.get('ANTHROPIC_API_BASE') || undefined,
                 today: new Date().toISOString().slice(0, 10) };

  try {
    let target: { id: string; family: string; external_org_id: string | null } | null = null;
    if (connectorId) {
      const { data } = await supabase.from('connector').select('id, family, external_org_id')
        .eq('org_id', orgId).eq('id', connectorId).maybeSingle();
      if (!data) return json({ error: 'Connection not found' }, 404);
      target = data;
    }
    // Rotation probes the new key without creating a connector for it.
    const reg = await probeAndRegister(port, { ...opts, kind, forceProbe: true, register: !target,
      name: typeof body.name === 'string' ? body.name : undefined });
    if (target) {
      if (reg.family !== target.family) {
        return json({ error: 'The new key is for a different kind of connection.' }, 422);
      }
      if (target.external_org_id && reg.organization.id !== target.external_org_id) {
        return json({ error: 'The new key belongs to a different Anthropic organization.' }, 422);
      }
    }
    const id = target?.id ?? reg.connectorId;
    const credentialId = crypto.randomUUID();
    const envelope = await sealSecret(credential.value,
      { orgId, connectorId: id, credentialId, provider: 'anthropic' }, kekInfo.ref, kekInfo.key);

    const { data: stored, error } = await supabase.rpc('credential_store', {
      p_org_id: orgId, p_connector_id: id, p_credential_id: credentialId, p_envelope: envelope,
      p_fingerprint: reg.fingerprint, p_key_sha256: reg.keySha256, p_external_org_id: reg.organization.id,
      p_expires_at: expiresAt,
    });
    if (error) {
      const f = rpcFailure(error, 'Could not store the key');
      return json(f.body, f.status);
    }
    return json({ connector_id: id, family: reg.family, fingerprint: reg.fingerprint, organization: reg.organization,
      capabilities: reg.capabilities, credential: stored }, 200);
  } catch (e) {
    if (e instanceof RunFailure) return json(e.body, e.status);
    if (e instanceof AnthropicApiError) {
      return json({ error: ERROR_HINTS[e.kind] ?? `Anthropic returned an error (${e.status || e.kind}).`, kind: e.kind, status: e.status || null }, e.kind === 'unauthorized' ? 401 : 502);
    }
    console.error('[credential-intake] unexpected error');
    return json({ error: 'Could not store the key' }, 500);
  }
});
