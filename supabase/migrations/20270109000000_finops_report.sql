-- Phase 1 W4.4: the AI FinOps report (target architecture v3.2 P1, amended by
-- v3.2.1 §4). One read-only function builds the whole report as JSON from
-- what Peek already holds: current cost and usage facts, the latest committed
-- allocation of each cell, bindings, invoices and their reconciliation, the
-- contract, connectors and their sync runs. W4.5 freezes this JSON into a
-- snapshot; the screen renders it.
--
-- Rules the report keeps (v3.2.1 §4.1):
--   * Dimensions are never summed. Application and person coverage are each
--     a share of reported usage spend; overall coverage is the union by cell.
--   * A cell counts as allocated in a dimension only if its latest committed
--     run's rows in that dimension still add up to the cell's current cost.
--     A cell whose facts changed since (or never allocated) is "not allocated
--     yet", and is never explained.
--   * Money is in one currency: the one with the most reported spend in the
--     period. Facts in other currencies are counted, not converted.
--   * The run-rate is a projection (spend so far ÷ days of data × days in the
--     month), labelled as such, never a forecast.
-- Spec: docs/architecture/finops-report.md.

-- ---------------------------------------------------------------------------
-- 1. The cells of a period, with their current allocation (internal)
-- ---------------------------------------------------------------------------
-- One row per usage cell in the period and currency: its current cost, the
-- key and workspace it was reported on (NULL when absent or mixed), and per
-- dimension the attributed amount, or NULL when the cell has no current
-- allocation in that dimension.
CREATE OR REPLACE FUNCTION public.finops_cells(p_org_id text, p_from date, p_to date, p_currency text)
RETURNS TABLE (cell_key text, cost numeric, principal_id uuid, scope_id uuid, app_attributed numeric, person_attributed numeric)
LANGUAGE sql STABLE
SET search_path = ''
AS $$
  WITH cells AS (
    SELECT f.cell_key, sum(f.amount) AS cost,
           CASE WHEN count(DISTINCT f.principal_id) = 1 AND count(f.principal_id) = count(*) THEN (array_agg(f.principal_id))[1] END AS principal_id,
           CASE WHEN count(DISTINCT f.scope_id) = 1 AND count(f.scope_id) = count(*) THEN (array_agg(f.scope_id))[1] END AS scope_id
    FROM public.cost_fact f
    WHERE f.org_id = p_org_id AND f.superseded_by IS NULL AND f.is_usage AND f.cell_key IS NOT NULL
      AND f.cost_date BETWEEN p_from AND p_to AND f.currency = p_currency
    GROUP BY f.cell_key
  ),
  latest AS (
    SELECT DISTINCT ON (a.cell_key, a.dimension) a.cell_key, a.dimension, a.alloc_run_id
    FROM public.allocation a
    JOIN public.alloc_run r ON r.org_id = a.org_id AND r.id = a.alloc_run_id AND r.status = 'committed'
    WHERE a.org_id = p_org_id AND a.source_kind = 'cost_cell' AND a.cell_key IN (SELECT c.cell_key FROM cells c)
    ORDER BY a.cell_key, a.dimension, r.epoch DESC
  ),
  dims AS (
    SELECT l.cell_key, l.dimension, sum(a.amount) AS total,
           coalesce(sum(a.amount) FILTER (WHERE a.target_type <> 'unattributed'), 0) AS attributed
    FROM latest l
    JOIN public.allocation a ON a.org_id = p_org_id AND a.alloc_run_id = l.alloc_run_id
                            AND a.cell_key = l.cell_key AND a.dimension = l.dimension AND a.source_kind = 'cost_cell'
    GROUP BY l.cell_key, l.dimension
  )
  SELECT c.cell_key, c.cost, c.principal_id, c.scope_id,
         (SELECT d.attributed FROM dims d WHERE d.cell_key = c.cell_key AND d.dimension = 'application' AND d.total = c.cost),
         (SELECT d.attributed FROM dims d WHERE d.cell_key = c.cell_key AND d.dimension = 'person' AND d.total = c.cost)
  FROM cells c;
$$;

-- Per dimension, the targets of the period's current allocation (internal):
-- only cells whose allocation is current, as above.
CREATE OR REPLACE FUNCTION public.finops_targets(p_org_id text, p_from date, p_to date, p_currency text, p_dimension text)
RETURNS TABLE (target_type text, target_id uuid, amount numeric)
LANGUAGE sql STABLE
SET search_path = ''
AS $$
  WITH cells AS (
    SELECT f.cell_key, sum(f.amount) AS cost
    FROM public.cost_fact f
    WHERE f.org_id = p_org_id AND f.superseded_by IS NULL AND f.is_usage AND f.cell_key IS NOT NULL
      AND f.cost_date BETWEEN p_from AND p_to AND f.currency = p_currency
    GROUP BY f.cell_key
  ),
  latest AS (
    SELECT DISTINCT ON (a.cell_key) a.cell_key, a.alloc_run_id
    FROM public.allocation a
    JOIN public.alloc_run r ON r.org_id = a.org_id AND r.id = a.alloc_run_id AND r.status = 'committed'
    WHERE a.org_id = p_org_id AND a.source_kind = 'cost_cell' AND a.dimension = p_dimension
      AND a.cell_key IN (SELECT c.cell_key FROM cells c)
    ORDER BY a.cell_key, r.epoch DESC
  ),
  fresh AS (
    SELECT l.cell_key, l.alloc_run_id
    FROM latest l JOIN cells c ON c.cell_key = l.cell_key
    WHERE c.cost = (SELECT sum(a.amount) FROM public.allocation a
                    WHERE a.org_id = p_org_id AND a.alloc_run_id = l.alloc_run_id AND a.cell_key = l.cell_key
                      AND a.dimension = p_dimension AND a.source_kind = 'cost_cell')
  )
  SELECT a.target_type, a.target_id, sum(a.amount)
  FROM fresh x
  JOIN public.allocation a ON a.org_id = p_org_id AND a.alloc_run_id = x.alloc_run_id AND a.cell_key = x.cell_key
                          AND a.dimension = p_dimension AND a.source_kind = 'cost_cell'
  GROUP BY a.target_type, a.target_id;
$$;

-- A key's label: its name and hint from the Admin API listing, else its id.
CREATE OR REPLACE FUNCTION public.finops_key_label(p_org_id text, p_principal uuid)
RETURNS text
LANGUAGE sql STABLE
SET search_path = ''
AS $$
  SELECT coalesce(
    (SELECT CASE WHEN k.name IS NOT NULL AND k.partial_key_hint IS NOT NULL THEN k.name || ' (' || k.partial_key_hint || ')'
                 ELSE coalesce(k.name, k.partial_key_hint) END
     FROM public.provider_key_listing k
     WHERE k.org_id = p_org_id AND k.principal_id = p_principal
     ORDER BY k.last_listed_at DESC NULLS LAST LIMIT 1),
    (SELECT p.external_subject FROM public.principal p WHERE p.org_id = p_org_id AND p.id = p_principal),
    'Unknown key');
$$;

-- The earliest day a live binding (active or suspect, not yet ended) covers
-- a key: bound directly, or covered by an exclusive workspace binding whose
-- confirmed list holds it. NULL when nothing binds it: the key is unbound.
CREATE OR REPLACE FUNCTION public.finops_key_bound_from(p_org_id text, p_principal uuid)
RETURNS date
LANGUAGE sql STABLE
SET search_path = ''
AS $$
  SELECT min(x.d) FROM (
    SELECT (e ->> 'valid_from')::date AS d FROM jsonb_array_elements(public.binding_live_summary(p_org_id, 'principal', p_principal)) e
    UNION ALL
    SELECT (e ->> 'valid_from')::date FROM jsonb_array_elements(public.binding_live_covering(p_org_id, p_principal)) e) x;
$$;

CREATE OR REPLACE FUNCTION public.finops_scope_bound_from(p_org_id text, p_scope uuid)
RETURNS date
LANGUAGE sql STABLE
SET search_path = ''
AS $$
  SELECT min((e ->> 'valid_from')::date) FROM jsonb_array_elements(public.binding_live_summary(p_org_id, 'scope', p_scope)) e;
$$;

CREATE OR REPLACE FUNCTION public.finops_scope_label(p_org_id text, p_scope uuid)
RETURNS text
LANGUAGE sql STABLE
SET search_path = ''
AS $$
  SELECT coalesce((SELECT coalesce(s.name, s.external_id) FROM public.provider_scope s WHERE s.org_id = p_org_id AND s.id = p_scope),
                  'No workspace reported');
$$;

-- ---------------------------------------------------------------------------
-- 2. The report
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.finops_report(p_org_id text, p_from date, p_to date)
RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_cur          text;
  v_days         integer;
  v_prev_from    date;
  v_prev_to      date;
  v_spend        numeric;
  v_usage        numeric;
  v_prev         numeric;
  v_other_cur    jsonb;
  v_cells        jsonb;
  v_cov          record;
  v_through      date;
  v_runrate      jsonb := NULL;
  v_month_start  date;
  v_month_end    date;
  v_breakdowns   jsonb;
  v_unattr_keys  jsonb;
  v_unattr_ws    jsonb;
  v_recon        jsonb;
  v_no_invoice   jsonb;
  v_steps        jsonb := '[]'::jsonb;
  v_bind_amt     numeric;
  v_bind_items   jsonb;
  v_shared       jsonb;
  v_cc           numeric;
  v_enterprise   boolean;
  v_contract     boolean;
  v_seat         jsonb;
  v_connectors   jsonb;
  v_gaps         jsonb := '[]'::jsonb;
  v_epoch        bigint;
BEGIN
  IF NOT public.is_org_member(p_org_id) THEN
    RAISE EXCEPTION 'not a member of this organization' USING ERRCODE = '42501';
  END IF;
  IF p_from IS NULL OR p_to IS NULL OR p_to < p_from THEN
    RAISE EXCEPTION 'the period needs a start and an end on or after it' USING ERRCODE = '22023';
  END IF;
  IF p_to - p_from > 366 THEN
    RAISE EXCEPTION 'the period can be at most 367 days' USING ERRCODE = '22023';
  END IF;

  v_days := p_to - p_from + 1;
  -- The comparison period: the same number of whole calendar months before,
  -- when the period is whole months (month on month); else the same number
  -- of days just before.
  IF p_from = date_trunc('month', p_from)::date AND p_to = (date_trunc('month', p_to) + interval '1 month - 1 day')::date THEN
    v_prev_to := p_from - 1;
    v_prev_from := (p_from - make_interval(months => (extract(year FROM p_to)::int * 12 + extract(month FROM p_to)::int)
                                                   - (extract(year FROM p_from)::int * 12 + extract(month FROM p_from)::int) + 1))::date;
  ELSE
    v_prev_to := p_from - 1;
    v_prev_from := p_from - v_days;
  END IF;

  -- The report's currency: the one with the most reported spend in the period.
  SELECT f.currency INTO v_cur FROM public.cost_fact f
  WHERE f.org_id = p_org_id AND f.superseded_by IS NULL AND f.cost_date BETWEEN p_from AND p_to
  GROUP BY f.currency ORDER BY sum(f.amount) DESC, f.currency LIMIT 1;
  v_cur := coalesce(v_cur, 'USD');

  SELECT coalesce(sum(f.amount), 0), coalesce(sum(f.amount) FILTER (WHERE f.is_usage), 0)
  INTO v_spend, v_usage
  FROM public.cost_fact f
  WHERE f.org_id = p_org_id AND f.superseded_by IS NULL AND f.cost_date BETWEEN p_from AND p_to AND f.currency = v_cur;

  -- Run-rate: only for the month in progress (the period ends in the current
  -- month, starting at its first day). Spend so far ÷ days of data × days in
  -- the month. A projection, not a forecast.
  v_month_start := date_trunc('month', p_to)::date;
  v_month_end := (date_trunc('month', p_to) + interval '1 month - 1 day')::date;
  IF p_from <= v_month_start AND current_date BETWEEN v_month_start AND v_month_end THEN
    SELECT max(f.cost_date) INTO v_through FROM public.cost_fact f
    WHERE f.org_id = p_org_id AND f.superseded_by IS NULL AND f.currency = v_cur AND f.cost_date BETWEEN v_month_start AND least(p_to, current_date);
    IF v_through IS NOT NULL THEN
      SELECT jsonb_build_object('label', 'projection', 'month', v_month_start, 'through', v_through,
               'days_of_data', v_through - v_month_start + 1, 'days_in_month', v_month_end - v_month_start + 1,
               'spend_to_date', s.amount,
               'projected', round(s.amount / (v_through - v_month_start + 1) * (v_month_end - v_month_start + 1), 2))
      INTO v_runrate
      FROM (SELECT coalesce(sum(f.amount), 0) AS amount FROM public.cost_fact f
            WHERE f.org_id = p_org_id AND f.superseded_by IS NULL AND f.currency = v_cur
              AND f.cost_date BETWEEN v_month_start AND v_through) s;
    END IF;
  END IF;

  -- A month in progress is compared with the same number of days at the
  -- start of the comparison period, not with the whole of it.
  IF v_runrate IS NOT NULL AND v_through < p_to THEN
    v_prev_to := least(v_prev_to, v_prev_from + (v_through - p_from));
  END IF;

  SELECT coalesce(sum(f.amount), 0) INTO v_prev
  FROM public.cost_fact f
  WHERE f.org_id = p_org_id AND f.superseded_by IS NULL AND f.cost_date BETWEEN v_prev_from AND v_prev_to AND f.currency = v_cur;

  SELECT coalesce(jsonb_agg(jsonb_build_object('currency', x.currency, 'rows', x.n, 'amount', x.amount) ORDER BY x.currency), '[]'::jsonb)
  INTO v_other_cur
  FROM (SELECT f.currency, count(*) AS n, sum(f.amount) AS amount FROM public.cost_fact f
        WHERE f.org_id = p_org_id AND f.superseded_by IS NULL AND f.cost_date BETWEEN p_from AND p_to AND f.currency <> v_cur
        GROUP BY f.currency) x;

  -- Coverage (v3.2.1 §4.1).
  SELECT coalesce(jsonb_agg(to_jsonb(c)), '[]'::jsonb) INTO v_cells
  FROM public.finops_cells(p_org_id, p_from, p_to, v_cur) c;

  SELECT coalesce(sum(c.cost), 0) AS usage_cells,
         coalesce(sum(c.app_attributed), 0) AS app,
         coalesce(sum(c.person_attributed), 0) AS person,
         -- Union by cell: the larger of the two dimensions' attributed amounts.
         -- In Phase 1 a cell is attributed whole or not at all, so this is
         -- the spec's Σ C_u · [attributed in ≥ 1 dimension].
         coalesce(sum(greatest(coalesce(c.app_attributed, 0), coalesce(c.person_attributed, 0))), 0) AS overall,
         coalesce(sum(c.cost) FILTER (WHERE c.app_attributed IS NULL AND c.person_attributed IS NULL), 0) AS not_allocated,
         count(*) FILTER (WHERE c.app_attributed IS NULL AND c.person_attributed IS NULL) AS cells_not_allocated
  INTO v_cov
  FROM jsonb_to_recordset(v_cells) AS c(cell_key text, cost numeric, principal_id uuid, scope_id uuid, app_attributed numeric, person_attributed numeric);

  -- Unexplained spend by key (cells reported with one key), else by workspace.
  SELECT coalesce(jsonb_agg(jsonb_build_object('principal_id', x.principal_id, 'label', public.finops_key_label(p_org_id, x.principal_id),
           'amount', x.amount, 'share', CASE WHEN v_usage > 0 THEN round(x.amount / v_usage, 6) END,
           'bound_from', public.finops_key_bound_from(p_org_id, x.principal_id))
           ORDER BY x.amount DESC, x.principal_id), '[]'::jsonb)
  INTO v_unattr_keys
  FROM (SELECT c.principal_id, sum(c.cost - greatest(coalesce(c.app_attributed, 0), coalesce(c.person_attributed, 0))) AS amount
        FROM jsonb_to_recordset(v_cells) AS c(cell_key text, cost numeric, principal_id uuid, scope_id uuid, app_attributed numeric, person_attributed numeric)
        WHERE c.principal_id IS NOT NULL
        GROUP BY c.principal_id) x
  WHERE x.amount > 0;

  SELECT coalesce(jsonb_agg(jsonb_build_object('scope_id', x.scope_id, 'label', public.finops_scope_label(p_org_id, x.scope_id),
           'amount', x.amount, 'share', CASE WHEN v_usage > 0 THEN round(x.amount / v_usage, 6) END,
           'bound_from', CASE WHEN x.scope_id IS NOT NULL THEN public.finops_scope_bound_from(p_org_id, x.scope_id) END)
           ORDER BY x.amount DESC, x.scope_id), '[]'::jsonb)
  INTO v_unattr_ws
  FROM (SELECT c.scope_id, sum(c.cost - greatest(coalesce(c.app_attributed, 0), coalesce(c.person_attributed, 0))) AS amount
        FROM jsonb_to_recordset(v_cells) AS c(cell_key text, cost numeric, principal_id uuid, scope_id uuid, app_attributed numeric, person_attributed numeric)
        WHERE c.principal_id IS NULL
        GROUP BY c.scope_id) x
  WHERE x.amount > 0;

  SELECT max(r.epoch) INTO v_epoch FROM public.alloc_run r WHERE r.org_id = p_org_id AND r.status = 'committed';

  -- Breakdowns: cost facts (all of them, usage and not) and their tokens.
  WITH cf AS (
    SELECT CASE WHEN grouping(f.provider) = 0 THEN 'provider' WHEN grouping(f.provider_model_id) = 0 THEN 'model'
                WHEN grouping(f.product) = 0 THEN 'product' WHEN grouping(f.service_tier) = 0 THEN 'service_tier'
                WHEN grouping(f.scope_id) = 0 THEN 'workspace' ELSE 'api_key' END AS dim,
           coalesce(f.provider, f.provider_model_id, f.product, f.service_tier, f.scope_id::text, f.principal_id::text) AS k,
           sum(f.amount) AS spend
    FROM public.cost_fact f
    WHERE f.org_id = p_org_id AND f.superseded_by IS NULL AND f.cost_date BETWEEN p_from AND p_to AND f.currency = v_cur
    GROUP BY GROUPING SETS ((f.provider), (f.provider_model_id), (f.product), (f.service_tier), (f.scope_id), (f.principal_id))
  ),
  uf AS (
    SELECT CASE WHEN grouping(u.provider) = 0 THEN 'provider' WHEN grouping(u.provider_model_id) = 0 THEN 'model'
                WHEN grouping(u.product) = 0 THEN 'product' WHEN grouping(u.service_tier) = 0 THEN 'service_tier'
                WHEN grouping(u.scope_id) = 0 THEN 'workspace' ELSE 'api_key' END AS dim,
           coalesce(u.provider, u.provider_model_id, u.product, u.service_tier, u.scope_id::text, u.principal_id::text) AS k,
           sum(coalesce(u.input_tokens, 0) + coalesce(u.output_tokens, 0) + coalesce(u.cache_read_tokens, 0)
               + coalesce(u.cache_write_tokens, coalesce(u.cache_write_5m_tokens, 0) + coalesce(u.cache_write_1h_tokens, 0))) AS tokens
    FROM public.usage_fact u
    WHERE u.org_id = p_org_id AND u.superseded_by IS NULL AND u.usage_date BETWEEN p_from AND p_to AND u.provider IS NOT NULL
    GROUP BY GROUPING SETS ((u.provider), (u.provider_model_id), (u.product), (u.service_tier), (u.scope_id), (u.principal_id))
  ),
  j AS (
    SELECT coalesce(cf.dim, uf.dim) AS dim, coalesce(cf.k, uf.k) AS k, coalesce(cf.spend, 0) AS spend, uf.tokens
    FROM cf FULL JOIN uf ON uf.dim = cf.dim AND uf.k IS NOT DISTINCT FROM cf.k
  )
  SELECT coalesce(jsonb_object_agg(d.dim, d.rows), '{}'::jsonb) INTO v_breakdowns
  FROM (SELECT j.dim, jsonb_agg(jsonb_build_object(
          'key', j.k,
          'label', CASE j.dim
                     WHEN 'model' THEN coalesce((SELECT m.display_name FROM public.provider_model pm JOIN public.model m ON m.id = pm.model_id
                                                 WHERE pm.provider_model_id = j.k LIMIT 1), j.k, 'No model reported')
                     WHEN 'workspace' THEN public.finops_scope_label(p_org_id, j.k::uuid)
                     WHEN 'api_key' THEN CASE WHEN j.k IS NULL THEN 'No key reported' ELSE public.finops_key_label(p_org_id, j.k::uuid) END
                     ELSE coalesce(j.k, 'Not reported') END,
          'spend', j.spend, 'share', CASE WHEN v_spend > 0 THEN round(j.spend / v_spend, 6) END, 'tokens', j.tokens)
          ORDER BY j.spend DESC, j.k NULLS LAST) AS rows
        FROM j GROUP BY j.dim) d;

  -- Application and person: the current allocation, each its own view.
  v_breakdowns := v_breakdowns
    || jsonb_build_object('application', (
         SELECT coalesce(jsonb_agg(jsonb_build_object('key', t.target_id,
                  'label', CASE WHEN t.target_type = 'unattributed' THEN 'Unattributed'
                                ELSE coalesce((SELECT a.name FROM public.application a WHERE a.org_id = p_org_id AND a.id = t.target_id), 'Application') END,
                  'spend', t.amount, 'share', CASE WHEN v_usage > 0 THEN round(t.amount / v_usage, 6) END)
                  ORDER BY (t.target_type = 'unattributed'), t.amount DESC, t.target_id), '[]'::jsonb)
         FROM public.finops_targets(p_org_id, p_from, p_to, v_cur, 'application') t),
       'person', (
         SELECT coalesce(jsonb_agg(jsonb_build_object('key', t.target_id,
                  'label', CASE WHEN t.target_type = 'unattributed' THEN 'Unattributed'
                                ELSE coalesce((SELECT coalesce(p.display_name, p.email) FROM public.person p WHERE p.org_id = p_org_id AND p.id = t.target_id), 'Person') END,
                  'spend', t.amount, 'share', CASE WHEN v_usage > 0 THEN round(t.amount / v_usage, 6) END)
                  ORDER BY (t.target_type = 'unattributed'), t.amount DESC, t.target_id), '[]'::jsonb)
         FROM public.finops_targets(p_org_id, p_from, p_to, v_cur, 'person') t));

  -- Invoices of the period and their reconciliation.
  SELECT coalesce(jsonb_agg(jsonb_build_object('invoice_id', i.id, 'invoice_number', i.invoice_number, 'vendor', p.name,
           'period_start', i.billing_period_start, 'period_end', i.billing_period_end, 'total', i.total, 'currency', i.currency,
           'status', s.st ->> 'status',
           'variance', s.st #> '{reconciliation,variance}', 'variance_owner', s.st #>> '{reconciliation,variance_owner}',
           'revision', s.st #> '{reconciliation,revision}')
           ORDER BY i.billing_period_start, i.invoice_number), '[]'::jsonb)
  INTO v_recon
  FROM public.invoice i
  JOIN public.billing_account ba ON ba.org_id = i.org_id AND ba.id = i.billing_account_id
  JOIN public.party p ON p.org_id = ba.org_id AND p.id = ba.invoice_issuer_party_id
  CROSS JOIN LATERAL (SELECT public.reconciliation_status(p_org_id, i.id) AS st) s
  WHERE i.org_id = p_org_id AND i.billing_period_start <= p_to AND i.billing_period_end >= p_from;

  -- Full months in the period, ended, with reported spend on a provider
  -- account and no invoice for it: linked to that account, or issued by (or
  -- for) the account's vendor.
  SELECT coalesce(jsonb_agg(jsonb_build_object('month', x.m, 'provider_account_id', x.provider_account_id, 'vendor', x.vendor, 'amount', x.amount)
           ORDER BY x.m, x.vendor), '[]'::jsonb)
  INTO v_no_invoice
  FROM (SELECT date_trunc('month', f.cost_date)::date AS m, f.provider_account_id, max(pt.name) AS vendor, sum(f.amount) AS amount
        FROM public.cost_fact f
        JOIN public.provider_account pa ON pa.org_id = f.org_id AND pa.id = f.provider_account_id
        JOIN public.party pt ON pt.org_id = pa.org_id AND pt.id = pa.party_id
        WHERE f.org_id = p_org_id AND f.superseded_by IS NULL AND f.currency = v_cur AND f.cost_date BETWEEN p_from AND p_to
          AND date_trunc('month', f.cost_date)::date >= p_from
          AND (date_trunc('month', f.cost_date) + interval '1 month - 1 day')::date <= p_to
          AND (date_trunc('month', f.cost_date) + interval '1 month - 1 day')::date < current_date
        GROUP BY 1, 2) x
  WHERE x.amount > 0
    AND NOT EXISTS (
      SELECT 1 FROM public.invoice i
      JOIN public.billing_account ba ON ba.org_id = i.org_id AND ba.id = i.billing_account_id
      JOIN public.provider_account pa ON pa.org_id = p_org_id AND pa.id = x.provider_account_id
      WHERE i.org_id = p_org_id AND i.billing_period_start <= (x.m + interval '1 month - 1 day')::date AND i.billing_period_end >= x.m
        AND (ba.provider_account_id = x.provider_account_id OR ba.invoice_issuer_party_id = pa.party_id
             OR EXISTS (SELECT 1 FROM public.charge c WHERE c.org_id = p_org_id AND c.invoice_id = i.id AND c.provider_party_id = pa.party_id)));

  -- Estimated seat cost: the early spend view's latest snapshot per month of
  -- the period (seat count × seat price, never invoice money).
  SELECT jsonb_build_object(
           'amount', sum((s.totals #>> ARRAY['estimated', v_cur])::numeric),
           'months', coalesce(jsonb_agg(jsonb_build_object('month', s.period_start, 'amount', (s.totals #>> ARRAY['estimated', v_cur])::numeric,
                                                           'computed_at', s.created_at) ORDER BY s.period_start), '[]'::jsonb))
  INTO v_seat
  FROM (SELECT DISTINCT ON (v.period_start) v.period_start, v.totals, v.created_at
        FROM public.spend_view_snapshot v
        WHERE v.org_id = p_org_id AND v.period_start >= date_trunc('month', p_from)::date AND v.period_start <= p_to
        ORDER BY v.period_start, v.created_at DESC) s
  WHERE s.totals #> ARRAY['estimated', v_cur] IS NOT NULL;

  -- Freshness and limits.
  SELECT coalesce(jsonb_agg(jsonb_build_object('connector_id', c.id, 'name', c.name, 'family', c.family, 'status', c.status,
           'credential_status', c.credential_status, 'complete_through', c.complete_through, 'last_sync_at', c.last_sync_at,
           'data_refreshed_at', (SELECT max(r.data_refreshed_at) FROM public.sync_run r WHERE r.org_id = c.org_id AND r.connector_id = c.id),
           'limits', (SELECT coalesce(jsonb_agg(jsonb_build_object('adapter', e ->> 'adapter', 'status', e ->> 'status', 'note', e ->> 'note')
                                       ORDER BY e ->> 'adapter'), '[]'::jsonb)
                      FROM jsonb_array_elements(CASE WHEN jsonb_typeof(c.capabilities) = 'array' THEN c.capabilities ELSE '[]'::jsonb END) e
                      WHERE e ->> 'status' IS DISTINCT FROM 'ok'))
           ORDER BY c.created_at), '[]'::jsonb)
  INTO v_connectors
  FROM public.connector c
  WHERE c.org_id = p_org_id AND c.status IS DISTINCT FROM 'disconnected';

  SELECT EXISTS (SELECT 1 FROM public.connector c WHERE c.org_id = p_org_id AND c.family = 'claude_enterprise'
                 AND c.status IS DISTINCT FROM 'disconnected') INTO v_enterprise;
  SELECT EXISTS (SELECT 1 FROM public.contract k
                 JOIN public.billing_account ba ON ba.org_id = k.org_id AND ba.id = k.billing_account_id
                 JOIN public.party p ON p.org_id = ba.org_id AND p.id = ba.invoice_issuer_party_id
                 WHERE k.org_id = p_org_id AND lower(p.name) = 'anthropic' AND k.source = 'order_form') INTO v_contract;

  IF v_enterprise THEN
    v_gaps := v_gaps || jsonb_build_array('Seat fees are not in Anthropic''s API. They come from contract terms or the invoice.');
  END IF;
  IF jsonb_array_length(v_other_cur) > 0 THEN
    v_gaps := v_gaps || jsonb_build_array(format('Spend in other currencies is counted, not converted (%s).',
      (SELECT string_agg(e ->> 'currency', ', ') FROM jsonb_array_elements(v_other_cur) e)));
  END IF;
  IF v_cov.not_allocated > 0 THEN
    v_gaps := v_gaps || jsonb_build_array(format('%s of usage spend is not allocated yet; it is not counted as explained.',
      public.recon_money(v_cov.not_allocated)));
  END IF;
  IF v_spend <> v_usage THEN
    v_gaps := v_gaps || jsonb_build_array('Reported costs that are not usage (credits the provider reports) are in the total, not in coverage.');
  END IF;
  v_gaps := v_gaps || jsonb_build_array('Claude Team and ChatGPT exports (uploaded files) are in Spend verification, not in this report.');

  -- Next steps (v3.2 P1), each with the spend it would explain.
  SELECT coalesce(sum((e ->> 'amount')::numeric), 0), coalesce(jsonb_agg(e ORDER BY (e ->> 'amount')::numeric DESC), '[]'::jsonb)
  INTO v_bind_amt, v_bind_items
  FROM jsonb_array_elements(v_unattr_keys) e
  WHERE e ->> 'bound_from' IS NULL AND v_usage > 0 AND (e ->> 'amount')::numeric > 0.02 * v_usage;
  -- Spend with no key can only be bound through its workspace.
  v_bind_items := v_bind_items || coalesce((
    SELECT jsonb_agg(e ORDER BY (e ->> 'amount')::numeric DESC) FROM jsonb_array_elements(v_unattr_ws) e
    WHERE e ->> 'scope_id' IS NOT NULL AND e ->> 'bound_from' IS NULL AND v_usage > 0 AND (e ->> 'amount')::numeric > 0.02 * v_usage), '[]'::jsonb);
  v_bind_amt := coalesce((SELECT sum((e ->> 'amount')::numeric) FROM jsonb_array_elements(v_bind_items) e), 0);
  IF jsonb_array_length(v_bind_items) > 0 THEN
    v_steps := v_steps || jsonb_build_array(jsonb_build_object('rule', 'bind_unbound', 'amount', v_bind_amt,
      'share', round(v_bind_amt / v_usage, 6),
      'explained_after', round(least(v_usage, v_cov.overall + v_bind_amt) / v_usage, 6), 'items', v_bind_items));
  END IF;

  SELECT coalesce(jsonb_agg(jsonb_build_object('principal_id', x.principal_id, 'label', public.finops_key_label(p_org_id, x.principal_id),
           'applications', x.n, 'amount', x.amount) ORDER BY x.amount DESC), '[]'::jsonb)
  INTO v_shared
  FROM (SELECT b.subject_id AS principal_id, count(DISTINCT b.target_id) AS n,
               (SELECT sum(f.amount) FROM public.cost_fact f WHERE f.org_id = p_org_id AND f.superseded_by IS NULL AND f.is_usage
                  AND f.principal_id = b.subject_id AND f.currency = v_cur AND f.cost_date BETWEEN p_from AND p_to) AS amount
        FROM public.principal_binding b
        WHERE b.org_id = p_org_id AND b.subject_type = 'principal' AND b.target_type = 'application' AND b.mode = 'shared'
          AND b.state = 'active' AND b.valid_days && daterange(p_from, p_to + 1)
        GROUP BY b.subject_id
        HAVING count(DISTINCT b.target_id) >= 2) x
  WHERE x.amount > 0;
  IF jsonb_array_length(v_shared) > 0 THEN
    v_steps := v_steps || jsonb_build_array(jsonb_build_object('rule', 'split_shared_key',
      'amount', (SELECT sum((e ->> 'amount')::numeric) FROM jsonb_array_elements(v_shared) e), 'items', v_shared));
  END IF;

  IF v_enterprise AND NOT v_contract THEN
    v_steps := v_steps || jsonb_build_array(jsonb_build_object('rule', 'add_contract_terms', 'amount', NULL));
  END IF;

  IF jsonb_array_length(v_no_invoice) > 0 THEN
    v_steps := v_steps || jsonb_build_array(jsonb_build_object('rule', 'upload_invoice',
      'amount', (SELECT sum((e ->> 'amount')::numeric) FROM jsonb_array_elements(v_no_invoice) e), 'items', v_no_invoice));
  END IF;

  SELECT coalesce(sum(f.amount), 0) INTO v_cc FROM public.cost_fact f
  WHERE f.org_id = p_org_id AND f.superseded_by IS NULL AND f.currency = v_cur AND f.cost_date BETWEEN p_from AND p_to
    AND f.product = 'claude_code';
  IF v_cc > 0 THEN
    v_steps := v_steps || jsonb_build_array(jsonb_build_object('rule', 'claude_code_telemetry', 'amount', v_cc));
  END IF;

  v_steps := v_steps || jsonb_build_array(jsonb_build_object('rule', 'agent_keys', 'amount', NULL));

  RETURN jsonb_build_object(
    'version', 'finops-v1',
    'period', jsonb_build_object('from', p_from, 'to', p_to, 'days', v_days, 'previous_from', v_prev_from, 'previous_to', v_prev_to,
                                 'data_through', coalesce(v_through, (SELECT max(f.cost_date) FROM public.cost_fact f WHERE f.org_id = p_org_id
                                   AND f.superseded_by IS NULL AND f.currency = v_cur AND f.cost_date BETWEEN p_from AND p_to))),
    'currency', v_cur,
    'generated_at', now(),
    'alloc_epoch', v_epoch,
    'summary', jsonb_build_object(
      'reported_spend', v_spend, 'reported_usage', v_usage, 'reported_other', v_spend - v_usage,
      'previous_spend', v_prev,
      'change', CASE WHEN v_prev > 0 THEN round((v_spend - v_prev) / v_prev, 6) END,
      'billed', jsonb_build_object(
        'reconciled_total', (SELECT sum((e ->> 'total')::numeric) FROM jsonb_array_elements(v_recon) e
                             WHERE e ->> 'status' IN ('reconciled', 'reconciled_with_variance') AND e ->> 'currency' = v_cur),
        'invoices', jsonb_array_length(v_recon),
        'reconciled', (SELECT count(*) FROM jsonb_array_elements(v_recon) e WHERE e ->> 'status' IN ('reconciled', 'reconciled_with_variance'))),
      'seat_estimate', v_seat,
      'explained', v_cov.overall,
      'explained_share', CASE WHEN v_usage > 0 THEN round(v_cov.overall / v_usage, 6) END,
      'unexplained', v_usage - v_cov.overall,
      'unexplained_keys', jsonb_array_length(v_unattr_keys),
      'unexplained_workspaces', jsonb_array_length(v_unattr_ws)),
    'trends', jsonb_build_object(
      'daily', (SELECT coalesce(jsonb_agg(jsonb_build_object('day', d.day, 'spend', d.spend, 'tokens', d.tokens) ORDER BY d.day), '[]'::jsonb)
                FROM (SELECT g.day::date AS day,
                             (SELECT coalesce(sum(f.amount), 0) FROM public.cost_fact f WHERE f.org_id = p_org_id AND f.superseded_by IS NULL
                                AND f.currency = v_cur AND f.cost_date = g.day::date) AS spend,
                             (SELECT sum(coalesce(u.input_tokens, 0) + coalesce(u.output_tokens, 0) + coalesce(u.cache_read_tokens, 0)
                                       + coalesce(u.cache_write_tokens, coalesce(u.cache_write_5m_tokens, 0) + coalesce(u.cache_write_1h_tokens, 0)))
                              FROM public.usage_fact u WHERE u.org_id = p_org_id AND u.superseded_by IS NULL AND u.usage_date = g.day::date) AS tokens
                      FROM generate_series(p_from, p_to, interval '1 day') g(day)) d),
      -- ISO weeks (Monday start) that overlap the period, counting only the
      -- period's days.
      'weekly', (SELECT coalesce(jsonb_agg(jsonb_build_object('week', w.w, 'spend', w.spend) ORDER BY w.w), '[]'::jsonb)
                 FROM (SELECT wk.w,
                              (SELECT coalesce(sum(f.amount), 0) FROM public.cost_fact f WHERE f.org_id = p_org_id AND f.superseded_by IS NULL
                                 AND f.currency = v_cur AND f.cost_date BETWEEN greatest(p_from, wk.w) AND least(p_to, wk.w + 6)) AS spend
                       FROM (SELECT DISTINCT date_trunc('week', g.day)::date AS w
                             FROM generate_series(p_from, p_to, interval '1 day') g(day)) wk) w),
      'monthly', (SELECT coalesce(jsonb_agg(jsonb_build_object('month', m.m, 'spend', m.spend) ORDER BY m.m), '[]'::jsonb)
                  FROM (SELECT date_trunc('month', f.cost_date)::date AS m, sum(f.amount) AS spend
                        FROM public.cost_fact f
                        WHERE f.org_id = p_org_id AND f.superseded_by IS NULL AND f.currency = v_cur
                          AND f.cost_date BETWEEN (date_trunc('month', p_to) - interval '11 months')::date AND p_to
                        GROUP BY 1) m),
      'run_rate', v_runrate),
    'breakdowns', v_breakdowns,
    'tokens', (SELECT jsonb_build_object('input', coalesce(sum(u.input_tokens), 0), 'output', coalesce(sum(u.output_tokens), 0),
                 'cache_read', coalesce(sum(u.cache_read_tokens), 0),
                 'cache_write_5m', coalesce(sum(u.cache_write_5m_tokens), 0), 'cache_write_1h', coalesce(sum(u.cache_write_1h_tokens), 0),
                 'cache_write', coalesce(sum(coalesce(u.cache_write_tokens, coalesce(u.cache_write_5m_tokens, 0) + coalesce(u.cache_write_1h_tokens, 0))), 0),
                 'requests', coalesce(sum(u.requests), 0))
               FROM public.usage_fact u WHERE u.org_id = p_org_id AND u.superseded_by IS NULL AND u.usage_date BETWEEN p_from AND p_to),
    'models', (SELECT coalesce(jsonb_agg(jsonb_build_object('model', x.m,
                 'label', coalesce((SELECT md.display_name FROM public.provider_model pm JOIN public.model md ON md.id = pm.model_id
                                    WHERE pm.provider_model_id = x.m LIMIT 1), x.m),
                 'spend', x.spend, 'list_spend', x.list_spend, 'spend_with_list', x.spend_listed,
                 -- Reported ÷ list, on the rows that report both.
                 'effective_rate', CASE WHEN x.list_spend > 0 THEN round(x.spend_listed / x.list_spend, 6) END,
                 'input', t.input, 'output', t.output, 'cache_read', t.cache_read, 'cache_write', t.cache_write,
                 'cache_read_share', CASE WHEN t.input + t.cache_read + t.cache_write > 0 THEN round(t.cache_read::numeric / (t.input + t.cache_read + t.cache_write), 6) END,
                 'output_share', CASE WHEN t.input + t.output + t.cache_read + t.cache_write > 0
                                      THEN round(t.output::numeric / (t.input + t.output + t.cache_read + t.cache_write), 6) END)
                 ORDER BY x.spend DESC, x.m), '[]'::jsonb)
               FROM (SELECT f.provider_model_id AS m, sum(f.amount) AS spend,
                            sum(f.list_amount) FILTER (WHERE f.list_amount IS NOT NULL) AS list_spend,
                            sum(f.amount) FILTER (WHERE f.list_amount IS NOT NULL) AS spend_listed
                     FROM public.cost_fact f
                     WHERE f.org_id = p_org_id AND f.superseded_by IS NULL AND f.is_usage AND f.currency = v_cur
                       AND f.cost_date BETWEEN p_from AND p_to AND f.provider_model_id IS NOT NULL
                     GROUP BY f.provider_model_id) x
               LEFT JOIN LATERAL (
                 SELECT coalesce(sum(u.input_tokens), 0) AS input, coalesce(sum(u.output_tokens), 0) AS output,
                        coalesce(sum(u.cache_read_tokens), 0) AS cache_read,
                        coalesce(sum(coalesce(u.cache_write_tokens, coalesce(u.cache_write_5m_tokens, 0) + coalesce(u.cache_write_1h_tokens, 0))), 0) AS cache_write
                 FROM public.usage_fact u
                 WHERE u.org_id = p_org_id AND u.superseded_by IS NULL AND u.usage_date BETWEEN p_from AND p_to AND u.provider_model_id = x.m) t ON true),
    'coverage', jsonb_build_object(
      'reported_usage', v_usage,
      'not_allocated', v_cov.not_allocated,
      'cells_not_allocated', v_cov.cells_not_allocated,
      'application', jsonb_build_object('attributed', v_cov.app, 'share', CASE WHEN v_usage > 0 THEN round(v_cov.app / v_usage, 6) END),
      'person', jsonb_build_object('attributed', v_cov.person, 'share', CASE WHEN v_usage > 0 THEN round(v_cov.person / v_usage, 6) END),
      'overall', jsonb_build_object('attributed', v_cov.overall, 'share', CASE WHEN v_usage > 0 THEN round(v_cov.overall / v_usage, 6) END),
      'unattributed_keys', v_unattr_keys,
      'unattributed_workspaces', v_unattr_ws),
    'pricing', jsonb_build_object(
      'reported_basis', (SELECT coalesce(jsonb_agg(jsonb_build_object('basis', b.basis, 'spend', b.spend) ORDER BY b.spend DESC), '[]'::jsonb)
                         FROM (SELECT coalesce(f.reported_basis, 'unknown') AS basis, sum(f.amount) AS spend FROM public.cost_fact f
                               WHERE f.org_id = p_org_id AND f.superseded_by IS NULL AND f.currency = v_cur AND f.cost_date BETWEEN p_from AND p_to
                               GROUP BY 1) b),
      'models', (SELECT coalesce(jsonb_agg(jsonb_build_object('model', x.m, 'priced', x.priced) ORDER BY x.m), '[]'::jsonb)
                 FROM (SELECT DISTINCT u.provider_model_id AS m,
                              EXISTS (SELECT 1 FROM public.provider_model pm JOIN public.price_entry pe ON pe.model_id = pm.model_id
                                      WHERE pm.provider = u.provider AND pm.provider_model_id = u.provider_model_id
                                        AND pe.effective && daterange(p_from, p_to + 1)) AS priced
                       FROM public.usage_fact u
                       WHERE u.org_id = p_org_id AND u.superseded_by IS NULL AND u.usage_date BETWEEN p_from AND p_to
                         AND u.provider_model_id IS NOT NULL) x)),
    'reconciliation', v_recon,
    'months_without_invoice', v_no_invoice,
    'freshness', jsonb_build_object('connectors', v_connectors, 'other_currencies', v_other_cur, 'gaps', v_gaps),
    'next_steps', v_steps);
END $$;

REVOKE ALL ON FUNCTION public.finops_cells(text, date, date, text), public.finops_targets(text, date, date, text, text),
  public.finops_key_label(text, uuid), public.finops_scope_label(text, uuid),
  public.finops_key_bound_from(text, uuid), public.finops_scope_bound_from(text, uuid) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.finops_report(text, date, date) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.finops_report(text, date, date) TO authenticated, service_role;
