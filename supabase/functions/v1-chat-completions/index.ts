// @ts-ignore
import { createClient } from 'https://esm.sh/@supabase/supabase-js@2';
import { forwardChat, parseChatRequest, promptTextOf } from '../_shared/gateway.ts';

declare const Deno: {
  serve: (handler: (req: Request) => Promise<Response>) => void;
  env: {
    get: (key: string) => string | undefined;
  };
};

const corsHeaders = {
  'Access-Control-Allow-Origin': '*',
  'Access-Control-Allow-Headers': 'authorization, x-client-info, apikey, content-type, x-peek-team, x-peek-workflow, x-peek-customer',
  'Access-Control-Allow-Methods': 'POST, GET, OPTIONS',
};

const json = (body: unknown, status: number) =>
  new Response(JSON.stringify(body), { status, headers: { ...corsHeaders, 'Content-Type': 'application/json' } });

const errorResponse = (status: number, type: string, message: string) =>
  json({ error: { message, type, code: status } }, status);

const sha256Hex = async (value: string) => {
  const digest = await crypto.subtle.digest('SHA-256', new TextEncoder().encode(value));
  return Array.from(new Uint8Array(digest), b => b.toString(16).padStart(2, '0')).join('');
};

Deno.serve(async (req: Request) => {
  if (req.method === 'OPTIONS') {
    return new Response('ok', { headers: corsHeaders });
  }

  const startTime = performance.now();

  try {
    const authHeader = req.headers.get('Authorization') || '';
    const virtualKey = authHeader.replace('Bearer ', '').trim();

    const supabaseAdmin = createClient(
      Deno.env.get('SUPABASE_URL') ?? '',
      Deno.env.get('SUPABASE_SERVICE_ROLE_KEY') ?? '',
      { auth: { autoRefreshToken: false, persistSession: false } }
    );

    // 1. Authenticate the Peek virtual key. There is no anonymous or default
    //    tenant: a missing, malformed, unknown or revoked key is rejected.
    const unauthorized = () => errorResponse(401, 'peek_authentication_error', 'Invalid or revoked Peek virtual API key.');

    if (!/^pk_live_[0-9a-f]{48}$/.test(virtualKey)) {
      return unauthorized();
    }

    const keyHash = await sha256Hex(virtualKey);
    const { data: keyRow, error: keyErr } = await supabaseAdmin
      .from('api_keys')
      .select('org_id, team')
      .eq('key_hash', keyHash)
      .eq('active', true)
      .maybeSingle();

    if (keyErr) {
      console.error('[v1-chat-completions] key lookup failed:', keyErr.code);
      return errorResponse(503, 'peek_gateway_error', 'The gateway is temporarily unavailable.');
    }
    if (!keyRow) {
      return unauthorized();
    }

    const team: string = keyRow.team;
    const orgId: string = keyRow.org_id;

    const workflow = req.headers.get('X-Peek-Workflow') || 'API Gateway Proxy';
    const customer = req.headers.get('X-Peek-Customer') || 'Unassigned';

    // 2. Parse the OpenAI chat-completion request
    const parsed = parseChatRequest(await req.json().catch(() => null));
    if (!parsed.ok) return errorResponse(parsed.status, parsed.type, parsed.message);
    const model = parsed.body.model;
    const promptText = promptTextOf(parsed.body);

    // 3. Fetch active governance policies for this organization
    const { data: dbPolicies, error: policyErr } = await supabaseAdmin
      .from('policies')
      .select('*')
      .eq('org_id', orgId)
      .eq('active', true);

    // Without its policies the gateway can't tell what to block, so it stops.
    if (policyErr) {
      console.error('[v1-chat-completions] policy lookup failed:', policyErr.code);
      return errorResponse(503, 'peek_gateway_error', 'The gateway could not load its policies, so the request was not sent.');
    }

    let status = 'Optimal';
    let blockRequest = false;
    let blockReason = '';

    // Check PII Protection Policy
    const piiPolicy = dbPolicies?.find((p: any) => p.id === 'pol-pii' || p.type === 'data_leakage');
    if (piiPolicy) {
      const hasEmail = /\b[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}\b/.test(promptText);
      const hasCard = /\b(?:\d[ -]*?){13,16}\b/.test(promptText);
      const hasSSN = /\b\d{3}-\d{2}-\d{4}\b/.test(promptText);

      if (hasEmail || hasCard || hasSSN) {
        const piiKind = hasEmail ? 'Email' : hasCard ? 'Credit Card' : 'SSN';
        if (piiPolicy.action === 'block') {
          blockRequest = true;
          status = 'PII Leak Blocked';
          blockReason = `Gateway Blocked: ${piiKind} pattern detected in prompt payload.`;
        } else {
          status = 'PII Leak Flagged';
        }
      }
    }

    // Check Model Restriction Policy
    const modelPolicy = dbPolicies?.find((p: any) => p.id === 'pol-models' || p.type === 'model_restriction');
    if (!blockRequest && modelPolicy) {
      if (model === 'gpt-4o' && team === 'Marketing') {
        if (modelPolicy.action === 'block') {
          blockRequest = true;
          status = 'Policy Blocked';
          blockReason = `Gateway Blocked: Model 'gpt-4o' is restricted for '${team}' team.`;
        } else {
          status = 'Policy Flagged';
        }
      }
    }

    // Handle Policy Rejection Immediately
    if (blockRequest) {
      const endTime = performance.now();
      const latency = parseFloat(((endTime - startTime) / 1000).toFixed(2));

      // Log blocked attempt to DB
      const { error: logErr } = await supabaseAdmin.from('requests').insert({
        id: 'req-' + crypto.randomUUID(),
        org_id: orgId,
        provider: 'openai',
        model,
        tokens_in: 0, // never sent, so nothing was used
        tokens_out: 0,
        cost: 0,
        latency,
        timestamp: Date.now(),
        team,
        project: 'Unassigned',
        department: 'Unassigned',
        workflow,
        customer,
        // Prompt and response text are not stored (see S1, finding F10).
        prompt: null,
        response: `ERROR 403: ${blockReason}`,
        status
      });

      if (logErr) console.error('[v1-chat-completions] blocked request not logged:', logErr.code);

      return errorResponse(403, 'peek_policy_violation', blockReason);
    }

    // 4. Forward to the provider. Its answer is returned as it came; a failure
    //    is returned as a failure and records no usage.
    const result = await forwardChat(parsed, Deno.env.get('OPENAI_API_KEY'));
    if (!result.ok) {
      console.warn('[v1-chat-completions] not forwarded:', result.type, result.status);
      return errorResponse(result.status, result.type, result.message);
    }

    const latency = Number(((performance.now() - startTime) / 1000).toFixed(2));

    // 5. Record what the provider metered.
    if (!result.usage) {
      console.error('[v1-chat-completions] provider sent no usage; request not metered');
      return json({ ...result.data, peek_telemetry: null }, 200);
    }
    const { tokensIn, tokensOut, cost } = result.usage;

    // Update team budget spend atomically (no read-modify-write race)
    const { error: budgetErr } = await supabaseAdmin.rpc('increment_budget_spent', {
      p_org_id: orgId,
      p_team: team,
      p_amount: cost,
    });
    if (budgetErr) console.error('[v1-chat-completions] budget update failed:', budgetErr.code);

    const { error: logErr } = await supabaseAdmin.from('requests').insert({
      id: 'req-' + crypto.randomUUID(),
      org_id: orgId,
      provider: 'openai',
      model,
      tokens_in: tokensIn,
      tokens_out: tokensOut,
      cost,
      latency,
      timestamp: Date.now(),
      team,
      project: 'Unassigned',
      department: 'Unassigned',
      workflow,
      customer,
      // Prompt and response text are not stored (see S1, finding F10).
      prompt: null,
      response: null,
      status,
    });
    if (logErr) console.error('[v1-chat-completions] request not logged:', logErr.code);

    return json({ ...result.data, peek_telemetry: { cost, latency, status, team } }, 200);
  } catch (err) {
    console.error('[v1-chat-completions] unexpected error:', err instanceof Error ? err.name : 'unknown');
    return errorResponse(500, 'peek_gateway_error', 'Internal gateway error.');
  }
});
