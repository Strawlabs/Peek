-- Phase 1 W3.3: allocation runs, cells, factors, allocation rows and
-- conservation. See 20270102000000_allocation_runs.sql.
-- Runs as REPEATABLE READ, as an allocation run does. Refusal under READ
-- COMMITTED: scope_day_coverage_isolation.test.sql; two runs at once:
-- allocation_runs_concurrency.test.sql.
BEGIN ISOLATION LEVEL REPEATABLE READ;
CREATE EXTENSION IF NOT EXISTS pgtap WITH SCHEMA extensions;

SELECT plan(51);

-- ---------------------------------------------------------------------------
-- Fixtures. Workspace W, 2026-11-10: K1 $4.00, K2 $1.50, a row with no key
-- $0.75, and a $-1.00 credit (not usage). K1 is bound exclusively to App A.
-- ---------------------------------------------------------------------------
INSERT INTO auth.users (id, email, raw_user_meta_data) VALUES
  ('d1d1d1d1-0000-0000-0000-000000000001', 'owner@ar.test',    '{}'),
  ('d1d1d1d1-0000-0000-0000-000000000002', 'viewer@ar.test',   '{}'),
  ('d2d2d2d2-0000-0000-0000-000000000001', 'outsider@ar.test', '{}');
INSERT INTO public.organizations (id, name) VALUES ('org_ar', 'Allocation Org'), ('org_ar_out', 'Other Org');
INSERT INTO public.org_members (org_id, user_id, role) VALUES
  ('org_ar',     'd1d1d1d1-0000-0000-0000-000000000001', 'owner'),
  ('org_ar',     'd1d1d1d1-0000-0000-0000-000000000002', 'viewer'),
  ('org_ar_out', 'd2d2d2d2-0000-0000-0000-000000000001', 'owner');
INSERT INTO public.person (org_id, id, email, display_name) VALUES
  ('org_ar', 'd3d3d3d3-0000-0000-0000-000000000001', 'p@ar.test', 'P');

CREATE SCHEMA ar;
GRANT USAGE ON SCHEMA ar TO authenticated;
CREATE FUNCTION ar.login(uid text) RETURNS void LANGUAGE sql AS $$
  SELECT set_config('request.jwt.claims', json_build_object('sub', uid, 'role', 'authenticated')::text, true);
$$;
CREATE FUNCTION ar.cost(day text, k text, amount text, ct text DEFAULT 'tokens') RETURNS jsonb LANGUAGE sql AS $$
  SELECT jsonb_build_object('usage_date', day, 'model', 'claude-test-model', 'product', 'messages_api', 'workspace_id', 'wrkspc_W',
    'api_key_id', k, 'service_tier', 'standard', 'cost_type', ct, 'amount', amount, 'currency', 'USD',
    'mapping_version', 3, 'dedupe_key', day || coalesce(k, 'nokey') || ct);
$$;
CREATE FUNCTION ar.ingest(conn uuid, sha text, costs jsonb) RETURNS boolean LANGUAGE sql AS $$
  SELECT public.connector_ingest('org_ar', conn, jsonb_build_object(
    'manifest', jsonb_build_object('sha256', sha, 'period_start', '2026-11-01', 'period_end', '2026-11-30'),
    'family', 'anthropic_console', 'runs', '[]'::jsonb, 'usage', '[]'::jsonb, 'costs', costs)) IS NOT NULL;
$$;
-- Runs a statement and then the deferred checks, so a failure can be caught.
CREATE FUNCTION ar.now_check(stmt text, cons text DEFAULT 'public.allocation_conservation') RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  IF stmt IS NOT NULL THEN EXECUTE stmt; END IF;
  EXECUTE 'SET CONSTRAINTS ' || cons || ' IMMEDIATE';
END $$;
GRANT EXECUTE ON ALL FUNCTIONS IN SCHEMA ar TO authenticated;

SET LOCAL ROLE authenticated;
SELECT ar.login('d1d1d1d1-0000-0000-0000-000000000001');
SELECT public.connector_register('org_ar', 'anthropic', 'anthropic_console', 'Console', 'api_key', 'sk-ant-admin01-…dddd',
  repeat('d', 64), 'org_AR', '[{"adapter":"analytics_usage","status":"ok"},{"adapter":"analytics_cost","status":"ok"}]') AS conn \gset
SELECT ar.ingest(:'conn', repeat('4', 64), jsonb_build_array(
  ar.cost('2026-11-10', 'apikey_K1', '4.00'), ar.cost('2026-11-10', 'apikey_K2', '1.50'),
  ar.cost('2026-11-10', NULL, '0.75'))) AS loaded \gset
SELECT public.application_create('org_ar', 'App A') AS app_a \gset
RESET ROLE;
-- A credit row (not usage) in the same workspace: never part of a cell.
INSERT INTO public.cost_fact (org_id, source_kind, raw_id, provider, provider_account_id, cost_date, scope_id, cell_grain,
                              workspace_external_id, amount, currency, reported_basis, is_usage, mapping_version, dedupe_key, content_hash)
SELECT org_id, source_kind, raw_id, provider, provider_account_id, cost_date, scope_id, cell_grain,
       workspace_external_id, -1.00, currency, reported_basis, false, mapping_version, 'credit-1', 'credit-1'
FROM public.cost_fact WHERE org_id = 'org_ar' LIMIT 1;

SELECT id AS ws_w FROM public.provider_scope WHERE org_id = 'org_ar' AND external_id = 'wrkspc_W' \gset
SELECT id AS k1 FROM public.principal WHERE org_id = 'org_ar' AND external_subject = 'apikey_K1' \gset
SELECT id AS k2 FROM public.principal WHERE org_id = 'org_ar' AND external_subject = 'apikey_K2' \gset
SELECT cell_key AS cell_k1 FROM public.cost_fact WHERE org_id = 'org_ar' AND api_key_external_id = 'apikey_K1' \gset
SELECT cell_key AS cell_k2 FROM public.cost_fact WHERE org_id = 'org_ar' AND api_key_external_id = 'apikey_K2' \gset
SELECT cell_key AS cell_nk FROM public.cost_fact WHERE org_id = 'org_ar' AND api_key_external_id IS NULL AND is_usage \gset
SELECT 'd3d3d3d3-0000-0000-0000-000000000001'::uuid AS person_p \gset
INSERT INTO public.principal_binding (org_id, subject_type, subject_id, target_type, target_id, mode, state, valid_days, attested_by, attested_on)
VALUES ('org_ar', 'principal', :'k1', 'application', :'app_a', 'exclusive', 'active', daterange('2026-11-01', '2026-12-01'),
        'd1d1d1d1-0000-0000-0000-000000000001', '2026-11-01')
RETURNING id AS b_k1 \gset
INSERT INTO public.principal_binding (org_id, subject_type, subject_id, target_type, target_id, mode, state, valid_days, attested_by, attested_on)
VALUES ('org_ar', 'principal', :'k2', 'application', :'app_a', 'shared', 'active', daterange('2026-11-01', '2026-12-01'),
        'd1d1d1d1-0000-0000-0000-000000000001', '2026-11-01')
RETURNING id AS b_k2_shared \gset

-- ---------------------------------------------------------------------------
-- 1. Price book version
-- ---------------------------------------------------------------------------
SELECT public.price_book_version() AS pbv0 \gset
SELECT ok(:'pbv0' ~ '^[0-9a-f]{64}$', 'the price book version is a sha-256');
INSERT INTO public.model (id, vendor, display_name) VALUES ('ar-test-model', 'anthropic', 'AR test model');
INSERT INTO public.price_entry (model_id, measure, unit_price, per_quantity, currency, effective, source_url, retrieved_on)
VALUES ('ar-test-model', 'input_tokens', 3, 1000000, 'USD', daterange('2026-01-01', NULL), 'https://example.test/pricing', '2026-11-01');
SELECT isnt(public.price_book_version(), :'pbv0', 'adding a price changes the version');

-- ---------------------------------------------------------------------------
-- 2. Begin: epoch, cells snapshotted by the database
-- ---------------------------------------------------------------------------
SELECT public.alloc_run_begin('org_ar', '2026-11-01', '2026-11-30', ARRAY['person', 'application', 'person'], 'engine-test.1') AS run1 \gset
SELECT is((SELECT (epoch, status, dimensions)::text FROM public.alloc_run WHERE id = :'run1'), '(1,running,"{application,person}")',
  'the first run gets epoch 1, running, dimensions deduplicated');
SELECT is((SELECT price_book_version FROM public.alloc_run WHERE id = :'run1'), public.price_book_version(), 'it records the price book version');
SELECT is((SELECT count(*)::int FROM public.alloc_cell WHERE alloc_run_id = :'run1'), 3, 'three usage cells; the credit is not a cell');
SELECT is((SELECT (cost_usage, principal_id = :'k1'::uuid, scope_id = :'ws_w'::uuid, source_revision)::text FROM public.alloc_cell
           WHERE alloc_run_id = :'run1' AND cell_key = :'cell_k1'), '(4.000000,t,t,1)', 'a cell carries C_u, its key, its scope and revision');
SELECT is((SELECT principal_id FROM public.alloc_cell WHERE alloc_run_id = :'run1' AND cell_key = :'cell_nk'), NULL, 'a cell with no key has none');

SELECT throws_ok($$INSERT INTO public.alloc_cell (org_id, alloc_run_id, cell_key, cell_day, provider_account_id, currency, cost_usage, source_revision, cost_fact_ids)
  SELECT org_id, alloc_run_id, 'x', cell_day, provider_account_id, currency, 1, 1, '{}' FROM public.alloc_cell LIMIT 1$$,
  '42501', NULL, 'cells cannot be written directly');
SELECT throws_ok($$INSERT INTO public.alloc_run (org_id, epoch, from_day, to_day, dimensions, calc_version, price_book_version)
  VALUES ('org_ar', 99, '2026-11-01', '2026-11-02', '{application}', 'x', 'x')$$, '42501', NULL, 'runs are started only by alloc_run_begin');
SELECT throws_ok($$SELECT public.alloc_run_begin('org_ar', '2026-11-01', '2026-11-30', ARRAY['team'], 'x')$$, '23514', NULL,
  'unknown dimensions are refused');

-- ---------------------------------------------------------------------------
-- 3. Allocation rows
-- ---------------------------------------------------------------------------
SELECT lives_ok(format($$INSERT INTO public.allocation (org_id, alloc_run_id, cell_key, dimension, target_type, target_id, method,
  binding_id, amount, unrounded_amount, confidence) VALUES ('org_ar', %L, %L, 'application', 'application', %L, 'direct_1to1', %L, 4.00, 4.00, 'high')$$,
  :'run1', :'cell_k1', :'app_a', :'b_k1'), 'K1''s cell goes directly to App A through its binding');
SELECT is((SELECT (cell_day, currency, calc_version, price_book_version = public.price_book_version(), source_revision)::text
           FROM public.allocation WHERE alloc_run_id = :'run1' AND cell_key = :'cell_k1'),
  '(2026-11-10,USD,engine-test.1,t,1)', 'derived columns come from the run and the cell');
SELECT throws_ok(format($$INSERT INTO public.allocation (org_id, alloc_run_id, cell_key, dimension, target_type, target_id, method,
  binding_id, amount, unrounded_amount, confidence) VALUES ('org_ar', %L, %L, 'application', 'application', %L, 'direct_1to1', %L, 1.50, 1.50, 'high')$$,
  :'run1', :'cell_k2', :'app_a', :'b_k1'), '23514', NULL, 'direct attribution the eligibility rules do not give is refused (K2 is only shared)');
SELECT throws_ok(format($$INSERT INTO public.allocation (org_id, alloc_run_id, cell_key, dimension, target_type, target_id, method,
  binding_id, amount, unrounded_amount, confidence) VALUES ('org_ar', %L, %L, 'application', 'application', %L, 'direct_1to1', %L, 4.00, 4.00, 'high')$$,
  :'run1', :'cell_k1', :'app_a', :'b_k2_shared'), '23514', NULL, 'a direct row must name the binding it relies on');
SELECT throws_ok(format($$INSERT INTO public.allocation (org_id, alloc_run_id, cell_key, dimension, target_type, method,
  amount, unrounded_amount, confidence) VALUES ('org_ar', %L, %L, 'agent', 'unattributed', 'unattributed', 1.50, 1.50, 'high')$$,
  :'run1', :'cell_k2'), '22023', NULL, 'a dimension the run does not allocate is refused');
SELECT throws_ok(format($$INSERT INTO public.allocation (org_id, alloc_run_id, cell_key, dimension, target_type, target_id, method,
  amount, unrounded_amount, confidence) VALUES ('org_ar', %L, %L, 'application', 'application', %L, 'priced_weight', 1.50, 1.50, 'low')$$,
  :'run1', :'cell_k2', :'app_a'), '23514', NULL, 'a priced-weight row needs its weight, factor and denominator');
SELECT throws_ok(format($$INSERT INTO public.allocation (org_id, alloc_run_id, cell_key, dimension, target_type, target_id, method,
  weight, factor, denominator_kind, amount, unrounded_amount, confidence)
  VALUES ('org_ar', %L, %L, 'application', 'application', gen_random_uuid(), 'priced_weight', 1, 1, 'E_pl', 1.50, 1.50, 'low')$$,
  :'run1', :'cell_k2'), '23503', NULL, 'the target must exist in the org');
SELECT throws_ok(format($$INSERT INTO public.allocation (org_id, alloc_run_id, cell_key, dimension, target_type, target_id, method,
  amount, unrounded_amount, confidence) VALUES ('org_ar', %L, %L, 'application', 'person', %L, 'unattributed', 1.50, 1.50, 'high')$$,
  :'run1', :'cell_k2', :'person_p'), '23514', NULL, 'a target is in its own dimension');

-- Conservation per run, cell and dimension, at the end of the transaction.
SELECT throws_ok(format($$SELECT ar.now_check(format('INSERT INTO public.allocation (org_id, alloc_run_id, cell_key, dimension, target_type, method,
  amount, unrounded_amount, confidence) VALUES (''org_ar'', %%L, %%L, ''application'', ''unattributed'', ''unattributed'', 1.00, 1.00, ''high'')', %L, %L))$$,
  :'run1', :'cell_k2'), '23514', NULL, 'a cell that does not add up to C_u fails at commit');
SET CONSTRAINTS ALL DEFERRED;
INSERT INTO public.allocation (org_id, alloc_run_id, cell_key, dimension, target_type, method, amount, unrounded_amount, confidence, reason)
VALUES ('org_ar', :'run1', :'cell_k2',  'application', 'unattributed', 'unattributed', 1.50, 1.50, 'high', 'shared key, no weights'),
       ('org_ar', :'run1', :'cell_nk',  'application', 'unattributed', 'unattributed', 0.75, 0.75, 'high', 'no key'),
       ('org_ar', :'run1', :'cell_k1',  'person', 'unattributed', 'unattributed', 4.00, 4.00, 'high', NULL),
       ('org_ar', :'run1', :'cell_k2',  'person', 'unattributed', 'unattributed', 1.50, 1.50, 'high', NULL);
SELECT throws_ok(format($$INSERT INTO public.allocation (org_id, alloc_run_id, cell_key, dimension, target_type, method,
  amount, unrounded_amount, confidence) VALUES ('org_ar', %L, %L, 'person', 'unattributed', 'unattributed', 0, 0, 'high')$$,
  :'run1', :'cell_k2'), '23505', NULL, 'one Unattributed row per cell and dimension');
SELECT lives_ok($$SELECT ar.now_check(NULL)$$, 'every cell written so far conserves in its dimension');
SET CONSTRAINTS ALL DEFERRED;

-- Commit refuses an incomplete run: the no-key cell has no person rows yet.
SELECT throws_ok(format($$SELECT public.alloc_run_commit('org_ar', %L)$$, :'run1'), '23514', NULL,
  'commit refuses a run with a cell missing in a dimension');
INSERT INTO public.allocation (org_id, alloc_run_id, cell_key, dimension, target_type, target_id, method,
                               weight, factor, denominator_kind, amount, unrounded_amount, confidence)
VALUES ('org_ar', :'run1', :'cell_nk', 'person', 'person', :'person_p', 'priced_weight', 0.30, 1.0, 'E_pl', 0.30, 0.30, 'medium'),
       ('org_ar', :'run1', :'cell_nk', 'person', 'unattributed', NULL, 'unattributed', NULL, NULL, NULL, 0.45, 0.45, 'high');

-- Cell factors: epoch from the run; provisional means list price.
INSERT INTO public.cell_factor (org_id, cell_key, alloc_run_id, cell_day, status, f, price_book_version, epoch_from)
VALUES ('org_ar', :'cell_k1', :'run1', '1999-01-01', 'provisional', 1, 'ignored', 999);
SELECT is((SELECT (epoch_from, cell_day, price_book_version = public.price_book_version())::text FROM public.cell_factor
           WHERE cell_key = :'cell_k1'), '(1,2026-11-10,t)', 'a factor row takes the run''s epoch, the cell''s day and the price book');
SELECT throws_ok(format($$INSERT INTO public.cell_factor (org_id, cell_key, alloc_run_id, cell_day, status, f, price_book_version, epoch_from)
  VALUES ('org_ar', %L, %L, '2026-11-10', 'provisional', 0.9, 'x', 0)$$, :'cell_k2', :'run1'), '23514', NULL, 'a provisional factor is at list price');
SELECT throws_ok(format($$INSERT INTO public.cell_factor (org_id, cell_key, alloc_run_id, cell_day, status, f, price_book_version, epoch_from)
  VALUES ('org_ar', 'no-such-cell', %L, '2026-11-10', 'closed', 1, 'x', 0)$$, :'run1'), '23503', NULL, 'a factor is for a cell of the run');

SELECT is(public.alloc_run_commit('org_ar', :'run1'), 1::bigint, 'commit returns the epoch');
SELECT lives_ok($$SELECT ar.now_check(NULL, 'ALL')$$, 'all deferred checks pass after commit');
SET CONSTRAINTS ALL DEFERRED;
SELECT is((SELECT (status, committed_at IS NOT NULL)::text FROM public.alloc_run WHERE id = :'run1'), '(committed,t)', 'the run is committed');
SELECT is((SELECT epoch FROM public.alloc_epoch WHERE alloc_run_id = :'run1'), 1::bigint, 'the epoch is recorded');
SELECT is((SELECT summary -> 'by_dimension' -> 'application' ->> 'direct_1to1' FROM public.alloc_run WHERE id = :'run1'), '4.000000',
  'the summary shows direct attribution per dimension');
SELECT is((SELECT (summary ->> 'cost_usage')::numeric FROM public.alloc_run WHERE id = :'run1'), 6.25, '…and the usage cost: 4.00 + 1.50 + 0.75');
SELECT ok(EXISTS (SELECT 1 FROM public.audit_events WHERE org_id = 'org_ar' AND action = 'allocation.committed' AND entity_id = :'run1'),
  'the commit is audited');

-- Committed runs are final.
SELECT throws_ok(format($$INSERT INTO public.allocation (org_id, alloc_run_id, cell_key, dimension, target_type, method,
  amount, unrounded_amount, confidence) VALUES ('org_ar', %L, %L, 'application', 'unattributed', 'unattributed', 0, 0, 'high')$$,
  :'run1', :'cell_k1'), '42501', NULL, 'nothing is added to a committed run');
SELECT throws_ok(format($$UPDATE public.allocation SET amount = 0 WHERE alloc_run_id = %L$$, :'run1'), '42501', NULL, 'allocation rows are never changed');
SELECT throws_ok(format($$DELETE FROM public.allocation WHERE alloc_run_id = %L$$, :'run1'), '42501', NULL, '…or deleted');
SELECT throws_ok(format($$UPDATE public.cell_factor SET f = 2 WHERE alloc_run_id = %L$$, :'run1'), '42501', NULL, 'factors are insert-only');
SELECT throws_ok(format($$UPDATE public.alloc_run SET calc_version = 'x' WHERE id = %L$$, :'run1'), '42501', NULL, 'runs are never changed after commit');
SELECT throws_ok(format($$SELECT public.alloc_run_commit('org_ar', %L)$$, :'run1'), '42501', NULL, 'a run is committed once');

-- ---------------------------------------------------------------------------
-- 4. A provider revision: restated in a new run, the old one reproduces
-- ---------------------------------------------------------------------------
SET LOCAL ROLE authenticated;
SELECT ar.login('d1d1d1d1-0000-0000-0000-000000000001');
SELECT ar.ingest(:'conn', repeat('5', 64), jsonb_build_array(ar.cost('2026-11-10', 'apikey_K1', '3.60'))) AS revised \gset
RESET ROLE;
SELECT public.alloc_run_begin('org_ar', '2026-11-01', '2026-11-30', ARRAY['application'], 'engine-test.1') AS run2 \gset
SELECT is((SELECT (epoch)::text FROM public.alloc_run WHERE id = :'run2'), '2', 'the next run gets epoch 2');
SELECT is((SELECT (cost_usage, source_revision)::text FROM public.alloc_cell WHERE alloc_run_id = :'run2' AND cell_key = :'cell_k1'),
  '(3.600000,2)', 'the new run sees the revised cost and revision');
INSERT INTO public.cell_factor (org_id, cell_key, alloc_run_id, cell_day, status, f, price_book_version, epoch_from)
VALUES ('org_ar', :'cell_k1', :'run2', '2026-11-10', 'closed', 0.9, 'x', 0);
INSERT INTO public.allocation (org_id, alloc_run_id, cell_key, dimension, target_type, target_id, method, binding_id, amount, unrounded_amount, confidence)
VALUES ('org_ar', :'run2', :'cell_k1', 'application', 'application', :'app_a', 'direct_1to1', :'b_k1', 3.60, 3.60, 'high');
INSERT INTO public.allocation (org_id, alloc_run_id, cell_key, dimension, target_type, method, amount, unrounded_amount, confidence)
VALUES ('org_ar', :'run2', :'cell_k2', 'application', 'unattributed', 'unattributed', 1.50, 1.50, 'high'),
       ('org_ar', :'run2', :'cell_nk', 'application', 'unattributed', 'unattributed', 0.75, 0.75, 'high');
SELECT is(public.alloc_run_commit('org_ar', :'run2'), 2::bigint, 'the restated run commits as epoch 2');
SELECT is((SELECT amount FROM public.allocation WHERE alloc_run_id = :'run1' AND cell_key = :'cell_k1' AND dimension = 'application'),
  4.000000::numeric(20,6), 'epoch 1 still holds the figure as first reported');
SELECT is((public.cell_factor_at('org_ar', :'cell_k1', 1)).f, 1::numeric, 'the factor as of epoch 1: provisional, list price');
SELECT is((public.cell_factor_at('org_ar', :'cell_k1', 2)).f, 0.9, 'as of epoch 2: the closed factor');
SELECT is((public.cell_factor_at('org_ar', :'cell_k1', 5)).epoch_from, 2::bigint, 'a later epoch with no new row keeps the last one');

-- Facts that change during a run make it retry.
SELECT public.alloc_run_begin('org_ar', '2026-11-01', '2026-11-30', ARRAY['application'], 'engine-test.1') AS run3 \gset
INSERT INTO public.allocation (org_id, alloc_run_id, cell_key, dimension, target_type, method, amount, unrounded_amount, confidence)
SELECT 'org_ar', :'run3', cell_key, 'application', 'unattributed', 'unattributed', cost_usage, cost_usage, 'high'
FROM public.alloc_cell WHERE alloc_run_id = :'run3';
SET LOCAL ROLE authenticated;
SELECT ar.ingest(:'conn', repeat('6', 64), jsonb_build_array(ar.cost('2026-11-12', 'apikey_K2', '0.10'))) AS late \gset
RESET ROLE;
SELECT throws_ok(format($$SELECT public.alloc_run_commit('org_ar', %L)$$, :'run3'), '40001', NULL,
  'cost facts that changed during the run fail the commit with a retryable error');
SELECT throws_ok($$SELECT ar.now_check(NULL, 'public.alloc_run_must_commit')$$, '23514', NULL, 'and a run left open fails the transaction');

-- ---------------------------------------------------------------------------
-- 5. Access
-- ---------------------------------------------------------------------------
SET CONSTRAINTS ALL DEFERRED;
SELECT is((SELECT count(*)::int FROM unnest(ARRAY[
    'public.alloc_run_begin(text, date, date, text[], text)',
    'public.alloc_run_commit(text, uuid, timestamptz, timestamptz)']) f
  WHERE has_function_privilege('authenticated', f, 'EXECUTE') OR has_function_privilege('anon', f, 'EXECUTE')), 0,
  'users cannot start or commit runs');
SELECT is((SELECT count(*)::int FROM unnest(ARRAY['alloc_run', 'alloc_epoch', 'alloc_cell', 'cell_factor', 'allocation']) t,
                  unnest(ARRAY['INSERT', 'UPDATE', 'DELETE']) p
           WHERE has_table_privilege('authenticated', 'public.' || t, p) OR has_table_privilege('anon', 'public.' || t, p)), 0,
  'nobody writes these tables directly');
SET LOCAL ROLE authenticated;
SELECT ar.login('d1d1d1d1-0000-0000-0000-000000000002');
SELECT ok((SELECT count(*) FROM public.allocation WHERE org_id = 'org_ar') > 0
      AND (SELECT count(*) FROM public.alloc_epoch WHERE org_id = 'org_ar') = 2
      AND (public.cell_factor_at('org_ar', :'cell_k1', 2)).f = 0.9, 'members read runs, epochs, factors and allocation');
SELECT ar.login('d2d2d2d2-0000-0000-0000-000000000001');
SELECT is((SELECT count(*)::int FROM public.allocation) + (SELECT count(*)::int FROM public.alloc_run)
        + (SELECT count(*)::int FROM public.cell_factor) + (SELECT count(*)::int FROM public.alloc_cell), 0, 'other orgs see nothing');
RESET ROLE;

SELECT * FROM finish();
ROLLBACK;
