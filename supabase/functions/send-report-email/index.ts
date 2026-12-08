// Reports screen "Run now" by email (W5.5 security pass).
//
// Before W5.5 this function sent any HTML the caller described, with figures
// and a caller-chosen link, to any address, to anyone holding the public anon
// key. Now:
//   * the caller must be signed in, and an owner or admin of org_id
//     (report_share_candidates checks it in the database);
//   * the recipient must be a member of that organization;
//   * the email is links only (v3.1 §6.3): organization name, a fixed report
//     title and PEEK_APP_URL; no figures, nothing else from the request;
//   * provider errors are not echoed back, and the send is audited.
//
// POST { org_id, report_id: 'exec' | 'spend' | 'gov' | 'forecast', to }
// Settings: PEEK_APP_URL, RESEND_API_KEY, REPORT_EMAIL_FROM (provider not
// chosen yet; without them nothing is sent and the reason is returned).

// @ts-ignore Deno resolves URL imports
import { createClient } from 'https://esm.sh/@supabase/supabase-js@2';
import { NO_PROVIDER, resendSender } from '../_shared/reportLink.ts';
import { planNotice, type Candidate } from '../_shared/scheduledNotice.ts';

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

Deno.serve(async (req: Request) => {
  if (req.method === 'OPTIONS') return new Response('ok', { headers: corsHeaders });
  if (req.method !== 'POST') return json({ error: 'Method not allowed' }, 405);

  const authorization = req.headers.get('Authorization') ?? '';
  if (!/^Bearer\s+\S+/i.test(authorization)) return json({ error: 'Authentication required' }, 401);
  const token = authorization.replace(/^Bearer\s+/i, '');

  let body: { org_id?: unknown; report_id?: unknown; to?: unknown };
  try {
    body = await req.json();
  } catch {
    return json({ error: 'Send JSON with org_id, report_id and to' }, 400);
  }
  const orgId = typeof body.org_id === 'string' ? body.org_id : '';
  const reportId = typeof body.report_id === 'string' ? body.report_id : '';
  const to = typeof body.to === 'string' ? body.to : '';
  if (!orgId || !reportId || !to || to.length > 320) return json({ error: 'org_id, report_id and to are required' }, 400);

  const asCaller = createClient(Deno.env.get('SUPABASE_URL') ?? '', Deno.env.get('SUPABASE_ANON_KEY') ?? '', {
    global: { headers: { Authorization: authorization } },
    auth: { autoRefreshToken: false, persistSession: false },
  });
  // The anon key is a valid JWT for the gateway; a real user is required here.
  const { data: userData } = await asCaller.auth.getUser(token);
  if (!userData?.user?.id) return json({ error: 'Authentication required' }, 401);

  const { data: candidates, error: cErr } = await asCaller.rpc('report_share_candidates', { p_org_id: orgId });
  if (cErr) {
    return cErr.code === '42501'
      ? json({ error: 'Only an owner or admin of this organization can email reports' }, 403)
      : json({ error: 'Could not check the recipient' }, 500);
  }
  const { data: org } = await asCaller.from('organizations').select('name').eq('id', orgId).maybeSingle();
  if (!org?.name) return json({ error: 'Organization not found' }, 404);

  const plan = planNotice({ candidates: (candidates ?? []) as Candidate[], to, reportId, orgName: org.name,
    appUrl: Deno.env.get('PEEK_APP_URL') });
  if (!plan.ok) return json({ error: plan.error }, plan.status);

  const apiKey = Deno.env.get('RESEND_API_KEY');
  const from = Deno.env.get('REPORT_EMAIL_FROM');
  if (!apiKey || !from) return json({ sent: false, reason: NO_PROVIDER }, 503);

  const r = await resendSender(apiKey, from)(plan.email);
  await asCaller.rpc('append_audit_event', {
    p_org_id: orgId, p_action: 'report.notice_emailed', p_entity_type: 'report', p_entity_id: reportId,
    p_payload: { recipient_user_id: plan.recipient.user_id, sent: r.ok, reason: r.ok ? null : r.reason },
  });
  if (!r.ok) return json({ sent: false, reason: r.reason }, 502);
  return json({ sent: true }, 200);
});
