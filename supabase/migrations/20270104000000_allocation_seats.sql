-- Phase 1 W3.4 (second part): seat charges → people, the S3 method
-- (assign-v0.2), moved into the allocation run.
--
-- A run that allocates the person dimension also allocates each seat fee on
-- an invoice whose charge period overlaps the run's days:
--   alloc_seat_charge       the run's seat charges, snapshotted when it begins
--   allocation              source_kind 'seat_charge' rows, one per person and
--                           at most one Unattributed, per run and charge
--   alloc_seat_basis        per seat charge: its owner and the tool's usage by
--                           person in the charge period (seat_usage_basis, S3)
-- The engine applies the S3 rules (owner, else share of usage, else
-- Unattributed); the database checks the rows, conserves each charge, and at
-- commit requires every snapshotted charge allocated and unchanged.
--
-- Seat credits (a seat line with a negative effective cost) are not
-- allocated here: they are financial adjustments (W3.5). The run's summary
-- counts them. The S3 pilot's run_assignment_v0 and cost_assignment are
-- unchanged; the pilot report still reads them until the W4.4/4.5 report.

-- ---------------------------------------------------------------------------
-- 1. Which charges a run allocates: seat fees (price component seat_fee) on an
-- invoice, charge period overlapping the days, not a credit.
CREATE OR REPLACE FUNCTION public.alloc_seat_charges_in(p_org text, p_from date, p_to date)
RETURNS TABLE (charge_id uuid, charge_day date, period_start date, period_end date, currency char(3), amount numeric,
               tool text, vendor_party_id uuid, owner_person_id uuid, owner_team text, owner_unknown boolean, charge_revision integer)
LANGUAGE sql STABLE
SET search_path = ''
AS $$
  SELECT c.id, c.charge_period_start, c.charge_period_start, c.charge_period_end, c.billing_currency, c.effective_cost,
         o.tool, c.invoice_issuer_party_id, p.id, nullif(btrim(c.owner_team), ''),
         c.owner_email IS NOT NULL AND p.id IS NULL, c.revision
  FROM public.charge c
  JOIN public.invoice i ON i.org_id = c.org_id AND i.id = c.invoice_id
  JOIN public.price_component pc ON pc.org_id = c.org_id AND pc.id = c.price_component_id AND pc.type = 'seat_fee'
  LEFT JOIN public.offering o ON o.org_id = c.org_id AND o.id = c.offering_id
  LEFT JOIN public.person p ON p.org_id = c.org_id AND p.email = lower(btrim(c.owner_email))
  WHERE c.org_id = p_org AND c.charge_period_start <= p_to AND c.charge_period_end >= p_from AND c.effective_cost >= 0;
$$;
REVOKE ALL ON FUNCTION public.alloc_seat_charges_in(text, date, date) FROM PUBLIC, anon, authenticated, service_role;

-- ---------------------------------------------------------------------------
-- 2. The run's seat charges, snapshotted by alloc_run_begin.
CREATE TABLE public.alloc_seat_charge (
  org_id           text          NOT NULL,
  alloc_run_id     uuid          NOT NULL,
  charge_id        uuid          NOT NULL,     -- public.charge; no FK: charges are client-editable, the run keeps its copy
  charge_day       date          NOT NULL,     -- the charge period's first day
  period_start     date          NOT NULL,
  period_end       date          NOT NULL,
  currency         char(3)       NOT NULL,
  amount           numeric(20,6) NOT NULL CHECK (amount >= 0),
  tool             text,
  vendor_party_id  uuid          NOT NULL,
  owner_person_id  uuid,
  owner_team       text,
  owner_unknown    boolean       NOT NULL,
  charge_revision  integer       NOT NULL,
  PRIMARY KEY (org_id, alloc_run_id, charge_id),
  FOREIGN KEY (org_id, alloc_run_id) REFERENCES public.alloc_run (org_id, id) ON DELETE CASCADE,
  CHECK (period_end >= period_start)
);

CREATE OR REPLACE FUNCTION public.alloc_seat_charge_guard() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF current_setting('peek.alloc_writer', true) IS DISTINCT FROM 'begin' THEN
    RAISE EXCEPTION 'seat charges are snapshotted by alloc_run_begin' USING ERRCODE = '42501';
  END IF;
  PERFORM public.alloc_run_open(NEW.org_id, NEW.alloc_run_id);
  RETURN NEW;
END $$;
CREATE TRIGGER alloc_seat_charge_guard BEFORE INSERT ON public.alloc_seat_charge
  FOR EACH ROW EXECUTE FUNCTION public.alloc_seat_charge_guard();
CREATE TRIGGER alloc_seat_charge_insert_only BEFORE UPDATE OR DELETE ON public.alloc_seat_charge
  FOR EACH ROW EXECUTE FUNCTION public.alloc_insert_only();

ALTER TABLE public.alloc_seat_charge ENABLE ROW LEVEL SECURITY;
CREATE POLICY alloc_seat_charge_member_read ON public.alloc_seat_charge FOR SELECT TO authenticated USING (public.is_org_member(org_id));
REVOKE ALL ON TABLE public.alloc_seat_charge FROM PUBLIC, anon, authenticated, service_role;
GRANT SELECT ON TABLE public.alloc_seat_charge TO authenticated;

-- ---------------------------------------------------------------------------
-- 3. Allocation rows from a seat charge.
ALTER TABLE public.allocation ALTER COLUMN cell_key DROP NOT NULL;
ALTER TABLE public.allocation ADD COLUMN charge_id  uuid;
ALTER TABLE public.allocation ADD COLUMN basis_qty  numeric CHECK (basis_qty >= 0);   -- seat_usage_share: the person's usage
ALTER TABLE public.allocation ADD COLUMN basis_unit text;

ALTER TABLE public.allocation DROP CONSTRAINT allocation_source_kind_check;
ALTER TABLE public.allocation ADD CONSTRAINT allocation_source_kind_check CHECK (source_kind IN ('cost_cell', 'seat_charge'));
ALTER TABLE public.allocation DROP CONSTRAINT allocation_method_check;
ALTER TABLE public.allocation ADD CONSTRAINT allocation_method_check
  CHECK (method IN ('direct_1to1', 'priced_weight', 'priced_weight_coarse', 'seat_owner', 'seat_usage_share', 'unattributed'));
ALTER TABLE public.allocation ADD CONSTRAINT allocation_source_check CHECK (
  CASE source_kind
    WHEN 'cost_cell'   THEN cell_key IS NOT NULL AND charge_id IS NULL
                            AND method IN ('direct_1to1', 'priced_weight', 'priced_weight_coarse', 'unattributed')
    WHEN 'seat_charge' THEN charge_id IS NOT NULL AND cell_key IS NULL AND dimension = 'person'
                            AND method IN ('seat_owner', 'seat_usage_share', 'unattributed')
  END);
ALTER TABLE public.allocation ADD CONSTRAINT allocation_basis_check
  CHECK ((method = 'seat_usage_share') = (basis_qty IS NOT NULL AND basis_unit IS NOT NULL)
         OR (method = 'unattributed' AND source_kind = 'seat_charge'));
ALTER TABLE public.allocation ADD CONSTRAINT allocation_seat_charge_fkey
  FOREIGN KEY (org_id, alloc_run_id, charge_id) REFERENCES public.alloc_seat_charge (org_id, alloc_run_id, charge_id) ON DELETE CASCADE;

-- One row per target, and one Unattributed row, per run, source and dimension.
ALTER TABLE public.allocation DROP CONSTRAINT allocation_org_id_alloc_run_id_cell_key_dimension_target_id_key;
CREATE UNIQUE INDEX allocation_cell_target_uidx ON public.allocation (org_id, alloc_run_id, cell_key, dimension, target_id)
  NULLS NOT DISTINCT WHERE source_kind = 'cost_cell';
CREATE UNIQUE INDEX allocation_charge_target_uidx ON public.allocation (org_id, alloc_run_id, charge_id, dimension, target_id)
  NULLS NOT DISTINCT WHERE source_kind = 'seat_charge';

-- ---------------------------------------------------------------------------
-- 4. The row guard: derived columns from the run and the source; a cell row
-- as in W3.3; a seat row goes to the owner the line names (whole charge), or
-- by usage share only when the line names no owner.
CREATE OR REPLACE FUNCTION public.allocation_guard() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  r      public.alloc_run;
  c      public.alloc_cell;
  s      public.alloc_seat_charge;
  b      record;
  chain  uuid[];
  ctypes text[];
BEGIN
  r := public.alloc_run_open(NEW.org_id, NEW.alloc_run_id);
  IF NOT NEW.dimension = ANY (r.dimensions) THEN
    RAISE EXCEPTION 'allocation run % does not allocate %', r.id, NEW.dimension USING ERRCODE = '22023';
  END IF;
  NEW.calc_version := r.calc_version;
  NEW.price_book_version := r.price_book_version;

  IF NEW.target_type = 'application'
     AND NOT EXISTS (SELECT 1 FROM public.application WHERE org_id = NEW.org_id AND id = NEW.target_id) THEN
    RAISE EXCEPTION 'application not found' USING ERRCODE = '23503';
  ELSIF NEW.target_type = 'person'
     AND NOT EXISTS (SELECT 1 FROM public.person WHERE org_id = NEW.org_id AND id = NEW.target_id) THEN
    RAISE EXCEPTION 'person not found' USING ERRCODE = '23503';
  END IF;

  IF NEW.source_kind = 'seat_charge' THEN
    SELECT * INTO s FROM public.alloc_seat_charge
    WHERE org_id = NEW.org_id AND alloc_run_id = NEW.alloc_run_id AND charge_id = NEW.charge_id;
    IF NOT FOUND THEN
      RAISE EXCEPTION 'seat charge % is not in allocation run %', NEW.charge_id, NEW.alloc_run_id USING ERRCODE = '23503';
    END IF;
    NEW.cell_day := s.charge_day;
    NEW.currency := s.currency;
    NEW.source_revision := s.charge_revision;
    IF (NEW.method = 'seat_owner') <> (s.owner_person_id IS NOT NULL)
       OR (NEW.method = 'seat_owner' AND (NEW.target_id IS DISTINCT FROM s.owner_person_id OR NEW.amount <> s.amount)) THEN
      RAISE EXCEPTION 'seat charge % goes whole to the owner its invoice line names', NEW.charge_id USING ERRCODE = '23514';
    END IF;
    IF NEW.method = 'seat_usage_share'
       AND (s.owner_person_id IS NOT NULL OR s.owner_team IS NOT NULL OR s.owner_unknown OR s.tool IS NULL) THEN
      RAISE EXCEPTION 'seat charge % names an owner or no tool, so it is not split by usage', NEW.charge_id USING ERRCODE = '23514';
    END IF;
    RETURN NEW;
  END IF;

  SELECT * INTO c FROM public.alloc_cell WHERE org_id = NEW.org_id AND alloc_run_id = NEW.alloc_run_id AND cell_key = NEW.cell_key;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'cell % is not in allocation run %', NEW.cell_key, NEW.alloc_run_id USING ERRCODE = '23503';
  END IF;
  NEW.cell_day := c.cell_day;
  NEW.currency := c.currency;
  NEW.source_revision := c.source_revision;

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

-- Conservation: per run, source and dimension, Σ amount = the source's amount.
CREATE OR REPLACE FUNCTION public.allocation_conservation() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE v_sum numeric; v_total numeric;
BEGIN
  IF NEW.source_kind = 'seat_charge' THEN
    SELECT amount INTO v_total FROM public.alloc_seat_charge
    WHERE org_id = NEW.org_id AND alloc_run_id = NEW.alloc_run_id AND charge_id = NEW.charge_id;
    SELECT sum(amount) INTO v_sum FROM public.allocation
    WHERE org_id = NEW.org_id AND alloc_run_id = NEW.alloc_run_id AND charge_id = NEW.charge_id AND dimension = NEW.dimension;
    IF v_sum IS DISTINCT FROM v_total THEN
      RAISE EXCEPTION 'allocation does not conserve seat charge % in %: % allocated, % charged', NEW.charge_id, NEW.dimension, v_sum, v_total
        USING ERRCODE = '23514';
    END IF;
    RETURN NULL;
  END IF;
  SELECT cost_usage INTO v_total FROM public.alloc_cell
  WHERE org_id = NEW.org_id AND alloc_run_id = NEW.alloc_run_id AND cell_key = NEW.cell_key;
  SELECT sum(amount) INTO v_sum FROM public.allocation
  WHERE org_id = NEW.org_id AND alloc_run_id = NEW.alloc_run_id AND cell_key = NEW.cell_key AND dimension = NEW.dimension;
  IF v_sum IS DISTINCT FROM v_total THEN
    RAISE EXCEPTION 'allocation does not conserve cell % in %: % allocated, % reported', NEW.cell_key, NEW.dimension, v_sum, v_total
      USING ERRCODE = '23514';
  END IF;
  RETURN NULL;
END $$;

-- ---------------------------------------------------------------------------
-- 5. Begin snapshots the seat charges too (person dimension only).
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

  IF 'person' = ANY (p_dimensions) THEN
    INSERT INTO public.alloc_seat_charge (org_id, alloc_run_id, charge_id, charge_day, period_start, period_end, currency, amount,
                                          tool, vendor_party_id, owner_person_id, owner_team, owner_unknown, charge_revision)
    SELECT p_org, v_run, s.charge_id, s.charge_day, s.period_start, s.period_end, s.currency, s.amount,
           s.tool, s.vendor_party_id, s.owner_person_id, s.owner_team, s.owner_unknown, s.charge_revision
    FROM public.alloc_seat_charges_in(p_org, p_from, p_to) s;
  END IF;
  PERFORM set_config('peek.alloc_writer', '', true);
  RETURN v_run;
END $$;

-- ---------------------------------------------------------------------------
-- 6. What the engine needs per seat charge: the owner the line names, and
-- the tool's usage by person over the charge period (S3 seat_usage_basis:
-- usage by an identity not matched to a person has person_id null).
CREATE OR REPLACE FUNCTION public.alloc_seat_basis(p_org text, p_run uuid)
RETURNS TABLE (charge_id uuid, amount text, tool text, owner_person_id uuid, owner_team text, owner_unknown boolean, basis jsonb)
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  PERFORM public.alloc_run_open(p_org, p_run);
  RETURN QUERY
  SELECT s.charge_id, s.amount::text, s.tool, s.owner_person_id, s.owner_team, s.owner_unknown,
         CASE WHEN s.tool IS NULL THEN '[]'::jsonb ELSE coalesce((
           SELECT jsonb_agg(jsonb_build_object('person_id', g.person_id, 'unit', g.unit, 'qty', g.qty::text)
                            ORDER BY g.person_id NULLS LAST, g.unit)
           FROM (SELECT p.id AS person_id, u.unit, sum(u.qty) AS qty
                 FROM public.seat_usage_basis(p_org, s.tool, s.vendor_party_id, s.period_start, s.period_end) u
                 LEFT JOIN public.principal pr ON pr.org_id = p_org AND pr.id = u.principal_id
                 LEFT JOIN public.person p ON p.org_id = pr.org_id AND p.id = pr.person_id
                 GROUP BY p.id, u.unit) g), '[]'::jsonb) END
  FROM public.alloc_seat_charge s
  WHERE s.org_id = p_org AND s.alloc_run_id = p_run
  ORDER BY s.charge_id;
END $$;

-- ---------------------------------------------------------------------------
-- 7. Rows as JSON: a cell row names cell_key, a seat row charge_id.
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
  INSERT INTO public.allocation (org_id, alloc_run_id, source_kind, cell_key, charge_id, dimension, target_type, target_id, method,
                                 flag, weight, factor, denominator_kind, binding_id, basis_qty, basis_unit, amount, unrounded_amount,
                                 confidence, reason)
  SELECT p_org, p_run, coalesce(x.source_kind, 'cost_cell'), x.cell_key, x.charge_id, x.dimension, x.target_type, x.target_id,
         x.method, x.flag, x.weight, x.factor, x.denominator_kind, x.binding_id, x.basis_qty, x.basis_unit, x.amount,
         x.unrounded_amount, x.confidence, x.reason
  FROM jsonb_to_recordset(p_rows) AS x(source_kind text, cell_key text, charge_id uuid, dimension text, target_type text,
                                       target_id uuid, method text, flag text, weight numeric, factor numeric,
                                       denominator_kind text, binding_id uuid, basis_qty numeric, basis_unit text,
                                       amount numeric, unrounded_amount numeric, confidence text, reason text);
  GET DIAGNOSTICS n = ROW_COUNT;
  RETURN n;
END $$;

-- ---------------------------------------------------------------------------
-- 8. Commit: every cell in every dimension and every seat charge allocated;
-- cells and seat charges unchanged since begin; the summary keeps usage cells
-- and seat charges apart.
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

  SELECT s.charge_id, coalesce(sum(a.amount), 0) AS allocated, s.amount INTO v_bad
  FROM public.alloc_seat_charge s
  LEFT JOIN public.allocation a ON a.org_id = s.org_id AND a.alloc_run_id = s.alloc_run_id
                               AND a.charge_id = s.charge_id AND a.dimension = 'person'
  WHERE s.org_id = p_org AND s.alloc_run_id = p_run
  GROUP BY s.charge_id, s.amount
  HAVING coalesce(sum(a.amount), 0) <> s.amount OR count(a.id) = 0
  LIMIT 1;
  IF FOUND THEN
    RAISE EXCEPTION 'seat charge % is not fully allocated: % of %', v_bad.charge_id, v_bad.allocated, v_bad.amount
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

  IF 'person' = ANY (r.dimensions) AND EXISTS (
    (SELECT charge_id, charge_day, period_start, period_end, currency, amount::numeric(20,6), tool, vendor_party_id,
            owner_person_id, owner_team, owner_unknown, charge_revision
     FROM public.alloc_seat_charges_in(p_org, r.from_day, r.to_day)
     EXCEPT
     SELECT charge_id, charge_day, period_start, period_end, currency, amount, tool, vendor_party_id,
            owner_person_id, owner_team, owner_unknown, charge_revision
     FROM public.alloc_seat_charge WHERE org_id = p_org AND alloc_run_id = p_run)
    UNION ALL
    (SELECT charge_id, charge_day, period_start, period_end, currency, amount, tool, vendor_party_id,
            owner_person_id, owner_team, owner_unknown, charge_revision
     FROM public.alloc_seat_charge WHERE org_id = p_org AND alloc_run_id = p_run
     EXCEPT
     SELECT charge_id, charge_day, period_start, period_end, currency, amount::numeric(20,6), tool, vendor_party_id,
            owner_person_id, owner_team, owner_unknown, charge_revision
     FROM public.alloc_seat_charges_in(p_org, r.from_day, r.to_day))
  ) THEN
    RAISE EXCEPTION 'seat charges changed during the allocation run; run it again' USING ERRCODE = '40001';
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
               FROM public.allocation WHERE org_id = p_org AND alloc_run_id = p_run AND source_kind = 'cost_cell'
               GROUP BY dimension) s), '{}'),
           'seat_charges', CASE WHEN 'person' = ANY (r.dimensions) THEN jsonb_build_object(
             'charges', (SELECT count(*) FROM public.alloc_seat_charge WHERE org_id = p_org AND alloc_run_id = p_run),
             'amount', (SELECT coalesce(sum(amount), 0) FROM public.alloc_seat_charge WHERE org_id = p_org AND alloc_run_id = p_run),
             'seat_owner', (SELECT sum(amount) FROM public.allocation
                            WHERE org_id = p_org AND alloc_run_id = p_run AND method = 'seat_owner'),
             'seat_usage_share', (SELECT sum(amount) FROM public.allocation
                                  WHERE org_id = p_org AND alloc_run_id = p_run AND method = 'seat_usage_share'),
             'unattributed', (SELECT sum(amount) FROM public.allocation
                              WHERE org_id = p_org AND alloc_run_id = p_run AND source_kind = 'seat_charge' AND method = 'unattributed'),
             'credits_not_allocated', (
               SELECT count(*) FROM public.charge c
               JOIN public.invoice i ON i.org_id = c.org_id AND i.id = c.invoice_id
               JOIN public.price_component pc ON pc.org_id = c.org_id AND pc.id = c.price_component_id AND pc.type = 'seat_fee'
               WHERE c.org_id = p_org AND c.charge_period_start <= r.to_day AND c.charge_period_end >= r.from_day
                 AND c.effective_cost < 0)) END)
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

-- ---------------------------------------------------------------------------
-- 9. Access
REVOKE ALL ON FUNCTION public.alloc_seat_basis(text, uuid) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.alloc_seat_basis(text, uuid) TO peek_ingest_worker;
