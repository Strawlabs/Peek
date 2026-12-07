-- Phase 1 W3.2: when a binding may be trusted on a day.
--
-- Spec: target-architecture-v3.2.1 §1 (scope/day coverage, generalised
-- eligibility), v3.2 C1 (B2a–c redefined), v3.1 §1.3 (checks run nightly and
-- after each sync; a conflict makes the binding suspect from that day).
--
--   principal_day_usage          every (day, scope, key) with usage or usage cost; key NULL = provider rows with no key
--   scope_day_coverage           per run, binding and day: covered | uncovered | unknown
--   prepare_scope_day_coverage   fills it inside an allocation run (REPEATABLE READ), once per target type
--   direct_target_for_cell       the one target a cell may be attributed to directly, or NULL
--   binding_check_run            log of check runs
--   binding_checks_run           B2a chain conflict, B2b uncovered key, B2c more specific override:
--                                writes binding_conflict and marks bindings suspect
--   nightly cron job + after each successful sync window
--
-- Decisions taken here (flagged in the PR):
--   * Target types: application, person and agent. v3.2.1 lists application
--     and agent, but W3.1 binds to people too, and v3.2.1 §4.1 allocates per
--     target type including person. Unknown types still raise 22023, and
--     types are never mixed.
--   * Suspect is per day. v3.2/v3.1 say a binding is suspect "from the first
--     conflicting day" and that cells "from that day" fall back, but the
--     v3.2.1 SQL refused every day once the state was suspect. Here a suspect
--     binding still attributes days before suspect_since (and after them,
--     nothing). The conflict rows block their own days as before.
--   * 'unknown' (provider rows with no key in the scope) fails closed in
--     direct_target_for_cell, as v3.2.1 says, but is not a B2b conflict and
--     does not make the binding suspect: re-attesting cannot fix it, and the
--     coverage row already shows why the scope did not attribute that day.
--   * Until allocation runs exist (W3.3), the checks compute coverage under
--     their own run id, logged in binding_check_run. Only the latest check
--     run's coverage rows are kept per org; allocation-run rows are never
--     touched. scope_day_coverage.alloc_run_id gets its foreign key in W3.3.
--   * Conflicts are kept when facts are later revised (they are evidence of
--     what was seen); a suspect binding is re-attested, never re-activated.
--   * The checks never fail a sync: after a sync, an error is logged as a
--     warning and the nightly run picks the window up again.

-- ---------------------------------------------------------------------------
-- 1. Usage per day, scope and key (v3.2.1 §1.2)
-- Non-zero usage or non-zero usage cost. principal_id NULL: rows the provider
-- reports without a key (Workbench, Claude Code via OAuth, workspace totals).
CREATE VIEW public.principal_day_usage WITH (security_invoker = true) AS
SELECT DISTINCT org_id, day, scope_id, principal_id
FROM (
  SELECT u.org_id, u.usage_date AS day, u.scope_id, u.principal_id
  FROM public.usage_fact u
  WHERE u.superseded_by IS NULL AND u.scope_id IS NOT NULL AND u.usage_date IS NOT NULL
    AND (  coalesce(u.input_tokens, 0) + coalesce(u.output_tokens, 0) + coalesce(u.cache_read_tokens, 0)
         + coalesce(u.cache_write_tokens, 0) + coalesce(u.cache_write_5m_tokens, 0) + coalesce(u.cache_write_1h_tokens, 0)
         + coalesce(u.web_search_requests, 0) + coalesce(u.requests, 0) + coalesce(u.messages, 0) > 0
         OR coalesce(u.consumed_quantity, 0) <> 0)
  UNION ALL
  SELECT c.org_id, c.cost_date, c.scope_id, c.principal_id
  FROM public.cost_fact c
  WHERE c.superseded_by IS NULL AND c.is_usage AND c.amount <> 0
) x;
REVOKE ALL ON public.principal_day_usage FROM PUBLIC, anon, authenticated, service_role;

-- ---------------------------------------------------------------------------
-- 2. Coverage per run, binding and day (v3.2.1 §1.2)
CREATE TABLE public.scope_day_coverage (
  org_id               text        NOT NULL,
  alloc_run_id         uuid        NOT NULL,
  binding_id           uuid        NOT NULL,
  day                  date        NOT NULL,
  status               text        NOT NULL CHECK (status IN ('covered','uncovered','unknown')),
  used_principals      integer     NOT NULL,
  uncovered_principals uuid[]      NOT NULL DEFAULT '{}',
  aggregate_rows       boolean     NOT NULL,          -- provider rows in the scope with no key
  created_at           timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (org_id, alloc_run_id, binding_id, day),
  FOREIGN KEY (org_id, binding_id) REFERENCES public.principal_binding (org_id, id) ON DELETE CASCADE
);
CREATE INDEX scope_day_coverage_binding_idx ON public.scope_day_coverage (org_id, binding_id, day);

CREATE TABLE public.binding_check_run (
  org_id      text        NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
  id          uuid        NOT NULL DEFAULT gen_random_uuid(),
  from_day    date        NOT NULL,
  to_day      date        NOT NULL CHECK (to_day >= from_day),
  trigger     text        NOT NULL CHECK (trigger IN ('nightly','sync','manual')),
  started_at  timestamptz NOT NULL DEFAULT clock_timestamp(),
  summary     jsonb       NOT NULL DEFAULT '{}',
  PRIMARY KEY (org_id, id)
);
CREATE INDEX binding_check_run_recent_idx ON public.binding_check_run (org_id, started_at DESC);

ALTER TABLE public.scope_day_coverage ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.binding_check_run  ENABLE ROW LEVEL SECURITY;
CREATE POLICY scope_day_coverage_member_read ON public.scope_day_coverage FOR SELECT TO authenticated USING (public.is_org_member(org_id));
CREATE POLICY binding_check_run_member_read  ON public.binding_check_run  FOR SELECT TO authenticated USING (public.is_org_member(org_id));
REVOKE ALL ON TABLE public.scope_day_coverage, public.binding_check_run FROM PUBLIC, anon, authenticated, service_role;
GRANT SELECT ON TABLE public.scope_day_coverage, public.binding_check_run TO authenticated;

-- ---------------------------------------------------------------------------
-- 3. Whether a live binding still counts on a day: active, or suspect on a
-- day before it became suspect.
CREATE OR REPLACE FUNCTION public.binding_usable_on(p_state text, p_suspect_since date, p_day date)
RETURNS boolean
LANGUAGE sql IMMUTABLE
SET search_path = ''
AS $$
  SELECT p_state = 'active' OR (p_state = 'suspect' AND p_day < p_suspect_since);
$$;

-- ---------------------------------------------------------------------------
-- 4. Coverage (v3.2.1 §1.2, with this schema's scope_ancestor.descendant_id).
-- A scope binding covers a day only if every key used in the scope (or a
-- scope under it) that day is in its coverage list, or is bound exclusively
-- to the same target in its own right. A provider row with no key makes the
-- day 'unknown'.
CREATE OR REPLACE FUNCTION public.scope_day_coverage_compute(
  p_org text, p_alloc_run uuid, p_from date, p_to date, p_target_type text
) RETURNS integer
LANGUAGE sql SECURITY DEFINER
SET search_path = ''
AS $$
  WITH b AS (
    SELECT * FROM public.principal_binding
    WHERE org_id = p_org AND subject_type = 'scope' AND mode = 'exclusive'
      AND target_type = p_target_type AND state IN ('active','suspect')
      AND valid_days && daterange(p_from, p_to + 1)
  ), u AS (
    SELECT b.id AS binding_id, pu.day, pu.principal_id,
           pu.principal_id IS NOT NULL AND (
             EXISTS (SELECT 1 FROM public.principal_binding_coverage cv
                     WHERE cv.org_id = p_org AND cv.binding_id = b.id AND cv.principal_id = pu.principal_id)
          OR EXISTS (SELECT 1 FROM public.principal_binding ob
                     WHERE ob.org_id = p_org AND ob.subject_type = 'principal' AND ob.subject_id = pu.principal_id
                       AND ob.target_type = b.target_type AND ob.target_id = b.target_id
                       AND ob.mode = 'exclusive' AND ob.state IN ('active','suspect')
                       AND public.binding_usable_on(ob.state, ob.suspect_since, pu.day)
                       AND ob.valid_days @> pu.day)
           ) AS covered
    FROM b
    JOIN public.scope_ancestor sa      ON sa.org_id = p_org AND sa.ancestor_id = b.subject_id   -- the scope and all under it
    JOIN public.principal_day_usage pu ON pu.org_id = p_org AND pu.scope_id = sa.descendant_id
                                      AND pu.day BETWEEN p_from AND p_to AND b.valid_days @> pu.day
  ), ins AS (
    INSERT INTO public.scope_day_coverage
      (org_id, alloc_run_id, binding_id, day, status, used_principals, uncovered_principals, aggregate_rows)
    SELECT p_org, p_alloc_run, binding_id, day,
           CASE WHEN bool_or(principal_id IS NULL) THEN 'unknown'
                WHEN bool_and(covered)             THEN 'covered'
                ELSE 'uncovered' END,
           count(DISTINCT principal_id),
           coalesce(array_agg(DISTINCT principal_id) FILTER (WHERE principal_id IS NOT NULL AND NOT covered), '{}'),
           bool_or(principal_id IS NULL)
    FROM u GROUP BY binding_id, day
    RETURNING 1
  )
  SELECT count(*)::int FROM ins;
$$;

-- Called by the allocation run (W3.3–3.4) inside its REPEATABLE READ
-- transaction, once per target type, before any direct_target_for_cell call,
-- so coverage and cells are read from the same snapshot.
CREATE OR REPLACE FUNCTION public.prepare_scope_day_coverage(
  p_org text, p_alloc_run uuid, p_from date, p_to date, p_target_type text
) RETURNS integer
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF current_setting('transaction_isolation') NOT IN ('repeatable read', 'serializable') THEN
    RAISE EXCEPTION 'prepare_scope_day_coverage runs inside the allocation transaction (REPEATABLE READ)'
      USING ERRCODE = '25000';
  END IF;
  IF p_target_type IS NULL OR p_target_type NOT IN ('application','person','agent') THEN
    RAISE EXCEPTION 'unsupported target type %', p_target_type USING ERRCODE = '22023';
  END IF;
  IF p_org IS NULL OR p_alloc_run IS NULL OR p_from IS NULL OR p_to IS NULL OR p_to < p_from THEN
    RAISE EXCEPTION 'org, run and a day range are required' USING ERRCODE = '22023';
  END IF;
  RETURN public.scope_day_coverage_compute(p_org, p_alloc_run, p_from, p_to, p_target_type);
END $$;

-- ---------------------------------------------------------------------------
-- 5. Eligibility (v3.2.1 §1.2; replaces v3.2 direct_agent_for_cell)
--   p_chain       [key or NULL, innermost scope, …, outermost]
--   p_chain_type  ['principal', 'scope', …]
-- Returns the target, or NULL: fall back to weights or Unattributed.
CREATE OR REPLACE FUNCTION public.direct_target_for_cell(
  p_org text, p_alloc_run uuid, p_day date,
  p_chain uuid[], p_chain_type text[],
  p_target_type text
) RETURNS uuid
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  b_star record;
BEGIN
  IF p_target_type IS NULL OR p_target_type NOT IN ('application','person','agent') THEN
    RAISE EXCEPTION 'unsupported target type %', p_target_type USING ERRCODE = '22023';
  END IF;
  IF p_day IS NULL OR cardinality(p_chain) IS DISTINCT FROM cardinality(p_chain_type)
     OR EXISTS (SELECT 1 FROM unnest(p_chain_type) t WHERE t IS NULL OR t NOT IN ('principal','scope')) THEN
    RAISE EXCEPTION 'a day and a chain of principal/scope entries are required' USING ERRCODE = '22023';
  END IF;

  -- most specific live exclusive binding of THIS target type on the chain
  SELECT b.*, x.ix INTO b_star
  FROM unnest(p_chain, p_chain_type) WITH ORDINALITY AS x(subject_id, subject_type, ix)
  JOIN public.principal_binding b
    ON b.org_id = p_org AND b.subject_id = x.subject_id AND b.subject_type = x.subject_type
   AND b.target_type = p_target_type AND b.mode = 'exclusive'
   AND b.state IN ('active','suspect') AND b.valid_days @> p_day
  WHERE x.subject_id IS NOT NULL
  ORDER BY x.ix LIMIT 1;
  -- rule 1: usable that day (suspect only before suspect_since), and no conflict that day
  IF NOT FOUND OR NOT public.binding_usable_on(b_star.state, b_star.suspect_since, p_day) THEN RETURN NULL; END IF;
  IF EXISTS (SELECT 1 FROM public.binding_conflict bc
             WHERE bc.org_id = p_org AND bc.binding_id = b_star.id AND bc.day = p_day) THEN RETURN NULL; END IF;

  -- rules 2 and 3: no live exclusive binding anywhere on the chain, and no live
  -- binding of any mode more specific than b*, points elsewhere
  IF EXISTS (
    SELECT 1
    FROM unnest(p_chain, p_chain_type) WITH ORDINALITY AS x(subject_id, subject_type, ix)
    JOIN public.principal_binding b
      ON b.org_id = p_org AND b.subject_id = x.subject_id AND b.subject_type = x.subject_type
     AND b.target_type = p_target_type AND b.state IN ('active','suspect') AND b.valid_days @> p_day
    WHERE b.target_id <> b_star.target_id
      AND (b.mode = 'exclusive' OR x.ix < b_star.ix)) THEN RETURN NULL; END IF;

  -- rule 4: a scope binding is usable only if this run found every key used in
  -- the scope that day covered. No row, 'uncovered' or 'unknown' → fail closed.
  IF b_star.subject_type = 'scope' AND NOT EXISTS (
       SELECT 1 FROM public.scope_day_coverage s
       WHERE s.org_id = p_org AND s.alloc_run_id = p_alloc_run AND s.binding_id = b_star.id
         AND s.day = p_day AND s.status = 'covered') THEN
    RETURN NULL;
  END IF;
  RETURN b_star.target_id;
END $$;

-- ---------------------------------------------------------------------------
-- 6. The checks (v3.2 C1 B2a–c; v3.1 §1.3). Idempotent: conflicts are keyed by
-- binding, check and day, and a binding only becomes suspect earlier, never later.
--   B2a chain conflict      two live exclusive bindings on one chain, different targets → both
--   B2b uncovered principal a key used in an exclusive scope binding's scope that day, not covered → the scope binding
--   B2c specific override   a binding of any mode more specific than an exclusive scope binding, different target → the scope binding
-- A chain is one (day, scope, key) with usage: the key (if any), then the
-- scope and every scope above it.
CREATE OR REPLACE FUNCTION public.binding_checks_run(p_org text, p_from date, p_to date, p_trigger text DEFAULT 'manual')
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_run      uuid;
  v_started  timestamptz;
  v_type     text;
  v_cov      integer := 0;
  v_b2a      integer;
  v_b2b      integer;
  v_b2c      integer;
  v_suspect  integer := 0;
  r          record;
  v_summary  jsonb;
BEGIN
  IF p_org IS NULL OR p_from IS NULL OR p_to IS NULL OR p_to < p_from THEN
    RAISE EXCEPTION 'org and a day range are required' USING ERRCODE = '22023';
  END IF;
  -- One check run per org at a time (nightly and after-sync runs may meet).
  PERFORM pg_advisory_xact_lock(hashtextextended('binding_checks:' || p_org, 0));

  INSERT INTO public.binding_check_run (org_id, from_day, to_day, trigger)
  VALUES (p_org, p_from, p_to, p_trigger) RETURNING id, started_at INTO v_run, v_started;

  FOR v_type IN
    SELECT DISTINCT target_type FROM public.principal_binding
    WHERE org_id = p_org AND subject_type = 'scope' AND mode = 'exclusive' AND state IN ('active','suspect')
      AND valid_days && daterange(p_from, p_to + 1)
  LOOP
    v_cov := v_cov + public.scope_day_coverage_compute(p_org, v_run, p_from, p_to, v_type);
  END LOOP;

  -- B2b
  INSERT INTO public.binding_conflict (org_id, binding_id, "check", day, detail)
  SELECT org_id, binding_id, 'uncovered_principal', day,
         jsonb_build_object('uncovered_principals', to_jsonb(uncovered_principals), 'check_run', v_run)
  FROM public.scope_day_coverage
  WHERE org_id = p_org AND alloc_run_id = v_run AND status = 'uncovered'
  ON CONFLICT DO NOTHING;
  GET DIAGNOSTICS v_b2b = ROW_COUNT;

  -- Chains with usage in the range, and the live bindings on them.
  IF to_regclass('pg_temp.binding_chain_live') IS NULL THEN
    CREATE TEMP TABLE binding_chain_live (
      cid bigint, day date, scope_id uuid, principal_id uuid, ix integer,
      binding_id uuid, subject_type text, target_type text, target_id uuid, mode text
    ) ON COMMIT DROP;
  ELSE
    TRUNCATE pg_temp.binding_chain_live;
  END IF;
  INSERT INTO pg_temp.binding_chain_live
  WITH chain AS (
    SELECT row_number() OVER () AS cid, day, scope_id, principal_id
    FROM public.principal_day_usage
    WHERE org_id = p_org AND day BETWEEN p_from AND p_to
  ), el AS (
    SELECT cid, day, scope_id, principal_id, 'principal' AS st, principal_id AS sid, 0 AS ix
    FROM chain WHERE principal_id IS NOT NULL
    UNION ALL
    SELECT c.cid, c.day, c.scope_id, c.principal_id, 'scope', sa.ancestor_id, sa.depth + 1
    FROM chain c JOIN public.scope_ancestor sa ON sa.org_id = p_org AND sa.descendant_id = c.scope_id
  )
  SELECT el.cid, el.day, el.scope_id, el.principal_id, el.ix, b.id, b.subject_type, b.target_type, b.target_id, b.mode
  FROM el JOIN public.principal_binding b
    ON b.org_id = p_org AND b.subject_type = el.st AND b.subject_id = el.sid
   AND b.state IN ('active','suspect') AND b.valid_days @> el.day;

  -- B2a
  INSERT INTO public.binding_conflict (org_id, binding_id, "check", day, detail)
  SELECT DISTINCT ON (x.binding_id, x.day) p_org, x.binding_id, 'chain_conflict', x.day,
         jsonb_build_object('other_binding', y.binding_id, 'scope_id', x.scope_id, 'principal_id', x.principal_id, 'check_run', v_run)
  FROM pg_temp.binding_chain_live x
  JOIN pg_temp.binding_chain_live y ON y.cid = x.cid AND y.binding_id <> x.binding_id
   AND y.target_type = x.target_type AND y.target_id <> x.target_id
  WHERE x.mode = 'exclusive' AND y.mode = 'exclusive'
  ORDER BY x.binding_id, x.day, y.binding_id
  ON CONFLICT DO NOTHING;
  GET DIAGNOSTICS v_b2a = ROW_COUNT;

  -- B2c
  INSERT INTO public.binding_conflict (org_id, binding_id, "check", day, detail)
  SELECT DISTINCT ON (x.binding_id, x.day) p_org, x.binding_id, 'specific_override', x.day,
         jsonb_build_object('override_binding', y.binding_id, 'scope_id', x.scope_id, 'principal_id', x.principal_id, 'check_run', v_run)
  FROM pg_temp.binding_chain_live x
  JOIN pg_temp.binding_chain_live y ON y.cid = x.cid AND y.ix < x.ix
   AND y.target_type = x.target_type AND y.target_id <> x.target_id
  WHERE x.subject_type = 'scope' AND x.mode = 'exclusive'
  ORDER BY x.binding_id, x.day, y.ix, y.binding_id
  ON CONFLICT DO NOTHING;
  GET DIAGNOSTICS v_b2c = ROW_COUNT;

  -- Suspect from the first conflicting day (moved earlier if an earlier
  -- conflict appears, e.g. after a backfill; never later).
  FOR r IN
    WITH first AS (
      SELECT binding_id, min(day) AS d,
             (array_agg("check" ORDER BY day, "check"))[1] AS chk
      FROM public.binding_conflict WHERE org_id = p_org GROUP BY binding_id
    )
    UPDATE public.principal_binding b
    SET state = 'suspect', suspect_since = f.d, suspect_reason = f.chk
    FROM first f
    WHERE b.org_id = p_org AND b.id = f.binding_id AND b.state IN ('active','suspect')
      AND (b.state = 'active' OR f.d < b.suspect_since)
    RETURNING b.id, b.suspect_since, b.suspect_reason
  LOOP
    v_suspect := v_suspect + 1;
    PERFORM public.append_audit_event_system(p_org, 'binding.suspect', 'binding', r.id::text,
      jsonb_build_object('suspect_since', r.suspect_since, 'reason', r.suspect_reason, 'check_run', v_run));
  END LOOP;

  -- Keep only the latest check run's coverage rows (allocation runs untouched).
  DELETE FROM public.scope_day_coverage s
  USING public.binding_check_run cr
  WHERE s.org_id = p_org AND cr.org_id = p_org AND s.alloc_run_id = cr.id AND cr.id <> v_run;
  DELETE FROM public.binding_check_run
  WHERE org_id = p_org AND started_at < v_started - interval '90 days';

  v_summary := jsonb_build_object('check_run', v_run, 'coverage_rows', v_cov, 'chain_conflict', v_b2a,
    'uncovered_principal', v_b2b, 'specific_override', v_b2c, 'marked_suspect', v_suspect);
  UPDATE public.binding_check_run SET summary = v_summary WHERE org_id = p_org AND id = v_run;
  RETURN v_summary;
END $$;

-- Nightly: every org with a live binding, over the last 45 days (the month
-- close re-pulls the previous month on day 8, up to ~39 days back).
CREATE OR REPLACE FUNCTION public.binding_checks_nightly(p_now timestamptz DEFAULT now())
RETURNS integer
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_today date := (p_now AT TIME ZONE 'UTC')::date;
  v_org   text;
  n       integer := 0;
BEGIN
  FOR v_org IN
    SELECT DISTINCT org_id FROM public.principal_binding
    WHERE state IN ('active','suspect') AND valid_days && daterange(v_today - 45, v_today + 1)
  LOOP
    PERFORM public.binding_checks_run(v_org, v_today - 45, v_today, 'nightly');
    n := n + 1;
  END LOOP;
  RETURN n;
END $$;

-- After each successful sync window. Never fails the sync.
CREATE OR REPLACE FUNCTION public.binding_checks_after_sync() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF EXISTS (SELECT 1 FROM public.principal_binding
             WHERE org_id = NEW.org_id AND state IN ('active','suspect')
               AND valid_days && daterange(NEW.window_start, NEW.window_end + 1)) THEN
    BEGIN
      PERFORM public.binding_checks_run(NEW.org_id, NEW.window_start, NEW.window_end, 'sync');
    EXCEPTION WHEN OTHERS THEN
      RAISE WARNING 'binding checks after sync failed for org %: % (%)', NEW.org_id, SQLERRM, SQLSTATE;
    END;
  END IF;
  RETURN NULL;
END $$;
CREATE TRIGGER ingest_task_binding_checks
  AFTER UPDATE OF status ON public.ingest_task
  FOR EACH ROW
  WHEN (NEW.status = 'succeeded' AND OLD.status IS DISTINCT FROM 'succeeded' AND NEW.window_start IS NOT NULL)
  EXECUTE FUNCTION public.binding_checks_after_sync();

-- ---------------------------------------------------------------------------
-- 7. Access: internal functions; the allocation engine gets its grants with
-- the allocation run (W3.3–3.4).
REVOKE ALL ON FUNCTION public.binding_usable_on(text, date, date) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.binding_usable_on(text, date, date) TO authenticated;
REVOKE ALL ON FUNCTION public.scope_day_coverage_compute(text, uuid, date, date, text)            FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.prepare_scope_day_coverage(text, uuid, date, date, text)            FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.direct_target_for_cell(text, uuid, date, uuid[], text[], text)      FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.binding_checks_run(text, date, date, text)                          FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.binding_checks_nightly(timestamptz)                                 FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.binding_checks_after_sync()                                         FROM PUBLIC, anon, authenticated, service_role;

SELECT cron.schedule('peek-binding-checks', '30 2 * * *', $$SELECT public.binding_checks_nightly()$$);
