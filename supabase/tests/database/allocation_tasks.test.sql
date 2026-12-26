-- Allocation-only tasks (20270116000000): a binding change queues a
-- re-allocation of the days it touches, and the worker runs it with no
-- connector and no key. Lease and finish are checked as the real
-- peek_ingest_worker login over dblink (they check session_user). The
-- fixture is committed and deleted again (also at the start, in case a run
-- stopped midway). Run with scripts/dev-worker.sh test-db, so a running dev
-- worker does not lease this test's tasks.
CREATE EXTENSION IF NOT EXISTS pgtap WITH SCHEMA extensions;
CREATE EXTENSION IF NOT EXISTS dblink WITH SCHEMA extensions;

BEGIN;
ALTER TABLE public.cost_fact DISABLE TRIGGER cost_fact_guard;
DELETE FROM public.organizations WHERE id IN ('org_at', 'org_at_empty');
DELETE FROM auth.users WHERE id = 'e5e5e5e5-0000-0000-0000-000000000001';
SET CONSTRAINTS ALL IMMEDIATE;
ALTER TABLE public.cost_fact ENABLE TRIGGER cost_fact_guard;
COMMIT;

-- ---------------------------------------------------------------------------
-- Fixture: org_at has a Console connector with a stored key and usage cost
-- on 2026-11-10 (key K1) and 2026-11-20 (K2); org_at_empty has no cost.
-- ---------------------------------------------------------------------------
BEGIN;
INSERT INTO auth.users (id, email, raw_user_meta_data) VALUES ('e5e5e5e5-0000-0000-0000-000000000001', 'owner@at.test', '{}');
INSERT INTO public.organizations (id, name) VALUES ('org_at', 'Re-allocating Org'), ('org_at_empty', 'No Cost Org');
INSERT INTO public.org_members (org_id, user_id, role) VALUES
  ('org_at', 'e5e5e5e5-0000-0000-0000-000000000001', 'owner'), ('org_at_empty', 'e5e5e5e5-0000-0000-0000-000000000001', 'owner');
SELECT set_config('request.jwt.claims', json_build_object('sub', 'e5e5e5e5-0000-0000-0000-000000000001', 'role', 'authenticated',
  'amr', json_build_array(json_build_object('method', 'password', 'timestamp', floor(extract(epoch FROM now()))::bigint - 10)))::text, true);
CREATE FUNCTION pg_temp.env(tag text) RETURNS jsonb LANGUAGE sql AS $$
  SELECT jsonb_build_object('scheme', 'peek.envelope.v1', 'kek_ref', 'local:dev',
    'wrapped_dek', encode(extensions.digest(tag, 'sha512') || extensions.gen_random_bytes(320), 'base64'),
    'nonce', encode(extensions.gen_random_bytes(12), 'base64'),
    'ciphertext', encode(convert_to('sealed:' || tag, 'UTF8') || extensions.gen_random_bytes(16), 'base64'));
$$;
CREATE FUNCTION pg_temp.cost(day text, k text, amount text) RETURNS jsonb LANGUAGE sql AS $$
  SELECT jsonb_build_object('usage_date', day, 'model', 'claude-test-model', 'product', 'messages_api', 'workspace_id', 'wrkspc_AT',
    'api_key_id', k, 'service_tier', 'standard', 'cost_type', 'tokens', 'amount', amount, 'currency', 'USD',
    'mapping_version', 3, 'dedupe_key', day || k);
$$;
SET LOCAL ROLE authenticated;
SELECT public.connector_register('org_at', 'anthropic', 'anthropic_console', 'AT', 'api_key', 'sk-ant-admin01-…aaat',
  encode(extensions.digest('at', 'sha256'), 'hex'), 'ant-at-1', '[{"adapter":"analytics_usage","status":"ok"},{"adapter":"analytics_cost","status":"ok"}]') AS conn \gset
SELECT public.credential_store('org_at', :'conn', gen_random_uuid(), pg_temp.env('at'), 'fp',
  encode(extensions.digest('at', 'sha256'), 'hex'), 'ant-at-1') IS NOT NULL AS stored \gset
SELECT public.connector_ingest('org_at', :'conn', jsonb_build_object(
    'manifest', jsonb_build_object('sha256', repeat('b', 63) || 'e', 'period_start', '2026-11-01', 'period_end', '2026-11-30'),
    'family', 'anthropic_console', 'runs', '[]'::jsonb, 'usage', '[]'::jsonb, 'costs', jsonb_build_array(
      pg_temp.cost('2026-11-10', 'apikey_AT1', '4.00'), pg_temp.cost('2026-11-20', 'apikey_AT2', '1.50')))) IS NOT NULL AS loaded \gset
SELECT public.application_create('org_at', 'App A') AS app_a \gset
SELECT public.application_create('org_at_empty', 'App E') AS app_e \gset
RESET ROLE;
COMMIT;

-- Storing planned the schedule; set it aside so this test controls the queue.
UPDATE public.ingest_task SET status = 'cancelled', finished_at = now() WHERE org_id = 'org_at' AND status = 'queued';
UPDATE public.connector SET next_run_at = now() + interval '30 days' WHERE org_id = 'org_at';
SELECT id AS k1 FROM public.principal WHERE org_id = 'org_at' AND external_subject = 'apikey_AT1' \gset
SELECT id AS k2 FROM public.principal WHERE org_id = 'org_at' AND external_subject = 'apikey_AT2' \gset

SELECT extensions.dblink_connect('at', format('host=%s port=%s dbname=%s user=peek_ingest_worker password=peek-local-worker',
  host(inet_server_addr()), inet_server_port(), current_database()));
CREATE FUNCTION pg_temp.wq(q text) RETURNS text LANGUAGE sql AS $$ SELECT r FROM extensions.dblink('at', q) AS t(r text) $$;
CREATE FUNCTION pg_temp.queued(org text) RETURNS text LANGUAGE sql AS $$
  SELECT string_agg(format('%s..%s', window_start, window_end), ',' ORDER BY created_at)
  FROM public.ingest_task WHERE org_id = org AND kind = 'allocate' AND status = 'queued';
$$;

-- Autocommit from here: the worker's own connection must see what is queued.
SELECT plan(24);

-- 1. Shape
SELECT throws_ok($$INSERT INTO public.ingest_task (org_id, connector_id, kind, window_start, window_end, priority)
  VALUES ('org_at', NULL, 'manual', '2026-11-01', '2026-11-02', 0)$$, '23514', NULL, 'a connector task needs its connector');
SELECT throws_ok(format($$INSERT INTO public.ingest_task (org_id, connector_id, kind, window_start, window_end, priority)
  VALUES ('org_at', %L, 'allocate', '2026-11-01', '2026-11-02', 0)$$, :'conn'), '23514', NULL, 'an allocate task has no connector');
SELECT throws_ok($$INSERT INTO public.ingest_task (org_id, connector_id, kind, priority) VALUES ('org_at', NULL, 'allocate', 0)$$,
  '23514', NULL, 'an allocate task has a window');
SELECT ok(NOT has_function_privilege('authenticated', 'public.ingest_allocate_request(text, date, date, text)', 'EXECUTE')
      AND NOT has_function_privilege('service_role', 'public.ingest_allocate_request(text, date, date, text)', 'EXECUTE'),
  'only triggers queue a re-allocation');
SELECT is(pg_temp.queued('org_at'), NULL, 'loading usage queues no re-allocation (the sync allocates)');

-- 2. A binding change queues the days it touches, up to today.
INSERT INTO public.principal_binding (org_id, subject_type, subject_id, target_type, target_id, mode, state, valid_days, attested_by, attested_on)
VALUES ('org_at', 'principal', :'k1', 'application', :'app_a', 'exclusive', 'proposed', daterange('2026-11-05', '2026-11-15'), NULL, NULL);
SELECT is(pg_temp.queued('org_at'), NULL, 'a proposed binding attributes nothing, so nothing is queued');

INSERT INTO public.principal_binding (org_id, subject_type, subject_id, target_type, target_id, mode, state, valid_days, attested_by, attested_on)
VALUES ('org_at', 'principal', :'k1', 'application', :'app_a', 'exclusive', 'active', daterange('2026-11-08', '2027-02-01'),
        'e5e5e5e5-0000-0000-0000-000000000001', '2026-11-08')
RETURNING id AS b1 \gset
SELECT is(pg_temp.queued('org_at'), format('2026-11-08..%s', least(date '2027-01-31', (now() AT TIME ZONE 'UTC')::date)),
  'attesting queues one task from the first bound day to today');
SELECT is((SELECT (priority, run_after > now(), requested_by IS NULL)::text FROM public.ingest_task WHERE org_id = 'org_at' AND kind = 'allocate'),
  '(1,t,t)', 'it waits a moment, so edits made together share one run');

INSERT INTO public.principal_binding (org_id, subject_type, subject_id, target_type, target_id, mode, state, valid_days, attested_by, attested_on)
VALUES ('org_at', 'principal', :'k2', 'application', :'app_a', 'exclusive', 'active', daterange('2026-11-02', '2026-11-25'),
        'e5e5e5e5-0000-0000-0000-000000000001', '2026-11-08');
SELECT is(pg_temp.queued('org_at'), format('2026-11-02..%s', least(date '2027-01-31', (now() AT TIME ZONE 'UTC')::date)),
  'a second change widens the waiting task instead of queuing another');
SELECT is((SELECT result -> 'reasons' FROM public.ingest_task WHERE org_id = 'org_at' AND kind = 'allocate' AND status = 'queued'),
  '["binding:insert"]'::jsonb, 'and records why it was queued');

INSERT INTO public.principal_binding (org_id, subject_type, subject_id, target_type, target_id, mode, state, valid_days, attested_by, attested_on)
VALUES ('org_at_empty', 'principal', gen_random_uuid(), 'application', :'app_e', 'exclusive', 'active', daterange('2026-11-08', '2026-11-20'),
        'e5e5e5e5-0000-0000-0000-000000000001', '2026-11-08');
SELECT is(pg_temp.queued('org_at_empty'), NULL, 'an org with no usage cost in those days queues nothing');

-- 3. Leasing as the worker: no connector, no key, no key-use audit.
UPDATE public.ingest_task SET priority = 0, run_after = '2000-01-01' WHERE org_id = 'org_at' AND kind = 'allocate' AND status = 'queued'
RETURNING id AS task \gset
SELECT is(pg_temp.wq('SELECT session_user::text'), 'peek_ingest_worker', 'connected as the worker login');
SELECT pg_temp.wq('SELECT public.worker_lease(''w-at'', 300)::text')::jsonb AS lease \gset
SELECT is((:'lease'::jsonb) #>> '{task,id}', :'task', 'the worker leases the allocate task');
SELECT is(jsonb_build_array((:'lease'::jsonb) -> 'connector', (:'lease'::jsonb) -> 'credential', (:'lease'::jsonb) #> '{task,connector_id}'),
  '[null, null, null]'::jsonb, 'with no connector and no credential envelope');
SELECT is((SELECT count(*)::int FROM public.audit_events WHERE org_id = 'org_at' AND action = 'credential.used' AND payload ->> 'task_id' = :'task'),
  0, 'and records no use of a key');
SELECT is(pg_temp.wq(format('BEGIN ISOLATION LEVEL REPEATABLE READ; SELECT public.worker_begin(%L, ''local'')', :'task')), 'org_at',
  'the task binds the worker to its org, so it may allocate there');
SELECT extensions.dblink_exec('at', 'ROLLBACK') IS NOT NULL AS rb \gset

-- 4. A change while it runs queues a new task, which waits for the running one.
BEGIN;
SELECT set_config('request.jwt.claims', json_build_object('sub', 'e5e5e5e5-0000-0000-0000-000000000001', 'role', 'authenticated',
  'amr', json_build_array(json_build_object('method', 'password', 'timestamp', floor(extract(epoch FROM now()))::bigint - 10)))::text, true);
SET LOCAL ROLE authenticated;
SELECT public.binding_revoke('org_at', :'b1', 'wrong key', NULL) IS NOT NULL AS revoked \gset
COMMIT;
SELECT is(pg_temp.queued('org_at'), format('2026-11-08..%s', least(date '2027-01-31', (now() AT TIME ZONE 'UTC')::date)),
  'revoking queues the days the binding covered');
SELECT is((SELECT result -> 'reasons' FROM public.ingest_task WHERE org_id = 'org_at' AND kind = 'allocate' AND status = 'queued'),
  '["binding:update"]'::jsonb, 'as an update');
UPDATE public.ingest_task SET priority = 0, run_after = '2000-01-01' WHERE org_id = 'org_at' AND kind = 'allocate' AND status = 'queued'
RETURNING id AS task2 \gset
SELECT isnt(pg_temp.wq('SELECT coalesce(public.worker_lease(''w-at2'', 300) #>> ''{task,id}'', ''none'')'), :'task2',
  'a second allocate task for the org is not leased while one runs');

-- 5. Finishing: succeeded keeps the reasons; a failure raises an org alert
-- and touches no connector; a key cannot be rejected.
SELECT throws_ok(format($$SELECT pg_temp.wq('SELECT public.worker_finish(''%s'', ''auth_failed'')::text')$$, :'task'),
  '22023', NULL, 'an allocate task uses no key, so it cannot be rejected');
SELECT is(pg_temp.wq(format($q$SELECT public.worker_finish(%L, 'succeeded', '{"allocation":{"epoch":1}}')$q$, :'task')), 'succeeded', 'it succeeds');
SELECT is((SELECT result FROM public.ingest_task WHERE id = :'task'), '{"allocation":{"epoch":1},"reasons":["binding:insert"]}'::jsonb,
  'with what the run did and why it was queued');
SELECT is(pg_temp.wq('SELECT public.worker_lease(''w-at3'', 300) #>> ''{task,id}'''), :'task2', 'then the waiting task is leased');
-- (finish on the worker's connection first: a statement's snapshot is taken before it calls out)
SELECT pg_temp.wq(format($q$SELECT public.worker_finish(%L, 'failed', NULL, '{"kind":"allocation","code":"23514"}')$q$, :'task2')) AS failed_status \gset
SELECT is(:'failed_status' || '/' || (SELECT count(*) FROM public.ingest_alert WHERE org_id = 'org_at' AND connector_id IS NULL AND kind = 'task_dead')
          || '/' || (SELECT consecutive_failures FROM public.connector WHERE org_id = 'org_at'),
  'failed/1/0', 'a failed run raises one org-level alert and counts nothing against the connector');

SELECT * FROM finish();

SELECT extensions.dblink_disconnect('at');
BEGIN;
ALTER TABLE public.cost_fact DISABLE TRIGGER cost_fact_guard;
DELETE FROM public.organizations WHERE id IN ('org_at', 'org_at_empty');
DELETE FROM auth.users WHERE id = 'e5e5e5e5-0000-0000-0000-000000000001';
SET CONSTRAINTS ALL IMMEDIATE;
ALTER TABLE public.cost_fact ENABLE TRIGGER cost_fact_guard;
COMMIT;
