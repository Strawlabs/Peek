-- Phase 1 W3.4: an allocation run as the real peek_ingest_worker login over
-- dblink (its checks use session_user, which no test session can fake). The
-- worker allocates only inside a REPEATABLE READ transaction bound to a task
-- it holds a live lease on, and only that task's org. The fixture is
-- committed and deleted again (also at the start, in case a run stopped
-- midway). Needs the local worker password from supabase/seed.sql.
-- A worker running against the same database (scripts/dev-worker.sh) leases
-- this test's tasks too: run it with scripts/dev-worker.sh test-db.
CREATE EXTENSION IF NOT EXISTS pgtap WITH SCHEMA extensions;
CREATE EXTENSION IF NOT EXISTS dblink WITH SCHEMA extensions;

-- Cost facts are never deleted; the fixture's are, with the guard lifted for
-- this one transaction. Deleting the org also cascades through its committed
-- allocation rows, which name a binding (checked at commit, W3.4).
BEGIN;
ALTER TABLE public.cost_fact DISABLE TRIGGER cost_fact_guard;
DELETE FROM public.organizations WHERE id IN ('org_aw', 'org_aw_out');
DELETE FROM auth.users WHERE id = 'e4e4e4e4-0000-0000-0000-000000000001';
SET CONSTRAINTS ALL IMMEDIATE;
ALTER TABLE public.cost_fact ENABLE TRIGGER cost_fact_guard;
COMMIT;

-- ---------------------------------------------------------------------------
-- Fixture: one connector with a stored key; 2026-11-10: K1 $4.00 bound
-- exclusively to App A, K2 $1.50 unbound. A second org with nothing in it.
-- ---------------------------------------------------------------------------
BEGIN;
INSERT INTO auth.users (id, email, raw_user_meta_data) VALUES ('e4e4e4e4-0000-0000-0000-000000000001', 'owner@aw.test', '{}');
INSERT INTO public.organizations (id, name) VALUES ('org_aw', 'Allocating Org'), ('org_aw_out', 'Other');
INSERT INTO public.org_members (org_id, user_id, role) VALUES ('org_aw', 'e4e4e4e4-0000-0000-0000-000000000001', 'owner');
SELECT set_config('request.jwt.claims', json_build_object('sub', 'e4e4e4e4-0000-0000-0000-000000000001', 'role', 'authenticated',
  'amr', json_build_array(json_build_object('method', 'password', 'timestamp', floor(extract(epoch FROM now()))::bigint - 10)))::text, true);
CREATE FUNCTION pg_temp.env(tag text) RETURNS jsonb LANGUAGE sql AS $$
  SELECT jsonb_build_object('scheme', 'peek.envelope.v1', 'kek_ref', 'local:dev',
    'wrapped_dek', encode(extensions.digest(tag, 'sha512') || extensions.gen_random_bytes(320), 'base64'),
    'nonce', encode(extensions.gen_random_bytes(12), 'base64'),
    'ciphertext', encode(convert_to('sealed:' || tag, 'UTF8') || extensions.gen_random_bytes(16), 'base64'));
$$;
CREATE FUNCTION pg_temp.cost(day text, k text, amount text) RETURNS jsonb LANGUAGE sql AS $$
  SELECT jsonb_build_object('usage_date', day, 'model', 'claude-test-model', 'product', 'messages_api', 'workspace_id', 'wrkspc_AW',
    'api_key_id', k, 'service_tier', 'standard', 'cost_type', 'tokens', 'amount', amount, 'currency', 'USD',
    'mapping_version', 3, 'dedupe_key', day || k);
$$;
SET LOCAL ROLE authenticated;
SELECT public.connector_register('org_aw', 'anthropic', 'anthropic_console', 'AW', 'api_key', 'sk-ant-admin01-…aaaw',
  encode(extensions.digest('aw', 'sha256'), 'hex'), 'ant-aw-1', '[{"adapter":"analytics_usage","status":"ok"},{"adapter":"analytics_cost","status":"ok"}]') AS conn \gset
SELECT public.credential_store('org_aw', :'conn', gen_random_uuid(), pg_temp.env('aw'), 'fp',
  encode(extensions.digest('aw', 'sha256'), 'hex'), 'ant-aw-1') IS NOT NULL AS stored \gset
SELECT public.connector_ingest('org_aw', :'conn', jsonb_build_object(
    'manifest', jsonb_build_object('sha256', repeat('a', 63) || 'e', 'period_start', '2026-11-01', 'period_end', '2026-11-30'),
    'family', 'anthropic_console', 'runs', '[]'::jsonb, 'usage', '[]'::jsonb, 'costs', jsonb_build_array(
      pg_temp.cost('2026-11-10', 'apikey_AW1', '4.00'), pg_temp.cost('2026-11-10', 'apikey_AW2', '1.50')))) IS NOT NULL AS loaded \gset
SELECT public.application_create('org_aw', 'App A') AS app_a \gset
RESET ROLE;
INSERT INTO public.principal_binding (org_id, subject_type, subject_id, target_type, target_id, mode, state, valid_days, attested_by, attested_on)
SELECT 'org_aw', 'principal', id, 'application', :'app_a', 'exclusive', 'active', daterange('2026-11-01', '2026-12-01'),
       'e4e4e4e4-0000-0000-0000-000000000001', '2026-11-01'
FROM public.principal WHERE org_id = 'org_aw' AND external_subject = 'apikey_AW1';
COMMIT;

-- Storing planned the schedule; set it aside so this test controls the queue.
UPDATE public.ingest_task SET status = 'cancelled', finished_at = now() WHERE org_id = 'org_aw' AND status = 'queued';
UPDATE public.connector SET next_run_at = now() + interval '30 days' WHERE org_id = 'org_aw';
SELECT public.ingest_enqueue('org_aw', :'conn', 'manual', '2026-11-01', '2026-11-30', '2000-01-01 00:00Z') AS task \gset

SELECT extensions.dblink_connect('aw', format('host=%s port=%s dbname=%s user=peek_ingest_worker password=peek-local-worker',
  host(inet_server_addr()), inet_server_port(), current_database()));
CREATE FUNCTION pg_temp.wq(q text) RETURNS text LANGUAGE sql AS $$ SELECT r FROM extensions.dblink('aw', q) AS t(r text) $$;
-- One statement list in a fresh REPEATABLE READ transaction on the worker's
-- connection; rolled back if it fails, so the next check starts clean.
CREATE FUNCTION pg_temp.wtx(q text) RETURNS text LANGUAGE plpgsql AS $$
DECLARE r text;
BEGIN
  PERFORM extensions.dblink_exec('aw', 'BEGIN ISOLATION LEVEL REPEATABLE READ');
  BEGIN
    r := pg_temp.wq(q);
  EXCEPTION WHEN OTHERS THEN
    PERFORM extensions.dblink_exec('aw', 'ROLLBACK');
    RAISE;
  END;
  PERFORM extensions.dblink_exec('aw', 'ROLLBACK');
  RETURN r;
END $$;

BEGIN;
SELECT plan(12);

SELECT is(pg_temp.wq('SELECT session_user::text'), 'peek_ingest_worker', 'connected as the worker login');
SELECT throws_ok($$SELECT pg_temp.wq('SELECT public.alloc_run_begin(''org_aw'', ''2026-11-01'', ''2026-11-30'', ''{application}'', ''t'')::text')$$,
  '25000', NULL, 'an allocation run is one REPEATABLE READ transaction');
SELECT throws_ok($$SELECT pg_temp.wtx('SELECT public.alloc_run_begin(''org_aw'', ''2026-11-01'', ''2026-11-30'', ''{application}'', ''t'')::text')$$,
  '42501', NULL, 'without a task bound to the transaction, the worker cannot start a run');

SELECT is(pg_temp.wq('SELECT (public.worker_lease(''w-alloc'', 300)->''task''->>''id'')'), :'task', 'the worker leases the task');
SELECT throws_ok(format($$SELECT pg_temp.wtx('SELECT public.worker_begin(''%s'', ''local''); SELECT public.alloc_run_begin(''org_aw_out'', ''2026-11-01'', ''2026-11-30'', ''{application}'', ''t'')::text')$$, :'task'),
  '42501', NULL, 'bound to a task, it cannot start a run for another org');
SELECT throws_ok(format($$SELECT pg_temp.wtx('SELECT public.worker_begin(''%s'', ''local''); SELECT public.prepare_scope_day_coverage(''org_aw_out'', gen_random_uuid(), ''2026-11-01'', ''2026-11-30'', ''application'')::text')$$, :'task'),
  '42501', NULL, 'nor prepare coverage for another org');

-- A whole run, as the driver makes it: begin, coverage, eligibility, rows, commit.
SELECT extensions.dblink_exec('aw', 'BEGIN ISOLATION LEVEL REPEATABLE READ') IS NOT NULL AS b1 \gset
SELECT pg_temp.wq(format('SELECT public.worker_begin(%L, ''local'')', :'task')) AS bound \gset
SELECT pg_temp.wq($q$SELECT public.alloc_run_begin('org_aw', '2026-11-01', '2026-11-30', '{application,person}', 'alloc-v1.0')::text$q$) AS run \gset
SELECT pg_temp.wq(format($q$SELECT public.prepare_scope_day_coverage('org_aw', %L, '2026-11-01', '2026-11-30', d)::text
  FROM unnest('{application,person}'::text[]) d ORDER BY d DESC LIMIT 1$q$, :'run')) AS cov \gset
SELECT is(pg_temp.wq(format($q$SELECT public.alloc_rows_insert('org_aw', %1$L, (
  SELECT jsonb_agg(jsonb_build_object('cell_key', e.cell_key, 'dimension', e.dimension,
    'target_type', CASE WHEN e.target_id IS NULL THEN 'unattributed' ELSE e.dimension END, 'target_id', e.target_id,
    'method', CASE WHEN e.target_id IS NULL THEN 'unattributed' ELSE 'direct_1to1' END, 'binding_id', e.binding_id,
    'amount', e.cost_usage, 'unrounded_amount', e.cost_usage, 'confidence', CASE WHEN e.target_id IS NULL THEN 'low' ELSE 'high' END))
  FROM public.alloc_cell_eligibility('org_aw', %1$L) e))::text$q$, :'run')), '4', 'the worker reads eligibility and writes the rows');
SELECT is(pg_temp.wq(format($q$SELECT public.alloc_run_commit('org_aw', %L)::text$q$, :'run')), '1', 'and commits the run as epoch 1');
SELECT extensions.dblink_exec('aw', 'COMMIT') IS NOT NULL AS c1 \gset

SELECT is((SELECT (status, calc_version)::text FROM public.alloc_run WHERE id = :'run'), '(committed,alloc-v1.0)', 'the run is committed');
SELECT is((SELECT array_agg((dimension, target_type, method, amount)::text ORDER BY dimension, amount DESC)::text FROM public.allocation WHERE alloc_run_id = :'run'),
  '{"(application,application,direct_1to1,4.000000)","(application,unattributed,unattributed,1.500000)","(person,unattributed,unattributed,4.000000)","(person,unattributed,unattributed,1.500000)"}',
  'K1''s cost is App A''s; the rest, and every person, is Unattributed');
SELECT throws_ok($$SELECT pg_temp.wq('SELECT count(*)::text FROM public.allocation')$$, '42501', NULL, 'the worker cannot read the allocation table');

SELECT pg_temp.wq(format($q$SELECT public.worker_finish(%L, 'succeeded')$q$, :'task')) AS finished \gset
SELECT throws_ok(format($$SELECT pg_temp.wtx('SELECT public.worker_begin(''%s'', ''local''); SELECT public.alloc_run_begin(''org_aw'', ''2026-11-01'', ''2026-11-30'', ''{application}'', ''t'')::text')$$, :'task'),
  '55000', NULL, 'once the task is finished, the worker cannot allocate for it');

SELECT * FROM finish();
ROLLBACK;

SELECT extensions.dblink_disconnect('aw');
-- Cost facts are never deleted; the fixture's are, with the guard lifted for
-- this one transaction.
BEGIN;
ALTER TABLE public.cost_fact DISABLE TRIGGER cost_fact_guard;
DELETE FROM public.organizations WHERE id IN ('org_aw', 'org_aw_out');
DELETE FROM auth.users WHERE id = 'e4e4e4e4-0000-0000-0000-000000000001';
SET CONSTRAINTS ALL IMMEDIATE;
ALTER TABLE public.cost_fact ENABLE TRIGGER cost_fact_guard;
COMMIT;
