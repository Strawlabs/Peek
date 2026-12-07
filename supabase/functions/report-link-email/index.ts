// W4.5: email a link to a saved FinOps report snapshot to members of the org.
//
// POST application/json { org_id, snapshot_id, recipient_user_ids: uuid[] }
//
// public.report_share runs as the caller (their JWT): it checks that they are
// an owner or admin, that the snapshot is the org's and that every recipient
// is a member, queues one delivery each and audits the share. Only then does
// this function use the service role, and only to record each delivery's
// outcome through public.report_delivery_mark.
//
// Settings: PEEK_APP_URL (the app's address for the link; never taken from the
// request), RESEND_API_KEY and REPORT_EMAIL_FROM (the provider; if either is
// missing, nothing is sent and each delivery says why).

// @ts-ignore Deno resolves URL imports
import { createClient } from 'https://esm.sh/@supabase/supabase-js@2';
import { deliverLinks, resendSender, type ShareResult } from '../_shared/reportLink.ts';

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

  const authorization = req.headers.get('Authorization') ?? '';
  if (!/^Bearer\s+\S+/i.test(authorization)) return json({ error: 'Authentication required' }, 401);

  let body: { org_id?: unknown; snapshot_id?: unknown; recipient_user_ids?: unknown };
  try {
    body = await req.json();
  } catch {
    return json({ error: 'Send JSON with org_id, snapshot_id and recipient_user_ids' }, 400);
  }
  const orgId = typeof body.org_id === 'string' ? body.org_id : '';
  const snapshotId = typeof body.snapshot_id === 'string' ? body.snapshot_id : '';
  const recipients = Array.isArray(body.recipient_user_ids) ? body.recipient_user_ids : [];
  if (!orgId || !UUID.test(snapshotId) || recipients.length === 0 || recipients.length > 50
      || !recipients.every((r) => typeof r === 'string' && UUID.test(r))) {
    return json({ error: 'org_id, snapshot_id and 1 to 50 recipient_user_ids are required' }, 400);
  }

  const url = Deno.env.get('SUPABASE_URL') ?? '';
  const asCaller = createClient(url, Deno.env.get('SUPABASE_ANON_KEY') ?? '', {
    global: { headers: { Authorization: authorization } },
    auth: { autoRefreshToken: false, persistSession: false },
  });
  const { data, error } = await asCaller.rpc('report_share', { p_org_id: orgId, p_snapshot_id: snapshotId, p_recipients: recipients });
  if (error) {
    const status = error.code === '42501' ? 403 : error.code === '22023' || error.code === 'P0002' ? 422 : 500;
    return json({ error: status === 500 ? 'Could not share the report' : error.message }, status);
  }
  const share = data as ShareResult;

  const service = createClient(url, Deno.env.get('SUPABASE_SERVICE_ROLE_KEY') ?? '', {
    auth: { autoRefreshToken: false, persistSession: false },
  });
  const apiKey = Deno.env.get('RESEND_API_KEY');
  const from = Deno.env.get('REPORT_EMAIL_FROM');
  const outcomes = await deliverLinks(share, {
    appUrl: Deno.env.get('PEEK_APP_URL'),
    send: apiKey && from ? resendSender(apiKey, from) : null,
    mark: async (id, status, reason, ref) => {
      const { error: markError } = await service.rpc('report_delivery_mark',
        { p_org_id: orgId, p_delivery_id: id, p_status: status, p_reason: reason, p_provider_ref: ref });
      if (markError) console.error('report_delivery_mark failed', markError.code);
    },
  });
  return json({ snapshot_id: share.snapshot_id, deliveries: outcomes }, 200);
});
