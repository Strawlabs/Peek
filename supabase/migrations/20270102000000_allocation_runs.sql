-- Phase 1 W3.3: allocation runs, epochs, cell factors and allocation rows.
--
-- Spec: phase-1 plan W3.3; v3.2 C3 (epochs, insert-only cell_factor with
-- per-category g_k); v3.2.1 §1.1 (run order), §4.1 (one allocation set per
-- dimension, conservation per run × cell × dimension); v3.1 §3 (C_u,
-- f = C_u / max(E_pl, W), flags, methods, conservation enforced); v3 §8.2
-- (versioning columns on each allocation row).
--
--   price_book_version()   a hash over the price book as it stands
--   alloc_run              one allocation run: day range, dimensions, calc and price-book version, epoch
--   alloc_cell             the run's cells: usage cost C_u per cell, snapshotted by the database
--   cell_factor            insert-only factors per (cell, epoch_from), with per-category g_k
--   allocation             the output rows: per run, cell, dimension and target (or Unattributed)
--   alloc_epoch            one row per committed run: the epoch and its watermarks
--   alloc_run_begin / alloc_run_commit, cell_factor_at
--
-- Decisions taken here (flagged in the PR):
--   * allocation is a new table with cost_assignment's shape plus the new
--     columns, not an in-place change: the S3 pilot's assignment run, report
--     and its client-writable policies depend on cost_assignment. Cost cells
--     come first; seat charges move here in W3.4 (seat → person) and credits
--     (unapplied_credit) in W3.5 with financial adjustments.
--   * The conservation key is (run, cell, dimension). An Unattributed row
--     belongs to a dimension (v3.2.1 §4.1: "each set … with its own
--     Unattributed row"), so a dimension column carries what v3.2.1 calls
--     target_type in that key.
--   * The database, not the engine, decides C_u (snapshotted at begin from
--     current usage cost facts) and refuses a direct_1to1 row that
--     direct_target_for_cell does not return for that cell.
--   * Epochs: reserved at begin, so cell_factor rows carry their epoch. A run
--     is one transaction that must end committed (a deferred check); two runs
--     for one org at once: the second fails on the epoch and retries.
--   * Every table here is insert-only; rows are written only while their run
--     is open.

-- ---------------------------------------------------------------------------
-- 1. Price book version: changes whenever a price is added or a range closed.
CREATE OR REPLACE FUNCTION public.price_book_version()
RETURNS text
LANGUAGE sql STABLE
SET search_path = ''
AS $$
  SELECT encode(extensions.digest(coalesce(string_agg(id::text || ':' || coalesce(upper(effective)::text, ''), ',' ORDER BY id), ''), 'sha256'), 'hex')
  FROM public.price_entry;
$$;

-- ---------------------------------------------------------------------------
-- 2. Runs and epochs
CREATE TABLE public.alloc_run (
  org_id             text        NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
  id                 uuid        NOT NULL DEFAULT gen_random_uuid(),
  epoch              bigint      NOT NULL CHECK (epoch >= 1),
  from_day           date        NOT NULL,
  to_day             date        NOT NULL,
  dimensions         text[]      NOT NULL,
  calc_version       text        NOT NULL CHECK (calc_version ~ '^[A-Za-z0-9._-]{1,40}$'),
  price_book_version text        NOT NULL,
  status             text        NOT NULL DEFAULT 'running' CHECK (status IN ('running', 'committed')),
  started_at         timestamptz NOT NULL DEFAULT now(),
  committed_at       timestamptz,
  summary            jsonb       NOT NULL DEFAULT '{}',
  PRIMARY KEY (org_id, id),
  UNIQUE (org_id, epoch),
  CHECK (to_day >= from_day),
  CHECK (cardinality(dimensions) >= 1 AND dimensions <@ ARRAY['application', 'person', 'agent']),
  CHECK ((status = 'committed') = (committed_at IS NOT NULL))
);

CREATE TABLE public.alloc_epoch (
  org_id              text        NOT NULL,
  epoch               bigint      NOT NULL,
  alloc_run_id        uuid        NOT NULL,
  telemetry_watermark timestamptz,          -- max span ingested_at the run used (runtime telemetry: Phase 2)
  dedupe_watermark    timestamptz,          -- dedupe state the weights used (Phase 2)
  committed_at        timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (org_id, epoch),
  UNIQUE (org_id, alloc_run_id),
  FOREIGN KEY (org_id, alloc_run_id) REFERENCES public.alloc_run (org_id, id) ON DELETE CASCADE
);

-- ---------------------------------------------------------------------------
-- 3. The run's cells. C_u = Σ current usage cost in the cell (never negative:
-- credits and refunds are not usage and go to financial adjustments).
CREATE TABLE public.alloc_cell (
  org_id              text          NOT NULL,
  alloc_run_id        uuid          NOT NULL,
  cell_key            text          NOT NULL,
  cell_day            date          NOT NULL,
  provider_account_id uuid          NOT NULL,
  scope_id            uuid,                   -- NULL: the cell's rows span several scopes
  principal_id        uuid,                   -- NULL: no key, or several
  currency            char(3)       NOT NULL,
  cost_usage          numeric(20,6) NOT NULL CHECK (cost_usage >= 0),
  source_revision     integer       NOT NULL,  -- highest cost_fact revision in the cell
  cost_fact_ids       uuid[]        NOT NULL,
  PRIMARY KEY (org_id, alloc_run_id, cell_key),
  FOREIGN KEY (org_id, alloc_run_id) REFERENCES public.alloc_run (org_id, id) ON DELETE CASCADE
);

-- ---------------------------------------------------------------------------
-- 4. Cell factors (v3.2 C3): insert-only, keyed by cell and the epoch they
-- apply from; written only when a cell's factors change (the engine's job).
-- g_k = f · p_k per fine category, per M tokens; g_input_total for coarse
-- input (f · p̄_input); g_unit for non-token cost types, per unit.
CREATE TABLE public.cell_factor (
  org_id             text          NOT NULL,
  cell_key           text          NOT NULL,
  epoch_from         bigint        NOT NULL,
  alloc_run_id       uuid          NOT NULL,
  cell_day           date          NOT NULL,
  status             text          NOT NULL CHECK (status IN ('closed', 'provisional')),
  f                  numeric       NOT NULL CHECK (f >= 0),
  denominator_kind   text          CHECK (denominator_kind IN ('E_pl', 'W')),
  e_pl               numeric       CHECK (e_pl >= 0),
  w                  numeric       CHECK (w >= 0),
  g_input_uncached   numeric       CHECK (g_input_uncached >= 0),
  g_cache_read       numeric       CHECK (g_cache_read >= 0),
  g_cache_write_5m   numeric       CHECK (g_cache_write_5m >= 0),
  g_cache_write_1h   numeric       CHECK (g_cache_write_1h >= 0),
  g_output           numeric       CHECK (g_output >= 0),
  g_input_total      numeric       CHECK (g_input_total >= 0),
  g_unit             numeric       CHECK (g_unit >= 0),
  coarse_price       jsonb,
  price_book_version text          NOT NULL,
  created_at         timestamptz   NOT NULL DEFAULT now(),
  PRIMARY KEY (org_id, cell_key, epoch_from),
  FOREIGN KEY (org_id, alloc_run_id) REFERENCES public.alloc_run (org_id, id) ON DELETE CASCADE,
  -- provisional rows are at list price (f = 1) until the provider reports the cell
  CHECK (status <> 'provisional' OR f = 1)
);
CREATE INDEX cell_factor_day_idx ON public.cell_factor (org_id, cell_day, epoch_from);

-- ---------------------------------------------------------------------------
-- 5. Allocation rows
CREATE TABLE public.allocation (
  org_id             text          NOT NULL,
  id                 uuid          NOT NULL DEFAULT gen_random_uuid(),
  alloc_run_id       uuid          NOT NULL,
  source_kind        text          NOT NULL DEFAULT 'cost_cell' CHECK (source_kind IN ('cost_cell')),
  cell_key           text          NOT NULL,
  cell_day           date          NOT NULL,     -- filled from the cell
  dimension          text          NOT NULL CHECK (dimension IN ('application', 'person', 'agent')),
  target_type        text          NOT NULL CHECK (target_type IN ('application', 'person', 'agent', 'unattributed')),
  target_id          uuid,
  method             text          NOT NULL CHECK (method IN ('direct_1to1', 'priced_weight', 'priced_weight_coarse', 'unattributed')),
  flag               text          CHECK (flag IN ('within_tolerance', 'over_coverage', 'price_missing', 'category_conflict')),
  weight             numeric       CHECK (weight >= 0),          -- w_a, priced
  factor             numeric       CHECK (factor >= 0),          -- f(c)
  denominator_kind   text          CHECK (denominator_kind IN ('E_pl', 'W')),
  binding_id         uuid,
  amount             numeric(20,6) NOT NULL CHECK (amount >= 0),
  unrounded_amount   numeric       NOT NULL CHECK (unrounded_amount >= 0),
  currency           char(3)       NOT NULL,     -- filled from the cell
  confidence         text          NOT NULL CHECK (confidence IN ('high', 'medium', 'low')),
  reason             text,
  calc_version       text          NOT NULL,     -- filled from the run
  price_book_version text          NOT NULL,     -- filled from the run
  source_revision    integer       NOT NULL,     -- filled from the cell
  created_at         timestamptz   NOT NULL DEFAULT now(),
  PRIMARY KEY (org_id, id),
  FOREIGN KEY (org_id, alloc_run_id, cell_key) REFERENCES public.alloc_cell (org_id, alloc_run_id, cell_key) ON DELETE CASCADE,
  FOREIGN KEY (org_id, binding_id)             REFERENCES public.principal_binding (org_id, id),
  -- a target row is in its own dimension; Unattributed has no target
  CHECK ((target_type = 'unattributed') = (target_id IS NULL)),
  CHECK (target_type = 'unattributed' OR target_type = dimension),
  CHECK ((method = 'unattributed') = (target_type = 'unattributed')),
  CHECK ((method = 'direct_1to1') = (binding_id IS NOT NULL)),
  CHECK (method NOT IN ('priced_weight', 'priced_weight_coarse') OR (weight IS NOT NULL AND factor IS NOT NULL AND denominator_kind IS NOT NULL)),
  -- one row per target, and one Unattributed row, per run, cell and dimension
  UNIQUE NULLS NOT DISTINCT (org_id, alloc_run_id, cell_key, dimension, target_id)
);
CREATE INDEX allocation_target_idx ON public.allocation (org_id, dimension, target_id, cell_day);

-- ---------------------------------------------------------------------------
-- 6. Guards
-- Insert-only, and only while the run is open.
CREATE OR REPLACE FUNCTION public.alloc_insert_only() RETURNS trigger
LANGUAGE plpgsql
SET search_path = ''
AS $$
BEGIN
  IF TG_OP = 'DELETE' AND NOT EXISTS (SELECT 1 FROM public.organizations WHERE id = OLD.org_id) THEN
    RETURN OLD;   -- cascading from the organization being deleted
  END IF;
  IF TG_OP = 'DELETE' AND TG_TABLE_NAME <> 'alloc_run'
     AND NOT EXISTS (SELECT 1 FROM public.alloc_run WHERE org_id = OLD.org_id AND id = OLD.alloc_run_id) THEN
    RETURN OLD;   -- cascading from the run being deleted with its organization
  END IF;
  RAISE EXCEPTION '% rows are never changed or deleted; run a new allocation', TG_TABLE_NAME USING ERRCODE = '42501';
END $$;

CREATE OR REPLACE FUNCTION public.alloc_run_open(p_org text, p_run uuid) RETURNS public.alloc_run
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE r public.alloc_run;
BEGIN
  SELECT * INTO r FROM public.alloc_run WHERE org_id = p_org AND id = p_run;
  IF NOT FOUND OR r.status <> 'running' THEN
    RAISE EXCEPTION 'allocation run % is not open', p_run USING ERRCODE = '42501';
  END IF;
  RETURN r;
END $$;

-- alloc_run: only alloc_run_begin creates it, only alloc_run_commit changes it (running → committed).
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
    RETURN NEW;
  END IF;
  IF OLD.status <> 'running' OR NEW.status <> 'committed'
     OR current_setting('peek.alloc_writer', true) IS DISTINCT FROM 'commit'
     OR (to_jsonb(NEW) - 'status' - 'committed_at' - 'summary') IS DISTINCT FROM (to_jsonb(OLD) - 'status' - 'committed_at' - 'summary') THEN
    RAISE EXCEPTION 'allocation runs are committed with alloc_run_commit and never changed after' USING ERRCODE = '42501';
  END IF;
  RETURN NEW;
END $$;
CREATE TRIGGER alloc_run_guard BEFORE INSERT OR UPDATE OR DELETE ON public.alloc_run
  FOR EACH ROW EXECUTE FUNCTION public.alloc_run_guard();

-- A run is one transaction and must end committed: no run is left open.
CREATE OR REPLACE FUNCTION public.alloc_run_must_commit() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF EXISTS (SELECT 1 FROM public.alloc_run WHERE org_id = NEW.org_id AND id = NEW.id AND status = 'running') THEN
    RAISE EXCEPTION 'allocation run % was not committed', NEW.id USING ERRCODE = '23514';
  END IF;
  RETURN NULL;
END $$;
CREATE CONSTRAINT TRIGGER alloc_run_must_commit AFTER INSERT ON public.alloc_run
  DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION public.alloc_run_must_commit();

CREATE OR REPLACE FUNCTION public.alloc_epoch_guard() RETURNS trigger
LANGUAGE plpgsql
SET search_path = ''
AS $$
BEGIN
  IF current_setting('peek.alloc_writer', true) IS DISTINCT FROM 'commit' THEN
    RAISE EXCEPTION 'epochs are written by alloc_run_commit' USING ERRCODE = '42501';
  END IF;
  RETURN NEW;
END $$;
CREATE TRIGGER alloc_epoch_guard BEFORE INSERT ON public.alloc_epoch
  FOR EACH ROW EXECUTE FUNCTION public.alloc_epoch_guard();
CREATE TRIGGER alloc_epoch_insert_only BEFORE UPDATE OR DELETE ON public.alloc_epoch
  FOR EACH ROW EXECUTE FUNCTION public.alloc_insert_only();

-- alloc_cell: only alloc_run_begin snapshots cells.
CREATE OR REPLACE FUNCTION public.alloc_cell_guard() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF current_setting('peek.alloc_writer', true) IS DISTINCT FROM 'begin' THEN
    RAISE EXCEPTION 'cells are snapshotted by alloc_run_begin' USING ERRCODE = '42501';
  END IF;
  PERFORM public.alloc_run_open(NEW.org_id, NEW.alloc_run_id);
  RETURN NEW;
END $$;
CREATE TRIGGER alloc_cell_guard BEFORE INSERT ON public.alloc_cell
  FOR EACH ROW EXECUTE FUNCTION public.alloc_cell_guard();
CREATE TRIGGER alloc_cell_insert_only BEFORE UPDATE OR DELETE ON public.alloc_cell
  FOR EACH ROW EXECUTE FUNCTION public.alloc_insert_only();

-- cell_factor: the run must be open; epoch_from is the run's epoch; the
-- price-book version is the run's.
CREATE OR REPLACE FUNCTION public.cell_factor_guard() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE r public.alloc_run; c public.alloc_cell;
BEGIN
  r := public.alloc_run_open(NEW.org_id, NEW.alloc_run_id);
  SELECT * INTO c FROM public.alloc_cell WHERE org_id = NEW.org_id AND alloc_run_id = NEW.alloc_run_id AND cell_key = NEW.cell_key;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'cell % is not in allocation run %', NEW.cell_key, NEW.alloc_run_id USING ERRCODE = '23503';
  END IF;
  NEW.epoch_from := r.epoch;
  NEW.cell_day := c.cell_day;
  NEW.price_book_version := r.price_book_version;
  RETURN NEW;
END $$;
CREATE TRIGGER cell_factor_guard BEFORE INSERT ON public.cell_factor
  FOR EACH ROW EXECUTE FUNCTION public.cell_factor_guard();
CREATE TRIGGER cell_factor_insert_only BEFORE UPDATE OR DELETE ON public.cell_factor
  FOR EACH ROW EXECUTE FUNCTION public.alloc_insert_only();

-- allocation: derived columns come from the run and the cell, the dimension
-- must be one the run allocates, and direct attribution must be eligible.
CREATE OR REPLACE FUNCTION public.allocation_guard() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  r      public.alloc_run;
  c      public.alloc_cell;
  b      record;
  chain  uuid[];
  ctypes text[];
BEGIN
  r := public.alloc_run_open(NEW.org_id, NEW.alloc_run_id);
  IF NOT NEW.dimension = ANY (r.dimensions) THEN
    RAISE EXCEPTION 'allocation run % does not allocate %', r.id, NEW.dimension USING ERRCODE = '22023';
  END IF;
  SELECT * INTO c FROM public.alloc_cell WHERE org_id = NEW.org_id AND alloc_run_id = NEW.alloc_run_id AND cell_key = NEW.cell_key;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'cell % is not in allocation run %', NEW.cell_key, NEW.alloc_run_id USING ERRCODE = '23503';
  END IF;
  NEW.cell_day := c.cell_day;
  NEW.currency := c.currency;
  NEW.source_revision := c.source_revision;
  NEW.calc_version := r.calc_version;
  NEW.price_book_version := r.price_book_version;

  IF NEW.target_type = 'application'
     AND NOT EXISTS (SELECT 1 FROM public.application WHERE org_id = NEW.org_id AND id = NEW.target_id) THEN
    RAISE EXCEPTION 'application not found' USING ERRCODE = '23503';
  ELSIF NEW.target_type = 'person'
     AND NOT EXISTS (SELECT 1 FROM public.person WHERE org_id = NEW.org_id AND id = NEW.target_id) THEN
    RAISE EXCEPTION 'person not found' USING ERRCODE = '23503';
  END IF;

  IF NEW.method = 'direct_1to1' THEN
    -- The whole cell, to the target the eligibility rules give for this cell
    -- (v3.2.1 §1.2), through the binding they rely on.
    IF c.scope_id IS NULL THEN
      chain := ARRAY[c.principal_id]; ctypes := ARRAY['principal'];
    ELSE
      SELECT ARRAY[c.principal_id] || array_agg(sa.ancestor_id ORDER BY sa.depth),
             ARRAY['principal'] || array_agg('scope'::text ORDER BY sa.depth)
      INTO chain, ctypes
      FROM public.scope_ancestor sa WHERE sa.org_id = NEW.org_id AND sa.descendant_id = c.scope_id;
    END IF;
    IF public.direct_target_for_cell(NEW.org_id, NEW.alloc_run_id, c.cell_day, chain, ctypes, NEW.dimension)
       IS DISTINCT FROM NEW.target_id THEN
      RAISE EXCEPTION 'direct attribution of cell % to % is not eligible', NEW.cell_key, NEW.target_id USING ERRCODE = '23514';
    END IF;
    SELECT * INTO b FROM public.principal_binding WHERE org_id = NEW.org_id AND id = NEW.binding_id;
    IF NOT FOUND OR b.target_type <> NEW.dimension OR b.target_id <> NEW.target_id OR b.mode <> 'exclusive'
       OR NOT b.valid_days @> c.cell_day
       OR NOT (b.subject_id = ANY (chain)) THEN
      RAISE EXCEPTION 'binding % is not the binding behind this cell''s attribution', NEW.binding_id USING ERRCODE = '23514';
    END IF;
    IF NEW.amount <> c.cost_usage THEN
      RAISE EXCEPTION 'direct attribution takes the whole cell (%), not %', c.cost_usage, NEW.amount USING ERRCODE = '23514';
    END IF;
  END IF;
  RETURN NEW;
END $$;
CREATE TRIGGER allocation_guard BEFORE INSERT ON public.allocation
  FOR EACH ROW EXECUTE FUNCTION public.allocation_guard();
CREATE TRIGGER allocation_insert_only BEFORE UPDATE OR DELETE ON public.allocation
  FOR EACH ROW EXECUTE FUNCTION public.alloc_insert_only();

-- Conservation (v3.2.1 §4.1): per run, cell and dimension, Σ amount = C_u to
-- the last digit, checked at the end of the transaction for every group a
-- statement touched. Completeness (every cell in every dimension) is checked
-- by alloc_run_commit.
CREATE OR REPLACE FUNCTION public.allocation_conservation() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE v_sum numeric; v_cu numeric;
BEGIN
  SELECT cost_usage INTO v_cu FROM public.alloc_cell
  WHERE org_id = NEW.org_id AND alloc_run_id = NEW.alloc_run_id AND cell_key = NEW.cell_key;
  SELECT sum(amount) INTO v_sum FROM public.allocation
  WHERE org_id = NEW.org_id AND alloc_run_id = NEW.alloc_run_id AND cell_key = NEW.cell_key AND dimension = NEW.dimension;
  IF v_sum IS DISTINCT FROM v_cu THEN
    RAISE EXCEPTION 'allocation does not conserve cell % in %: % allocated, % reported', NEW.cell_key, NEW.dimension, v_sum, v_cu
      USING ERRCODE = '23514';
  END IF;
  RETURN NULL;
END $$;
CREATE CONSTRAINT TRIGGER allocation_conservation AFTER INSERT ON public.allocation
  DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION public.allocation_conservation();

-- ---------------------------------------------------------------------------
-- 7. Begin and commit
-- Begin: inside the allocation transaction (REPEATABLE READ), first. Reserves
-- the next epoch, records the price-book version, and snapshots the cells of
-- the day range: current usage cost facts grouped by cell.
CREATE OR REPLACE FUNCTION public.alloc_run_begin(
  p_org text, p_from date, p_to date, p_dimensions text[], p_calc_version text
) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE v_run uuid; v_epoch bigint;
BEGIN
  IF current_setting('transaction_isolation') NOT IN ('repeatable read', 'serializable') THEN
    RAISE EXCEPTION 'an allocation run is one REPEATABLE READ transaction' USING ERRCODE = '25000';
  END IF;
  IF p_org IS NULL OR NOT EXISTS (SELECT 1 FROM public.organizations WHERE id = p_org) THEN
    RAISE EXCEPTION 'organization not found' USING ERRCODE = '22023';
  END IF;
  IF p_from IS NULL OR p_to IS NULL OR p_to < p_from OR p_to - p_from > 400 THEN
    RAISE EXCEPTION 'a day range of at most 400 days is required' USING ERRCODE = '22023';
  END IF;
  IF EXISTS (SELECT 1 FROM public.cost_fact WHERE org_id = p_org AND superseded_by IS NULL AND is_usage
               AND cost_date BETWEEN p_from AND p_to
             GROUP BY cell_key HAVING count(DISTINCT currency) > 1) THEN
    RAISE EXCEPTION 'a cell has more than one currency' USING ERRCODE = '23514';
  END IF;

  SELECT coalesce(max(epoch), 0) + 1 INTO v_epoch FROM public.alloc_run WHERE org_id = p_org;
  PERFORM set_config('peek.alloc_writer', 'begin', true);
  INSERT INTO public.alloc_run (org_id, epoch, from_day, to_day, dimensions, calc_version, price_book_version)
  VALUES (p_org, v_epoch, p_from, p_to, (SELECT array_agg(DISTINCT d ORDER BY d) FROM unnest(p_dimensions) d),
          p_calc_version, public.price_book_version())
  RETURNING id INTO v_run;

  INSERT INTO public.alloc_cell (org_id, alloc_run_id, cell_key, cell_day, provider_account_id, scope_id, principal_id,
                                 currency, cost_usage, source_revision, cost_fact_ids)
  SELECT p_org, v_run, cell_key, min(cost_date), (array_agg(provider_account_id))[1],
         CASE WHEN count(DISTINCT scope_id) = 1 THEN (array_agg(scope_id))[1] END,
         CASE WHEN count(DISTINCT principal_id) = 1 AND bool_and(principal_id IS NOT NULL) THEN (array_agg(principal_id))[1] END,
         (array_agg(currency))[1], sum(amount), max(revision), array_agg(id ORDER BY id)
  FROM public.cost_fact
  WHERE org_id = p_org AND superseded_by IS NULL AND is_usage AND cost_date BETWEEN p_from AND p_to
  GROUP BY cell_key;
  PERFORM set_config('peek.alloc_writer', '', true);
  RETURN v_run;
END $$;

-- Commit: every cell is allocated in every dimension of the run and conserves;
-- the cells still match the facts (same snapshot); the epoch is recorded.
CREATE OR REPLACE FUNCTION public.alloc_run_commit(
  p_org text, p_run uuid, p_telemetry_watermark timestamptz DEFAULT NULL, p_dedupe_watermark timestamptz DEFAULT NULL
) RETURNS bigint
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  r       public.alloc_run;
  v_bad   record;
  v_sum   jsonb;
BEGIN
  r := public.alloc_run_open(p_org, p_run);

  SELECT c.cell_key, d.dim, coalesce(sum(a.amount), 0) AS allocated, c.cost_usage INTO v_bad
  FROM public.alloc_cell c
  CROSS JOIN unnest(r.dimensions) AS d(dim)
  LEFT JOIN public.allocation a ON a.org_id = c.org_id AND a.alloc_run_id = c.alloc_run_id
                               AND a.cell_key = c.cell_key AND a.dimension = d.dim
  WHERE c.org_id = p_org AND c.alloc_run_id = p_run
  GROUP BY c.cell_key, d.dim, c.cost_usage
  HAVING coalesce(sum(a.amount), 0) <> c.cost_usage OR count(a.id) = 0
  LIMIT 1;
  IF FOUND THEN
    RAISE EXCEPTION 'cell % is not fully allocated in %: % of %', v_bad.cell_key, v_bad.dim, v_bad.allocated, v_bad.cost_usage
      USING ERRCODE = '23514';
  END IF;

  IF EXISTS (
    SELECT 1 FROM public.alloc_cell c
    WHERE c.org_id = p_org AND c.alloc_run_id = p_run
      AND c.cost_usage IS DISTINCT FROM (SELECT sum(f.amount) FROM public.cost_fact f
                                         WHERE f.org_id = p_org AND f.cell_key = c.cell_key
                                           AND f.superseded_by IS NULL AND f.is_usage)
    UNION ALL
    SELECT 1 FROM public.cost_fact f
    WHERE f.org_id = p_org AND f.superseded_by IS NULL AND f.is_usage AND f.cost_date BETWEEN r.from_day AND r.to_day
      AND NOT EXISTS (SELECT 1 FROM public.alloc_cell c WHERE c.org_id = p_org AND c.alloc_run_id = p_run AND c.cell_key = f.cell_key)
  ) THEN
    RAISE EXCEPTION 'cost facts changed during the allocation run; run it again' USING ERRCODE = '40001';
  END IF;

  SELECT jsonb_build_object(
           'cells', (SELECT count(*) FROM public.alloc_cell WHERE org_id = p_org AND alloc_run_id = p_run),
           'cost_usage', (SELECT coalesce(sum(cost_usage), 0) FROM public.alloc_cell WHERE org_id = p_org AND alloc_run_id = p_run),
           'by_dimension', coalesce((
             SELECT jsonb_object_agg(dimension, x) FROM (
               SELECT dimension, jsonb_build_object(
                        'attributed', sum(amount) FILTER (WHERE target_type <> 'unattributed'),
                        'unattributed', sum(amount) FILTER (WHERE target_type = 'unattributed'),
                        'direct_1to1', sum(amount) FILTER (WHERE method = 'direct_1to1')) AS x
               FROM public.allocation WHERE org_id = p_org AND alloc_run_id = p_run GROUP BY dimension) s), '{}'))
  INTO v_sum;

  PERFORM set_config('peek.alloc_writer', 'commit', true);
  UPDATE public.alloc_run SET status = 'committed', committed_at = now(), summary = v_sum
  WHERE org_id = p_org AND id = p_run;
  INSERT INTO public.alloc_epoch (org_id, epoch, alloc_run_id, telemetry_watermark, dedupe_watermark)
  VALUES (p_org, r.epoch, p_run, p_telemetry_watermark, p_dedupe_watermark);
  PERFORM set_config('peek.alloc_writer', '', true);
  PERFORM public.append_audit_event_system(p_org, 'allocation.committed', 'alloc_run', p_run::text,
    v_sum || jsonb_build_object('epoch', r.epoch, 'from', r.from_day, 'to', r.to_day,
                                'calc_version', r.calc_version, 'price_book_version', r.price_book_version));
  RETURN r.epoch;
END $$;

-- The factors of a cell as of an epoch (v3.2 C3 lookup, one cell): the latest
-- row with epoch_from ≤ the epoch. Snapshots pin an epoch, so a restated cell
-- still reproduces its earlier figures.
CREATE OR REPLACE FUNCTION public.cell_factor_at(p_org text, p_cell_key text, p_epoch bigint)
RETURNS public.cell_factor
LANGUAGE sql STABLE
SET search_path = ''
AS $$
  SELECT * FROM public.cell_factor
  WHERE org_id = p_org AND cell_key = p_cell_key AND epoch_from <= p_epoch
  ORDER BY epoch_from DESC LIMIT 1;
$$;

-- ---------------------------------------------------------------------------
-- 8. Access: members read; nobody writes directly. The allocation engine
-- (W3.4) gets EXECUTE on begin/commit, prepare_scope_day_coverage and
-- direct_target_for_cell, and INSERT on cell_factor and allocation, with it.
ALTER TABLE public.alloc_run   ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.alloc_epoch ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.alloc_cell  ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.cell_factor ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.allocation  ENABLE ROW LEVEL SECURITY;
CREATE POLICY alloc_run_member_read   ON public.alloc_run   FOR SELECT TO authenticated USING (public.is_org_member(org_id));
CREATE POLICY alloc_epoch_member_read ON public.alloc_epoch FOR SELECT TO authenticated USING (public.is_org_member(org_id));
CREATE POLICY alloc_cell_member_read  ON public.alloc_cell  FOR SELECT TO authenticated USING (public.is_org_member(org_id));
CREATE POLICY cell_factor_member_read ON public.cell_factor FOR SELECT TO authenticated USING (public.is_org_member(org_id));
CREATE POLICY allocation_member_read  ON public.allocation  FOR SELECT TO authenticated USING (public.is_org_member(org_id));
REVOKE ALL ON TABLE public.alloc_run, public.alloc_epoch, public.alloc_cell, public.cell_factor, public.allocation
  FROM PUBLIC, anon, authenticated, service_role;
GRANT SELECT ON TABLE public.alloc_run, public.alloc_epoch, public.alloc_cell, public.cell_factor, public.allocation
  TO authenticated;

REVOKE ALL ON FUNCTION public.alloc_run_begin(text, date, date, text[], text)               FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.alloc_run_commit(text, uuid, timestamptz, timestamptz)         FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.alloc_run_open(text, uuid)                                     FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.cell_factor_at(text, text, bigint)                             FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.cell_factor_at(text, text, bigint) TO authenticated;   -- reads under the caller's RLS
REVOKE ALL ON FUNCTION public.price_book_version() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.price_book_version() TO authenticated;
