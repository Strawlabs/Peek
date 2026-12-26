// @ts-ignore
import { createClient } from 'https://esm.sh/@supabase/supabase-js@2';
import { runAnthropicIngestion } from '../_shared/anthropicIngest.ts';

declare const Deno: {
  serve: (handler: (req: Request) => Promise<Response>) => void;
  env: { get: (key: string) => string | undefined };
};

const corsHeaders = {
  'Access-Control-Allow-Origin': '*',
  'Access-Control-Allow-Headers': 'authorization, x-client-info, apikey, content-type',
  'Access-Control-Allow-Methods': 'POST, OPTIONS',
};

interface SyncRequest {
  orgId?: string;
  sinceDays?: number;
}

Deno.serve(async (req: Request) => {
  if (req.method === 'OPTIONS') {
    return new Response('ok', { headers: corsHeaders });
  }

  try {
    const body = (await req.json().catch(() => ({}))) as SyncRequest;
    const orgId = body.orgId || 'org-default';
    const sinceDays = body.sinceDays || 30;

    const supabaseAdmin = createClient(
      Deno.env.get('SUPABASE_URL') ?? '',
      Deno.env.get('SUPABASE_SERVICE_ROLE_KEY') ?? '',
      { auth: { autoRefreshToken: false, persistSession: false } }
    );

    const { data: adminKey, error: secretErr } = await supabaseAdmin.rpc('peek_get_provider_secret', {
      p_org_id: orgId,
      p_provider: 'anthropic',
      p_key_type: 'admin',
    });

    if (secretErr || !adminKey) {
      return new Response(
        JSON.stringify({ error: 'No connected Anthropic Admin API key found for this organization. Connect one in Integrations first.' }),
        { status: 400, headers: { ...corsHeaders, 'Content-Type': 'application/json' } }
      );
    }

    try {
      const result = await runAnthropicIngestion(supabaseAdmin, orgId, adminKey as string, sinceDays);
      await supabaseAdmin
        .from('provider_connections')
        .update({ last_sync_at: new Date().toISOString(), last_sync_status: result.costUnitWarning || 'ok' })
        .eq('id', `conn-anthropic-${orgId}`);

      return new Response(
        JSON.stringify(result),
        { status: 200, headers: { ...corsHeaders, 'Content-Type': 'application/json' } }
      );
    } catch (ingestErr) {
      const msg = ingestErr instanceof Error ? ingestErr.message : 'Unknown ingestion error';
      await supabaseAdmin
        .from('provider_connections')
        .update({ last_sync_status: `error: ${msg}` })
        .eq('id', `conn-anthropic-${orgId}`);
      return new Response(
        JSON.stringify({ error: msg }),
        { status: 502, headers: { ...corsHeaders, 'Content-Type': 'application/json' } }
      );
    }
  } catch (err) {
    const msg = err instanceof Error ? err.message : 'Unknown error';
    console.error('[ingest-anthropic-usage] Unexpected error:', msg);
    return new Response(
      JSON.stringify({ error: 'Internal server error', details: msg }),
      { status: 500, headers: { ...corsHeaders, 'Content-Type': 'application/json' } }
    );
  }
});
