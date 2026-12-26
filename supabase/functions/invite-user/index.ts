// @ts-ignore
import { createClient } from 'https://esm.sh/@supabase/supabase-js@2';
import { ownsAddress, unusablePassword } from '../_shared/invite.ts';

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

    const body = (await req.json().catch(() => null)) as Partial<Record<keyof InviteRequest, unknown>> | null;
    const { email, name, role, org_id, redirectTo } = (body ?? {}) as InviteRequest;
    if (![email, name, role, org_id].every((v) => typeof v === 'string' && v)) {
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
    if (typeof redirectTo === 'string' && redirectTo) {
      try {
        if (new URL(redirectTo).origin === new URL(siteUrl).origin) finalRedirectTo = redirectTo;
      } catch {
        // ignore malformed redirect and keep the default
      }
    }

    // Inviting never changes someone who is already a member. Role changes go
    // through public.users, where the database protects owners; this function
    // writes with the service role, which would skip those checks.
    const alreadyMember = () =>
      json({ error: 'This person is already a member. Change their role from the members list.' }, 409);
    const findMembership = (userId: string) => supabaseAdmin
      .from('org_members').select('role').eq('org_id', org_id).eq('user_id', userId).maybeSingle();

    // 3. Find or invite the auth user.
    const normalisedEmail = email.trim().toLowerCase();
    let authUserId: string | null = null;
    // 'added': an existing account got access; no email is sent.
    let linkType: 'invite' | 'recovery' | 'added' = 'invite';

    const { data: existingProfile, error: findErr } = await supabaseAdmin
      .from('users')
      .select('id')
      .ilike('email', normalisedEmail)
      .limit(1);
    if (findErr) throw new Error('profile lookup failed');
    const candidateId = existingProfile?.[0]?.id;
    if (candidateId && /^[0-9a-f-]{36}$/i.test(candidateId)) {
      const { data: existing } = await supabaseAdmin.auth.admin.getUserById(candidateId);
      if (existing?.user?.email?.toLowerCase() === normalisedEmail) {
        // Checked first: inviting again would cancel the link they already have.
        const { data: member, error: lookupErr } = await findMembership(existing.user.id);
        if (lookupErr) throw new Error('membership lookup failed');
        if (member) return alreadyMember();
        if (ownsAddress(existing.user, normalisedEmail)) {
          authUserId = existing.user.id;
          linkType = 'added';
        }
      }
    }

    if (!authUserId) {
      // Create the account, or find one that was never confirmed, without
      // sending anything yet. Someone else may have made it with this address,
      // so drop whatever password it has: the invited person sets their own.
      // This comes before the email, because a password change cancels its link.
      const { data: pending, error: authError } = await supabaseAdmin.auth.admin.generateLink({
        type: 'invite', email: normalisedEmail, options: { data: { name }, redirectTo: finalRedirectTo },
      });
      if (authError) {
        const refuse = () => {
          console.error('[invite-user] invite failed:', authError.code ?? authError.status);
          return json({ error: 'Could not invite this email address' }, 400);
        };
        // Already registered: send a password reset instead of a new invite.
        // Any other failure, such as an email limit, must not add a member.
        if (authError.code !== 'email_exists') return refuse();
        const { data: linkData, error: linkErr } = await supabaseAdmin.auth.admin.generateLink({
          type: 'recovery',
          email: normalisedEmail,
          options: { redirectTo: finalRedirectTo },
        });
        if (linkErr || !ownsAddress(linkData?.user, normalisedEmail)) return refuse();
        const { data: member, error: lookupErr } = await findMembership(linkData.user.id);
        if (lookupErr) throw new Error('membership lookup failed');
        if (member) return alreadyMember();
        await supabaseAdmin.auth.resetPasswordForEmail(normalisedEmail, { redirectTo: finalRedirectTo });
        authUserId = linkData.user.id;
        linkType = 'recovery';
      } else {
        authUserId = pending.user.id;
        const { error: pwErr } = await supabaseAdmin.auth.admin.updateUserById(authUserId, { password: unusablePassword() });
        const { error: sendErr } = pwErr ? { error: pwErr } : await supabaseAdmin.auth.admin.inviteUserByEmail(
          normalisedEmail,
          { data: { name }, redirectTo: finalRedirectTo }
        );
        if (sendErr) {
          console.error('[invite-user] invite failed:', sendErr.code ?? sendErr.status);
          return json({ error: 'Could not invite this email address' }, 400);
        }
      }
    }

    // 4. Membership (source of truth for access) and the display profile.
    const { error: memberErr } = await supabaseAdmin
      .from('org_members')
      .insert({ org_id, user_id: authUserId, role: memberRole });
    // Added by someone else since the check above: leave their role alone.
    if (memberErr?.code === '23505') return alreadyMember();
    if (memberErr) {
      console.error('[invite-user] membership insert failed:', memberErr.code);
      return json({ error: 'Could not add the member' }, 500);
    }

    const { error: profileErr } = await supabaseAdmin
      .from('users')
      .upsert(
        { id: authUserId, org_id, name, email: normalisedEmail, role, status: 'Pending' },
        { onConflict: 'org_id,id' }
      );
    if (profileErr) {
      // Without a profile the person would have access but not show up in the
      // members list. Undo the membership added above so the invite can be retried.
      console.error('[invite-user] profile upsert failed:', profileErr.code);
      const { error: undoErr } = await supabaseAdmin
        .from('org_members').delete().eq('org_id', org_id).eq('user_id', authUserId);
      if (undoErr) console.error('[invite-user] membership undo failed:', undoErr.code);
      return json({ error: 'Could not add the member' }, 500);
    }

    return json({ success: true, userId: authUserId, linkType }, 200);
  } catch (err) {
    console.error('[invite-user] unexpected error:', err instanceof Error ? err.name : 'unknown');
    return json({ error: 'Internal server error' }, 500);
  }
});
