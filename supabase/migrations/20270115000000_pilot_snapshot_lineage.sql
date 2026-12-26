-- Migration: pilot report lineage stays within pilot reports
--
-- Since W4.5, FinOps snapshots share report_snapshot (kind = 'finops').
-- build_pilot_report chose supersedes_id from the newest snapshot of the
-- period of either kind, so a pilot report built after a FinOps snapshot of
-- the same period claimed to supersede it. Only the kind filter changes; the
-- function body is otherwise the one in 20261215000000_s3_file_pilot.sql.
-- (The UI readers were fixed in the same change: OverviewScreen,
-- PilotReportScreen and useSetupProgress now read kind = 'pilot' only.)

CREATE OR REPLACE FUNCTION public.build_pilot_report(
  p_org_id       text,
  p_period_start date,
  p_period_end   date,
  p_run_id       uuid,
  p_unit_name    text    DEFAULT NULL,
  p_unit_count   numeric DEFAULT NULL,
  p_unit_team    text    DEFAULT NULL)
RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_currency     text;
  v_n_currency   integer;
  v_calc_version text;
  v_invoice_total numeric;
  v_billed       numeric;
  v_effective    numeric;
  v_unassigned   numeric;
  v_uncovered    integer;
  v_covered_cost numeric;
  v_marginal     numeric;
  v_full         numeric;
  v_ident_total  integer;
  v_ident_matched integer;
  v_report       jsonb;
  v_prev         uuid;
  v_id           uuid;
BEGIN
  IF NOT public.has_org_role(p_org_id, ARRAY['owner', 'admin']) THEN
    RAISE EXCEPTION 'only an owner or admin can build reports' USING ERRCODE = '42501';
  END IF;

  CREATE TEMP TABLE IF NOT EXISTS pg_temp.pilot_scope (charge_id uuid PRIMARY KEY) ON COMMIT DROP;
  TRUNCATE pg_temp.pilot_scope;
  INSERT INTO pg_temp.pilot_scope
  SELECT c.id FROM public.charge c
  JOIN public.invoice i ON i.org_id = c.org_id AND i.id = c.invoice_id
  WHERE c.org_id = p_org_id AND i.billing_period_start BETWEEN p_period_start AND p_period_end;

  SELECT count(DISTINCT currency), min(currency), coalesce(sum(total), 0)
    INTO v_n_currency, v_currency, v_invoice_total
  FROM public.invoice
  WHERE org_id = p_org_id AND billing_period_start BETWEEN p_period_start AND p_period_end;
  IF v_n_currency = 0 THEN
    RAISE EXCEPTION 'no invoices in % to %', p_period_start, p_period_end USING ERRCODE = 'P0002';
  ELSIF v_n_currency > 1 THEN
    RAISE EXCEPTION 'invoices in this period use % currencies; S3 has no FX', v_n_currency USING ERRCODE = '22023';
  END IF;

  SELECT min(calc_version) INTO v_calc_version FROM public.cost_assignment WHERE org_id = p_org_id AND run_id = p_run_id;
  IF v_calc_version IS NULL THEN
    RAISE EXCEPTION 'assignment run % not found', p_run_id USING ERRCODE = 'P0002';
  END IF;
  SELECT count(*) INTO v_uncovered FROM pg_temp.pilot_scope s
  WHERE NOT EXISTS (SELECT 1 FROM public.cost_assignment a
                    WHERE a.org_id = p_org_id AND a.run_id = p_run_id AND a.charge_id = s.charge_id);
  IF v_uncovered > 0 THEN
    RAISE EXCEPTION '% charges in the period are not covered by run %; run assignment again', v_uncovered, p_run_id
      USING ERRCODE = '22023';
  END IF;

  SELECT coalesce(sum(c.billed_cost), 0), coalesce(sum(c.effective_cost), 0)
    INTO v_billed, v_effective
  FROM public.charge c JOIN pg_temp.pilot_scope s ON s.charge_id = c.id WHERE c.org_id = p_org_id;

  SELECT coalesce(sum(a.assigned_cost), 0) INTO v_unassigned
  FROM public.cost_assignment a JOIN pg_temp.pilot_scope s ON s.charge_id = a.charge_id
  WHERE a.org_id = p_org_id AND a.run_id = p_run_id AND a.method = 'unassigned';

  -- Coverage: spend on (vendor, tool) pairs that have usage data in the period.
  SELECT coalesce(sum(c.effective_cost), 0) INTO v_covered_cost
  FROM public.charge c JOIN pg_temp.pilot_scope s ON s.charge_id = c.id
  WHERE c.org_id = p_org_id AND c.tool IS NOT NULL
    AND EXISTS (SELECT 1 FROM public.consumption co
                WHERE co.org_id = p_org_id AND co.superseded_by IS NULL
                  AND co.vendor_party_id = c.invoice_issuer_party_id AND co.tool = c.tool
                  AND co.usage_date BETWEEN p_period_start AND p_period_end);

  SELECT count(DISTINCT co.identity_id), count(DISTINCT co.identity_id) FILTER (WHERE idn.person_id IS NOT NULL)
    INTO v_ident_total, v_ident_matched
  FROM public.consumption co
  JOIN public.identity idn ON idn.org_id = co.org_id AND idn.id = co.identity_id
  WHERE co.org_id = p_org_id AND co.superseded_by IS NULL
    AND co.usage_date BETWEEN p_period_start AND p_period_end
    AND idn.kind = 'user'; -- API keys and service accounts are not people

  -- Unit metric: marginal = usage-based charges; fully loaded = everything
  -- (seats, usage, tax, credits). Team scope uses that team's assignments.
  IF p_unit_team IS NULL THEN
    SELECT coalesce(sum(c.effective_cost) FILTER (WHERE c.charge_category = 'Usage'), 0), coalesce(sum(c.effective_cost), 0)
      INTO v_marginal, v_full
    FROM public.charge c JOIN pg_temp.pilot_scope s ON s.charge_id = c.id WHERE c.org_id = p_org_id;
  ELSE
    SELECT coalesce(sum(a.assigned_cost) FILTER (WHERE c.charge_category = 'Usage'), 0), coalesce(sum(a.assigned_cost), 0)
      INTO v_marginal, v_full
    FROM public.cost_assignment a
    JOIN public.charge c ON c.org_id = a.org_id AND c.id = a.charge_id
    JOIN pg_temp.pilot_scope s ON s.charge_id = a.charge_id
    WHERE a.org_id = p_org_id AND a.run_id = p_run_id AND a.team = p_unit_team;
  END IF;

  v_report := jsonb_build_object(
    'schema', 'peek.pilot_report.v1',
    'period', jsonb_build_object('start', p_period_start, 'end', p_period_end),
    'run_id', p_run_id,
    'calc_version', v_calc_version,
    'currency', v_currency,
    'totals', jsonb_build_object(
      'invoice_total', v_invoice_total,
      'billed_cost', v_billed,
      'effective_cost', v_effective,
      'reconciled_to_invoices', v_invoice_total = v_billed),
    'invoices', (
      SELECT coalesce(jsonb_agg(jsonb_build_object(
               'vendor', p.name, 'invoice_number', i.invoice_number, 'total', i.total,
               'charges_sum', (SELECT coalesce(sum(c.billed_cost), 0) FROM public.charge c
                               WHERE c.org_id = i.org_id AND c.invoice_id = i.id))
             ORDER BY p.name, i.invoice_number), '[]'::jsonb)
      FROM public.invoice i JOIN public.party p ON p.org_id = i.org_id AND p.id = i.invoice_issuer_party_id
      WHERE i.org_id = p_org_id AND i.billing_period_start BETWEEN p_period_start AND p_period_end),
    'by_vendor', (
      SELECT coalesce(jsonb_agg(jsonb_build_object('vendor', x.name, 'cost', x.cost) ORDER BY x.cost DESC, x.name), '[]'::jsonb)
      FROM (SELECT p.name, sum(c.effective_cost) AS cost
            FROM public.charge c JOIN pg_temp.pilot_scope s ON s.charge_id = c.id
            JOIN public.party p ON p.org_id = c.org_id AND p.id = c.invoice_issuer_party_id
            WHERE c.org_id = p_org_id GROUP BY p.name) x),
    'by_model_maker', (
      SELECT coalesce(jsonb_agg(jsonb_build_object('publisher', x.name, 'cost', x.cost) ORDER BY x.cost DESC, x.name), '[]'::jsonb)
      FROM (SELECT coalesce(p.name, 'Not stated') AS name, sum(c.effective_cost) AS cost
            FROM public.charge c JOIN pg_temp.pilot_scope s ON s.charge_id = c.id
            LEFT JOIN public.party p ON p.org_id = c.org_id AND p.id = c.publisher_party_id
            WHERE c.org_id = p_org_id GROUP BY 1) x),
    'by_tool', (
      SELECT coalesce(jsonb_agg(jsonb_build_object('tool', x.tool, 'cost', x.cost) ORDER BY x.cost DESC, x.tool), '[]'::jsonb)
      FROM (SELECT coalesce(c.tool, 'unspecified') AS tool, sum(c.effective_cost) AS cost
            FROM public.charge c JOIN pg_temp.pilot_scope s ON s.charge_id = c.id
            WHERE c.org_id = p_org_id GROUP BY 1) x),
    'by_team', (
      SELECT coalesce(jsonb_agg(jsonb_build_object('team', x.team, 'cost', x.cost) ORDER BY x.cost DESC, x.team), '[]'::jsonb)
      FROM (SELECT CASE WHEN a.method = 'unassigned' THEN 'Unassigned' ELSE coalesce(a.team, 'No team') END AS team,
                   sum(a.assigned_cost) AS cost
            FROM public.cost_assignment a JOIN pg_temp.pilot_scope s ON s.charge_id = a.charge_id
            WHERE a.org_id = p_org_id AND a.run_id = p_run_id GROUP BY 1) x),
    'by_team_and_tool', (
      SELECT coalesce(jsonb_agg(jsonb_build_object('team', x.team, 'tool', x.tool, 'cost', x.cost)
                                ORDER BY x.team, x.tool), '[]'::jsonb)
      FROM (SELECT CASE WHEN a.method = 'unassigned' THEN 'Unassigned' ELSE coalesce(a.team, 'No team') END AS team,
                   coalesce(c.tool, 'unspecified') AS tool, sum(a.assigned_cost) AS cost
            FROM public.cost_assignment a JOIN pg_temp.pilot_scope s ON s.charge_id = a.charge_id
            JOIN public.charge c ON c.org_id = a.org_id AND c.id = a.charge_id
            WHERE a.org_id = p_org_id AND a.run_id = p_run_id GROUP BY 1, 2) x),
    'by_method', (
      SELECT coalesce(jsonb_agg(jsonb_build_object('method', x.method, 'cost', x.cost) ORDER BY x.method), '[]'::jsonb)
      FROM (SELECT a.method, sum(a.assigned_cost) AS cost
            FROM public.cost_assignment a JOIN pg_temp.pilot_scope s ON s.charge_id = a.charge_id
            WHERE a.org_id = p_org_id AND a.run_id = p_run_id GROUP BY 1) x),
    'idle_seats', (
      SELECT coalesce(jsonb_agg(jsonb_build_object(
               'tool', x.tool, 'plan', x.plan_name, 'email', x.email, 'team', x.team,
               'seat_type', x.seat_type, 'seat_rate', x.rate, 'status', x.status)
             ORDER BY x.status, x.tool, x.email), '[]'::jsonb)
      FROM (
        SELECT o.tool, o.plan_name, p.email, p.team, e.seat_type,
               (SELECT pc.rate FROM public.price_component pc
                WHERE pc.org_id = o.org_id AND pc.offering_id = o.id AND pc.type = 'seat_fee'
                ORDER BY pc.effective_from DESC LIMIT 1) AS rate,
               CASE WHEN EXISTS (SELECT 1 FROM public.consumption co
                                 WHERE co.org_id = o.org_id AND co.tool = o.tool AND co.superseded_by IS NULL
                                   AND co.vendor_party_id = ba.invoice_issuer_party_id
                                   AND co.usage_date BETWEEN p_period_start AND p_period_end)
                    THEN 'idle' ELSE 'no_usage_data' END AS status
        FROM public.entitlement e
        JOIN public.offering o ON o.org_id = e.org_id AND o.id = e.offering_id
        JOIN public.contract k ON k.org_id = o.org_id AND k.id = o.contract_id
        JOIN public.billing_account ba ON ba.org_id = k.org_id AND ba.id = k.billing_account_id
        JOIN public.person p ON p.org_id = e.org_id AND p.id = e.person_id
        WHERE e.org_id = p_org_id
          AND e.effective_from <= p_period_end AND (e.effective_to IS NULL OR e.effective_to >= p_period_start)
          -- A row with a NULL measure is "used, amount unknown"; only explicit zeros or no rows count as idle.
          AND NOT EXISTS (
            SELECT 1 FROM public.consumption co
            JOIN public.identity idn ON idn.org_id = co.org_id AND idn.id = co.identity_id
            WHERE co.org_id = p_org_id AND idn.person_id = p.id AND co.tool = o.tool
              AND co.superseded_by IS NULL AND co.usage_date BETWEEN p_period_start AND p_period_end
              AND (co.consumed_quantity IS NULL OR co.consumed_quantity > 0))
      ) x),
    'unassigned', jsonb_build_object(
      'cost', v_unassigned,
      'share', CASE WHEN v_effective <> 0 THEN round(v_unassigned / v_effective, 4) END),
    'coverage', jsonb_build_object(
      'spend_with_usage_data', v_covered_cost,
      'spend_with_usage_data_share', CASE WHEN v_effective <> 0 THEN round(v_covered_cost / v_effective, 4) END,
      'identities_seen', v_ident_total,
      'identities_matched', v_ident_matched,
      'identity_match_share', CASE WHEN v_ident_total > 0 THEN round(v_ident_matched::numeric / v_ident_total, 4) END,
      'unmatched_identities', (
        SELECT coalesce(jsonb_agg(jsonb_build_object('vendor', u.vendor, 'subject', u.external_subject)
                                  ORDER BY u.vendor, u.external_subject), '[]'::jsonb)
        FROM public.unmatched_identity u
        WHERE u.org_id = p_org_id AND EXISTS (
          SELECT 1 FROM public.consumption co WHERE co.org_id = p_org_id AND co.identity_id = u.identity_id
            AND co.superseded_by IS NULL AND co.usage_date BETWEEN p_period_start AND p_period_end))),
    'unit_metric', CASE WHEN p_unit_name IS NULL OR coalesce(p_unit_count, 0) <= 0 THEN NULL ELSE jsonb_build_object(
      'unit', p_unit_name, 'count', p_unit_count, 'scope', coalesce(p_unit_team, 'organization'),
      'marginal_cost', v_marginal, 'fully_loaded_cost', v_full,
      'marginal_per_unit', round(v_marginal / p_unit_count, 4),
      'fully_loaded_per_unit', round(v_full / p_unit_count, 4),
      'definition', 'marginal = usage-based charges; fully loaded = all charges incl. seats, tax and credits') END,
    'gate', jsonb_build_object(
      'reconciled_to_the_cent', v_invoice_total = v_billed,
      'unassigned_share_at_most_20pct', v_effective <> 0 AND v_unassigned / v_effective <= 0.20));

  SELECT id INTO v_prev FROM public.report_snapshot
  WHERE org_id = p_org_id AND kind = 'pilot' AND period_start = p_period_start AND period_end = p_period_end
  ORDER BY created_at DESC, id LIMIT 1;

  INSERT INTO public.report_snapshot (org_id, period_start, period_end, run_id, calc_version, report,
                                      content_hash, supersedes_id)
  VALUES (p_org_id, p_period_start, p_period_end, p_run_id, v_calc_version, v_report,
          encode(extensions.digest(v_report::text, 'sha256'), 'hex'), v_prev)
  RETURNING id INTO v_id;

  PERFORM public.append_audit_event(p_org_id, 'pilot.report_built', 'report_snapshot', v_id::text,
    jsonb_build_object('run_id', p_run_id, 'period_start', p_period_start, 'period_end', p_period_end,
                       'supersedes', v_prev));
  RETURN v_id;
END;
$$;
