-- Phase 1 W5.2: person erasure (DSAR), target architecture v3.2 C5 and v3.2.1 §3.
--
-- The orchestration (tombstone first, keyed HMACs with the per-tenant k_tomb
-- from KMS, the write-once ledger) runs outside the database in the
-- person-erasure function: k_tomb never enters the database. This migration
-- does the database part, in one transaction:
--
--   * every reference to the person is re-keyed to the org's erased_person
--     bucket (a person row with no identifier), totals conserved;
--   * every identifier of the person (email, provider user id, name,
--     principal subject) is removed from every table;
--   * snapshot person detail is merged into the erased_person line (the
--     core and its hash are untouched);
--   * the tombstone's keyed hashes are kept for suppression and restore
--     replay, and the request is recorded with counts only;
--   * a self-check scans every org table for the identifiers and refuses
--     to commit if any remain.
--
-- NOT in this migration (see docs/architecture/person-erasure.md):
--   * merging the person's principal UUIDs in the cost ledger (cell keys and
--     historical allocations are built on them): an open decision;
--   * redacting raw evidence objects: the v3.2 [DECISION] redact vs legal hold;
--   * suppression at re-ingestion, which needs k_tomb in the ingestion path.
-- Erasure is service-role only, and the function refuses to run unless
-- PEEK_ERASURE_ENABLED=1: production needs legal review first.

-- ---------------------------------------------------------------------------
-- 1. The erased_person bucket: one person row per org, no identifier
-- ---------------------------------------------------------------------------
ALTER TABLE public.person ADD COLUMN IF NOT EXISTS kind text NOT NULL DEFAULT 'person'
  CHECK (kind IN ('person', 'erased_bucket'));
ALTER TABLE public.person ALTER COLUMN email DROP NOT NULL;
ALTER TABLE public.person ADD CONSTRAINT person_email_unless_bucket
  CHECK ((kind = 'person' AND email IS NOT NULL) OR (kind = 'erased_bucket' AND email IS NULL AND team IS NULL AND cost_centre IS NULL));
CREATE UNIQUE INDEX IF NOT EXISTS person_one_bucket_uidx ON public.person (org_id) WHERE kind = 'erased_bucket';


-- ---------------------------------------------------------------------------
-- 1b. Append-only guards step aside for an erasure only. The flag is set
--     transaction-locally by person_erase (SECURITY DEFINER, service role);
--     signed-in users have no write path that could set it.
-- ---------------------------------------------------------------------------
DO $$
DECLARE
  t record;
  def text;
  cond constant text := $c$current_setting('peek.erasure', true) IS DISTINCT FROM 'on'$c$;
BEGIN
  FOR t IN SELECT tg.oid, tg.tgname, c.relname FROM pg_trigger tg JOIN pg_class c ON c.oid = tg.tgrelid
           WHERE c.relnamespace = 'public'::regnamespace AND NOT tg.tgisinternal
             AND (c.relname, tg.tgname) IN (('allocation', 'allocation_insert_only'), ('allocation', 'allocation_guard'),
               ('principal_binding', 'principal_binding_guard'), ('compliance_activity', 'compliance_activity_no_update'),
               ('actor_attribution', 'actor_attribution_guard'), ('report_snapshot', 'report_snapshot_immutable'),
               ('invoice_reconciliation', 'invoice_reconciliation_insert_only')) LOOP
    def := pg_get_triggerdef(t.oid);
    IF position('peek.erasure' IN def) > 0 THEN CONTINUE; END IF;
    IF position(' WHEN (' IN def) > 0 THEN
      def := replace(def, ' WHEN (', ' WHEN (' || cond || ' AND ');
    ELSE
      def := replace(def, ' EXECUTE FUNCTION', ' WHEN (' || cond || ') EXECUTE FUNCTION');
    END IF;
    EXECUTE format('DROP TRIGGER %I ON public.%I', t.tgname, t.relname);
    EXECUTE def;
  END LOOP;
END $$;

CREATE OR REPLACE FUNCTION public.erased_person_bucket(p_org_id text)
RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE v uuid;
BEGIN
  SELECT id INTO v FROM public.person WHERE org_id = p_org_id AND kind = 'erased_bucket';
  IF v IS NULL THEN
    INSERT INTO public.person (org_id, id, email, display_name, kind)
    VALUES (p_org_id, gen_random_uuid(), NULL, 'Erased person', 'erased_bucket')
    RETURNING id INTO v;
  END IF;
  RETURN v;
END $$;

-- ---------------------------------------------------------------------------
-- 2. Records: the request (no identifiers) and the suppression hashes
-- ---------------------------------------------------------------------------
CREATE TABLE public.erasure_request (
  org_id         text        NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
  tombstone_id   uuid        NOT NULL,
  requested_by   uuid,
  controller_ref text        CHECK (controller_ref IS NULL OR length(controller_ref) <= 200),
  requested_at   timestamptz NOT NULL,
  completed_at   timestamptz NOT NULL DEFAULT now(),
  replay         boolean     NOT NULL DEFAULT false,
  counts         jsonb       NOT NULL,
  PRIMARY KEY (org_id, tombstone_id, completed_at)
);
COMMENT ON TABLE public.erasure_request IS
  'One row per completed person erasure (or restore replay of one). Counts only: no person id, email or name.';

-- Keyed hashes (HMAC-SHA256 with k_tomb[org], hex): pseudonymised personal
-- data (v3.2.1 §3.1), kept while the erasure instruction stands. The ledger
-- outside the database is the source of truth; this copy serves suppression.
CREATE TABLE public.erasure_suppression (
  org_id       text        NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
  subject_hmac text        NOT NULL CHECK (subject_hmac ~ '^[0-9a-f]{64}$'),
  tombstone_id uuid        NOT NULL,
  created_at   timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (org_id, subject_hmac)
);

ALTER TABLE public.erasure_request ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.erasure_suppression ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.erasure_request, public.erasure_suppression FROM PUBLIC, anon, authenticated;
GRANT SELECT ON TABLE public.erasure_request TO authenticated;
CREATE POLICY erasure_request_owner_read ON public.erasure_request FOR SELECT TO authenticated
  USING (public.has_org_role(org_id, ARRAY['owner', 'admin']));
-- erasure_suppression: no policy, service role only.

-- ---------------------------------------------------------------------------
-- 3. Who may ask (the controller's representative: an owner) and what to hash
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.erasure_authorize(p_org_id text, p_person_id uuid)
RETURNS boolean
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF auth.uid() IS NULL OR NOT public.has_org_role(p_org_id, ARRAY['owner']) THEN
    RAISE EXCEPTION 'only an owner of this organization can request a person erasure' USING ERRCODE = '42501';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.person WHERE org_id = p_org_id AND id = p_person_id AND kind = 'person') THEN
    RAISE EXCEPTION 'person not found' USING ERRCODE = 'P0002';
  END IF;
  RETURN true;
END $$;

-- Every identifier the person is known by, as "<kind>:<normalised value>"
-- strings to be HMAC'd outside the database. Also used by restore replay
-- (p_person_id NULL: every person in the org).
CREATE OR REPLACE FUNCTION public.erasure_identifiers(p_org_id text, p_person_id uuid DEFAULT NULL)
RETURNS TABLE (person_id uuid, identifier text)
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  WITH persons AS (
    SELECT p.id, p.email FROM public.person p
    WHERE p.org_id = p_org_id AND p.kind = 'person' AND (p_person_id IS NULL OR p.id = p_person_id)
  ), ids AS (
    SELECT id, 'email:' || lower(btrim(email)) AS identifier FROM persons WHERE email IS NOT NULL
    UNION
    SELECT pr.person_id, CASE WHEN pr.external_subject LIKE '%@%' THEN 'email:' || lower(btrim(pr.external_subject))
                              ELSE lower(coalesce(pa.name, 'provider')) || '_user:' || btrim(pr.external_subject) END
    FROM public.principal pr JOIN persons ON persons.id = pr.person_id
    LEFT JOIN public.party pa ON pa.org_id = pr.org_id AND pa.id = pr.party_id
    WHERE pr.kind = 'user'
    UNION
    SELECT pr.person_id, k.provider || '_user:' || btrim(m.external_user_id)
    FROM public.provider_member m
    JOIN public.principal pr ON pr.org_id = m.org_id AND pr.id = m.principal_id
    JOIN persons ON persons.id = pr.person_id
    JOIN public.connector k ON k.org_id = m.org_id AND k.id = m.connector_id
    WHERE m.external_user_id NOT LIKE 'erased:%'
    UNION
    SELECT pr.person_id, 'email:' || lower(btrim(m.email))
    FROM public.provider_member m
    JOIN public.principal pr ON pr.org_id = m.org_id AND pr.id = m.principal_id
    JOIN persons ON persons.id = pr.person_id
    WHERE m.email IS NOT NULL
  )
  SELECT id, identifier FROM ids WHERE identifier IS NOT NULL ORDER BY 1, 2;
$$;

-- ---------------------------------------------------------------------------
-- 4. Residue scan: any org row whose text holds one of these values
-- ---------------------------------------------------------------------------
-- p_needles: lower-case values searched as substrings (emails, provider user
-- ids, subjects); p_names: values matched whole (display names).
CREATE OR REPLACE FUNCTION public.erasure_residue(p_org_id text, p_needles text[], p_names text[] DEFAULT '{}')
RETURNS TABLE (table_name text, column_name text, hits bigint)
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  c record;
  n bigint;
  pats text[];
BEGIN
  SELECT coalesce(array_agg('%' || replace(replace(replace(x, '\', '\\'), '%', '\%'), '_', '\_') || '%'), '{}')
  INTO pats FROM unnest(p_needles) x WHERE length(x) >= 3;
  FOR c IN
    SELECT col.table_name AS t, col.column_name AS col, col.data_type AS dt
    FROM information_schema.columns col
    JOIN information_schema.tables tb ON tb.table_schema = col.table_schema AND tb.table_name = col.table_name AND tb.table_type = 'BASE TABLE'
    WHERE col.table_schema = 'public'
      AND col.data_type IN ('text', 'character varying', 'jsonb', 'ARRAY')
      AND EXISTS (SELECT 1 FROM information_schema.columns o WHERE o.table_schema = 'public' AND o.table_name = col.table_name AND o.column_name = 'org_id')
      AND col.column_name <> 'org_id'
      AND col.table_name NOT IN ('erasure_suppression', 'erasure_request')
  LOOP
    EXECUTE format('SELECT count(*) FROM public.%I WHERE org_id = $1 AND (lower(%I::text) LIKE ANY ($2) OR %I::text = ANY ($3))',
                   c.t, c.col, c.col)
      INTO n USING p_org_id, pats, p_names;
    IF n > 0 THEN
      table_name := c.t; column_name := c.col; hits := n;
      RETURN NEXT;
    END IF;
  END LOOP;
END $$;

-- ---------------------------------------------------------------------------
-- 5. The erasure itself
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.person_erase(
  p_org_id text, p_person_id uuid, p_tombstone_id uuid, p_subject_hmacs text[],
  p_requested_at timestamptz, p_requested_by uuid DEFAULT NULL, p_controller_ref text DEFAULT NULL, p_replay boolean DEFAULT false)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_bucket     uuid;
  v_email      text;
  v_name       text;
  v_principals uuid[];
  v_needles    text[];
  v_names      text[];
  v_counts     jsonb := '{}';
  v_n          bigint;
  v_residue    jsonb;
  r            record;
BEGIN
  -- Execute is granted to the service role only (the person-erasure function).
  SELECT email, display_name INTO v_email, v_name FROM public.person
  WHERE org_id = p_org_id AND id = p_person_id AND kind = 'person' FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'person not found' USING ERRCODE = 'P0002';
  END IF;
  IF p_subject_hmacs IS NULL OR cardinality(p_subject_hmacs) = 0 THEN
    RAISE EXCEPTION 'an erasure needs the tombstone''s keyed hashes' USING ERRCODE = '22023';
  END IF;

  PERFORM set_config('peek.erasure', 'on', true);
  v_bucket := public.erased_person_bucket(p_org_id);
  SELECT coalesce(array_agg(id), '{}') INTO v_principals FROM public.principal WHERE org_id = p_org_id AND person_id = p_person_id;

  -- What to scan for afterwards: every identifier, before it is removed.
  SELECT coalesce(array_agg(DISTINCT lower(x)), '{}') INTO v_needles FROM (
    SELECT v_email AS x
    UNION SELECT external_subject FROM public.principal WHERE org_id = p_org_id AND id = ANY (v_principals) AND kind = 'user'
    UNION SELECT email FROM public.provider_member WHERE org_id = p_org_id AND principal_id = ANY (v_principals)
    UNION SELECT external_user_id FROM public.provider_member WHERE org_id = p_org_id AND principal_id = ANY (v_principals)
    UNION SELECT email FROM public.provider_group_membership WHERE org_id = p_org_id AND principal_id = ANY (v_principals)
    UNION SELECT external_user_id FROM public.provider_group_membership WHERE org_id = p_org_id AND principal_id = ANY (v_principals)
  ) s WHERE x IS NOT NULL AND x NOT LIKE 'erased:%';
  SELECT coalesce(array_agg(DISTINCT x), '{}') INTO v_names FROM (
    SELECT v_name AS x UNION SELECT name FROM public.provider_member WHERE org_id = p_org_id AND principal_id = ANY (v_principals)
  ) s WHERE x IS NOT NULL;

  -- The append-only guards skip their check while peek.erasure is on
  -- (section 1b); the deferred conservation checks still run at commit.

  -- Principals: the person's identities lose their subject and point at the bucket.
  UPDATE public.principal SET person_id = v_bucket,
         external_subject = CASE WHEN kind = 'user' THEN 'erased:' || id ELSE external_subject END
  WHERE org_id = p_org_id AND id = ANY (v_principals);
  GET DIAGNOSTICS v_n = ROW_COUNT; v_counts := v_counts || jsonb_build_object('principals', v_n);

  UPDATE public.provider_member SET email = NULL, name = NULL, external_user_id = 'erased:' || id
  WHERE org_id = p_org_id AND principal_id = ANY (v_principals);
  GET DIAGNOSTICS v_n = ROW_COUNT; v_counts := v_counts || jsonb_build_object('provider_members', v_n);
  UPDATE public.provider_group_membership SET email = NULL, external_user_id = 'erased:' || id
  WHERE org_id = p_org_id AND (principal_id = ANY (v_principals) OR lower(email) = ANY (v_needles) OR lower(external_user_id) = ANY (v_needles));
  GET DIAGNOSTICS v_n = ROW_COUNT; v_counts := v_counts || jsonb_build_object('group_memberships', v_n);
  UPDATE public.compliance_activity SET actor_email = NULL, actor_external_id = CASE WHEN actor_external_id IS NULL THEN NULL ELSE 'erased' END
  WHERE org_id = p_org_id AND (principal_id = ANY (v_principals) OR lower(actor_email) = ANY (v_needles) OR lower(actor_external_id) = ANY (v_needles));
  GET DIAGNOSTICS v_n = ROW_COUNT; v_counts := v_counts || jsonb_build_object('compliance_activity', v_n);

  -- Facts keep their amounts; identifier text in them is replaced.
  UPDATE public.consumption SET actor_subject = CASE WHEN lower(actor_subject) = ANY (v_needles) THEN 'erased' ELSE actor_subject END,
         attrs = (SELECT coalesce(jsonb_object_agg(k, CASE WHEN lower(v #>> '{}') = ANY (v_needles) THEN '"erased"'::jsonb ELSE v END), '{}')
                  FROM jsonb_each(attrs) e(k, v))
  WHERE org_id = p_org_id AND (identity_id = ANY (v_principals) OR lower(actor_subject) = ANY (v_needles)
         OR EXISTS (SELECT 1 FROM jsonb_each(attrs) e(k, v) WHERE lower(v #>> '{}') = ANY (v_needles)));
  GET DIAGNOSTICS v_n = ROW_COUNT; v_counts := v_counts || jsonb_build_object('consumption', v_n);
  UPDATE public.actor_attribution SET attrs = (SELECT coalesce(jsonb_object_agg(k, CASE WHEN lower(v #>> '{}') = ANY (v_needles) THEN '"erased"'::jsonb ELSE v END), '{}')
                                               FROM jsonb_each(attrs) e(k, v))
  WHERE org_id = p_org_id AND EXISTS (SELECT 1 FROM jsonb_each(attrs) e(k, v) WHERE lower(v #>> '{}') = ANY (v_needles));
  UPDATE public.charge SET owner_email = NULL WHERE org_id = p_org_id AND lower(owner_email) = ANY (v_needles);
  GET DIAGNOSTICS v_n = ROW_COUNT; v_counts := v_counts || jsonb_build_object('charges', v_n);
  UPDATE public.invoice_reconciliation SET variance_owner = 'Erased person' WHERE org_id = p_org_id AND lower(btrim(variance_owner)) = ANY (v_needles);

  -- Person-keyed money moves to the bucket, totals unchanged.
  UPDATE public.principal_binding SET target_id = v_bucket WHERE org_id = p_org_id AND target_type = 'person' AND target_id = p_person_id;
  GET DIAGNOSTICS v_n = ROW_COUNT; v_counts := v_counts || jsonb_build_object('bindings', v_n);
  UPDATE public.cost_assignment SET person_id = v_bucket WHERE org_id = p_org_id AND person_id = p_person_id;
  GET DIAGNOSTICS v_n = ROW_COUNT; v_counts := v_counts || jsonb_build_object('cost_assignments', v_n);
  -- Seats: the bucket can hold one seat per offering and start date (the
  -- ingestion key). A seat that would collide is folded into the bucket's.
  DELETE FROM public.entitlement e WHERE e.org_id = p_org_id AND e.person_id = p_person_id
    AND EXISTS (SELECT 1 FROM public.entitlement b WHERE b.org_id = e.org_id AND b.person_id = v_bucket
                AND b.offering_id = e.offering_id AND b.effective_from = e.effective_from);
  GET DIAGNOSTICS v_n = ROW_COUNT; v_counts := v_counts || jsonb_build_object('entitlements_folded', v_n);
  UPDATE public.entitlement SET person_id = v_bucket WHERE org_id = p_org_id AND person_id = p_person_id;
  GET DIAGNOSTICS v_n = ROW_COUNT; v_counts := v_counts || jsonb_build_object('entitlements', v_n);

  -- Allocation rows: re-key; where the bucket already has the row for the
  -- same cell or charge, add the amount to it (the conservation sums hold).
  v_n := 0;
  FOR r IN SELECT a.* FROM public.allocation a WHERE a.org_id = p_org_id AND a.target_type = 'person' AND a.target_id = p_person_id LOOP
    UPDATE public.allocation b SET amount = b.amount + r.amount, unrounded_amount = b.unrounded_amount + r.unrounded_amount,
           basis_qty = CASE WHEN b.basis_qty IS NULL OR r.basis_qty IS NULL THEN NULL ELSE b.basis_qty + r.basis_qty END
    WHERE b.org_id = r.org_id AND b.alloc_run_id = r.alloc_run_id AND b.dimension = r.dimension AND b.target_id = v_bucket
      AND b.source_kind = r.source_kind
      AND b.cell_key IS NOT DISTINCT FROM r.cell_key AND b.charge_id IS NOT DISTINCT FROM r.charge_id;
    IF FOUND THEN
      DELETE FROM public.allocation WHERE org_id = r.org_id AND id = r.id;
    ELSE
      UPDATE public.allocation SET target_id = v_bucket WHERE org_id = r.org_id AND id = r.id;
    END IF;
    v_n := v_n + 1;
  END LOOP;
  v_counts := v_counts || jsonb_build_object('allocations', v_n);

  -- FinOps snapshot person detail: merge into the erased_person line, new detail hash.
  v_n := 0;
  FOR r IN SELECT DISTINCT snapshot_id FROM public.report_snapshot_person_line
           WHERE org_id = p_org_id AND line_kind = 'person' AND person_id = p_person_id LOOP
    INSERT INTO public.report_snapshot_person_line (org_id, snapshot_id, line_kind, person_id, amount)
    SELECT p_org_id, r.snapshot_id, 'erased_person', NULL, sum(amount) FROM public.report_snapshot_person_line
    WHERE org_id = p_org_id AND snapshot_id = r.snapshot_id AND line_kind = 'person' AND person_id = p_person_id
    ON CONFLICT (org_id, snapshot_id, line_kind, COALESCE(person_id, '00000000-0000-0000-0000-000000000000'::uuid))
    DO UPDATE SET amount = public.report_snapshot_person_line.amount + EXCLUDED.amount;
    DELETE FROM public.report_snapshot_person_line
    WHERE org_id = p_org_id AND snapshot_id = r.snapshot_id AND line_kind = 'person' AND person_id = p_person_id;
    UPDATE public.report_snapshot_person_detail
    SET content_hash = public.report_person_detail_hash(p_org_id, r.snapshot_id), erasures = erasures + 1
    WHERE org_id = p_org_id AND snapshot_id = r.snapshot_id;
    v_n := v_n + 1;
  END LOOP;
  v_counts := v_counts || jsonb_build_object('finops_snapshots', v_n);

  -- Pilot snapshots (before the split) list idle seats by email. Their
  -- email is replaced and the hash recomputed; the count is recorded.
  v_n := 0;
  FOR r IN SELECT id, report FROM public.report_snapshot
           WHERE org_id = p_org_id AND kind = 'pilot' AND lower(report::text) LIKE ANY (
             SELECT '%' || x || '%' FROM unnest(v_needles) x) LOOP
    UPDATE public.report_snapshot SET
      report = jsonb_set(r.report, '{idle_seats}', (
        SELECT coalesce(jsonb_agg(CASE WHEN lower(s ->> 'email') = ANY (v_needles)
                                       THEN s || '{"email": null, "erased": true}'::jsonb ELSE s END), '[]'::jsonb)
        FROM jsonb_array_elements(coalesce(r.report -> 'idle_seats', '[]'::jsonb)) s)),
      content_hash = encode(extensions.digest(jsonb_set(r.report, '{idle_seats}', (
        SELECT coalesce(jsonb_agg(CASE WHEN lower(s ->> 'email') = ANY (v_needles)
                                       THEN s || '{"email": null, "erased": true}'::jsonb ELSE s END), '[]'::jsonb)
        FROM jsonb_array_elements(coalesce(r.report -> 'idle_seats', '[]'::jsonb)) s))::text, 'sha256'), 'hex')
    WHERE org_id = p_org_id AND id = r.id;
    v_n := v_n + 1;
  END LOOP;
  v_counts := v_counts || jsonb_build_object('pilot_snapshots_redacted', v_n);

  DELETE FROM public.person WHERE org_id = p_org_id AND id = p_person_id;

  -- Self-check: nothing of the person remains in any org table. The audit
  -- trail is hash-chained and is reported, not changed (see the doc).
  SELECT coalesce(jsonb_agg(jsonb_build_object('table', x.table_name, 'column', x.column_name, 'rows', x.hits)), '[]'::jsonb)
  INTO v_residue FROM public.erasure_residue(p_org_id, v_needles, v_names) x WHERE x.table_name <> 'audit_events';
  IF jsonb_array_length(v_residue) > 0 THEN
    RAISE EXCEPTION 'erasure incomplete: identifiers remain in %', v_residue USING ERRCODE = 'P0001';
  END IF;
  SELECT coalesce(sum(x.hits), 0) INTO v_n FROM public.erasure_residue(p_org_id, v_needles, v_names) x WHERE x.table_name = 'audit_events';
  v_counts := v_counts || jsonb_build_object('audit_events_with_identifier', v_n);

  INSERT INTO public.erasure_suppression (org_id, subject_hmac, tombstone_id)
  SELECT p_org_id, lower(h), p_tombstone_id FROM unnest(p_subject_hmacs) h
  ON CONFLICT (org_id, subject_hmac) DO NOTHING;
  INSERT INTO public.erasure_request (org_id, tombstone_id, requested_by, controller_ref, requested_at, replay, counts)
  VALUES (p_org_id, p_tombstone_id, p_requested_by, p_controller_ref, p_requested_at, p_replay, v_counts);
  PERFORM public.append_audit_event_system(p_org_id, CASE WHEN p_replay THEN 'person.erasure_replayed' ELSE 'person.erased' END,
    'erasure', p_tombstone_id::text, jsonb_build_object('counts', v_counts));
  RETURN jsonb_build_object('tombstone_id', p_tombstone_id, 'counts', v_counts, 'completed_at', now());
END $$;

-- Re-ingestion and restore replay: which of these keyed hashes are suppressed.
CREATE OR REPLACE FUNCTION public.erasure_suppressed(p_org_id text, p_subject_hmacs text[])
RETURNS TABLE (subject_hmac text, tombstone_id uuid)
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT s.subject_hmac, s.tombstone_id FROM public.erasure_suppression s
  WHERE s.org_id = p_org_id AND s.subject_hmac = ANY (SELECT lower(h) FROM unnest(p_subject_hmacs) h);
$$;

-- People pickers leave the bucket out.
CREATE OR REPLACE VIEW public.person_directory WITH (security_invoker = true) AS
  SELECT org_id, id, email, display_name, team, cost_centre, created_at FROM public.person WHERE kind = 'person';
GRANT SELECT ON public.person_directory TO authenticated;

REVOKE ALL ON FUNCTION public.erased_person_bucket(text), public.erasure_identifiers(text, uuid), public.erasure_residue(text, text[], text[]),
  public.person_erase(text, uuid, uuid, text[], timestamptz, uuid, text, boolean), public.erasure_suppressed(text, text[]),
  public.erasure_authorize(text, uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.erasure_authorize(text, uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.erasure_identifiers(text, uuid), public.person_erase(text, uuid, uuid, text[], timestamptz, uuid, text, boolean),
  public.erasure_suppressed(text, text[]), public.erasure_residue(text, text[], text[]) TO service_role;

-- ---------------------------------------------------------------------------
-- 6. Local stand-in for the erasure ledger. Production: write-once object
--    storage with a retention lock, in-region, outside the database backup
--    domain (v3.2.1 §3.2), which this cannot be: it is for development only.
--    Private, no policies: the service role writes, nobody else reads.
-- ---------------------------------------------------------------------------
DO $$
BEGIN
  IF to_regclass('storage.buckets') IS NULL THEN
    RAISE NOTICE 'storage schema not present; skipping erasure-ledger-dev bucket';
    RETURN;
  END IF;
  INSERT INTO storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
  VALUES ('erasure-ledger-dev', 'erasure-ledger-dev', false, 65536, ARRAY['application/json'])
  ON CONFLICT (id) DO UPDATE SET public = false;
END $$;
