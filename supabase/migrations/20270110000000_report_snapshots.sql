-- Phase 1 W4.5: report snapshots for the AI FinOps report (target
-- architecture v3.2.1 §3.3), the emailed link, and its delivery record.
--
-- A FinOps snapshot is split in two:
--   * the financial core: report_snapshot.report, immutable and hashed. It
--     holds totals by non-person dimensions and one aggregate persons_total;
--     no person id, name or email.
--   * person detail: report_snapshot_person_line, keyed by person_id, with
--     its own hash in report_snapshot_person_detail. It changes only through
--     erasure (W5.2), which merges a person's lines into an erased_person
--     line and recomputes that hash; the core hash never changes.
-- Invariant: Σ person lines (erased_person included) = the core's
-- persons_total.
--
-- The snapshot pins the allocation epoch its figures came from
-- (report_snapshot.alloc_epoch), and supersedes the previous FinOps snapshot
-- of the same period. Spec: docs/architecture/report-snapshots.md.

-- ---------------------------------------------------------------------------
-- 1. Tables
-- ---------------------------------------------------------------------------
ALTER TABLE public.report_snapshot
  ADD COLUMN kind          text    NOT NULL DEFAULT 'pilot' CHECK (kind IN ('pilot', 'finops')),
  ADD COLUMN alloc_epoch   bigint,
  ADD COLUMN currency      character(3),
  ADD COLUMN persons_total numeric(20,6);
ALTER TABLE public.report_snapshot ALTER COLUMN run_id DROP NOT NULL;
ALTER TABLE public.report_snapshot ADD CONSTRAINT report_snapshot_kind_shape CHECK (
  CASE kind WHEN 'pilot' THEN run_id IS NOT NULL
            ELSE currency IS NOT NULL AND persons_total IS NOT NULL END);

-- Clients may still append pilot snapshots (S3); FinOps snapshots are made
-- only by finops_snapshot_create.
DROP POLICY report_snapshot_insert ON public.report_snapshot;
CREATE POLICY report_snapshot_insert ON public.report_snapshot FOR INSERT TO authenticated
  WITH CHECK (public.has_org_role(org_id, ARRAY['owner', 'admin']) AND kind = 'pilot');

CREATE TABLE public.report_snapshot_person_line (
  org_id       text          NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
  snapshot_id  uuid          NOT NULL,
  line_kind    text          NOT NULL CHECK (line_kind IN ('person', 'erased_person')),
  person_id    uuid,
  amount       numeric(20,6) NOT NULL,
  created_at   timestamptz   NOT NULL DEFAULT now(),
  CHECK ((line_kind = 'person') = (person_id IS NOT NULL)),
  FOREIGN KEY (org_id, snapshot_id) REFERENCES public.report_snapshot (org_id, id) ON DELETE CASCADE
);
CREATE UNIQUE INDEX report_snapshot_person_line_uidx
  ON public.report_snapshot_person_line (org_id, snapshot_id, line_kind, coalesce(person_id, '00000000-0000-0000-0000-000000000000'::uuid));
CREATE INDEX report_snapshot_person_line_person_idx ON public.report_snapshot_person_line (org_id, person_id);

CREATE TABLE public.report_snapshot_person_detail (
  org_id        text        NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
  snapshot_id   uuid        NOT NULL,
  content_hash  text        NOT NULL,
  line_count    integer     NOT NULL,
  erasures      integer     NOT NULL DEFAULT 0,
  computed_at   timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (org_id, snapshot_id),
  FOREIGN KEY (org_id, snapshot_id) REFERENCES public.report_snapshot (org_id, id) ON DELETE CASCADE
);

-- Who a snapshot's link was emailed to (link only: the email carries no figures).
CREATE TABLE public.report_delivery (
  org_id             text        NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
  id                 uuid        NOT NULL DEFAULT gen_random_uuid(),
  snapshot_id        uuid        NOT NULL,
  recipient_user_id  uuid        NOT NULL,
  status             text        NOT NULL DEFAULT 'queued' CHECK (status IN ('queued', 'sent', 'not_sent')),
  reason             text,
  provider_ref       text,
  created_by         uuid        NOT NULL,
  created_at         timestamptz NOT NULL DEFAULT now(),
  updated_at         timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (org_id, id),
  FOREIGN KEY (org_id, snapshot_id) REFERENCES public.report_snapshot (org_id, id) ON DELETE CASCADE
);

-- Members read; every write goes through the functions below.
ALTER TABLE public.report_snapshot_person_line ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.report_snapshot_person_detail ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.report_delivery ENABLE ROW LEVEL SECURITY;
CREATE POLICY report_snapshot_person_line_read ON public.report_snapshot_person_line FOR SELECT TO authenticated USING (public.is_org_member(org_id));
CREATE POLICY report_snapshot_person_detail_read ON public.report_snapshot_person_detail FOR SELECT TO authenticated USING (public.is_org_member(org_id));
CREATE POLICY report_delivery_read ON public.report_delivery FOR SELECT TO authenticated USING (public.has_org_role(org_id, ARRAY['owner', 'admin']));
REVOKE ALL ON TABLE public.report_snapshot_person_line, public.report_snapshot_person_detail, public.report_delivery
  FROM PUBLIC, anon, authenticated, service_role;
GRANT SELECT ON TABLE public.report_snapshot_person_line, public.report_snapshot_person_detail, public.report_delivery TO authenticated;

-- Person lines are written once, when the snapshot is made. Only the
-- erasure procedure (W5.2) may change them; it sets this flag for its
-- transaction.
CREATE OR REPLACE FUNCTION public.report_person_line_guard()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = ''
AS $$
BEGIN
  IF coalesce(current_setting('peek.erasure', true), '') <> 'on' THEN
    RAISE EXCEPTION 'report person lines change only through erasure' USING ERRCODE = '42501';
  END IF;
  RETURN CASE TG_OP WHEN 'DELETE' THEN OLD ELSE NEW END;
END $$;
CREATE TRIGGER report_snapshot_person_line_guard BEFORE UPDATE OR DELETE ON public.report_snapshot_person_line
  FOR EACH ROW EXECUTE FUNCTION public.report_person_line_guard();
CREATE TRIGGER report_snapshot_person_detail_guard BEFORE UPDATE OR DELETE ON public.report_snapshot_person_detail
  FOR EACH ROW EXECUTE FUNCTION public.report_person_line_guard();

-- ---------------------------------------------------------------------------
-- 2. Hashes
-- ---------------------------------------------------------------------------
-- The person detail's hash: its lines in a fixed order, amounts at their own
-- significant scale.
CREATE OR REPLACE FUNCTION public.report_person_detail_hash(p_org_id text, p_snapshot uuid)
RETURNS text
LANGUAGE sql STABLE
SET search_path = ''
AS $$
  SELECT encode(extensions.digest(coalesce(string_agg(
           l.line_kind || '|' || coalesce(l.person_id::text, '') || '|' || trim_scale(l.amount)::text, E'\n'
           ORDER BY l.line_kind, l.person_id NULLS FIRST), ''), 'sha256'), 'hex')
  FROM public.report_snapshot_person_line l
  WHERE l.org_id = p_org_id AND l.snapshot_id = p_snapshot;
$$;

-- ---------------------------------------------------------------------------
-- 3. Making a snapshot
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.finops_snapshot_create(p_org_id text, p_from date, p_to date)
RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_report   jsonb;
  v_core     jsonb;
  v_people   jsonb;
  v_persons  numeric;
  v_unattr   numeric;
  v_prev     uuid;
  v_id       uuid;
  v_run      uuid;
  v_hash     text;
BEGIN
  IF NOT public.has_org_role(p_org_id, ARRAY['owner', 'admin']) THEN
    RAISE EXCEPTION 'only an owner or admin can save a report snapshot' USING ERRCODE = '42501';
  END IF;

  v_report := public.finops_report(p_org_id, p_from, p_to);
  v_people := coalesce(v_report #> '{breakdowns,person}', '[]'::jsonb);
  SELECT coalesce(sum((e ->> 'spend')::numeric) FILTER (WHERE e ->> 'key' IS NOT NULL), 0),
         coalesce(sum((e ->> 'spend')::numeric) FILTER (WHERE e ->> 'key' IS NULL), 0)
  INTO v_persons, v_unattr
  FROM jsonb_array_elements(v_people) e;

  -- The core: the person view becomes two aggregate lines, and the
  -- variance owner (free text, often an email) is left out; the screen reads
  -- it live from the reconciliation.
  v_core := jsonb_set(v_report, '{breakdowns,person}', jsonb_build_array(
              jsonb_build_object('key', 'persons_total', 'label', 'People', 'spend', v_persons,
                                 'share', CASE WHEN (v_report #>> '{summary,reported_usage}')::numeric > 0
                                               THEN round(v_persons / (v_report #>> '{summary,reported_usage}')::numeric, 6) END),
              jsonb_build_object('key', NULL, 'label', 'Unattributed', 'spend', v_unattr,
                                 'share', CASE WHEN (v_report #>> '{summary,reported_usage}')::numeric > 0
                                               THEN round(v_unattr / (v_report #>> '{summary,reported_usage}')::numeric, 6) END)))
         || jsonb_build_object('reconciliation', (
              SELECT coalesce(jsonb_agg((e - 'variance_owner') || jsonb_build_object('has_variance_owner', e ->> 'variance_owner' IS NOT NULL)
                                        ORDER BY ord), '[]'::jsonb)
              FROM jsonb_array_elements(v_report -> 'reconciliation') WITH ORDINALITY AS x(e, ord)));
  v_hash := encode(extensions.digest(v_core::text, 'sha256'), 'hex');

  SELECT r.id INTO v_run FROM public.alloc_run r
  WHERE r.org_id = p_org_id AND r.status = 'committed' AND r.epoch = (v_report ->> 'alloc_epoch')::bigint;
  SELECT s.id INTO v_prev FROM public.report_snapshot s
  WHERE s.org_id = p_org_id AND s.kind = 'finops' AND s.period_start = p_from AND s.period_end = p_to
  ORDER BY s.created_at DESC, s.id LIMIT 1;

  INSERT INTO public.report_snapshot (org_id, period_start, period_end, run_id, calc_version, report, content_hash, supersedes_id,
                                      kind, alloc_epoch, currency, persons_total)
  VALUES (p_org_id, p_from, p_to, v_run, v_report ->> 'version', v_core, v_hash, v_prev,
          'finops', (v_report ->> 'alloc_epoch')::bigint, v_report ->> 'currency', v_persons)
  RETURNING id INTO v_id;

  INSERT INTO public.report_snapshot_person_line (org_id, snapshot_id, line_kind, person_id, amount)
  SELECT p_org_id, v_id, 'person', (e ->> 'key')::uuid, (e ->> 'spend')::numeric
  FROM jsonb_array_elements(v_people) e
  WHERE e ->> 'key' IS NOT NULL;

  INSERT INTO public.report_snapshot_person_detail (org_id, snapshot_id, content_hash, line_count)
  SELECT p_org_id, v_id, public.report_person_detail_hash(p_org_id, v_id),
         (SELECT count(*) FROM public.report_snapshot_person_line WHERE org_id = p_org_id AND snapshot_id = v_id);

  PERFORM public.append_audit_event(p_org_id, 'report.snapshot_created', 'report_snapshot', v_id::text,
    jsonb_build_object('kind', 'finops', 'period_start', p_from, 'period_end', p_to, 'alloc_epoch', v_report ->> 'alloc_epoch',
                       'content_hash', v_hash, 'supersedes', v_prev));
  RETURN v_id;
END $$;

-- ---------------------------------------------------------------------------
-- 4. Reading a snapshot: the core, its person lines (labelled now, so an
--    erased person reads "Erased person"), and whether both hashes hold.
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.finops_snapshot(p_org_id text, p_snapshot_id uuid)
RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  s  public.report_snapshot%ROWTYPE;
  d  public.report_snapshot_person_detail%ROWTYPE;
BEGIN
  IF NOT public.is_org_member(p_org_id) THEN
    RAISE EXCEPTION 'not a member of this organization' USING ERRCODE = '42501';
  END IF;
  SELECT * INTO s FROM public.report_snapshot WHERE org_id = p_org_id AND id = p_snapshot_id AND kind = 'finops';
  IF NOT FOUND THEN
    RAISE EXCEPTION 'report snapshot not found' USING ERRCODE = 'P0002';
  END IF;
  SELECT * INTO d FROM public.report_snapshot_person_detail WHERE org_id = p_org_id AND snapshot_id = s.id;

  RETURN jsonb_build_object(
    'id', s.id, 'period_start', s.period_start, 'period_end', s.period_end, 'created_at', s.created_at, 'created_by', s.created_by,
    'alloc_epoch', s.alloc_epoch, 'currency', s.currency, 'persons_total', s.persons_total, 'supersedes_id', s.supersedes_id,
    'superseded_by', (SELECT n.id FROM public.report_snapshot n WHERE n.org_id = s.org_id AND n.supersedes_id = s.id LIMIT 1),
    'report', s.report,
    'core_hash', s.content_hash,
    'core_hash_ok', encode(extensions.digest(s.report::text, 'sha256'), 'hex') = s.content_hash,
    'person_hash', d.content_hash,
    'person_hash_ok', d.content_hash = public.report_person_detail_hash(p_org_id, s.id),
    'persons_total_ok', s.persons_total = (SELECT coalesce(sum(l.amount), 0) FROM public.report_snapshot_person_line l
                                           WHERE l.org_id = s.org_id AND l.snapshot_id = s.id),
    'erasures', coalesce(d.erasures, 0),
    'people', (SELECT coalesce(jsonb_agg(jsonb_build_object(
                 'person_id', l.person_id,
                 'label', CASE WHEN l.line_kind = 'erased_person' THEN 'Erased person'
                               ELSE coalesce((SELECT coalesce(p.display_name, p.email) FROM public.person p
                                              WHERE p.org_id = l.org_id AND p.id = l.person_id), 'Erased person') END,
                 'amount', l.amount) ORDER BY l.amount DESC, l.person_id), '[]'::jsonb)
               FROM public.report_snapshot_person_line l WHERE l.org_id = s.org_id AND l.snapshot_id = s.id),
    'variance_owners', (SELECT coalesce(jsonb_object_agg(e ->> 'invoice_id', ir.variance_owner), '{}'::jsonb)
                        FROM jsonb_array_elements(s.report -> 'reconciliation') e
                        JOIN LATERAL (SELECT r.variance_owner FROM public.invoice_reconciliation r
                                      WHERE r.org_id = s.org_id AND r.invoice_id = (e ->> 'invoice_id')::uuid
                                        AND r.revision = (e ->> 'revision')::int) ir ON true
                        WHERE (e ->> 'has_variance_owner')::boolean));
END $$;

CREATE OR REPLACE FUNCTION public.finops_snapshots(p_org_id text)
RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT CASE WHEN NOT public.is_org_member(p_org_id) THEN NULL ELSE (
    SELECT coalesce(jsonb_agg(jsonb_build_object('id', s.id, 'period_start', s.period_start, 'period_end', s.period_end,
             'created_at', s.created_at, 'alloc_epoch', s.alloc_epoch,
             'superseded', EXISTS (SELECT 1 FROM public.report_snapshot n WHERE n.org_id = s.org_id AND n.supersedes_id = s.id))
             ORDER BY s.created_at DESC, s.id), '[]'::jsonb)
    FROM public.report_snapshot s WHERE s.org_id = p_org_id AND s.kind = 'finops') END;
$$;

-- ---------------------------------------------------------------------------
-- 5. Emailing the link. report_share records who gets it (members only)
--    and returns their addresses to the sending function, which marks each
--    delivery with report_delivery_mark (service role only).
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.report_share(p_org_id text, p_snapshot_id uuid, p_recipients uuid[])
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_bad  integer;
  v_out  jsonb;
  s      public.report_snapshot%ROWTYPE;
BEGIN
  IF auth.uid() IS NULL OR NOT public.has_org_role(p_org_id, ARRAY['owner', 'admin']) THEN
    RAISE EXCEPTION 'only an owner or admin can email a report link' USING ERRCODE = '42501';
  END IF;
  SELECT * INTO s FROM public.report_snapshot WHERE org_id = p_org_id AND id = p_snapshot_id AND kind = 'finops';
  IF NOT FOUND THEN
    RAISE EXCEPTION 'report snapshot not found' USING ERRCODE = 'P0002';
  END IF;
  IF p_recipients IS NULL OR cardinality(p_recipients) = 0 OR cardinality(p_recipients) > 50 THEN
    RAISE EXCEPTION 'choose between 1 and 50 recipients' USING ERRCODE = '22023';
  END IF;
  SELECT count(*) INTO v_bad FROM unnest(p_recipients) r(uid)
  WHERE NOT EXISTS (SELECT 1 FROM public.org_members m WHERE m.org_id = p_org_id AND m.user_id = r.uid);
  IF v_bad > 0 THEN
    RAISE EXCEPTION 'a report link can be emailed only to members of this organization' USING ERRCODE = '22023';
  END IF;

  WITH ins AS (
    INSERT INTO public.report_delivery (org_id, snapshot_id, recipient_user_id, created_by)
    SELECT p_org_id, p_snapshot_id, r.uid, auth.uid() FROM (SELECT DISTINCT unnest(p_recipients) AS uid) r
    RETURNING id, recipient_user_id
  )
  SELECT jsonb_build_object(
           'org_name', (SELECT o.name FROM public.organizations o WHERE o.id = p_org_id),
           'snapshot_id', s.id, 'period_start', s.period_start, 'period_end', s.period_end,
           'deliveries', coalesce(jsonb_agg(jsonb_build_object('id', ins.id, 'email', u.email) ORDER BY u.email), '[]'::jsonb))
  INTO v_out
  FROM ins JOIN auth.users u ON u.id = ins.recipient_user_id;

  PERFORM public.append_audit_event(p_org_id, 'report.link_shared', 'report_snapshot', p_snapshot_id::text,
    jsonb_build_object('recipients', (SELECT jsonb_agg(DISTINCT r) FROM unnest(p_recipients) r)));
  RETURN v_out;
END $$;

-- The sending function records each delivery's outcome. Service role only:
-- a person cannot mark a link as sent.
CREATE OR REPLACE FUNCTION public.report_delivery_mark(p_org_id text, p_delivery_id uuid, p_status text, p_reason text, p_provider_ref text)
RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF p_status NOT IN ('sent', 'not_sent') THEN
    RAISE EXCEPTION 'a delivery is marked sent or not_sent' USING ERRCODE = '22023';
  END IF;
  UPDATE public.report_delivery SET status = p_status, reason = left(p_reason, 300), provider_ref = left(p_provider_ref, 200), updated_at = now()
  WHERE org_id = p_org_id AND id = p_delivery_id AND status = 'queued';
  IF NOT FOUND THEN
    RAISE EXCEPTION 'delivery not found or already marked' USING ERRCODE = 'P0002';
  END IF;
END $$;

-- Who a link can go to: the org's members, for the owner or admin choosing.
CREATE OR REPLACE FUNCTION public.report_share_candidates(p_org_id text)
RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF NOT public.has_org_role(p_org_id, ARRAY['owner', 'admin']) THEN
    RAISE EXCEPTION 'only an owner or admin can email a report link' USING ERRCODE = '42501';
  END IF;
  RETURN (SELECT coalesce(jsonb_agg(jsonb_build_object('user_id', m.user_id, 'email', u.email, 'role', m.role) ORDER BY u.email), '[]'::jsonb)
          FROM public.org_members m JOIN auth.users u ON u.id = m.user_id
          WHERE m.org_id = p_org_id AND u.email IS NOT NULL);
END $$;

REVOKE ALL ON FUNCTION public.report_person_line_guard(), public.report_person_detail_hash(text, uuid) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.finops_snapshot_create(text, date, date), public.finops_snapshot(text, uuid), public.finops_snapshots(text),
  public.report_share(text, uuid, uuid[]), public.report_share_candidates(text), public.report_delivery_mark(text, uuid, text, text, text) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.report_delivery_mark(text, uuid, text, text, text) FROM authenticated;
GRANT EXECUTE ON FUNCTION public.finops_snapshot_create(text, date, date), public.finops_snapshot(text, uuid), public.finops_snapshots(text),
  public.report_share(text, uuid, uuid[]), public.report_share_candidates(text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.report_delivery_mark(text, uuid, text, text, text) TO service_role;
