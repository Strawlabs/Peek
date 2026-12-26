// W5.4: delete an organization and everything Peek holds for it.
//
// POST application/json { org_id, confirm_name }  (caller: an owner, typing the org's name)
// Returns the deletion certificate.
//
// OFF unless PEEK_OFFBOARDING_ENABLED=1: it is irreversible, and production
// needs the write-once ledger outside the database backups (not built: no
// cloud region chosen). Locally the private 'erasure-ledger-dev' bucket.

// @ts-ignore Deno resolves URL imports
import { createClient } from 'https://esm.sh/@supabase/supabase-js@2';
import { OffboardingError, offboardTenant } from '../_shared/offboarding.ts';
import { storageTenantFiles, storageTenantLedger, supabaseTenantDb } from '../_shared/erasurePorts.ts';

declare const Deno: {
  serve: (handler: (req: Request) => Promise<Response>) => void;
  env: { get: (key: string) => string | undefined };
};

const LEDGER_BUCKET = 'erasure-ledger-dev';
const corsHeaders = {
  'Access-Control-Allow-Origin': '*',
  'Access-Control-Allow-Headers': 'authorization, x-client-info, apikey, content-type',
  'Access-Control-Allow-Methods': 'POST, OPTIONS',
};
const json = (body: unknown, status: number) =>
  new Response(JSON.stringify(body), { status, headers: { ...corsHeaders, 'Content-Type': 'application/json' } });

Deno.serve(async (req: Request) => {
  if (req.method === 'OPTIONS') return new Response('ok', { headers: corsHeaders });
  if (req.method !== 'POST') return json({ error: 'Method not allowed' }, 405);
  if (Deno.env.get('PEEK_OFFBOARDING_ENABLED') !== '1') {
    return json({ error: 'Tenant offboarding is not enabled in this deployment.' }, 503);
  }
  const authorization = req.headers.get('Authorization') ?? '';
  if (!/^Bearer\s+\S+/i.test(authorization)) return json({ error: 'Authentication required' }, 401);
  let body: { org_id?: unknown; confirm_name?: unknown };
  try { body = await req.json(); } catch { return json({ error: 'Send JSON with org_id and confirm_name' }, 400); }
  const orgId = typeof body.org_id === 'string' ? body.org_id : '';
  const confirmName = typeof body.confirm_name === 'string' ? body.confirm_name : '';
  if (!orgId || !confirmName) return json({ error: 'org_id and confirm_name are required' }, 400);

  const url = Deno.env.get('SUPABASE_URL') ?? '';
  const asCaller = createClient(url, Deno.env.get('SUPABASE_ANON_KEY') ?? '', {
    global: { headers: { Authorization: authorization } }, auth: { autoRefreshToken: false, persistSession: false },
  });
  const { error: authError } = await asCaller.rpc('offboard_authorize', { p_org_id: orgId, p_confirm_name: confirmName });
  if (authError) {
    const status = authError.code === '42501' ? 403 : authError.code === '22023' ? 422 : 500;
    return json({ error: status === 500 ? 'Could not check the request' : authError.message }, status);
  }

  const service = createClient(url, Deno.env.get('SUPABASE_SERVICE_ROLE_KEY') ?? '', { auth: { autoRefreshToken: false, persistSession: false } });
  try {
    const cert = await offboardTenant({
      ledger: storageTenantLedger(service, LEDGER_BUCKET),
      files: storageTenantFiles(service, LEDGER_BUCKET),
      db: supabaseTenantDb(service),
      accounts: { delete: async (id: string) => {
        const { error } = await service.auth.admin.deleteUser(id);
        if (error) throw new Error(error.message);
      } },
    }, orgId);
    return json(cert, 200);
  } catch (e) {
    if (e instanceof OffboardingError) return json({ error: e.message, code: e.code }, 500);
    return json({ error: 'Offboarding failed' }, 500);
  }
});
