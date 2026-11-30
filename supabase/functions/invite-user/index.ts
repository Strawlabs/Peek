// @ts-ignore
import { createClient } from 'https://esm.sh/@supabase/supabase-js@2';

// Declare Deno globals for standard TypeScript compilers
declare const Deno: {
  serve: (handler: (req: Request) => Promise<Response>) => void;
  env: {
    get: (key: string) => string | undefined;
  };
};

interface InviteRequest {
  email: string;
  name: string;
  role: string;
  org_id: string;
  redirectTo?: string;
}

const corsHeaders = {
  'Access-Control-Allow-Origin': '*',
  'Access-Control-Allow-Headers': 'authorization, x-client-info, apikey, content-type',
  'Access-Control-Allow-Methods': 'POST, OPTIONS',
};

const json = (body: unknown, status: number) =>
  new Response(JSON.stringify(body), {
    status,
    headers: { ...corsHeaders, 'Content-Type': 'application/json' },
  });

// UI role labels -> org_members.role (mirrors public.ui_role_to_member_role)
const toMemberRole = (uiRole: string): 'owner' | 'admin' | 'analyst' | 'viewer' => {
  const r = uiRole.toLowerCase();
  if (r.includes('super') || r.includes('owner')) return 'owner';
  if (r.includes('admin')) return 'admin';
  if (r.includes('viewer')) return 'viewer';
  return 'analyst';
};

const EMAIL_RE = /^[^\s@]+@[^\s@]+\.[^\s@]+$/;

Deno.serve(async (req: Request) => {
  if (req.method === 'OPTIONS') {
    return new Response('ok', { headers: corsHeaders });
  }
  if (req.method !== 'POST') {
    return json({ error: 'Method not allowed' }, 405);
  }

  try {
    const supabaseUrl = Deno.env.get('SUPABASE_URL') ?? '';
    const serviceKey = Deno.env.get('SUPABASE_SERVICE_ROLE_KEY') ?? '';

    // 1. Identify the caller from their own JWT (never from the request body).
    const jwt = (req.headers.get('Authorization') || '').replace(/^Bearer\s+/i, '').trim();
    if (!jwt) {
      return json({ error: 'Authentication required' }, 401);
    }

    const supabaseAdmin = createClient(supabaseUrl, serviceKey, {
      auth: { autoRefreshToken: false, persistSession: false },
    });

    const { data: callerData, error: callerErr } = await supabaseAdmin.auth.getUser(jwt);
    const caller = callerData?.user;
    if (callerErr || !caller) {
      return json({ error: 'Authentication required' }, 401);
    }

    const { email, name, role, org_id, redirectTo } = (await req.json()) as InviteRequest;
    if (!email || !name || !role || !org_id) {
      return json({ error: 'email, name, role and org_id are required' }, 400);
    }
    if (!EMAIL_RE.test(email) || name.length > 120 || role.length > 60) {
      return json({ error: 'Invalid email, name or role' }, 400);
    }

    // 2. The caller must be an owner or admin of the target org.
    const { data: callerMembership } = await supabaseAdmin
      .from('org_members')
      .select('role')
      .eq('org_id', org_id)
      .eq('user_id', caller.id)
      .maybeSingle();

    if (!callerMembership || !['owner', 'admin'].includes(callerMembership.role)) {
      return json({ error: 'Only an owner or admin of this organization can invite members' }, 403);
    }

    const memberRole = toMemberRole(role);
    if (memberRole === 'owner' && callerMembership.role !== 'owner') {
      return json({ error: 'Only an owner can invite another owner' }, 403);
    }

    // Redirect only to this app's configured site, or a same-origin path under it.
    const siteUrl = Deno.env.get('SITE_URL') || Deno.env.get('PUBLIC_SITE_URL') || 'http://localhost:5173';
    let finalRedirectTo = `${siteUrl.replace(/\/$/, '')}/`;
    if (redirectTo) {
      try {
        if (new URL(redirectTo).origin === new URL(siteUrl).origin) finalRedirectTo = redirectTo;
      } catch {
        // ignore malformed redirect and keep the default
      }
    }

    // 3. Find or invite the auth user.
    const normalisedEmail = email.trim().toLowerCase();
    let authUserId: string | null = null;
    let linkType: 'invite' | 'recovery' = 'invite';

    const { data: existingProfile } = await supabaseAdmin
      .from('users')
      .select('id')
      .ilike('email', normalisedEmail)
      .limit(1);
    const candidateId = existingProfile?.[0]?.id;
    if (candidateId && /^[0-9a-f-]{36}$/i.test(candidateId)) {
      const { data: existing } = await supabaseAdmin.auth.admin.getUserById(candidateId);
      if (existing?.user?.email?.toLowerCase() === normalisedEmail) authUserId = existing.user.id;
    }

    if (!authUserId) {
      const { data: authData, error: authError } = await supabaseAdmin.auth.admin.inviteUserByEmail(
        normalisedEmail,
        { data: { name }, redirectTo: finalRedirectTo }
      );
      if (authError) {
        // Already registered: send a password reset instead of a new invite.
        const { data: linkData, error: linkErr } = await supabaseAdmin.auth.admin.generateLink({
          type: 'recovery',
          email: normalisedEmail,
          options: { redirectTo: finalRedirectTo },
        });
        if (linkErr || !linkData?.user) {
          console.error('[invite-user] invite failed:', authError.message);
          return json({ error: 'Could not invite this email address' }, 400);
        }
        await supabaseAdmin.auth.resetPasswordForEmail(normalisedEmail, { redirectTo: finalRedirectTo });
        authUserId = linkData.user.id;
        linkType = 'recovery';
      } else {
        authUserId = authData.user.id;
      }
    }

    // 4. Membership (source of truth for access) and the display profile.
    const { error: memberErr } = await supabaseAdmin
      .from('org_members')
      .upsert({ org_id, user_id: authUserId, role: memberRole }, { onConflict: 'org_id,user_id' });
    if (memberErr) {
      console.error('[invite-user] membership upsert failed:', memberErr.message);
      return json({ error: 'Could not add the member' }, 500);
    }

    const { error: profileErr } = await supabaseAdmin
      .from('users')
      .upsert(
        { id: authUserId, org_id, name, email: normalisedEmail, role, status: 'Pending' },
        { onConflict: 'org_id,id' }
      );
    if (profileErr) {
      console.warn('[invite-user] profile upsert warning:', profileErr.message);
    }

    return json({ success: true, userId: authUserId, linkType }, 200);
  } catch (err) {
    console.error('[invite-user] unexpected error:', err instanceof Error ? err.message : err);
    return json({ error: 'Internal server error' }, 500);
  }
});
