// @ts-ignore
import { createClient } from 'https://esm.sh/@supabase/supabase-js@2';
import { validateAnthropicAdminKey, runAnthropicIngestion } from '../_shared/anthropicIngest.ts';

declare const Deno: {
  serve: (handler: (req: Request) => Promise<Response>) => void;
  env: { get: (key: string) => string | undefined };
};

const corsHeaders = {
  'Access-Control-Allow-Origin': '*',
  'Access-Control-Allow-Headers': 'authorization, x-client-info, apikey, content-type',
  'Access-Control-Allow-Methods': 'POST, OPTIONS',
};

interface ConnectRequest {
  orgId?: string;
  adminApiKey: string;
}

Deno.serve(async (req: Request) => {
  if (req.method === 'OPTIONS') {
    return new Response('ok', { headers: corsHeaders });
  }

  try {
    const { orgId = 'org-default', adminApiKey } = (await req.json()) as ConnectRequest;

    if (!adminApiKey || !adminApiKey.trim()) {
      return new Response(
        JSON.stringify({ error: 'adminApiKey is required.' }),
        { status: 400, headers: { ...corsHeaders, 'Content-Type': 'application/json' } }
      );
    }

    const validation = await validateAnthropicAdminKey(adminApiKey);
    if (!validation.ok) {
      return new Response(
        JSON.stringify({ error: validation.error || 'Invalid Anthropic Admin API key.' }),
        { status: 401, headers: { ...corsHeaders, 'Content-Type': 'application/json' } }
      );
    }

    const supabaseAdmin = createClient(
      Deno.env.get('SUPABASE_URL') ?? '',
      Deno.env.get('SUPABASE_SERVICE_ROLE_KEY') ?? '',
      { auth: { autoRefreshToken: false, persistSession: false } }
    );

    const last4 = adminApiKey.slice(-4);
    const { error: rpcErr } = await supabaseAdmin.rpc('peek_upsert_provider_connection', {
      p_org_id: orgId,
      p_provider: 'anthropic',
      p_key_type: 'admin',
      p_secret: adminApiKey,
      p_last4: last4,
    });

    if (rpcErr) {
      return new Response(
        JSON.stringify({ error: `Failed to store connection: ${rpcErr.message}` }),
        { status: 500, headers: { ...corsHeaders, 'Content-Type': 'application/json' } }
      );
    }

    // Kick off an initial 30-day sync so the user sees data immediately.
    let initialSyncTriggered = false;
    let syncSummary: unknown = null;
    try {
      const result = await runAnthropicIngestion(supabaseAdmin, orgId, adminApiKey, 30);
      initialSyncTriggered = true;
      syncSummary = result;
      await supabaseAdmin
        .from('provider_connections')
        .update({ last_sync_at: new Date().toISOString(), last_sync_status: result.costUnitWarning || 'ok' })
        .eq('id', `conn-anthropic-${orgId}`);
    } catch (syncErr) {
      // Connection is still valid even if the first sync attempt fails — surface the
      // warning but don't fail the whole connect operation.
      await supabaseAdmin
        .from('provider_connections')
        .update({ last_sync_status: `error: ${syncErr instanceof Error ? syncErr.message : 'unknown'}` })
        .eq('id', `conn-anthropic-${orgId}`);
    }

    return new Response(
      JSON.stringify({ connected: true, last4, initialSyncTriggered, syncSummary }),
      { status: 200, headers: { ...corsHeaders, 'Content-Type': 'application/json' } }
    );
  } catch (err) {
    const msg = err instanceof Error ? err.message : 'Unknown error';
    console.error('[connect-anthropic] Unexpected error:', msg);
    return new Response(
      JSON.stringify({ error: 'Internal server error', details: msg }),
      { status: 500, headers: { ...corsHeaders, 'Content-Type': 'application/json' } }
    );
  }
});
