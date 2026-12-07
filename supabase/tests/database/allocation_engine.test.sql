-- Phase 1 W3.4: what the allocation engine calls. See
-- 20270103000000_allocation_engine.sql. Eligibility per cell and dimension,
-- rows sent as one JSON array (every W3.3 guard still applies), a full run,
-- and who may call what. The worker's own login (session_user checks):
-- allocation_engine_worker.test.sql.
BEGIN ISOLATION LEVEL REPEATABLE READ;
CREATE EXTENSION IF NOT EXISTS pgtap WITH SCHEMA extensions;

SELECT plan(25);

-- ---------------------------------------------------------------------------
-- Fixtures. Workspace W, 2026-11-10: K1 $4.00 (bound exclusively to App A),
-- K2 $1.50 (shared binding only), no key $0.75. K1 is also bound exclusively
-- to person P.
-- ---------------------------------------------------------------------------
INSERT INTO auth.users (id, email, raw_user_meta_data) VALUES
  ('d4d4d4d4-0000-0000-0000-000000000001', 'owner@ae.test', '{}');
INSERT INTO public.organizations (id, name) VALUES ('org_ae', 'Engine Org');
INSERT INTO public.org_members (org_id, user_id, role) VALUES ('org_ae', 'd4d4d4d4-0000-0000-0000-000000000001', 'owner');
INSERT INTO public.person (org_id, id, email, display_name) VALUES
  ('org_ae', 'd5d5d5d5-0000-0000-0000-000000000001', 'p@ae.test', 'P');

CREATE FUNCTION pg_temp.cost(day text, k text, amount text) RETURNS jsonb LANGUAGE sql AS $$
  SELECT jsonb_build_object('usage_date', day, 'model', 'claude-test-model', 'product', 'messages_api', 'workspace_id', 'wrkspc_W',
    'api_key_id', k, 'service_tier', 'standard', 'cost_type', 'tokens', 'amount', amount, 'currency', 'USD',
    'mapping_version', 3, 'dedupe_key', day || coalesce(k, 'nokey'));
$$;

SELECT set_config('request.jwt.claims', json_build_object('sub', 'd4d4d4d4-0000-0000-0000-000000000001', 'role', 'authenticated')::text, true);
SET LOCAL ROLE authenticated;
SELECT public.connector_register('org_ae', 'anthropic', 'anthropic_console', 'Console', 'api_key', 'sk-ant-admin01-…eeee',
  repeat('e', 64), 'org_AE', '[{"adapter":"analytics_usage","status":"ok"},{"adapter":"analytics_cost","status":"ok"}]') AS conn \gset
SELECT public.connector_ingest('org_ae', :'conn', jsonb_build_object(
    'manifest', jsonb_build_object('sha256', repeat('5', 64), 'period_start', '2026-11-01', 'period_end', '2026-11-30'),
    'family', 'anthropic_console', 'runs', '[]'::jsonb, 'usage', '[]'::jsonb, 'costs', jsonb_build_array(
      pg_temp.cost('2026-11-10', 'apikey_K1', '4.00'), pg_temp.cost('2026-11-10', 'apikey_K2', '1.50'),
      pg_temp.cost('2026-11-10', NULL, '0.75')))) IS NOT NULL AS loaded \gset
SELECT public.application_create('org_ae', 'App A') AS app_a \gset
RESET ROLE;

SELECT id AS k1 FROM public.principal WHERE org_id = 'org_ae' AND external_subject = 'apikey_K1' \gset
SELECT id AS k2 FROM public.principal WHERE org_id = 'org_ae' AND external_subject = 'apikey_K2' \gset
SELECT cell_key AS cell_k1 FROM public.cost_fact WHERE org_id = 'org_ae' AND api_key_external_id = 'apikey_K1' \gset
SELECT cell_key AS cell_k2 FROM public.cost_fact WHERE org_id = 'org_ae' AND api_key_external_id = 'apikey_K2' \gset
SELECT cell_key AS cell_nk FROM public.cost_fact WHERE org_id = 'org_ae' AND api_key_external_id IS NULL AND is_usage \gset
SELECT 'd5d5d5d5-0000-0000-0000-000000000001'::uuid AS person_p \gset
INSERT INTO public.principal_binding (org_id, subject_type, subject_id, target_type, target_id, mode, state, valid_days, attested_by, attested_on)
VALUES ('org_ae', 'principal', :'k1', 'application', :'app_a', 'exclusive', 'active', daterange('2026-11-01', '2026-12-01'),
        'd4d4d4d4-0000-0000-0000-000000000001', '2026-11-01')
RETURNING id AS b_k1_app \gset
INSERT INTO public.principal_binding (org_id, subject_type, subject_id, target_type, target_id, mode, state, valid_days, attested_by, attested_on)
VALUES ('org_ae', 'principal', :'k1', 'person', :'person_p', 'exclusive', 'active', daterange('2026-11-01', '2026-12-01'),
        'd4d4d4d4-0000-0000-0000-000000000001', '2026-11-01')
RETURNING id AS b_k1_person \gset
INSERT INTO public.principal_binding (org_id, subject_type, subject_id, target_type, target_id, mode, state, valid_days, attested_by, attested_on)
VALUES ('org_ae', 'principal', :'k2', 'application', :'app_a', 'shared', 'active', daterange('2026-11-01', '2026-12-01'),
        'd4d4d4d4-0000-0000-0000-000000000001', '2026-11-01');

-- ---------------------------------------------------------------------------
-- 1. Grants: the worker runs allocations; nobody else calls these.
-- ---------------------------------------------------------------------------
SELECT ok(bool_and(has_function_privilege('peek_ingest_worker', f, 'EXECUTE')), 'the worker may begin, prepare, read eligibility, insert rows and commit')
FROM unnest(ARRAY['public.alloc_run_begin(text,date,date,text[],text)', 'public.prepare_scope_day_coverage(text,uuid,date,date,text)',
                  'public.alloc_cell_eligibility(text,uuid)', 'public.alloc_rows_insert(text,uuid,jsonb)',
                  'public.alloc_run_commit(text,uuid,timestamptz,timestamptz)']) f;
SELECT ok(NOT bool_or(has_function_privilege(r, f, 'EXECUTE')), 'no API role may call them')
FROM unnest(ARRAY['anon', 'authenticated', 'service_role']) r,
     unnest(ARRAY['public.alloc_run_begin(text,date,date,text[],text)', 'public.prepare_scope_day_coverage(text,uuid,date,date,text)',
                  'public.alloc_cell_eligibility(text,uuid)', 'public.alloc_rows_insert(text,uuid,jsonb)',
                  'public.alloc_run_commit(text,uuid,timestamptz,timestamptz)', 'public.alloc_caller_ok(text)']) f;
SELECT ok(NOT has_function_privilege('peek_ingest_worker', 'public.alloc_caller_ok(text)', 'EXECUTE')
          AND NOT has_function_privilege('peek_ingest_worker', 'public.alloc_run_open(text,uuid)', 'EXECUTE'),
  'the worker does not call the internal checks itself');
SELECT ok(NOT has_table_privilege('peek_ingest_worker', 'public.allocation', 'INSERT')
          AND NOT has_table_privilege('peek_ingest_worker', 'public.allocation', 'SELECT'),
  'the worker has no privileges on the allocation table');
SELECT ok(public.alloc_caller_ok('org_ae'), 'anyone the functions are granted to, other than the worker, passes the caller check');

-- ---------------------------------------------------------------------------
-- 2. Eligibility
-- ---------------------------------------------------------------------------
SELECT public.alloc_run_begin('org_ae', '2026-11-01', '2026-11-30', ARRAY['application', 'person'], 'alloc-v1.0') AS run \gset
SELECT throws_ok(format($$SELECT public.alloc_cell_eligibility('org_ae', %L)$$, gen_random_uuid()), '42501', NULL,
  'eligibility is read only for an open run');
-- Coverage counts scope-binding days; this fixture binds keys only, so none.
SELECT is(public.prepare_scope_day_coverage('org_ae', :'run', '2026-11-01', '2026-11-30', 'application'), 0, 'coverage for applications');
SELECT is(public.prepare_scope_day_coverage('org_ae', :'run', '2026-11-01', '2026-11-30', 'person'), 0, 'and for people');

CREATE TEMP TABLE elig ON COMMIT DROP AS SELECT * FROM public.alloc_cell_eligibility('org_ae', :'run');
SELECT is((SELECT count(*)::int FROM elig), 6, 'one row per cell and dimension');
SELECT is((SELECT (target_id, binding_id, cost_usage, cell_day)::text FROM elig WHERE cell_key = :'cell_k1' AND dimension = 'application'),
  format('(%s,%s,4.000000,2026-11-10)', :'app_a', :'b_k1_app'), 'K1''s cell is App A''s, through K1''s exclusive application binding');
SELECT is((SELECT (target_id, binding_id)::text FROM elig WHERE cell_key = :'cell_k1' AND dimension = 'person'),
  format('(%s,%s)', :'person_p', :'b_k1_person'), 'and P''s, through K1''s exclusive person binding');
SELECT is((SELECT count(*)::int FROM elig WHERE cell_key = :'cell_k2' AND target_id IS NULL AND binding_id IS NULL), 2,
  'a shared binding makes nothing direct');
SELECT is((SELECT count(*)::int FROM elig WHERE cell_key = :'cell_nk' AND target_id IS NULL AND binding_id IS NULL), 2,
  'a cell with no key has no direct target');

-- ---------------------------------------------------------------------------
-- 3. Rows as one JSON array
-- ---------------------------------------------------------------------------
CREATE FUNCTION pg_temp.row_for(e elig, method text DEFAULT NULL, binding uuid DEFAULT NULL) RETURNS jsonb LANGUAGE sql AS $$
  SELECT jsonb_build_object('cell_key', e.cell_key, 'dimension', e.dimension,
    'target_type', CASE WHEN e.target_id IS NULL THEN 'unattributed' ELSE e.dimension END, 'target_id', e.target_id,
    'method', coalesce(method, CASE WHEN e.target_id IS NULL THEN 'unattributed' ELSE 'direct_1to1' END),
    'binding_id', coalesce(binding, e.binding_id), 'amount', e.cost_usage, 'unrounded_amount', e.cost_usage,
    'confidence', CASE WHEN e.target_id IS NULL THEN 'low' ELSE 'high' END,
    'reason', CASE WHEN e.target_id IS NULL THEN 'no eligible binding and no usage weights' END);
$$;
SELECT throws_ok(format($$SELECT public.alloc_rows_insert('org_ae', %L, '{"cell_key":"x"}'::jsonb)$$, :'run'), '22023', NULL,
  'rows are a JSON array');
SELECT throws_ok(format($$SELECT public.alloc_rows_insert('org_ae', %L, jsonb_build_array(pg_temp.row_for(e, NULL, %L)))
  FROM elig e WHERE cell_key = %L AND dimension = 'application'$$, :'run', :'b_k1_person', :'cell_k1'), '23514', NULL,
  'a direct row that names the wrong binding is refused, as for any insert');
SELECT throws_ok(format($$SELECT public.alloc_rows_insert('org_ae', %L, jsonb_build_array(pg_temp.row_for(e)))
  FROM elig e WHERE cell_key = %L AND dimension = 'application'$$, gen_random_uuid(), :'cell_k1'), '42501', NULL,
  'rows go only into an open run');
SELECT is(public.alloc_rows_insert('org_ae', :'run', (SELECT jsonb_agg(pg_temp.row_for(e)) FROM elig e)), 6, 'all six rows go in at once');
SELECT is((SELECT (org_id, method, binding_id, amount, cell_day, calc_version)::text FROM public.allocation
           WHERE alloc_run_id = :'run' AND cell_key = :'cell_k1' AND dimension = 'application'),
  format('(org_ae,direct_1to1,%s,4.000000,2026-11-10,alloc-v1.0)', :'b_k1_app'), 'org and run are the call''s; derived columns are filled');
SELECT is((SELECT count(*)::int FROM public.allocation WHERE alloc_run_id = :'run' AND target_type = 'unattributed'), 4,
  'the other four are Unattributed');

-- ---------------------------------------------------------------------------
-- 4. Commit
-- ---------------------------------------------------------------------------
SELECT is(public.alloc_run_commit('org_ae', :'run'), 1::bigint, 'the run commits as epoch 1');
SELECT is((SELECT summary->'by_dimension'->'application' FROM public.alloc_run WHERE id = :'run'),
  '{"attributed": 4.000000, "direct_1to1": 4.000000, "unattributed": 2.250000}'::jsonb, 'its summary: $4.00 direct, $2.25 Unattributed');
SELECT throws_ok(format($$SELECT public.alloc_rows_insert('org_ae', %L, jsonb_build_array(pg_temp.row_for(e)))
  FROM elig e WHERE cell_key = %L AND dimension = 'application'$$, :'run', :'cell_k1'), '42501', NULL,
  'a committed run takes no more rows');
SELECT throws_ok(format($$SELECT public.alloc_cell_eligibility('org_ae', %L)$$, :'run'), '42501', NULL,
  'nor is its eligibility read again');
SELECT is((SELECT count(*)::int FROM public.audit_events WHERE org_id = 'org_ae' AND action = 'allocation.committed'), 1, 'the commit is audited');

-- ---------------------------------------------------------------------------
-- 5. The binding a direct row names is checked at commit, not per statement
-- (so deleting an org cascades to its rows before the check).
-- ---------------------------------------------------------------------------
SELECT is((SELECT (condeferrable, condeferred)::text FROM pg_constraint WHERE conname = 'allocation_org_id_binding_id_fkey'), '(t,t)',
  'the binding reference is checked at commit');
-- Bindings are never deleted on their own (principal_binding_no_delete); the
-- org cascade is exercised by allocation_engine_worker.test.sql's cleanup.

SELECT * FROM finish();
ROLLBACK;
