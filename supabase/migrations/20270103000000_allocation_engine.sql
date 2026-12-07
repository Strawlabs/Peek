-- Phase 1 W3.4: what the allocation engine (TypeScript, in the ingestion
-- worker) calls. The engine computes rows; the database keeps every
-- guarantee from W3.3 (conservation, eligibility of direct rows, versions).
--
--   alloc_caller_ok              the worker may allocate only the org of the task it holds a live lease on
--   alloc_cell_eligibility       per cell and dimension of a run: the direct target and the binding behind it, or none
--   alloc_rows_insert            the engine's rows for a run, as one JSON array
--   grants to peek_ingest_worker for begin, coverage, eligibility, rows and commit
--
-- The worker's role has no table privileges; every write goes through these
-- SECURITY DEFINER functions, and the W3.3 guards still apply to each row.

-- ---------------------------------------------------------------------------
-- 1. Who may allocate an org: anyone this function is granted to, except that
-- the worker is bound to the org of its leased task (worker_begin in the same
-- transaction), as for its ingest writes.
CREATE OR REPLACE FUNCTION public.alloc_caller_ok(p_org text)
RETURNS boolean
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT session_user <> 'peek_ingest_worker' OR public.worker_task_org() IS NOT DISTINCT FROM p_org;
$$;
REVOKE ALL ON FUNCTION public.alloc_caller_ok(text) FROM PUBLIC, anon, authenticated, service_role;

-- alloc_run_open (W3.3) gates commit, factors and allocation rows: add the caller check.
CREATE OR REPLACE FUNCTION public.alloc_run_open(p_org text, p_run uuid) RETURNS public.alloc_run
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE r public.alloc_run;
BEGIN
  IF NOT public.alloc_caller_ok(p_org) THEN
    RAISE EXCEPTION 'the worker allocates only the org of its leased task' USING ERRCODE = '42501';
  END IF;
  SELECT * INTO r FROM public.alloc_run WHERE org_id = p_org AND id = p_run;
  IF NOT FOUND OR r.status <> 'running' THEN
    RAISE EXCEPTION 'allocation run % is not open', p_run USING ERRCODE = '42501';
  END IF;
  RETURN r;
END $$;

-- alloc_run_guard (W3.3) gates starting a run: add the caller check.
CREATE OR REPLACE FUNCTION public.alloc_run_guard() RETURNS trigger
LANGUAGE plpgsql
SET search_path = ''
AS $$
BEGIN
  IF TG_OP = 'DELETE' THEN
    IF NOT EXISTS (SELECT 1 FROM public.organizations WHERE id = OLD.org_id) THEN RETURN OLD; END IF;
    RAISE EXCEPTION 'allocation runs are never deleted' USING ERRCODE = '42501';
  END IF;
  IF TG_OP = 'INSERT' THEN
    IF current_setting('peek.alloc_writer', true) IS DISTINCT FROM 'begin' THEN
      RAISE EXCEPTION 'allocation runs are started with alloc_run_begin' USING ERRCODE = '42501';
    END IF;
    IF NOT public.alloc_caller_ok(NEW.org_id) THEN
      RAISE EXCEPTION 'the worker allocates only the org of its leased task' USING ERRCODE = '42501';
    END IF;
    RETURN NEW;
  END IF;
  IF OLD.status <> 'running' OR NEW.status <> 'committed'
     OR current_setting('peek.alloc_writer', true) IS DISTINCT FROM 'commit'
     OR (to_jsonb(NEW) - 'status' - 'committed_at' - 'summary') IS DISTINCT FROM (to_jsonb(OLD) - 'status' - 'committed_at' - 'summary') THEN
    RAISE EXCEPTION 'allocation runs are committed with alloc_run_commit and never changed after' USING ERRCODE = '42501';
  END IF;
  RETURN NEW;
END $$;

-- prepare_scope_day_coverage (W3.2): add the caller check.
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
  IF NOT public.alloc_caller_ok(p_org) THEN
    RAISE EXCEPTION 'the worker allocates only the org of its leased task' USING ERRCODE = '42501';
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
-- 2. Eligibility for every cell of a run, in every dimension it allocates.
-- target_id: what direct_target_for_cell returns (NULL: not eligible).
-- binding_id: when eligible, the most specific live exclusive binding on the
-- chain (b*), which is the binding the direct row must name.
-- Coverage must have been prepared for the run first.
CREATE OR REPLACE FUNCTION public.alloc_cell_eligibility(p_org text, p_run uuid)
RETURNS TABLE (cell_key text, cell_day date, cost_usage text, dimension text, target_id uuid, binding_id uuid)
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE r public.alloc_run;
BEGIN
  r := public.alloc_run_open(p_org, p_run);
  RETURN QUERY
  WITH c AS (
    SELECT ac.cell_key, ac.cell_day, ac.cost_usage, ch.chain, ch.types
    FROM public.alloc_cell ac
    CROSS JOIN LATERAL (
      SELECT CASE WHEN ac.scope_id IS NULL THEN ARRAY[ac.principal_id]
                  ELSE ARRAY[ac.principal_id] || (SELECT array_agg(sa.ancestor_id ORDER BY sa.depth) FROM public.scope_ancestor sa
                                                   WHERE sa.org_id = p_org AND sa.descendant_id = ac.scope_id) END AS chain,
             CASE WHEN ac.scope_id IS NULL THEN ARRAY['principal']
                  ELSE ARRAY['principal'] || (SELECT array_agg('scope'::text ORDER BY sa.depth) FROM public.scope_ancestor sa
                                              WHERE sa.org_id = p_org AND sa.descendant_id = ac.scope_id) END AS types
    ) ch
    WHERE ac.org_id = p_org AND ac.alloc_run_id = p_run
  ), e AS (
    SELECT c.*, d.dim,
           public.direct_target_for_cell(p_org, p_run, c.cell_day, c.chain, c.types, d.dim) AS target
    FROM c CROSS JOIN unnest(r.dimensions) AS d(dim)
  )
  SELECT e.cell_key, e.cell_day, e.cost_usage::text, e.dim, e.target,
         CASE WHEN e.target IS NULL THEN NULL ELSE (
           SELECT b.id
           FROM unnest(e.chain, e.types) WITH ORDINALITY AS x(subject_id, subject_type, ix)
           JOIN public.principal_binding b
             ON b.org_id = p_org AND b.subject_id = x.subject_id AND b.subject_type = x.subject_type
            AND b.target_type = e.dim AND b.mode = 'exclusive'
            AND b.state IN ('active','suspect') AND b.valid_days @> e.cell_day
           WHERE x.subject_id IS NOT NULL
           ORDER BY x.ix LIMIT 1) END
  FROM e
  ORDER BY e.cell_key, e.dim;
END $$;

-- ---------------------------------------------------------------------------
-- 3. The engine's rows for a run: [{cell_key, dimension, target_type,
-- target_id, method, flag, weight, factor, denominator_kind, binding_id,
-- amount, unrounded_amount, confidence, reason}]. Org and run are this call's;
-- every W3.3 guard applies to each row.
CREATE OR REPLACE FUNCTION public.alloc_rows_insert(p_org text, p_run uuid, p_rows jsonb)
RETURNS integer
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE n integer;
BEGIN
  PERFORM public.alloc_run_open(p_org, p_run);
  IF jsonb_typeof(p_rows) IS DISTINCT FROM 'array' THEN
    RAISE EXCEPTION 'rows must be a JSON array' USING ERRCODE = '22023';
  END IF;
  INSERT INTO public.allocation (org_id, alloc_run_id, cell_key, dimension, target_type, target_id, method, flag, weight,
                                 factor, denominator_kind, binding_id, amount, unrounded_amount, confidence, reason)
  SELECT p_org, p_run, x.cell_key, x.dimension, x.target_type, x.target_id, x.method, x.flag, x.weight,
         x.factor, x.denominator_kind, x.binding_id, x.amount, x.unrounded_amount, x.confidence, x.reason
  FROM jsonb_to_recordset(p_rows) AS x(cell_key text, dimension text, target_type text, target_id uuid, method text, flag text,
                                       weight numeric, factor numeric, denominator_kind text, binding_id uuid, amount numeric,
                                       unrounded_amount numeric, confidence text, reason text);
  GET DIAGNOSTICS n = ROW_COUNT;
  RETURN n;
END $$;

-- ---------------------------------------------------------------------------
-- 4. A direct row's binding (W3.3) is checked at commit. Checked per
-- statement, it fired before deleting an organization had cascaded down to
-- its allocation rows (org → run → cell → row is deeper than org → binding),
-- so an org with direct rows could not be deleted. A binding that rows name
-- still cannot be deleted on its own.
ALTER TABLE public.allocation DROP CONSTRAINT allocation_org_id_binding_id_fkey;
ALTER TABLE public.allocation ADD CONSTRAINT allocation_org_id_binding_id_fkey
  FOREIGN KEY (org_id, binding_id) REFERENCES public.principal_binding (org_id, id) DEFERRABLE INITIALLY DEFERRED;

-- ---------------------------------------------------------------------------
-- 5. Grants: the worker runs allocations; nobody else.
REVOKE ALL ON FUNCTION public.alloc_cell_eligibility(text, uuid)  FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.alloc_rows_insert(text, uuid, jsonb) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.alloc_run_begin(text, date, date, text[], text)        TO peek_ingest_worker;
GRANT EXECUTE ON FUNCTION public.prepare_scope_day_coverage(text, uuid, date, date, text) TO peek_ingest_worker;
GRANT EXECUTE ON FUNCTION public.alloc_cell_eligibility(text, uuid)                      TO peek_ingest_worker;
GRANT EXECUTE ON FUNCTION public.alloc_rows_insert(text, uuid, jsonb)                    TO peek_ingest_worker;
GRANT EXECUTE ON FUNCTION public.alloc_run_commit(text, uuid, timestamptz, timestamptz)  TO peek_ingest_worker;
