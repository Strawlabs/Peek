-- Phase 1 W4.4: the AI FinOps report. See 20270109000000_finops_report.sql.
-- Coverage per dimension and overall (the union by cell, v3.2.1 T10) on cells
-- attributed in both dimensions; an allocation that no longer matches its
-- cell is not counted; the next-step rules; breakdowns that add up; access.
BEGIN ISOLATION LEVEL REPEATABLE READ;
CREATE EXTENSION IF NOT EXISTS pgtap WITH SCHEMA extensions;

SELECT plan(30);

-- ---------------------------------------------------------------------------
-- Fixture. November 2026, workspace W:
--   K1 $4.00  bound exclusively to App A and to person P (both dimensions)
--   K2 $1.50  shared by App A and App B (nothing direct)
--   no key $0.75 (workspace W, unbound)
-- allocated by one run; then K3 $2.00 arrives (not allocated yet).
-- ---------------------------------------------------------------------------
INSERT INTO auth.users (id, email, raw_user_meta_data) VALUES
  ('f1f1f1f1-0000-0000-0000-000000000001', 'owner@fr.test', '{}'),
  ('f1f1f1f1-0000-0000-0000-000000000002', 'viewer@fr.test', '{}'),
  ('f1f1f1f1-0000-0000-0000-000000000003', 'outsider@fr.test', '{}');
INSERT INTO public.organizations (id, name) VALUES ('org_fr', 'Report Org');
INSERT INTO public.org_members (org_id, user_id, role) VALUES
  ('org_fr', 'f1f1f1f1-0000-0000-0000-000000000001', 'owner'),
  ('org_fr', 'f1f1f1f1-0000-0000-0000-000000000002', 'viewer');
INSERT INTO public.person (org_id, id, email, display_name) VALUES
  ('org_fr', 'f2f2f2f2-0000-0000-0000-000000000001', 'p@fr.test', 'Pat');

CREATE FUNCTION pg_temp.cost(day text, k text, amount text, list text DEFAULT NULL) RETURNS jsonb LANGUAGE sql AS $$
  SELECT jsonb_strip_nulls(jsonb_build_object('usage_date', day, 'model', 'claude-test-model', 'product', 'messages_api', 'workspace_id', 'wrkspc_W',
    'api_key_id', k, 'service_tier', 'standard', 'cost_type', 'tokens', 'amount', amount, 'list_amount', list, 'currency', 'USD',
    'mapping_version', 3, 'dedupe_key', day || coalesce(k, 'nokey')));
$$;
CREATE FUNCTION pg_temp.load(sha text, costs jsonb) RETURNS boolean LANGUAGE sql AS $$
  SELECT public.connector_ingest('org_fr', (SELECT id FROM public.connector WHERE org_id = 'org_fr'), jsonb_build_object(
    'manifest', jsonb_build_object('sha256', sha, 'period_start', '2026-11-01', 'period_end', '2026-11-30'),
    'family', 'anthropic_console', 'runs', '[]'::jsonb, 'usage', '[]'::jsonb, 'costs', costs)) IS NOT NULL;
$$;
CREATE FUNCTION pg_temp.report() RETURNS jsonb LANGUAGE sql AS $$
  SELECT public.finops_report('org_fr', '2026-11-01', '2026-11-30');
$$;
CREATE FUNCTION pg_temp.step(r jsonb, rule text) RETURNS jsonb LANGUAGE sql AS $$
  SELECT e FROM jsonb_array_elements(r -> 'next_steps') e WHERE e ->> 'rule' = rule;
$$;

SELECT set_config('request.jwt.claims', json_build_object('sub', 'f1f1f1f1-0000-0000-0000-000000000001', 'role', 'authenticated')::text, true);
SET LOCAL ROLE authenticated;
SELECT public.connector_register('org_fr', 'anthropic', 'anthropic_console', 'Console', 'api_key', 'sk-ant-admin01-…f1f1',
  repeat('f', 64), 'org_FR', '[{"adapter":"analytics_usage","status":"ok"},{"adapter":"analytics_cost","status":"ok"}]') AS conn \gset
SELECT pg_temp.load(repeat('1', 64), jsonb_build_array(
  pg_temp.cost('2026-11-10', 'apikey_K1', '4.00', '5.00'), pg_temp.cost('2026-11-10', 'apikey_K2', '1.50', '1.50'),
  pg_temp.cost('2026-11-10', NULL, '0.75'))) AS loaded \gset
SELECT public.application_create('org_fr', 'App A') AS app_a \gset
SELECT public.application_create('org_fr', 'App B') AS app_b \gset
RESET ROLE;

SELECT id AS k1 FROM public.principal WHERE org_id = 'org_fr' AND external_subject = 'apikey_K1' \gset
SELECT id AS k2 FROM public.principal WHERE org_id = 'org_fr' AND external_subject = 'apikey_K2' \gset
INSERT INTO public.principal_binding (org_id, subject_type, subject_id, target_type, target_id, mode, state, valid_days, attested_by, attested_on)
VALUES ('org_fr', 'principal', :'k1', 'application', :'app_a', 'exclusive', 'active', daterange('2026-11-01', '2026-12-01'), 'f1f1f1f1-0000-0000-0000-000000000001', '2026-11-01'),
       ('org_fr', 'principal', :'k1', 'person', 'f2f2f2f2-0000-0000-0000-000000000001', 'exclusive', 'active', daterange('2026-11-01', '2026-12-01'), 'f1f1f1f1-0000-0000-0000-000000000001', '2026-11-01'),
       ('org_fr', 'principal', :'k2', 'application', :'app_a', 'shared', 'active', daterange('2026-11-01', NULL), 'f1f1f1f1-0000-0000-0000-000000000001', '2026-11-01'),
       ('org_fr', 'principal', :'k2', 'application', :'app_b', 'shared', 'active', daterange('2026-11-01', NULL), 'f1f1f1f1-0000-0000-0000-000000000001', '2026-11-01');

-- One allocation run, as the engine would write it (Phase 1: direct or Unattributed).
SELECT public.alloc_run_begin('org_fr', '2026-11-01', '2026-11-30', ARRAY['application', 'person'], 'alloc-v1.0') AS run \gset
SELECT public.prepare_scope_day_coverage('org_fr', :'run', '2026-11-01', '2026-11-30', 'application') IS NOT NULL AS c1 \gset
SELECT public.prepare_scope_day_coverage('org_fr', :'run', '2026-11-01', '2026-11-30', 'person') IS NOT NULL AS c2 \gset
SELECT public.alloc_rows_insert('org_fr', :'run', (
  SELECT jsonb_agg(jsonb_build_object('cell_key', e.cell_key, 'dimension', e.dimension,
    'target_type', CASE WHEN e.target_id IS NULL THEN 'unattributed' ELSE e.dimension END, 'target_id', e.target_id,
    'method', CASE WHEN e.target_id IS NULL THEN 'unattributed' ELSE 'direct_1to1' END, 'binding_id', e.binding_id,
    'amount', e.cost_usage, 'unrounded_amount', e.cost_usage, 'confidence', CASE WHEN e.target_id IS NULL THEN 'low' ELSE 'high' END,
    'reason', CASE WHEN e.target_id IS NULL THEN 'no eligible binding' END))
  FROM public.alloc_cell_eligibility('org_fr', :'run') e)) AS rows_in \gset
SELECT public.alloc_run_commit('org_fr', :'run') AS epoch \gset

-- K3 arrives after the run.
SET LOCAL ROLE authenticated;
SELECT pg_temp.load(repeat('2', 64), jsonb_build_array(pg_temp.cost('2026-11-12', 'apikey_K3', '2.00'))) AS loaded2 \gset
CREATE TEMP TABLE r1 ON COMMIT DROP AS SELECT pg_temp.report() AS r;
RESET ROLE;

-- ---------------------------------------------------------------------------
-- 1. Summary and coverage
-- ---------------------------------------------------------------------------
SELECT is((SELECT (r #>> '{summary,reported_spend}')::numeric FROM r1), 8.25, 'reported spend: every current cost fact of the period');
SELECT is((SELECT (r #>> '{coverage,application,attributed}')::numeric FROM r1), 4.00, 'application coverage: K1');
SELECT is((SELECT (r #>> '{coverage,person,attributed}')::numeric FROM r1), 4.00, 'person coverage: K1 again, its own view');
SELECT is((SELECT (r #>> '{coverage,overall,attributed}')::numeric FROM r1), 4.00, 'overall is the union by cell, not the sum (8.00)');
SELECT ok((SELECT (r #>> '{coverage,overall,share}')::numeric <= 1
              AND (r #>> '{coverage,application,share}')::numeric + (r #>> '{coverage,person,share}')::numeric
                  > (r #>> '{coverage,overall,share}')::numeric FROM r1),
  'the two dimensions would add up to more than the overall; the overall stays within 100%');
SELECT is((SELECT (r #>> '{summary,explained}')::numeric FROM r1), 4.00, 'explained spend is the overall coverage');
SELECT is((SELECT (r #>> '{summary,unexplained}')::numeric FROM r1), 4.25, 'unexplained: everything else');
SELECT is((SELECT (r #>> '{coverage,not_allocated}')::numeric FROM r1), 2.00, 'K3 is not allocated yet and is not explained');
SELECT is((SELECT r ->> 'alloc_epoch' FROM r1), :'epoch', 'the report names the latest committed epoch');

-- ---------------------------------------------------------------------------
-- 2. Breakdowns, models, trend
-- ---------------------------------------------------------------------------
SELECT is((SELECT sum((e ->> 'spend')::numeric) FROM r1, jsonb_array_elements(r #> '{breakdowns,api_key}') e), 8.25,
  'the API key breakdown adds up to reported spend, no-key spend included');
SELECT is((SELECT e ->> 'label' FROM r1, jsonb_array_elements(r #> '{breakdowns,api_key}') e WHERE e ->> 'key' IS NULL), 'No key reported',
  'spend with no key is labelled as such');
SELECT is((SELECT jsonb_agg(e ->> 'label' ORDER BY e ->> 'label') FROM r1, jsonb_array_elements(r #> '{breakdowns,application}') e),
  '["App A", "Unattributed"]'::jsonb, 'the application view: App A and Unattributed');
SELECT is((SELECT sum((e ->> 'spend')::numeric) FROM r1, jsonb_array_elements(r #> '{breakdowns,application}') e), 6.25,
  'and it adds up to the allocated cells (K3 is not allocated)');
SELECT is((SELECT (e ->> 'effective_rate')::numeric FROM r1, jsonb_array_elements(r -> 'models') e), 0.846154,
  'effective rate vs list: 5.50 reported on 6.50 list, only the rows that report a list amount');
SELECT is((SELECT jsonb_array_length(r #> '{trends,daily}') FROM r1), 30, 'one daily point per day of the period');
SELECT ok((SELECT r #> '{trends,run_rate}' = 'null'::jsonb FROM r1), 'no run-rate for a month that has ended');
SELECT is((SELECT sum((e ->> 'spend')::numeric) FROM r1, jsonb_array_elements(r #> '{trends,weekly}') e), 8.25,
  'weekly totals count only the period''s days and add up to reported spend');

-- ---------------------------------------------------------------------------
-- 3. Next steps
-- ---------------------------------------------------------------------------
SELECT is((SELECT jsonb_agg(e ->> 'label' ORDER BY e ->> 'label') FROM r1, jsonb_array_elements(pg_temp.step(r, 'bind_unbound') -> 'items') e),
  '["apikey_K3", "wrkspc_W"]'::jsonb, 'bind: the unbound key over 2% and the unbound workspace (no name: its id) of the no-key spend; not K2, which is bound (shared)');
SELECT is((SELECT (pg_temp.step(r, 'bind_unbound') ->> 'explained_after')::numeric FROM r1), round(6.75 / 8.25, 6),
  'with the explained share after binding them');
SELECT is((SELECT pg_temp.step(r, 'split_shared_key') #>> '{items,0,applications}' FROM r1), '2', 'split: K2 is shared by two applications');
SELECT is((SELECT (pg_temp.step(r, 'upload_invoice') ->> 'amount')::numeric FROM r1), 8.25, 'a closed month with no invoice');
SELECT ok((SELECT pg_temp.step(r, 'claude_code_telemetry') IS NULL AND pg_temp.step(r, 'add_contract_terms') IS NULL FROM r1),
  'no Claude Code usage, and not an Enterprise org: those rules stay quiet');
SELECT is((SELECT r #>> '{next_steps,-1,rule}' FROM r1), 'agent_keys', 'the standing agent-key advice comes last');

-- An invoice for November removes the upload step and shows in the reconciliation status.
SET LOCAL ROLE authenticated;
SELECT public.pilot_ingest('org_fr', jsonb_build_object(
  'manifest', jsonb_build_object('source_kind', 'generic_invoice_csv', 'schema_version', 'generic_invoice.v1', 'file_name', 'nov.csv',
    'sha256', repeat('3', 64), 'byte_size', 100, 'row_count', 1),
  'invoices', jsonb_build_array(jsonb_build_object('invoice_issuer', 'Anthropic', 'account_external_id', 'org_FR', 'invoice_number', 'FR-11',
    'issued_on', '2026-11-30', 'billing_period_start', '2026-11-01', 'billing_period_end', '2026-11-30', 'currency', 'USD', 'total', '8.25',
    'lines', jsonb_build_array(jsonb_build_object('line_number', 1, 'description', 'API usage', 'charge_category', 'Usage',
      'charge_type', 'usage', 'charge_frequency', 'usage_based', 'billed_cost', '8.25')))))) ->> 'status' AS inv \gset
CREATE TEMP TABLE r2 ON COMMIT DROP AS SELECT pg_temp.report() AS r;
RESET ROLE;
SELECT ok((SELECT pg_temp.step(r, 'upload_invoice') IS NULL AND jsonb_array_length(r -> 'reconciliation') = 1
                  AND r #>> '{reconciliation,0,invoice_number}' = 'FR-11' FROM r2),
  'with the invoice in, no upload step; the invoice is listed with its status');

-- ---------------------------------------------------------------------------
-- 4. A revised cell is not explained until it is allocated again
-- ---------------------------------------------------------------------------
SET LOCAL ROLE authenticated;
SELECT pg_temp.load(repeat('4', 64), jsonb_build_array(pg_temp.cost('2026-11-10', 'apikey_K1', '4.40', '5.00'))) AS loaded3 \gset
SELECT is((SELECT (r #>> '{coverage,overall,attributed}')::numeric FROM (SELECT pg_temp.report() AS r) x), 0::numeric,
  'K1 was revised to 4.40: its 4.00 allocation is stale, so nothing is explained');

-- ---------------------------------------------------------------------------
-- 5. The month in progress: run-rate and a like-for-like comparison
-- ---------------------------------------------------------------------------
SELECT date_trunc('month', current_date)::date AS m0, (date_trunc('month', current_date) + interval '1 month - 1 day')::date AS m1 \gset
SET LOCAL ROLE authenticated;
SELECT pg_temp.load(repeat('5', 64), jsonb_build_array(pg_temp.cost(:'m0', 'apikey_K9', '3.00'))) AS loaded4 \gset
CREATE TEMP TABLE r3 ON COMMIT DROP AS SELECT public.finops_report('org_fr', :'m0', :'m1') AS r;
RESET ROLE;
SELECT is((SELECT (r #>> '{trends,run_rate,projected}')::numeric FROM r3), round(3.00 * (:'m1'::date - :'m0'::date + 1), 2),
  'run-rate: one day of data ($3.00) scaled to the month, labelled a projection');
SELECT is((SELECT (r #>> '{period,previous_to}')::date - (r #>> '{period,previous_from}')::date FROM r3), 0,
  'the comparison covers as many days as there is data, not the whole previous month');

-- ---------------------------------------------------------------------------
-- 6. Access and input
-- ---------------------------------------------------------------------------
SELECT set_config('request.jwt.claims', json_build_object('sub', 'f1f1f1f1-0000-0000-0000-000000000002', 'role', 'authenticated')::text, true);
SELECT ok((pg_temp.report() ->> 'version') = 'finops-v1', 'a viewer reads the report');
SELECT throws_ok($$SELECT public.finops_report('org_fr', '2026-11-30', '2026-11-01')$$, '22023', NULL, 'a period that ends before it starts is refused');
SELECT set_config('request.jwt.claims', json_build_object('sub', 'f1f1f1f1-0000-0000-0000-000000000003', 'role', 'authenticated')::text, true);
SELECT throws_ok($$SELECT public.finops_report('org_fr', '2026-11-01', '2026-11-30')$$, '42501', NULL, 'an outsider cannot');
RESET ROLE;

SELECT * FROM finish();
ROLLBACK;
