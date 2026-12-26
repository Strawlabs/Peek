-- Phase 1 W3.1: bindings. An owner or admin states that an API key (a
-- principal) or a workspace (a scope) belongs to an application or a person,
-- for a bounded period. The allocation engine (W3.3–3.4) reads these to
-- attribute cost directly; everything not bound stays Unattributed.
--
-- Spec: target-architecture-v3.2 C2 (constraints, guard trigger, org
-- settings), C1 coverage table and the attestation listing step, v3.1
-- binding_conflict; amended by v3.2.1 (coverage is checked per scope and
-- day inside the allocation run, W3.2).
--
--   application                 registry of binding targets (Phase 1 has no agents)
--   organizations               + binding_max_days (180), binding_backdate_days (31)
--   principal_binding           exactly as C2; writes only through the RPCs below
--   principal_binding_coverage  the keys an admin confirmed for an exclusive scope binding
--   binding_conflict            written by the checks in W3.2 (B2a–c); read by allocation
--   application_create / application_archive
--   binding_coverage_candidates  the listing step: keys seen in the scope, with a list token
--   binding_attest / binding_revoke
--
-- Decisions taken here (flagged in the PR):
--   * Phase 1 accepts subjects 'principal' and 'scope', and targets
--     'application' and 'person'. The table keeps C2's full value sets so
--     Phase 2 (agents, ingest tokens, OTel selectors) needs no table change.
--   * Coverage candidates are the keys Peek has seen used in the scope (its
--     usage and cost facts), not a live provider listing: Peek does not pull
--     Anthropic's api_keys list yet. A key that has never been used has no
--     cost to attribute; once used, it is uncovered and the scope binding
--     stops attributing for that day (v3.2.1 fail-closed) until re-attested.
--   * The list token makes the confirmation step binding: if the candidates
--     change between listing and attesting, attestation is refused.
--   * Ending a binding shortens its range and keeps the days it was valid
--     (history stays attributed). Revoking voids it entirely (it was wrong).
--     There is no state change on expiry: a binding whose range has passed is
--     simply not valid on later days, and the overlap constraints keep
--     covering its past days so no conflicting binding can be backdated over them.
--   * Lowering an org's maximum does not change existing bindings (grandfathered).

CREATE EXTENSION IF NOT EXISTS btree_gist WITH SCHEMA extensions;

-- ---------------------------------------------------------------------------
-- 1. Org settings (C2)
ALTER TABLE public.organizations
  ADD COLUMN binding_max_days      integer NOT NULL DEFAULT 180 CHECK (binding_max_days BETWEEN 1 AND 365),
  ADD COLUMN binding_backdate_days integer NOT NULL DEFAULT 31  CHECK (binding_backdate_days BETWEEN 0 AND 90);

-- ---------------------------------------------------------------------------
-- 2. Applications: what keys and workspaces are bound to in Phase 1
CREATE TABLE public.application (
  org_id      text        NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
  id          uuid        NOT NULL DEFAULT gen_random_uuid(),
  name        text        NOT NULL CHECK (btrim(name) <> '' AND length(name) <= 120),
  description text        CHECK (description IS NULL OR length(description) <= 1000),
  created_by  uuid,
  created_at  timestamptz NOT NULL DEFAULT now(),
  archived_at timestamptz,
  PRIMARY KEY (org_id, id)
);
CREATE UNIQUE INDEX application_name_uidx ON public.application (org_id, lower(btrim(name))) WHERE archived_at IS NULL;

-- ---------------------------------------------------------------------------
-- 3. Bindings (C2, verbatim apart from the comments)
CREATE TABLE public.principal_binding (
  org_id         text        NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
  id             uuid        NOT NULL DEFAULT gen_random_uuid(),
  subject_type   text        NOT NULL CHECK (subject_type IN ('principal','scope','ingest_token','otel_selector')),
  subject_id     uuid        NOT NULL,
  target_type    text        NOT NULL CHECK (target_type IN ('agent','application','person')),
  target_id      uuid        NOT NULL,
  mode           text        NOT NULL CHECK (mode IN ('exclusive','shared')),
  state          text        NOT NULL CHECK (state IN ('proposed','active','suspect','expired','revoked')),
  valid_days     daterange   NOT NULL,          -- canonical [) form; UTC days
  attested_by    uuid,
  attested_on    date,                          -- UTC date of attestation, set by binding_attest()
  evidence       jsonb       NOT NULL DEFAULT '{}',
  suspect_since  date,
  suspect_reason text,
  ended_reason   text,
  created_at     timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (org_id, id),

  CONSTRAINT binding_range_valid  CHECK (NOT isempty(valid_days) AND NOT lower_inf(valid_days)),
  CONSTRAINT binding_attested     CHECK (state = 'proposed' OR (attested_by IS NOT NULL AND attested_on IS NOT NULL)),
  -- exclusive: bounded, at most 365 days forward from attestation, at most 90 days backdated (hard limits)
  CONSTRAINT binding_excl_bounded CHECK (mode <> 'exclusive' OR (
        NOT upper_inf(valid_days)
    AND (attested_on IS NULL OR upper(valid_days) <= attested_on + 365)
    AND (attested_on IS NULL OR lower(valid_days) >= attested_on - 90))),
  CONSTRAINT binding_suspect_has_date CHECK ((state = 'suspect') = (suspect_since IS NOT NULL)),

  -- Exclusion constraints hold under concurrent inserts, unlike a trigger.
  -- (a) exclusive vs shared on the same subject and target type
  CONSTRAINT binding_no_mixed_overlap EXCLUDE USING gist (
    org_id WITH =, subject_type WITH =, subject_id WITH =, target_type WITH =, valid_days WITH &&, mode WITH <>)
    WHERE (state IN ('active','suspect')),
  -- (b) exclusive vs exclusive
  CONSTRAINT binding_no_exclusive_overlap EXCLUDE USING gist (
    org_id WITH =, subject_type WITH =, subject_id WITH =, target_type WITH =, valid_days WITH &&)
    WHERE (mode = 'exclusive' AND state IN ('active','suspect'))
);
CREATE INDEX principal_binding_subject_idx ON public.principal_binding (org_id, subject_type, subject_id);
CREATE INDEX principal_binding_target_idx  ON public.principal_binding (org_id, target_type, target_id);

-- Org-specific limits and the state machine (row-local, so a trigger is safe here).
-- Changed from C2: the org limits apply when a binding is created or first
-- activated (proposed → active). C2 re-checked them on any state or range
-- change, so after an org lowered its maximum, a grandfathered binding could
-- not be marked suspect (W3.2) or ended. Later updates can only shorten the
-- range, which keeps it inside the limits it was attested under, and
-- attested_on can no longer change once set.
CREATE OR REPLACE FUNCTION public.principal_binding_guard() RETURNS trigger
LANGUAGE plpgsql
SET search_path = ''
AS $$
DECLARE o record;
BEGIN
  IF TG_OP = 'UPDATE' THEN
    IF (OLD.org_id, OLD.subject_type, OLD.subject_id, OLD.target_type, OLD.target_id, OLD.mode)
       IS DISTINCT FROM (NEW.org_id, NEW.subject_type, NEW.subject_id, NEW.target_type, NEW.target_id, NEW.mode) THEN
      RAISE EXCEPTION 'binding identity is immutable; create a new binding' USING ERRCODE = '42501';
    END IF;
    IF OLD.state IN ('expired','revoked') THEN
      RAISE EXCEPTION 'binding is terminal' USING ERRCODE = '42501';
    END IF;
    IF NEW.state = 'active' AND OLD.state = 'suspect' THEN
      RAISE EXCEPTION 'suspect bindings are re-attested as a new binding' USING ERRCODE = '42501';
    END IF;
    IF NEW.state = 'proposed' AND OLD.state <> 'proposed' THEN
      RAISE EXCEPTION 'an attested binding cannot return to proposed' USING ERRCODE = '42501';
    END IF;
    IF OLD.attested_on IS NOT NULL AND NEW.attested_on IS DISTINCT FROM OLD.attested_on THEN
      RAISE EXCEPTION 'attestation date is immutable' USING ERRCODE = '42501';
    END IF;
    IF NEW.valid_days IS DISTINCT FROM OLD.valid_days
       AND NOT (lower(NEW.valid_days) = lower(OLD.valid_days) AND upper(NEW.valid_days) <= upper(OLD.valid_days)) THEN
      RAISE EXCEPTION 'a binding range may only be shortened' USING ERRCODE = '42501';
    END IF;
  END IF;
  IF NEW.mode = 'exclusive' AND NEW.state IN ('active','suspect')
     AND (TG_OP = 'INSERT' OR OLD.state = 'proposed') THEN
    SELECT binding_max_days, binding_backdate_days INTO o FROM public.organizations WHERE id = NEW.org_id;
    IF upper(NEW.valid_days) > NEW.attested_on + o.binding_max_days THEN
      RAISE EXCEPTION 'exclusive binding exceeds org maximum of % days', o.binding_max_days USING ERRCODE = '23514';
    END IF;
    IF lower(NEW.valid_days) < NEW.attested_on - o.binding_backdate_days THEN
      RAISE EXCEPTION 'exclusive binding backdated beyond % days', o.binding_backdate_days USING ERRCODE = '23514';
    END IF;
  END IF;
  RETURN NEW;
END $$;
CREATE TRIGGER principal_binding_guard BEFORE INSERT OR UPDATE ON public.principal_binding
  FOR EACH ROW EXECUTE FUNCTION public.principal_binding_guard();

-- Bindings are evidence for allocation: never deleted (the org cascade aside).
CREATE OR REPLACE FUNCTION public.principal_binding_no_delete() RETURNS trigger
LANGUAGE plpgsql
SET search_path = ''
AS $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM public.organizations WHERE id = OLD.org_id) THEN
    RETURN OLD;   -- cascading from the organization being deleted
  END IF;
  RAISE EXCEPTION 'bindings are never deleted; revoke or end them' USING ERRCODE = '42501';
END $$;
CREATE TRIGGER principal_binding_no_delete BEFORE DELETE ON public.principal_binding
  FOR EACH ROW EXECUTE FUNCTION public.principal_binding_no_delete();

-- ---------------------------------------------------------------------------
-- 4. Coverage (C1): written once by binding_attest(); never updated
CREATE TABLE public.principal_binding_coverage (
  org_id       text NOT NULL,
  binding_id   uuid NOT NULL,
  principal_id uuid NOT NULL,
  PRIMARY KEY (org_id, binding_id, principal_id),
  FOREIGN KEY (org_id, binding_id)   REFERENCES public.principal_binding (org_id, id) ON DELETE CASCADE,
  FOREIGN KEY (org_id, principal_id) REFERENCES public.principal (org_id, id)
);

CREATE OR REPLACE FUNCTION public.binding_coverage_immutable() RETURNS trigger
LANGUAGE plpgsql
SET search_path = ''
AS $$
BEGIN
  IF TG_OP = 'DELETE' AND NOT EXISTS (SELECT 1 FROM public.principal_binding WHERE org_id = OLD.org_id AND id = OLD.binding_id) THEN
    RETURN OLD;   -- cascading from an organization being deleted
  END IF;
  RAISE EXCEPTION 'binding coverage is written once; attest a new binding to change it' USING ERRCODE = '42501';
END $$;
CREATE TRIGGER binding_coverage_immutable BEFORE UPDATE OR DELETE ON public.principal_binding_coverage
  FOR EACH ROW EXECUTE FUNCTION public.binding_coverage_immutable();

-- ---------------------------------------------------------------------------
-- 5. Conflicts (v3.1 §7): one row per binding, check and day. Written by the
-- B2a–c checks (W3.2); a row blocks direct attribution through that binding
-- on that day (C1 rule 1).
CREATE TABLE public.binding_conflict (
  org_id     text        NOT NULL,
  binding_id uuid        NOT NULL,
  "check"    text        NOT NULL CHECK ("check" IN ('chain_conflict','uncovered_principal','specific_override')),
  day        date        NOT NULL,
  detail     jsonb       NOT NULL DEFAULT '{}',
  created_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (org_id, binding_id, "check", day),
  FOREIGN KEY (org_id, binding_id) REFERENCES public.principal_binding (org_id, id) ON DELETE CASCADE
);
CREATE INDEX binding_conflict_day_idx ON public.binding_conflict (org_id, binding_id, day);

-- ---------------------------------------------------------------------------
-- 6. Access: members read; nobody writes directly
ALTER TABLE public.application                ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.principal_binding          ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.principal_binding_coverage ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.binding_conflict           ENABLE ROW LEVEL SECURITY;
CREATE POLICY application_member_read       ON public.application                FOR SELECT TO authenticated USING (public.is_org_member(org_id));
CREATE POLICY principal_binding_member_read ON public.principal_binding          FOR SELECT TO authenticated USING (public.is_org_member(org_id));
CREATE POLICY binding_coverage_member_read  ON public.principal_binding_coverage FOR SELECT TO authenticated USING (public.is_org_member(org_id));
CREATE POLICY binding_conflict_member_read  ON public.binding_conflict           FOR SELECT TO authenticated USING (public.is_org_member(org_id));
REVOKE ALL ON TABLE public.application, public.principal_binding, public.principal_binding_coverage, public.binding_conflict
  FROM PUBLIC, anon, authenticated, service_role;
GRANT SELECT ON TABLE public.application, public.principal_binding, public.principal_binding_coverage, public.binding_conflict
  TO authenticated;

-- ---------------------------------------------------------------------------
-- 7. Applications
CREATE OR REPLACE FUNCTION public.application_create(p_org_id text, p_name text, p_description text DEFAULT NULL)
RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE v_id uuid;
BEGIN
  IF NOT public.has_org_role(p_org_id, ARRAY['owner', 'admin']) THEN
    RAISE EXCEPTION 'only an owner or admin can add applications' USING ERRCODE = '42501';
  END IF;
  BEGIN
    INSERT INTO public.application (org_id, name, description, created_by)
    VALUES (p_org_id, btrim(p_name), nullif(btrim(p_description), ''), auth.uid())
    RETURNING id INTO v_id;
  EXCEPTION WHEN unique_violation THEN
    RAISE EXCEPTION 'an application with this name already exists' USING ERRCODE = '23505';
  END;
  PERFORM public.append_audit_event(p_org_id, 'application.created', 'application', v_id::text,
    jsonb_build_object('name', btrim(p_name)));
  RETURN v_id;
END;
$$;

-- Archived applications take no new bindings; existing ones run their course.
CREATE OR REPLACE FUNCTION public.application_archive(p_org_id text, p_application_id uuid)
RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF NOT public.has_org_role(p_org_id, ARRAY['owner', 'admin']) THEN
    RAISE EXCEPTION 'only an owner or admin can archive applications' USING ERRCODE = '42501';
  END IF;
  UPDATE public.application SET archived_at = now()
  WHERE org_id = p_org_id AND id = p_application_id AND archived_at IS NULL;
  IF NOT FOUND THEN RAISE EXCEPTION 'application not found' USING ERRCODE = '22023'; END IF;
  PERFORM public.append_audit_event(p_org_id, 'application.archived', 'application', p_application_id::text, '{}');
END;
$$;

-- ---------------------------------------------------------------------------
-- 8. The listing step: keys seen in a scope (the scope and every scope under
-- it), with spend in the last 90 days, and a token over the exact list.
CREATE OR REPLACE FUNCTION public.binding_candidates_internal(p_org_id text, p_scope_id uuid)
RETURNS TABLE (principal_id uuid, external_subject text, kind text, last_seen date, cost_90d numeric)
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  WITH scopes AS (
    SELECT descendant_id FROM public.scope_ancestor WHERE org_id = p_org_id AND ancestor_id = p_scope_id
  ), seen AS (
    SELECT u.principal_id, u.usage_date AS day, 0::numeric AS amount
    FROM public.usage_fact u
    WHERE u.org_id = p_org_id AND u.principal_id IS NOT NULL AND u.scope_id IN (SELECT descendant_id FROM scopes)
    UNION ALL
    SELECT c.principal_id, c.cost_date, CASE WHEN c.cost_date > (now() AT TIME ZONE 'UTC')::date - 90 THEN c.amount ELSE 0 END
    FROM public.cost_fact c
    WHERE c.org_id = p_org_id AND c.principal_id IS NOT NULL AND c.superseded_by IS NULL
      AND c.scope_id IN (SELECT descendant_id FROM scopes)
  )
  SELECT p.id, p.external_subject, p.kind, max(s.day), sum(s.amount)
  FROM seen s JOIN public.principal p ON p.org_id = p_org_id AND p.id = s.principal_id
  GROUP BY p.id, p.external_subject, p.kind;
$$;

CREATE OR REPLACE FUNCTION public.binding_list_token(p_ids uuid[])
RETURNS text
LANGUAGE sql IMMUTABLE
SET search_path = ''
AS $$
  SELECT encode(extensions.digest(coalesce(string_agg(x::text, ',' ORDER BY x), ''), 'sha256'), 'hex')
  FROM unnest(p_ids) AS x;
$$;

CREATE OR REPLACE FUNCTION public.binding_coverage_candidates(p_org_id text, p_scope_id uuid)
RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE v_rows jsonb; v_ids uuid[];
BEGIN
  IF NOT public.has_org_role(p_org_id, ARRAY['owner', 'admin']) THEN
    RAISE EXCEPTION 'only an owner or admin can bind keys' USING ERRCODE = '42501';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.provider_scope WHERE org_id = p_org_id AND id = p_scope_id) THEN
    RAISE EXCEPTION 'scope not found' USING ERRCODE = '22023';
  END IF;
  SELECT coalesce(jsonb_agg(jsonb_build_object('principal_id', principal_id, 'external_subject', external_subject,
                                               'kind', kind, 'last_seen', last_seen, 'cost_90d', cost_90d)
                            ORDER BY cost_90d DESC, external_subject), '[]'),
         coalesce(array_agg(principal_id), '{}')
  INTO v_rows, v_ids
  FROM public.binding_candidates_internal(p_org_id, p_scope_id);
  RETURN jsonb_build_object('scope_id', p_scope_id, 'principals', v_rows, 'list_token', public.binding_list_token(v_ids));
END;
$$;

-- ---------------------------------------------------------------------------
-- 9. Attest: create an active binding.
--   p_valid_from  first day (default: today, UTC)
--   p_valid_to    first day it no longer applies (default: today + the org maximum)
--   p_coverage, p_list_token  required for an exclusive scope binding: the keys
--     the admin confirmed, out of the list binding_coverage_candidates returned
--     with that token. Ignored otherwise.
CREATE OR REPLACE FUNCTION public.binding_attest(
  p_org_id text, p_subject_type text, p_subject_id uuid, p_target_type text, p_target_id uuid, p_mode text,
  p_valid_from date DEFAULT NULL, p_valid_to date DEFAULT NULL,
  p_coverage uuid[] DEFAULT NULL, p_list_token text DEFAULT NULL, p_evidence jsonb DEFAULT '{}')
RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_today date := (now() AT TIME ZONE 'UTC')::date;
  v_max   integer;
  v_from  date;
  v_to    date;
  v_id    uuid;
  v_cands uuid[];
  v_cov   uuid[];
BEGIN
  IF NOT public.has_org_role(p_org_id, ARRAY['owner', 'admin']) THEN
    RAISE EXCEPTION 'only an owner or admin can bind keys' USING ERRCODE = '42501';
  END IF;
  IF p_subject_type NOT IN ('principal', 'scope') THEN
    RAISE EXCEPTION 'bind an API key or a workspace' USING ERRCODE = '22023';
  END IF;
  IF p_target_type NOT IN ('application', 'person') THEN
    RAISE EXCEPTION 'bind to an application or a person' USING ERRCODE = '22023';
  END IF;
  IF p_mode NOT IN ('exclusive', 'shared') THEN
    RAISE EXCEPTION 'mode is exclusive or shared' USING ERRCODE = '22023';
  END IF;

  IF p_subject_type = 'principal'
     AND NOT EXISTS (SELECT 1 FROM public.principal WHERE org_id = p_org_id AND id = p_subject_id) THEN
    RAISE EXCEPTION 'key not found' USING ERRCODE = '22023';
  ELSIF p_subject_type = 'scope'
     AND NOT EXISTS (SELECT 1 FROM public.provider_scope WHERE org_id = p_org_id AND id = p_subject_id) THEN
    RAISE EXCEPTION 'workspace not found' USING ERRCODE = '22023';
  END IF;
  IF p_target_type = 'application'
     AND NOT EXISTS (SELECT 1 FROM public.application WHERE org_id = p_org_id AND id = p_target_id AND archived_at IS NULL) THEN
    RAISE EXCEPTION 'application not found or archived' USING ERRCODE = '22023';
  ELSIF p_target_type = 'person'
     AND NOT EXISTS (SELECT 1 FROM public.person WHERE org_id = p_org_id AND id = p_target_id) THEN
    RAISE EXCEPTION 'person not found' USING ERRCODE = '22023';
  END IF;

  SELECT binding_max_days INTO v_max FROM public.organizations WHERE id = p_org_id;
  v_from := coalesce(p_valid_from, v_today);
  v_to   := coalesce(p_valid_to, v_today + v_max);
  IF v_to <= v_from THEN
    RAISE EXCEPTION 'the end must be after the start' USING ERRCODE = '22023';
  END IF;

  -- The confirmation step: the admin saw this exact list.
  IF p_mode = 'exclusive' AND p_subject_type = 'scope' THEN
    IF p_list_token IS NULL OR p_coverage IS NULL THEN
      RAISE EXCEPTION 'confirm which keys in the workspace this binding covers' USING ERRCODE = '22023';
    END IF;
    SELECT coalesce(array_agg(principal_id), '{}') INTO v_cands
    FROM public.binding_candidates_internal(p_org_id, p_subject_id);
    IF public.binding_list_token(v_cands) <> p_list_token THEN
      RAISE EXCEPTION 'the keys in this workspace changed since they were listed; review the list again' USING ERRCODE = '40001';
    END IF;
    SELECT coalesce(array_agg(DISTINCT x), '{}') INTO v_cov FROM unnest(p_coverage) AS x;
    IF NOT v_cov <@ v_cands THEN
      RAISE EXCEPTION 'only keys from the listed workspace can be covered' USING ERRCODE = '22023';
    END IF;
  END IF;

  BEGIN
    INSERT INTO public.principal_binding (org_id, subject_type, subject_id, target_type, target_id, mode, state,
                                          valid_days, attested_by, attested_on, evidence)
    VALUES (p_org_id, p_subject_type, p_subject_id, p_target_type, p_target_id, p_mode, 'active',
            daterange(v_from, v_to, '[)'), auth.uid(), v_today, coalesce(p_evidence, '{}'))
    RETURNING id INTO v_id;
  EXCEPTION WHEN exclusion_violation THEN
    RAISE EXCEPTION 'this % already has a live % binding to a % for part of these days; end it first',
      CASE p_subject_type WHEN 'scope' THEN 'workspace' ELSE 'key' END,
      CASE p_mode WHEN 'exclusive' THEN 'exclusive or shared' ELSE 'exclusive' END, p_target_type
      USING ERRCODE = '23P01';
  END;

  IF v_cov IS NOT NULL THEN
    INSERT INTO public.principal_binding_coverage (org_id, binding_id, principal_id)
    SELECT p_org_id, v_id, x FROM unnest(v_cov) AS x;
  END IF;

  PERFORM public.append_audit_event(p_org_id, 'binding.attested', 'principal_binding', v_id::text,
    jsonb_build_object('subject_type', p_subject_type, 'subject_id', p_subject_id, 'target_type', p_target_type,
                       'target_id', p_target_id, 'mode', p_mode, 'valid_from', v_from, 'valid_to', v_to,
                       'coverage', coalesce(to_jsonb(v_cov), 'null'::jsonb)));
  RETURN v_id;
END;
$$;

-- ---------------------------------------------------------------------------
-- 10. End or revoke.
--   p_end given: the binding stops applying from that day; the days before
--                keep their attribution (e.g. a key moved to another application).
--   p_end null:  revoked, void for every day (the binding was wrong).
CREATE OR REPLACE FUNCTION public.binding_revoke(p_org_id text, p_binding_id uuid, p_reason text, p_end date DEFAULT NULL)
RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE b public.principal_binding;
BEGIN
  IF NOT public.has_org_role(p_org_id, ARRAY['owner', 'admin']) THEN
    RAISE EXCEPTION 'only an owner or admin can change bindings' USING ERRCODE = '42501';
  END IF;
  IF p_reason IS NULL OR btrim(p_reason) = '' THEN
    RAISE EXCEPTION 'give a reason' USING ERRCODE = '22023';
  END IF;
  SELECT * INTO b FROM public.principal_binding WHERE org_id = p_org_id AND id = p_binding_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'binding not found' USING ERRCODE = '22023'; END IF;
  IF b.state IN ('expired', 'revoked') THEN
    RAISE EXCEPTION 'this binding has already ended' USING ERRCODE = '22023';
  END IF;

  IF p_end IS NULL THEN
    UPDATE public.principal_binding SET state = 'revoked', ended_reason = btrim(p_reason)
    WHERE org_id = p_org_id AND id = p_binding_id;
  ELSE
    IF p_end <= lower(b.valid_days) THEN
      RAISE EXCEPTION 'to end a binding before it starts, revoke it instead' USING ERRCODE = '22023';
    END IF;
    IF NOT upper_inf(b.valid_days) AND p_end >= upper(b.valid_days) THEN
      RAISE EXCEPTION 'the binding already ends on %', upper(b.valid_days) USING ERRCODE = '22023';
    END IF;
    UPDATE public.principal_binding SET valid_days = daterange(lower(b.valid_days), p_end, '[)'), ended_reason = btrim(p_reason)
    WHERE org_id = p_org_id AND id = p_binding_id;
  END IF;

  PERFORM public.append_audit_event(p_org_id, CASE WHEN p_end IS NULL THEN 'binding.revoked' ELSE 'binding.ended' END,
    'principal_binding', p_binding_id::text,
    jsonb_build_object('reason', btrim(p_reason), 'end', p_end, 'previous_valid_days', b.valid_days::text));
END;
$$;

-- ---------------------------------------------------------------------------
-- 11. Function grants
REVOKE ALL ON FUNCTION public.principal_binding_guard()      FROM PUBLIC;
REVOKE ALL ON FUNCTION public.principal_binding_no_delete()  FROM PUBLIC;
REVOKE ALL ON FUNCTION public.binding_coverage_immutable()   FROM PUBLIC;
REVOKE ALL ON FUNCTION public.binding_candidates_internal(text, uuid) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.application_create(text, text, text)    FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.application_archive(text, uuid)         FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.binding_coverage_candidates(text, uuid) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.binding_attest(text, text, uuid, text, uuid, text, date, date, uuid[], text, jsonb) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.binding_revoke(text, uuid, text, date) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.application_create(text, text, text)    TO authenticated;
GRANT EXECUTE ON FUNCTION public.application_archive(text, uuid)         TO authenticated;
GRANT EXECUTE ON FUNCTION public.binding_coverage_candidates(text, uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.binding_attest(text, text, uuid, text, uuid, text, date, date, uuid[], text, jsonb) TO authenticated;
GRANT EXECUTE ON FUNCTION public.binding_revoke(text, uuid, text, date) TO authenticated;
