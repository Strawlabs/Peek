-- Phase 1 W4.5: FinOps report snapshots (v3.2.1 §3.3) and the emailed link.
-- See 20270110000000_report_snapshots.sql. The core holds no person data and
-- never changes; person lines add up to persons_total and change only
-- through erasure, which leaves the core hash alone; snapshots supersede and
-- pin their epoch; the link goes only to members; who may do what.
BEGIN ISOLATION LEVEL REPEATABLE READ;
CREATE EXTENSION IF NOT EXISTS pgtap WITH SCHEMA extensions;

SELECT plan(29);

-- Fixture: November 2026, K1 $4.00 bound to App A and to person Pat
-- (pat@rs.test); K2 $1.50 and no-key $0.75 unattributed. One allocation run.
-- Invoice RS-11 ($10.00, one usage line) closed with a variance owner.
INSERT INTO auth.users (id, email, raw_user_meta_data) VALUES
  ('e1e1e1e1-0000-0000-0000-000000000001', 'owner@rs.test', '{}'),
  ('e1e1e1e1-0000-0000-0000-000000000002', 'viewer@rs.test', '{}'),
  ('e1e1e1e1-0000-0000-0000-000000000003', 'outsider@rs.test', '{}');
INSERT INTO public.organizations (id, name) VALUES ('org_rs', 'Snapshot Org');
INSERT INTO public.org_members (org_id, user_id, role) VALUES
  ('org_rs', 'e1e1e1e1-0000-0000-0000-000000000001', 'owner'),
  ('org_rs', 'e1e1e1e1-0000-0000-0000-000000000002', 'viewer');
INSERT INTO public.person (org_id, id, email, display_name) VALUES
  ('org_rs', 'e2e2e2e2-0000-0000-0000-000000000001', 'pat@rs.test', 'Pat Example');

CREATE FUNCTION pg_temp.cost(day text, k text, amount text) RETURNS jsonb LANGUAGE sql AS $$
  SELECT jsonb_build_object('usage_date', day, 'model', 'claude-test-model', 'product', 'messages_api', 'workspace_id', 'wrkspc_W',
    'api_key_id', k, 'service_tier', 'standard', 'cost_type', 'tokens', 'amount', amount, 'currency', 'USD',
    'mapping_version', 3, 'dedupe_key', day || coalesce(k, 'nokey'));
$$;
CREATE FUNCTION pg_temp.allocate() RETURNS bigint LANGUAGE plpgsql AS $$
DECLARE v_run uuid;
BEGIN
  v_run := public.alloc_run_begin('org_rs', '2026-11-01', '2026-11-30', ARRAY['application', 'person'], 'alloc-v1.0');
  PERFORM public.prepare_scope_day_coverage('org_rs', v_run, '2026-11-01', '2026-11-30', 'application');
  PERFORM public.prepare_scope_day_coverage('org_rs', v_run, '2026-11-01', '2026-11-30', 'person');
  PERFORM public.alloc_rows_insert('org_rs', v_run, (
    SELECT jsonb_agg(jsonb_build_object('cell_key', e.cell_key, 'dimension', e.dimension,
      'target_type', CASE WHEN e.target_id IS NULL THEN 'unattributed' ELSE e.dimension END, 'target_id', e.target_id,
      'method', CASE WHEN e.target_id IS NULL THEN 'unattributed' ELSE 'direct_1to1' END, 'binding_id', e.binding_id,
      'amount', e.cost_usage, 'unrounded_amount', e.cost_usage, 'confidence', CASE WHEN e.target_id IS NULL THEN 'low' ELSE 'high' END,
      'reason', CASE WHEN e.target_id IS NULL THEN 'no eligible binding' END))
    FROM public.alloc_cell_eligibility('org_rs', v_run) e));
  RETURN public.alloc_run_commit('org_rs', v_run);
END $$;

SELECT set_config('request.jwt.claims', json_build_object('sub', 'e1e1e1e1-0000-0000-0000-000000000001', 'role', 'authenticated')::text, true);
SET LOCAL ROLE authenticated;
SELECT public.connector_register('org_rs', 'anthropic', 'anthropic_console', 'Console', 'api_key', 'sk-ant-admin01-…e1e1',
  repeat('e', 64), 'org_RS', '[{"adapter":"analytics_usage","status":"ok"},{"adapter":"analytics_cost","status":"ok"}]') AS conn \gset
SELECT public.connector_ingest('org_rs', :'conn', jsonb_build_object(
    'manifest', jsonb_build_object('sha256', repeat('6', 64), 'period_start', '2026-11-01', 'period_end', '2026-11-30'),
    'family', 'anthropic_console', 'runs', '[]'::jsonb, 'usage', '[]'::jsonb, 'costs', jsonb_build_array(
      pg_temp.cost('2026-11-10', 'apikey_K1', '4.00'), pg_temp.cost('2026-11-10', 'apikey_K2', '1.50'),
      pg_temp.cost('2026-11-10', NULL, '0.75')))) IS NOT NULL AS loaded \gset
SELECT public.application_create('org_rs', 'App A') AS app_a \gset
SELECT public.pilot_ingest('org_rs', jsonb_build_object(
  'manifest', jsonb_build_object('source_kind', 'generic_invoice_csv', 'schema_version', 'generic_invoice.v1', 'file_name', 'rs.csv',
    'sha256', repeat('7', 64), 'byte_size', 100, 'row_count', 1),
  'invoices', jsonb_build_array(jsonb_build_object('invoice_issuer', 'Anthropic', 'account_external_id', 'org_RS', 'invoice_number', 'RS-11',
    'issued_on', '2026-11-30', 'billing_period_start', '2026-11-01', 'billing_period_end', '2026-11-30', 'currency', 'USD', 'total', '10.00',
    'lines', jsonb_build_array(jsonb_build_object('line_number', 1, 'description', 'API usage', 'charge_category', 'Usage',
      'charge_type', 'usage', 'charge_frequency', 'usage_based', 'billed_cost', '10.00')))))) ->> 'status' AS inv \gset
SELECT id AS inv_id FROM public.invoice WHERE org_id = 'org_rs' AND invoice_number = 'RS-11' \gset
SELECT public.reconcile_propose('org_rs', :'inv_id') ->> 'status' AS proposed \gset
SELECT public.reconcile_close('org_rs', :'inv_id', 'finance@rs.test') ->> 'status' AS closed \gset
RESET ROLE;

SELECT id AS k1 FROM public.principal WHERE org_id = 'org_rs' AND external_subject = 'apikey_K1' \gset
INSERT INTO public.principal_binding (org_id, subject_type, subject_id, target_type, target_id, mode, state, valid_days, attested_by, attested_on)
VALUES ('org_rs', 'principal', :'k1', 'application', :'app_a', 'exclusive', 'active', daterange('2026-11-01', '2026-12-01'), 'e1e1e1e1-0000-0000-0000-000000000001', '2026-11-01'),
       ('org_rs', 'principal', :'k1', 'person', 'e2e2e2e2-0000-0000-0000-000000000001', 'exclusive', 'active', daterange('2026-11-01', '2026-12-01'), 'e1e1e1e1-0000-0000-0000-000000000001', '2026-11-01');
SELECT pg_temp.allocate() AS epoch1 \gset

-- ---------------------------------------------------------------------------
-- 1. Making a snapshot
-- ---------------------------------------------------------------------------
SET LOCAL ROLE authenticated;
SELECT public.finops_snapshot_create('org_rs', '2026-11-01', '2026-11-30') AS snap1 \gset
RESET ROLE;
SELECT is((SELECT (kind, alloc_epoch, currency, persons_total)::text FROM public.report_snapshot WHERE id = :'snap1'),
  format('(finops,%s,USD,4.000000)', :'epoch1'), 'a FinOps snapshot pins its epoch and records persons_total');
SELECT is((SELECT content_hash FROM public.report_snapshot WHERE id = :'snap1'),
  (SELECT encode(extensions.digest(report::text, 'sha256'), 'hex') FROM public.report_snapshot WHERE id = :'snap1'), 'the core is hashed');
SELECT ok((SELECT position('e2e2e2e2-0000-0000-0000-000000000001' IN report::text) = 0 AND position('pat@rs.test' IN report::text) = 0
                  AND position('Pat Example' IN report::text) = 0 FROM public.report_snapshot WHERE id = :'snap1'),
  'the core holds no person id, email or name');
SELECT ok((SELECT position('finance@rs.test' IN report::text) = 0 AND (report #>> '{reconciliation,0,has_variance_owner}')::boolean
           FROM public.report_snapshot WHERE id = :'snap1'), 'nor the variance owner: only that one is set');
SELECT is((SELECT report #> '{breakdowns,person}' FROM public.report_snapshot WHERE id = :'snap1'),
  '[{"key": "persons_total", "label": "People", "share": 0.640000, "spend": 4.000000}, {"key": null, "label": "Unattributed", "share": 0.360000, "spend": 2.250000}]'::jsonb,
  'the person view in the core is two aggregate lines');
SELECT is((SELECT (line_kind, person_id, amount)::text FROM public.report_snapshot_person_line WHERE snapshot_id = :'snap1'),
  '(person,e2e2e2e2-0000-0000-0000-000000000001,4.000000)', 'person detail: one line per person, by id');

SET LOCAL ROLE authenticated;
CREATE TEMP TABLE v1 ON COMMIT DROP AS SELECT public.finops_snapshot('org_rs', :'snap1') AS v;
RESET ROLE;
SELECT ok((SELECT (v ->> 'core_hash_ok')::boolean AND (v ->> 'person_hash_ok')::boolean AND (v ->> 'persons_total_ok')::boolean FROM v1),
  'reading it: both hashes hold and the person lines add up to persons_total');
SELECT is((SELECT v #>> '{people,0,label}' FROM v1), 'Pat Example', 'person lines are labelled when read, not stored');
SELECT is((SELECT v -> 'variance_owners' ->> :'inv_id' FROM v1), 'finance@rs.test', 'the variance owner is read live from the reconciliation');

-- ---------------------------------------------------------------------------
-- 2. Immutable core, guarded person detail, erasure merge
-- ---------------------------------------------------------------------------
SELECT throws_ok(format($$UPDATE public.report_snapshot SET report = '{}' WHERE id = %L$$, :'snap1'), '42501', NULL, 'the core never changes');
SELECT throws_ok(format($$UPDATE public.report_snapshot_person_line SET amount = 1 WHERE snapshot_id = %L$$, :'snap1'), '42501',
  'report person lines change only through erasure', 'person lines do not change outside erasure');
SELECT throws_ok(format($$DELETE FROM public.report_snapshot_person_line WHERE snapshot_id = %L$$, :'snap1'), '42501', NULL, 'nor are they deleted');

-- What the W5.2 erasure does to a snapshot: merge the person into erased_person.
SELECT set_config('peek.erasure', 'on', true);
INSERT INTO public.report_snapshot_person_line (org_id, snapshot_id, line_kind, person_id, amount)
SELECT org_id, snapshot_id, 'erased_person', NULL, amount FROM public.report_snapshot_person_line WHERE snapshot_id = :'snap1';
DELETE FROM public.report_snapshot_person_line WHERE snapshot_id = :'snap1' AND line_kind = 'person';
UPDATE public.report_snapshot_person_detail SET content_hash = public.report_person_detail_hash('org_rs', :'snap1'), erasures = erasures + 1
WHERE snapshot_id = :'snap1';
SELECT set_config('peek.erasure', '', true);
SET LOCAL ROLE authenticated;
CREATE TEMP TABLE v2 ON COMMIT DROP AS SELECT public.finops_snapshot('org_rs', :'snap1') AS v;
RESET ROLE;
SELECT ok((SELECT (v ->> 'core_hash_ok')::boolean AND v ->> 'core_hash' = (SELECT v ->> 'core_hash' FROM v1) FROM v2),
  'after an erasure the core and its hash are unchanged');
SELECT ok((SELECT (v ->> 'person_hash_ok')::boolean AND v ->> 'person_hash' <> (SELECT v ->> 'person_hash' FROM v1)
                  AND (v ->> 'persons_total_ok')::boolean AND v #>> '{people,0,label}' = 'Erased person' FROM v2),
  'the person detail has a new hash, still adds up, and reads "Erased person"');

-- ---------------------------------------------------------------------------
-- 3. Supersession and the pinned epoch
-- ---------------------------------------------------------------------------
SET LOCAL ROLE authenticated;
SELECT public.connector_ingest('org_rs', :'conn', jsonb_build_object(
    'manifest', jsonb_build_object('sha256', repeat('8', 64), 'period_start', '2026-11-01', 'period_end', '2026-11-30'),
    'family', 'anthropic_console', 'runs', '[]'::jsonb, 'usage', '[]'::jsonb, 'costs', jsonb_build_array(
      pg_temp.cost('2026-11-11', 'apikey_K1', '1.00')))) IS NOT NULL AS loaded2 \gset
RESET ROLE;
SELECT pg_temp.allocate() AS epoch2 \gset
SET LOCAL ROLE authenticated;
SELECT public.finops_snapshot_create('org_rs', '2026-11-01', '2026-11-30') AS snap2 \gset
RESET ROLE;
SELECT is((SELECT (supersedes_id, alloc_epoch, persons_total)::text FROM public.report_snapshot WHERE id = :'snap2'),
  format('(%s,%s,5.000000)', :'snap1', :'epoch2'), 'a second snapshot of the period supersedes the first, at the new epoch');
SELECT ok((SELECT alloc_epoch = :'epoch1' AND (report #>> '{summary,reported_spend}')::numeric = 6.25 FROM public.report_snapshot WHERE id = :'snap1'),
  'the first keeps its epoch and its figures');
SET LOCAL ROLE authenticated;
SELECT is((SELECT jsonb_object_agg(CASE e ->> 'id' WHEN :'snap1' THEN 'first' ELSE 'second' END, e -> 'superseded')
           FROM jsonb_array_elements(public.finops_snapshots('org_rs')) e),
  '{"first": true, "second": false}'::jsonb, 'the list says which snapshot is superseded');

-- ---------------------------------------------------------------------------
-- 4. The emailed link
-- ---------------------------------------------------------------------------
SELECT is((SELECT jsonb_agg(e ->> 'email' ORDER BY e ->> 'email') FROM jsonb_array_elements(public.report_share_candidates('org_rs')) e),
  '["owner@rs.test", "viewer@rs.test"]'::jsonb, 'the owner can pick from the org''s members, and only them');
CREATE TEMP TABLE sh ON COMMIT DROP AS
  SELECT public.report_share('org_rs', :'snap2', ARRAY['e1e1e1e1-0000-0000-0000-000000000002'::uuid]) AS s;
SELECT s #>> '{deliveries,0,id}' AS delivery FROM sh \gset
SELECT is((SELECT s #>> '{deliveries,0,email}' FROM sh), 'viewer@rs.test', 'a member gets the link; the function returns their address');
SELECT throws_ok(format($$SELECT public.report_share('org_rs', %L, ARRAY['e1e1e1e1-0000-0000-0000-000000000003'::uuid])$$, :'snap2'), '22023',
  'a report link can be emailed only to members of this organization', 'not to someone outside the org');
SELECT throws_ok(format($$SELECT public.report_delivery_mark('org_rs', %L, 'sent', NULL, 'x')$$, :'delivery'),
  '42501', NULL, 'a person cannot mark a delivery as sent');
RESET ROLE;
SET LOCAL ROLE service_role;
SELECT lives_ok(format($$SELECT public.report_delivery_mark('org_rs', %L, 'not_sent', 'no email provider configured', NULL)$$,
  :'delivery'), 'the sending function records the outcome');
RESET ROLE;
SELECT is((SELECT (status, reason)::text FROM public.report_delivery WHERE snapshot_id = :'snap2'), '(not_sent,"no email provider configured")',
  'and the delivery says why it was not sent');

-- ---------------------------------------------------------------------------
-- 5. Who may do what
-- ---------------------------------------------------------------------------
SELECT set_config('request.jwt.claims', json_build_object('sub', 'e1e1e1e1-0000-0000-0000-000000000002', 'role', 'authenticated')::text, true);
SET LOCAL ROLE authenticated;
SELECT ok((public.finops_snapshot('org_rs', :'snap2') ->> 'core_hash_ok')::boolean, 'a viewer reads a snapshot');
SELECT throws_ok($$SELECT public.finops_snapshot_create('org_rs', '2026-11-01', '2026-11-30')$$, '42501', NULL, 'but cannot make one');
SELECT throws_ok(format($$SELECT public.report_share('org_rs', %L, ARRAY['e1e1e1e1-0000-0000-0000-000000000001'::uuid])$$, :'snap2'), '42501', NULL,
  'or email it');
SELECT throws_ok($$SELECT public.report_share_candidates('org_rs')$$, '42501', NULL, 'or list who it could go to');
SELECT set_config('request.jwt.claims', json_build_object('sub', 'e1e1e1e1-0000-0000-0000-000000000001', 'role', 'authenticated')::text, true);
SELECT throws_ok($$INSERT INTO public.report_snapshot (org_id, period_start, period_end, calc_version, report, content_hash, kind, currency, persons_total)
                   VALUES ('org_rs', '2026-11-01', '2026-11-30', 'x', '{}', 'x', 'finops', 'USD', 0)$$, '42501', NULL,
  'an owner cannot write a FinOps snapshot directly');
SELECT set_config('request.jwt.claims', json_build_object('sub', 'e1e1e1e1-0000-0000-0000-000000000003', 'role', 'authenticated')::text, true);
SELECT throws_ok(format($$SELECT public.finops_snapshot('org_rs', %L)$$, :'snap2'), '42501', NULL, 'an outsider cannot read one');
RESET ROLE;

SELECT * FROM finish();
ROLLBACK;
