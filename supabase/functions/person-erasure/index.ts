// W5.2: erase one person on the controller's instruction (DSAR).
//
// POST application/json { org_id, person_id, controller_ref? }  (caller: an owner)
// Returns the deletion certificate.
//
// OFF unless PEEK_ERASURE_ENABLED=1. Production needs legal review first
// (v3.2 C5 [DECISION + legal review]) and the production key and ledger:
//   * k_tomb: a KMS HMAC key per tenant (not built: no cloud region chosen).
//     Locally PEEK_TOMB_KEY_LOCAL (base64, >= 32 bytes) with PEEK_ALLOW_LOCAL_KEK=1.
//   * ledger: write-once object storage outside the database backups (not
//     built). Locally the private 'erasure-ledger-dev' bucket.

// @ts-ignore Deno resolves URL imports
import { createClient } from 'https://esm.sh/@supabase/supabase-js@2';
import { ErasureError, erasePerson, localTombKey } from '../_shared/erasure.ts';
import { storageLedger, supabaseErasureDb } from '../_shared/erasurePorts.ts';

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
const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

Deno.serve(async (req: Request) => {
  if (req.method === 'OPTIONS') return new Response('ok', { headers: corsHeaders });
  if (req.method !== 'POST') return json({ error: 'Method not allowed' }, 405);
  if (Deno.env.get('PEEK_ERASURE_ENABLED') !== '1') {
    return json({ error: 'Person erasure is not enabled in this deployment (it needs legal review first).' }, 503);
  }
  const localKey = Deno.env.get('PEEK_TOMB_KEY_LOCAL');
  if (!localKey || Deno.env.get('PEEK_ALLOW_LOCAL_KEK') !== '1') {
    return json({ error: 'No tombstone key is configured (production needs the KMS key).' }, 503);
  }

  const authorization = req.headers.get('Authorization') ?? '';
  if (!/^Bearer\s+\S+/i.test(authorization)) return json({ error: 'Authentication required' }, 401);
  let body: { org_id?: unknown; person_id?: unknown; controller_ref?: unknown };
  try { body = await req.json(); } catch { return json({ error: 'Send JSON with org_id and person_id' }, 400); }
  const orgId = typeof body.org_id === 'string' ? body.org_id : '';
  const personId = typeof body.person_id === 'string' && UUID.test(body.person_id) ? body.person_id : '';
  const controllerRef = typeof body.controller_ref === 'string' && body.controller_ref.trim() ? body.controller_ref.trim().slice(0, 200) : null;
  if (!orgId || !personId) return json({ error: 'org_id and person_id are required' }, 400);

  const url = Deno.env.get('SUPABASE_URL') ?? '';
  const asCaller = createClient(url, Deno.env.get('SUPABASE_ANON_KEY') ?? '', {
    global: { headers: { Authorization: authorization } }, auth: { autoRefreshToken: false, persistSession: false },
  });
  const { error: authError } = await asCaller.rpc('erasure_authorize', { p_org_id: orgId, p_person_id: personId });
  if (authError) {
    const status = authError.code === '42501' ? 403 : authError.code === 'P0002' ? 404 : 500;
    return json({ error: status === 500 ? 'Could not check the request' : authError.message }, status);
  }
  const { data: who } = await asCaller.auth.getUser();

  const service = createClient(url, Deno.env.get('SUPABASE_SERVICE_ROLE_KEY') ?? '', { auth: { autoRefreshToken: false, persistSession: false } });
  try {
    const cert = await erasePerson(
      { db: supabaseErasureDb(service), key: await localTombKey(localKey), ledger: storageLedger(service, 'erasure-ledger-dev') },
      { orgId, personId, requestedBy: who?.user?.id ?? null, controllerRef },
    );
    return json(cert, 200);
  } catch (e) {
    if (e instanceof ErasureError) return json({ error: e.message, code: e.code }, e.code === 'no_identifiers' ? 422 : 500);
    return json({ error: 'Erasure failed' }, 500);
  }
});
