-- Phase 1 W5.4: tenant offboarding and the deletion certificate
-- (target architecture v3.1 §6.2, v3.2 C5 "Tenant offboarding").
--
-- The tenant-offboard function writes the tenant tombstone to the ledger
-- (org id and timestamp only), deletes the org's stored files, then calls
-- tenant_offboard, which in one transaction:
--   * counts what is about to be deleted, per table;
--   * deletes the organization: everything else cascades, including
--     connector credentials (ciphertext and wrapped key: crypto-shred);
--   * checks that no row with this org_id is left in any table, and no file
--     under its prefix in any bucket, and refuses to commit otherwise;
--   * keeps one tenant_deletion row (no FK, no personal data) as the
--     certificate's record.
-- Append-only guards step aside for this transaction only (peek.offboarding).

-- ---------------------------------------------------------------------------
-- 1. Guards that refuse deletes step aside while peek.offboarding is on
-- ---------------------------------------------------------------------------
DO $$
DECLARE
  t record;
  def text;
  cond constant text := $c$current_setting('peek.offboarding', true) IS DISTINCT FROM 'on'$c$;
BEGIN
  FOR t IN SELECT tg.oid, tg.tgname, c.relname FROM pg_trigger tg JOIN pg_class c ON c.oid = tg.tgrelid
           WHERE c.relnamespace = 'public'::regnamespace AND NOT tg.tgisinternal AND tg.tgconstraint = 0
             AND (tg.tgtype & 8) > 0 AND (tg.tgtype & 2) > 0 LOOP          -- BEFORE ... DELETE
    def := pg_get_triggerdef(t.oid);
    IF position('peek.offboarding' IN def) > 0 THEN CONTINUE; END IF;
    IF position(' WHEN (' IN def) > 0 THEN
      def := replace(def, ' WHEN (', ' WHEN (' || cond || ' AND ');
    ELSE
      def := replace(def, ' EXECUTE FUNCTION', ' WHEN (' || cond || ') EXECUTE FUNCTION');
    END IF;
    EXECUTE format('DROP TRIGGER %I ON public.%I', t.tgname, t.relname);
    EXECUTE def;
  END LOOP;
END $$;

-- ---------------------------------------------------------------------------
-- 2. The record that outlives the tenant (no FK, no personal data)
-- ---------------------------------------------------------------------------
CREATE TABLE public.tenant_deletion (
  org_id        text        NOT NULL,
  tombstone_id  uuid        NOT NULL PRIMARY KEY,
  requested_at  timestamptz NOT NULL,
  completed_at  timestamptz NOT NULL DEFAULT now(),
  counts        jsonb       NOT NULL,
  storage       jsonb       NOT NULL DEFAULT '{}'
);
COMMENT ON TABLE public.tenant_deletion IS
  'One row per offboarded tenant: org id, timestamps and row counts. Read by the service role only.';
ALTER TABLE public.tenant_deletion ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.tenant_deletion FROM PUBLIC, anon, authenticated;

-- ---------------------------------------------------------------------------
-- 3. Who may ask: an owner, naming the organization exactly
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.offboard_authorize(p_org_id text, p_confirm_name text)
RETURNS boolean
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF auth.uid() IS NULL OR NOT public.has_org_role(p_org_id, ARRAY['owner']) THEN
    RAISE EXCEPTION 'only an owner of this organization can delete it' USING ERRCODE = '42501';
  END IF;
  IF p_confirm_name IS DISTINCT FROM (SELECT name FROM public.organizations WHERE id = p_org_id) THEN
    RAISE EXCEPTION 'type the organization''s name exactly to confirm' USING ERRCODE = '22023';
  END IF;
  RETURN true;
END $$;

-- Every org row, per table (for the certificate and the after-check).
CREATE OR REPLACE FUNCTION public.tenant_row_counts(p_org_id text)
RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  t record;
  n bigint;
  out jsonb := '{}';
BEGIN
  FOR t IN SELECT c.relname FROM pg_class c JOIN pg_attribute a ON a.attrelid = c.oid AND a.attname = 'org_id' AND NOT a.attisdropped
           WHERE c.relnamespace = 'public'::regnamespace AND c.relkind IN ('r', 'p') AND c.relname <> 'tenant_deletion' ORDER BY 1 LOOP
    EXECUTE format('SELECT count(*) FROM public.%I WHERE org_id = $1', t.relname) INTO n USING p_org_id;
    IF n > 0 THEN out := out || jsonb_build_object(t.relname, n); END IF;
  END LOOP;
  IF EXISTS (SELECT 1 FROM public.organizations WHERE id = p_org_id) THEN
    out := out || jsonb_build_object('organizations', 1);
  END IF;
  RETURN out;
END $$;

-- ---------------------------------------------------------------------------
-- 4. The deletion
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.tenant_offboard(p_org_id text, p_tombstone_id uuid, p_requested_at timestamptz, p_storage jsonb DEFAULT '{}')
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_counts jsonb;
  v_left   jsonb;
  v_files  bigint := 0;
  v_pass   integer;
  v_pending integer;
  v_orphans jsonb;
  t        record;
BEGIN
  IF NOT EXISTS (SELECT 1 FROM public.organizations WHERE id = p_org_id) THEN
    RAISE EXCEPTION 'organization not found' USING ERRCODE = 'P0002';
  END IF;
  -- Stored files go first (through the storage API, by the function).
  IF to_regclass('storage.objects') IS NOT NULL THEN
    EXECUTE $q$SELECT count(*) FROM storage.objects WHERE bucket_id <> 'erasure-ledger-dev' AND name LIKE $1$q$
      INTO v_files USING replace(replace(p_org_id, '%', '\%'), '_', '\_') || '/%';
    IF v_files > 0 THEN
      RAISE EXCEPTION '% stored files of this organization are still present; delete them first', v_files USING ERRCODE = 'P0001';
    END IF;
  END IF;

  v_counts := public.tenant_row_counts(p_org_id);
  -- Sign-in accounts that belong to no other organization: the function
  -- deletes them through the auth admin API once this commits.
  SELECT coalesce(jsonb_agg(m.user_id ORDER BY m.user_id), '[]'::jsonb) INTO v_orphans FROM public.org_members m
  WHERE m.org_id = p_org_id AND NOT EXISTS (SELECT 1 FROM public.org_members o WHERE o.user_id = m.user_id AND o.org_id <> p_org_id);
  PERFORM set_config('peek.offboarding', 'on', true);
  -- Delete table by table, leaves first: a table still referenced by
  -- another is retried on the next pass (each attempt in its own savepoint).
  FOR v_pass IN 1..30 LOOP
    v_pending := 0;
    FOR t IN SELECT c.relname FROM pg_class c JOIN pg_attribute a ON a.attrelid = c.oid AND a.attname = 'org_id' AND NOT a.attisdropped
             WHERE c.relnamespace = 'public'::regnamespace AND c.relkind IN ('r', 'p') AND c.relname NOT IN ('tenant_deletion', 'organizations')
             ORDER BY 1 LOOP
      BEGIN
        EXECUTE format('DELETE FROM public.%I WHERE org_id = $1', t.relname) USING p_org_id;
      EXCEPTION WHEN foreign_key_violation OR restrict_violation THEN
        v_pending := v_pending + 1;
      END;
    END LOOP;
    EXIT WHEN v_pending = 0;
  END LOOP;
  DELETE FROM public.organizations WHERE id = p_org_id;
  v_left := public.tenant_row_counts(p_org_id);
  IF v_left <> '{}'::jsonb THEN
    RAISE EXCEPTION 'offboarding incomplete: rows remain in %', v_left USING ERRCODE = 'P0001';
  END IF;

  INSERT INTO public.tenant_deletion (org_id, tombstone_id, requested_at, counts, storage)
  VALUES (p_org_id, p_tombstone_id, p_requested_at, v_counts, coalesce(p_storage, '{}'));
  RETURN jsonb_build_object('tombstone_id', p_tombstone_id, 'counts', v_counts, 'completed_at', now(), 'accounts_to_delete', v_orphans);
END $$;

REVOKE ALL ON FUNCTION public.offboard_authorize(text, text), public.tenant_row_counts(text),
  public.tenant_offboard(text, uuid, timestamptz, jsonb) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.offboard_authorize(text, text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.tenant_row_counts(text), public.tenant_offboard(text, uuid, timestamptz, jsonb) TO service_role;
