-- Migration: S1 tenant isolation
--
-- Replaces browser-trusted tenancy with database-enforced membership.
-- See docs/architecture/s1-security-implementation.md (findings F1-F3, F5, F11).
--
-- After this migration:
--   * org_members is the only source of org membership and role.
--   * Every RLS policy goes through is_org_member() / has_org_role(); nothing
--     reads JWT user_metadata and nothing falls back to 'org-default'.
--   * anon has no privileges on public tables or functions.
--   * Org creation, virtual key issuing and budget spend go through RPCs.
--
-- The Supabase CLI runs each migration in its own transaction.

CREATE EXTENSION IF NOT EXISTS pgcrypto WITH SCHEMA extensions;

-- ---------------------------------------------------------------------------
-- 1. Membership table
-- ---------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.org_members (
  org_id     text        NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
  user_id    uuid        NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  role       text        NOT NULL CHECK (role IN ('owner', 'admin', 'analyst', 'viewer')),
  created_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (org_id, user_id)
);
CREATE INDEX IF NOT EXISTS org_members_user_idx ON public.org_members (user_id);

-- ---------------------------------------------------------------------------
-- 2. org_id: backfill organizations, NOT NULL, no default, foreign keys
-- ---------------------------------------------------------------------------
DO $$
DECLARE
  t text;
  tenant_tables text[] := ARRAY['providers', 'api_keys', 'requests', 'policies', 'budgets',
                                'recommendations', 'outcomes', 'users', 'usage_connectors'];
BEGIN
  FOREACH t IN ARRAY tenant_tables LOOP
    EXECUTE format('UPDATE public.%I SET org_id = ''org-default'' WHERE org_id IS NULL', t);
    EXECUTE format(
      'INSERT INTO public.organizations (id, name)
         SELECT DISTINCT org_id, org_id FROM public.%I
         WHERE org_id IS NOT NULL
       ON CONFLICT (id) DO NOTHING', t);
    EXECUTE format('ALTER TABLE public.%I ALTER COLUMN org_id SET NOT NULL', t);
    EXECUTE format('ALTER TABLE public.%I ALTER COLUMN org_id DROP DEFAULT', t);
    EXECUTE format('ALTER TABLE public.%I DROP CONSTRAINT IF EXISTS %I', t, t || '_org_id_fkey');
    EXECUTE format(
      'ALTER TABLE public.%I ADD CONSTRAINT %I FOREIGN KEY (org_id)
         REFERENCES public.organizations(id) ON DELETE CASCADE', t, t || '_org_id_fkey');
  END LOOP;
END $$;

-- ---------------------------------------------------------------------------
-- 3. Primary keys that were global but must be per tenant (F11).
--    Seeded ids such as 'openai' or 'pol-pii' collide across orgs otherwise.
-- ---------------------------------------------------------------------------
ALTER TABLE public.budgets         DROP CONSTRAINT IF EXISTS budgets_pkey;
ALTER TABLE public.budgets         ADD PRIMARY KEY (org_id, team);
ALTER TABLE public.providers       DROP CONSTRAINT IF EXISTS providers_pkey;
ALTER TABLE public.providers       ADD PRIMARY KEY (org_id, id);
ALTER TABLE public.policies        DROP CONSTRAINT IF EXISTS policies_pkey;
ALTER TABLE public.policies        ADD PRIMARY KEY (org_id, id);
ALTER TABLE public.recommendations DROP CONSTRAINT IF EXISTS recommendations_pkey;
ALTER TABLE public.recommendations ADD PRIMARY KEY (org_id, id);
ALTER TABLE public.outcomes        DROP CONSTRAINT IF EXISTS outcomes_pkey;
ALTER TABLE public.outcomes        ADD PRIMARY KEY (org_id, id);
ALTER TABLE public.users           DROP CONSTRAINT IF EXISTS users_pkey;
ALTER TABLE public.users           ADD PRIMARY KEY (org_id, id);

-- ---------------------------------------------------------------------------
-- 4. Prompt and response text are no longer stored by the proxy (F10)
-- ---------------------------------------------------------------------------
ALTER TABLE public.requests ALTER COLUMN prompt   DROP NOT NULL;
ALTER TABLE public.requests ALTER COLUMN response DROP NOT NULL;

-- ---------------------------------------------------------------------------
-- 5. Virtual keys (F5). Legacy rows never stored a real hash and cannot
--    authenticate, so deactivate them. New keys store sha256 hex only.
-- ---------------------------------------------------------------------------
UPDATE public.api_keys SET active = false WHERE key_hash !~ '^[0-9a-f]{64}$';
CREATE UNIQUE INDEX IF NOT EXISTS api_keys_key_hash_uidx
  ON public.api_keys (key_hash) WHERE key_hash ~ '^[0-9a-f]{64}$';

-- ---------------------------------------------------------------------------
-- 6. Helper functions used by every policy
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.is_org_member(p_org_id text)
RETURNS boolean
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT EXISTS (
    SELECT 1 FROM public.org_members m
    WHERE m.org_id = p_org_id AND m.user_id = auth.uid()
  );
$$;

CREATE OR REPLACE FUNCTION public.has_org_role(p_org_id text, p_roles text[])
RETURNS boolean
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT EXISTS (
    SELECT 1 FROM public.org_members m
    WHERE m.org_id = p_org_id AND m.user_id = auth.uid() AND m.role = ANY (p_roles)
  );
$$;

-- Kept for compatibility with existing callers. Never reads JWT metadata and
-- never falls back to a default org: returns the caller's earliest membership.
CREATE OR REPLACE FUNCTION public.get_my_org_id()
RETURNS text
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT m.org_id FROM public.org_members m
  WHERE m.user_id = auth.uid()
  ORDER BY m.created_at, m.org_id
  LIMIT 1;
$$;

-- Maps the UI role labels stored in public.users.role to membership roles.
CREATE OR REPLACE FUNCTION public.ui_role_to_member_role(p_ui_role text)
RETURNS text
LANGUAGE sql IMMUTABLE
SET search_path = ''
AS $$
  SELECT CASE
    WHEN lower(coalesce(p_ui_role, '')) LIKE '%super%' OR lower(coalesce(p_ui_role, '')) LIKE '%owner%' THEN 'owner'
    WHEN lower(coalesce(p_ui_role, '')) LIKE '%admin%' THEN 'admin'
    WHEN lower(coalesce(p_ui_role, '')) LIKE '%viewer%' THEN 'viewer'
    ELSE 'analyst'
  END;
$$;

-- ---------------------------------------------------------------------------
-- 7. Backfill memberships from existing user rows that belong to a real
--    auth user (matched by id, or by email for rows already Active).
--    Review the result after deploy: the old client made most users Super Admin.
-- ---------------------------------------------------------------------------
INSERT INTO public.org_members (org_id, user_id, role)
SELECT DISTINCT ON (u.org_id, au.id) u.org_id, au.id, public.ui_role_to_member_role(u.role)
FROM public.users u
JOIN auth.users au
  ON au.id::text = u.id
  OR (u.status = 'Active' AND au.email IS NOT NULL AND lower(au.email) = lower(u.email))
ORDER BY u.org_id, au.id, (au.id::text = u.id) DESC
ON CONFLICT (org_id, user_id) DO NOTHING;

-- ---------------------------------------------------------------------------
-- 8. Keep org_members in step with public.users (the UI edits users.role)
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.sync_member_from_user()
RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_user uuid;
  v_new_role text;
  v_old_role text;
BEGIN
  IF TG_OP = 'DELETE' THEN
    IF OLD.id ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' THEN
      SELECT role INTO v_old_role FROM public.org_members
      WHERE org_id = OLD.org_id AND user_id = OLD.id::uuid;
      IF v_old_role = 'owner' AND (
        SELECT count(*) FROM public.org_members WHERE org_id = OLD.org_id AND role = 'owner') <= 1 THEN
        RAISE EXCEPTION 'cannot remove the last owner of an organization' USING ERRCODE = '42501';
      END IF;
      DELETE FROM public.org_members WHERE org_id = OLD.org_id AND user_id = OLD.id::uuid;
    END IF;
    RETURN OLD;
  END IF;

  -- UPDATE of role
  IF NEW.role IS DISTINCT FROM OLD.role
     AND NEW.id ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' THEN
    v_user := NEW.id::uuid;
    v_new_role := public.ui_role_to_member_role(NEW.role);
    SELECT role INTO v_old_role FROM public.org_members
    WHERE org_id = NEW.org_id AND user_id = v_user;

    IF v_old_role IS NOT NULL THEN
      -- Only owners may grant or revoke owner.
      IF (v_new_role = 'owner' OR v_old_role = 'owner')
         AND auth.uid() IS NOT NULL
         AND NOT public.has_org_role(NEW.org_id, ARRAY['owner']) THEN
        RAISE EXCEPTION 'only an owner can grant or remove the owner role' USING ERRCODE = '42501';
      END IF;
      IF v_old_role = 'owner' AND v_new_role <> 'owner' AND (
        SELECT count(*) FROM public.org_members WHERE org_id = NEW.org_id AND role = 'owner') <= 1 THEN
        RAISE EXCEPTION 'cannot demote the last owner of an organization' USING ERRCODE = '42501';
      END IF;
      UPDATE public.org_members SET role = v_new_role
      WHERE org_id = NEW.org_id AND user_id = v_user;
    END IF;
  END IF;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS users_sync_member_upd ON public.users;
CREATE TRIGGER users_sync_member_upd
  AFTER UPDATE OF role ON public.users
  FOR EACH ROW EXECUTE FUNCTION public.sync_member_from_user();

DROP TRIGGER IF EXISTS users_sync_member_del ON public.users;
CREATE TRIGGER users_sync_member_del
  BEFORE DELETE ON public.users
  FOR EACH ROW EXECUTE FUNCTION public.sync_member_from_user();

-- ---------------------------------------------------------------------------
-- 9. Policies: drop every existing public policy (F1), then rebuild
-- ---------------------------------------------------------------------------
DO $$
DECLARE r record;
BEGIN
  FOR r IN SELECT schemaname, tablename, policyname FROM pg_policies WHERE schemaname = 'public' LOOP
    EXECUTE format('DROP POLICY %I ON %I.%I', r.policyname, r.schemaname, r.tablename);
  END LOOP;
  FOR r IN SELECT tablename FROM pg_tables WHERE schemaname = 'public' LOOP
    EXECUTE format('ALTER TABLE public.%I ENABLE ROW LEVEL SECURITY', r.tablename);
  END LOOP;
END $$;

-- Standard tables: members read; owners and admins write.
DO $$
DECLARE t text;
BEGIN
  FOREACH t IN ARRAY ARRAY['providers', 'policies', 'budgets', 'outcomes', 'users', 'usage_connectors'] LOOP
    EXECUTE format('CREATE POLICY %I ON public.%I FOR SELECT TO authenticated USING (public.is_org_member(org_id))',
                   t || '_select', t);
    EXECUTE format('CREATE POLICY %I ON public.%I FOR INSERT TO authenticated WITH CHECK (public.has_org_role(org_id, ARRAY[''owner'',''admin'']))',
                   t || '_insert', t);
    EXECUTE format('CREATE POLICY %I ON public.%I FOR UPDATE TO authenticated USING (public.has_org_role(org_id, ARRAY[''owner'',''admin''])) WITH CHECK (public.has_org_role(org_id, ARRAY[''owner'',''admin'']))',
                   t || '_update', t);
    EXECUTE format('CREATE POLICY %I ON public.%I FOR DELETE TO authenticated USING (public.has_org_role(org_id, ARRAY[''owner'',''admin'']))',
                   t || '_delete', t);
  END LOOP;
END $$;

-- organizations: members read; owners and admins rename. Creation is RPC-only.
CREATE POLICY organizations_select ON public.organizations FOR SELECT TO authenticated
  USING (public.is_org_member(id));
CREATE POLICY organizations_update ON public.organizations FOR UPDATE TO authenticated
  USING (public.has_org_role(id, ARRAY['owner', 'admin']))
  WITH CHECK (public.has_org_role(id, ARRAY['owner', 'admin']));

-- org_members: members see who else is in their org. No direct writes.
CREATE POLICY org_members_select ON public.org_members FOR SELECT TO authenticated
  USING (public.is_org_member(org_id));

-- requests: append-only telemetry. Analysts and above may send simulated requests.
CREATE POLICY requests_select ON public.requests FOR SELECT TO authenticated
  USING (public.is_org_member(org_id));
CREATE POLICY requests_insert ON public.requests FOR INSERT TO authenticated
  WITH CHECK (public.has_org_role(org_id, ARRAY['owner', 'admin', 'analyst']));
-- Owners only, for the demo "reset" in the UI. Remove once real ingestion lands (S3):
-- telemetry is evidence and should be append-only.
CREATE POLICY requests_delete ON public.requests FOR DELETE TO authenticated
  USING (public.has_org_role(org_id, ARRAY['owner']));

-- recommendations: analysts may apply or dismiss.
CREATE POLICY recommendations_select ON public.recommendations FOR SELECT TO authenticated
  USING (public.is_org_member(org_id));
CREATE POLICY recommendations_insert ON public.recommendations FOR INSERT TO authenticated
  WITH CHECK (public.has_org_role(org_id, ARRAY['owner', 'admin']));
CREATE POLICY recommendations_update ON public.recommendations FOR UPDATE TO authenticated
  USING (public.has_org_role(org_id, ARRAY['owner', 'admin', 'analyst']))
  WITH CHECK (public.has_org_role(org_id, ARRAY['owner', 'admin', 'analyst']));
CREATE POLICY recommendations_delete ON public.recommendations FOR DELETE TO authenticated
  USING (public.has_org_role(org_id, ARRAY['owner', 'admin']));

-- api_keys: members read metadata; admins revoke. Issuing is RPC-only.
CREATE POLICY api_keys_select ON public.api_keys FOR SELECT TO authenticated
  USING (public.is_org_member(org_id));
CREATE POLICY api_keys_update ON public.api_keys FOR UPDATE TO authenticated
  USING (public.has_org_role(org_id, ARRAY['owner', 'admin']))
  WITH CHECK (public.has_org_role(org_id, ARRAY['owner', 'admin']));
CREATE POLICY api_keys_delete ON public.api_keys FOR DELETE TO authenticated
  USING (public.has_org_role(org_id, ARRAY['owner', 'admin']));

-- ---------------------------------------------------------------------------
-- 10. RPCs
-- ---------------------------------------------------------------------------

-- Creates an org and makes the caller its owner.
CREATE OR REPLACE FUNCTION public.create_organization(p_name text)
RETURNS text
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_uid   uuid := auth.uid();
  v_id    text;
  v_name  text := btrim(coalesce(p_name, ''));
  v_email text;
  v_display text;
BEGIN
  IF v_uid IS NULL THEN
    RAISE EXCEPTION 'not authenticated' USING ERRCODE = '42501';
  END IF;
  IF v_name = '' OR length(v_name) > 120 THEN
    RAISE EXCEPTION 'organization name must be 1-120 characters' USING ERRCODE = '22023';
  END IF;

  v_id := 'org-' || encode(extensions.gen_random_bytes(8), 'hex');
  INSERT INTO public.organizations (id, name) VALUES (v_id, v_name);
  INSERT INTO public.org_members (org_id, user_id, role) VALUES (v_id, v_uid, 'owner');

  SELECT au.email, coalesce(nullif(btrim(au.raw_user_meta_data ->> 'name'), ''), split_part(au.email, '@', 1))
    INTO v_email, v_display
  FROM auth.users au WHERE au.id = v_uid;

  INSERT INTO public.users (id, org_id, name, email, role, status)
  VALUES (v_uid::text, v_id, coalesce(v_display, 'Owner'), coalesce(v_email, ''), 'Super Admin', 'Active')
  ON CONFLICT (org_id, id) DO NOTHING;

  RETURN v_id;
END;
$$;

-- Issues a virtual key. The raw key is returned once and never stored.
CREATE OR REPLACE FUNCTION public.create_virtual_key(p_org_id text, p_team text, p_name text)
RETURNS json
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_key  text;
  v_id   text;
  v_team text := btrim(coalesce(p_team, ''));
  v_name text := btrim(coalesce(p_name, ''));
  v_created timestamptz;
BEGIN
  IF NOT public.has_org_role(p_org_id, ARRAY['owner', 'admin']) THEN
    RAISE EXCEPTION 'only an owner or admin of this organization can issue keys' USING ERRCODE = '42501';
  END IF;
  IF v_team = '' OR length(v_team) > 100 OR v_name = '' OR length(v_name) > 100 THEN
    RAISE EXCEPTION 'team and name must be 1-100 characters' USING ERRCODE = '22023';
  END IF;

  v_key := 'pk_live_' || encode(extensions.gen_random_bytes(24), 'hex');
  v_id  := 'key-' || encode(extensions.gen_random_bytes(8), 'hex');

  INSERT INTO public.api_keys (id, org_id, team, name, key_prefix, key_hash, active)
  VALUES (v_id, p_org_id, v_team, v_name, left(v_key, 16),
          encode(extensions.digest(v_key, 'sha256'), 'hex'), true)
  RETURNING created_at INTO v_created;

  RETURN json_build_object('id', v_id, 'key', v_key, 'key_prefix', left(v_key, 16),
                           'team', v_team, 'name', v_name, 'created_at', v_created);
END;
$$;

-- Activates the caller's invited profile rows in orgs they are a member of.
CREATE OR REPLACE FUNCTION public.claim_my_profile()
RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_uid   uuid := auth.uid();
  v_email text;
BEGIN
  IF v_uid IS NULL THEN
    RAISE EXCEPTION 'not authenticated' USING ERRCODE = '42501';
  END IF;
  SELECT email INTO v_email FROM auth.users WHERE id = v_uid;

  UPDATE public.users u SET status = 'Active'
  WHERE u.id = v_uid::text AND u.status = 'Pending' AND public.is_org_member(u.org_id);

  IF v_email IS NOT NULL THEN
    UPDATE public.users u SET id = v_uid::text, status = 'Active'
    WHERE lower(u.email) = lower(v_email)
      AND u.id <> v_uid::text
      AND public.is_org_member(u.org_id)
      AND NOT EXISTS (SELECT 1 FROM public.users x WHERE x.org_id = u.org_id AND x.id = v_uid::text);
  END IF;
END;
$$;

-- Atomic budget spend for the proxy (F11). Service role only.
CREATE OR REPLACE FUNCTION public.increment_budget_spent(p_org_id text, p_team text, p_amount numeric)
RETURNS void
LANGUAGE sql SECURITY DEFINER
SET search_path = ''
AS $$
  UPDATE public.budgets SET spent = spent + p_amount
  WHERE org_id = p_org_id AND team = p_team;
$$;

-- ---------------------------------------------------------------------------
-- 11. Privileges (F2)
-- ---------------------------------------------------------------------------
REVOKE ALL ON ALL TABLES    IN SCHEMA public FROM anon;
REVOKE ALL ON ALL SEQUENCES IN SCHEMA public FROM anon;
REVOKE ALL ON ALL FUNCTIONS IN SCHEMA public FROM anon;
ALTER DEFAULT PRIVILEGES IN SCHEMA public REVOKE ALL ON TABLES    FROM anon;
ALTER DEFAULT PRIVILEGES IN SCHEMA public REVOKE ALL ON SEQUENCES FROM anon;
ALTER DEFAULT PRIVILEGES IN SCHEMA public REVOKE ALL ON FUNCTIONS FROM anon;

GRANT SELECT, INSERT, UPDATE, DELETE ON ALL TABLES IN SCHEMA public TO authenticated;
REVOKE INSERT, UPDATE, DELETE ON public.org_members FROM authenticated;
GRANT SELECT ON public.org_members TO authenticated;
GRANT ALL ON public.org_members TO service_role;

-- Functions are executable by PUBLIC by default; tighten each one.
REVOKE ALL ON FUNCTION public.is_org_member(text)                       FROM PUBLIC;
REVOKE ALL ON FUNCTION public.has_org_role(text, text[])                FROM PUBLIC;
REVOKE ALL ON FUNCTION public.get_my_org_id()                           FROM PUBLIC;
REVOKE ALL ON FUNCTION public.ui_role_to_member_role(text)              FROM PUBLIC;
REVOKE ALL ON FUNCTION public.sync_member_from_user()                   FROM PUBLIC;
REVOKE ALL ON FUNCTION public.create_organization(text)                 FROM PUBLIC;
REVOKE ALL ON FUNCTION public.create_virtual_key(text, text, text)      FROM PUBLIC;
REVOKE ALL ON FUNCTION public.claim_my_profile()                        FROM PUBLIC;
REVOKE ALL ON FUNCTION public.increment_budget_spent(text, text, numeric) FROM PUBLIC;

GRANT EXECUTE ON FUNCTION public.is_org_member(text)                  TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.has_org_role(text, text[])           TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.get_my_org_id()                      TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.ui_role_to_member_role(text)         TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.create_organization(text)            TO authenticated;
GRANT EXECUTE ON FUNCTION public.create_virtual_key(text, text, text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.claim_my_profile()                   TO authenticated;
GRANT EXECUTE ON FUNCTION public.increment_budget_spent(text, text, numeric) TO service_role;

