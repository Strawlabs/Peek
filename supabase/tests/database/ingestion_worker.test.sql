-- The worker's path (W2.4), run as the real peek_ingest_worker login over
-- dblink: its checks use session_user, which no test session can fake, and
-- that is the point. The worker must see the fixture, so it is committed and
-- deleted again at the end (and at the start, in case a run stopped midway).
-- Needs the local worker password from supabase/seed.sql.
-- A worker running against the same database (scripts/dev-worker.sh) leases
-- this test's tasks too: run it with scripts/dev-worker.sh test-db.
CREATE EXTENSION IF NOT EXISTS pgtap WITH SCHEMA extensions;
CREATE EXTENSION IF NOT EXISTS dblink WITH SCHEMA extensions;

DELETE FROM public.organizations WHERE id IN ('org_wk', 'org_wk_out');
DELETE FROM auth.users WHERE id = 'e1e1e1e1-0000-0000-0000-000000000001';

-- ---------------------------------------------------------------------------
-- Fixture: three connectors with stored keys. A and B read the same provider
-- organization (ant-wk-1); C reads another.
-- ---------------------------------------------------------------------------
BEGIN;
INSERT INTO auth.users (id, email, raw_user_meta_data) VALUES ('e1e1e1e1-0000-0000-0000-000000000001', 'owner@wk.test', '{}');
INSERT INTO public.organizations (id, name) VALUES ('org_wk', 'Worker Org'), ('org_wk_out', 'Other');
INSERT INTO public.org_members (org_id, user_id, role) VALUES ('org_wk', 'e1e1e1e1-0000-0000-0000-000000000001', 'owner');
SELECT set_config('request.jwt.claims', json_build_object('sub', 'e1e1e1e1-0000-0000-0000-000000000001', 'role', 'authenticated',
  'amr', json_build_array(json_build_object('method', 'password', 'timestamp', floor(extract(epoch FROM now()))::bigint - 10)))::text, true);
CREATE FUNCTION pg_temp.env(tag text) RETURNS jsonb LANGUAGE sql AS $$
  SELECT jsonb_build_object('scheme', 'peek.envelope.v1', 'kek_ref', 'local:dev',
    'wrapped_dek', encode(extensions.digest(tag, 'sha512') || extensions.gen_random_bytes(320), 'base64'),
    'nonce', encode(extensions.gen_random_bytes(12), 'base64'),
    'ciphertext', encode(convert_to('sealed:' || tag, 'UTF8') || extensions.gen_random_bytes(16), 'base64'));
$$;
CREATE FUNCTION pg_temp.sha(t text) RETURNS text LANGUAGE sql AS $$ SELECT encode(extensions.digest(t, 'sha256'), 'hex') $$;
SET LOCAL ROLE authenticated;
SELECT public.connector_register('org_wk', 'anthropic', 'anthropic_console', 'WK A', 'api_key', 'sk-ant-admin01-…aaaa',
  encode(extensions.digest('wk-a', 'sha256'), 'hex'), 'ant-wk-1', '[{"adapter":"analytics_usage","status":"ok"}]') AS a \gset
SELECT public.connector_register('org_wk', 'anthropic', 'anthropic_console', 'WK B', 'api_key', 'sk-ant-admin01-…bbbb',
  encode(extensions.digest('wk-b', 'sha256'), 'hex'), 'ant-wk-1', '[{"adapter":"analytics_usage","status":"ok"}]') AS b \gset
SELECT public.connector_register('org_wk', 'anthropic', 'anthropic_console', 'WK C', 'api_key', 'sk-ant-admin01-…cccc',
  encode(extensions.digest('wk-c', 'sha256'), 'hex'), 'ant-wk-2', '[{"adapter":"analytics_usage","status":"ok"}]') AS c \gset
RESET ROLE;
SET LOCAL ROLE authenticated;
SELECT public.credential_store('org_wk', :'a', gen_random_uuid(), pg_temp.env('a'), 'fp',
  encode(extensions.digest('wk-a', 'sha256'), 'hex'), 'ant-wk-1') IS NOT NULL AS ok_a \gset
SELECT public.credential_store('org_wk', :'b', gen_random_uuid(), pg_temp.env('b'), 'fp',
  encode(extensions.digest('wk-b', 'sha256'), 'hex'), 'ant-wk-1') IS NOT NULL AS ok_b \gset
SELECT public.credential_store('org_wk', :'c', gen_random_uuid(), pg_temp.env('c'), 'fp',
  encode(extensions.digest('wk-c', 'sha256'), 'hex'), 'ant-wk-2') IS NOT NULL AS ok_c \gset
RESET ROLE;
COMMIT;

-- Storing planned the schedule; set it aside so this test controls the queue:
-- the history it queued counts as loaded, the rest is cancelled. Test tasks
-- run_after 2000-01-01, so they come before anything else queued.
UPDATE public.ingest_task SET status = 'succeeded', finished_at = now() WHERE org_id = 'org_wk' AND kind = 'backfill' AND status = 'queued';
UPDATE public.ingest_task SET status = 'cancelled', finished_at = now() WHERE org_id = 'org_wk' AND status = 'queued';
UPDATE public.connector SET next_run_at = now() + interval '30 days' WHERE org_id = 'org_wk';
SELECT public.ingest_enqueue('org_wk', :'a', 'manual', '2026-10-01', '2026-10-31', '2000-01-01 00:00Z') AS a1 \gset
SELECT public.ingest_enqueue('org_wk', :'a', 'manual', '2026-09-01', '2026-09-30', '2000-01-01 00:01Z') AS a2 \gset
SELECT public.ingest_enqueue('org_wk', :'b', 'manual', '2026-10-01', '2026-10-31', '2000-01-01 00:02Z') AS b1 \gset
SELECT public.ingest_enqueue('org_wk', :'b', 'manual', '2026-09-01', '2026-09-30', '2000-01-01 00:05Z') AS b2 \gset
SELECT public.ingest_enqueue('org_wk', :'c', 'manual', '2026-10-01', '2026-10-31', '2000-01-01 00:03Z') AS c1 \gset

-- The worker's connection, over TCP so the password is checked.
SELECT extensions.dblink_connect('wk', format('host=%s port=%s dbname=%s user=peek_ingest_worker password=peek-local-worker',
  host(inet_server_addr()), inet_server_port(), current_database()));
CREATE FUNCTION pg_temp.wq(q text) RETURNS text LANGUAGE sql AS $$ SELECT r FROM extensions.dblink('wk', q) AS t(r text) $$;
CREATE FUNCTION pg_temp.lease() RETURNS jsonb LANGUAGE sql AS $$ SELECT pg_temp.wq('SELECT public.worker_lease(''w-test'', 300)::text')::jsonb $$;

SELECT plan(47);

SELECT is(pg_temp.wq('SELECT session_user::text'), 'peek_ingest_worker', 'connected as the worker login');

-- ---------------------------------------------------------------------------
-- 1. Leasing
-- ---------------------------------------------------------------------------
SELECT throws_ok($$SELECT pg_temp.wq('SELECT public.worker_lease(''w'', 10)::text')$$, '22023', NULL, 'leases are 60 s to 1 h');
SELECT pg_temp.lease() AS l1 \gset
SELECT is((:'l1'::jsonb) -> 'task' ->> 'id', :'a1', 'the oldest ready task is leased first');
SELECT is((:'l1'::jsonb) -> 'credential' -> 'envelope' ->> 'scheme', 'peek.envelope.v1', 'with its key envelope');
SELECT is((:'l1'::jsonb) -> 'connector' ->> 'external_org_id', 'ant-wk-1', 'and its connector');
SELECT is((SELECT (status, attempts, leased_by)::text FROM public.ingest_task WHERE id = :'a1'), '(leased,1,w-test)',
  'the task is leased and counted as an attempt');
SELECT is((SELECT count(*)::int FROM public.audit_events WHERE org_id = 'org_wk' AND action = 'credential.used'
             AND payload ->> 'task_id' = :'a1'), 1, 'each use of a stored key is audited');
SELECT is(pg_temp.lease() -> 'task' ->> 'id', :'c1',
  'while A runs, neither A''s next task nor B''s (same provider organization) is leased');
SELECT is(pg_temp.lease(), NULL::jsonb, 'with A and C running, nothing else is ready');

-- ---------------------------------------------------------------------------
-- 2. The task context
-- ---------------------------------------------------------------------------
SELECT throws_ok(format($$SELECT pg_temp.wq('SELECT public.connector_ingest(''org_wk'', ''%s'', ''{"manifest":{"sha256":"%s"},"runs":[],"usage":[],"costs":[]}''::jsonb)::text')$$, :'a', repeat('f', 64)), '42501', NULL,
  'without binding a task, the worker cannot load anything');
SELECT throws_ok(format($$SELECT pg_temp.wq('SELECT public.worker_begin(''%s'', ''local'')')$$, :'a2'), '55000', NULL,
  'a task that is not leased cannot be bound');
SELECT throws_ok(format($$SELECT pg_temp.wq('SELECT public.worker_begin(''%s'', ''supabase'')')$$, :'a1'), '22023', NULL,
  'the worker''s evidence is in Cloud Storage or a local folder');
SELECT extensions.dblink_exec('wk', 'BEGIN');
SELECT is(pg_temp.wq(format('SELECT public.worker_begin(%L, ''local'')', :'a1')), 'org_wk', 'binding returns the task''s org');
SELECT is(pg_temp.wq(format($q$SELECT (public.connector_ingest('org_wk', %L,
  '{"manifest":{"sha256":"%s"},"runs":[],"usage":[],"costs":[]}'::jsonb) IS NOT NULL)::text$q$, :'a', repeat('d', 64))), 'true',
  'the worker loads data for its task''s org');
SELECT extensions.dblink_exec('wk', 'COMMIT');
SELECT is((SELECT storage_backend FROM public.raw_manifest WHERE org_id = 'org_wk' AND sha256 = repeat('d', 64)), 'local',
  'and its evidence is recorded where the worker put it');
SELECT throws_ok(format($$SELECT pg_temp.wq('SELECT public.connector_ingest(''org_wk'', ''%s'', ''{"manifest":{"sha256":"%s"},"runs":[],"usage":[],"costs":[]}''::jsonb)::text')$$, :'a', repeat('f', 64)), '42501', NULL,
  'the binding ends with the transaction');
SELECT extensions.dblink_exec('wk', 'BEGIN');
SELECT pg_temp.wq(format('SELECT public.worker_begin(%L, ''local'')', :'c1'));
SELECT throws_ok(format($$SELECT pg_temp.wq('SELECT public.connector_ingest(''org_wk_out'', ''%s'', ''{"manifest":{"sha256":"%s"},"runs":[],"usage":[],"costs":[]}''::jsonb)::text')$$, :'c', repeat('e', 64)), '42501', NULL,
  'inside a task, the worker cannot load into another org');
SELECT extensions.dblink_exec('wk', 'ROLLBACK');
SELECT throws_ok($$SELECT pg_temp.wq('SELECT count(*)::text FROM public.connector_credential')$$, '42501', NULL,
  'the worker cannot read stored keys directly');
SELECT throws_ok($$SELECT pg_temp.wq('SELECT count(*)::text FROM public.ingest_task')$$, '42501', NULL, 'nor the queue');
SELECT throws_ok($$SELECT pg_temp.wq('SELECT public.ingest_plan()::text')$$, '42501', NULL, 'nor plan');
SELECT throws_ok(format($$SELECT pg_temp.wq('SELECT public.credential_revoke(''org_wk'', ''%s'')::text')$$, :'a'), '42501', NULL,
  'nor revoke a key');

-- ---------------------------------------------------------------------------
-- 3. Heartbeat and outcomes
-- ---------------------------------------------------------------------------
SELECT is(pg_temp.wq(format('SELECT public.worker_heartbeat(%L, 600)::text', :'a1')), 'true', 'a heartbeat extends the lease');
SELECT ok((SELECT lease_until > now() + interval '500 seconds' FROM public.ingest_task WHERE id = :'a1'), '(by the time asked)');
SELECT is(pg_temp.wq(format('SELECT public.worker_heartbeat(%L, 600)::text', :'a2')), 'false', 'but not for a task it does not hold');
SELECT throws_ok(format($$SELECT pg_temp.wq('SELECT public.worker_finish(''%s'', ''maybe'')')$$, :'a1'), '22023', NULL,
  'outcomes are a fixed list');

SELECT is(pg_temp.wq(format($q$SELECT public.worker_finish(%L, 'succeeded', '{"rows":3}'::jsonb)$q$, :'a1')), 'succeeded', 'success');
SELECT is((SELECT (status, result ->> 'rows', lease_until IS NULL)::text FROM public.ingest_task WHERE id = :'a1'), '(succeeded,3,t)',
  'records the result as an object and releases the lease');
SELECT is(pg_temp.wq(format($q$SELECT public.worker_finish(%L, 'failed')$q$, :'a1')), 'succeeded', 'a finished task stays finished');

SELECT is(pg_temp.lease() -> 'task' ->> 'id', :'a2', 'A is free again, and its next task runs');
SELECT clock_timestamp() AS before_retry \gset
SELECT is(pg_temp.wq(format($q$SELECT public.worker_finish(%L, 'retry', NULL, '{"kind":"rate_limited"}'::jsonb)$q$, :'a2')), 'queued',
  'a transient failure goes back to the queue');
-- worker_finish ran over dblink between the two wall-clock readings. (These
-- checks run outside a transaction, so now() here is later than the worker's
-- now(): with 0 s of jitter, run_after was just under now() + 2 minutes.)
SELECT ok((SELECT run_after BETWEEN :'before_retry'::timestamptz + interval '2 minutes' AND clock_timestamp() + interval '2 minutes 30 seconds'
           AND jsonb_typeof(last_error) = 'object' AND leased_by IS NULL FROM public.ingest_task WHERE id = :'a2'),
  'after 2 minutes (plus jitter) on the first attempt, keeping the error');

SELECT is(pg_temp.lease() -> 'task' ->> 'id', :'b1', 'B''s task runs once A is not running');
SELECT is(pg_temp.wq(format($q$SELECT public.worker_finish(%L, 'auth_failed', NULL, '{"kind":"unauthorized"}'::jsonb)$q$, :'b1')),
  'failed', 'a rejected key fails the task');
SELECT is((SELECT (schedule_state, schedule_paused_reason)::text FROM public.connector WHERE id = :'b'), '(paused,key_rejected)',
  'and pauses the connector');
SELECT is((SELECT status FROM public.ingest_task WHERE id = :'b2'), 'cancelled', 'cancelling what was queued');
SELECT is((SELECT severity FROM public.ingest_alert WHERE connector_id = :'b' AND kind = 'connector_paused'), 'critical',
  'with a critical alert');
SELECT public.ingest_enqueue('org_wk', :'b', 'incremental', '2026-11-01', '2026-11-03', '2000-01-01 00:06Z') AS b3 \gset
SELECT public.ingest_enqueue('org_wk', :'b', 'manual', '2026-11-01', '2026-11-03', '2000-01-01 00:07Z') AS b4 \gset
SELECT is(pg_temp.lease() -> 'task' ->> 'id', :'b4', 'a paused connector runs a manual sync, not its schedule');
SELECT pg_temp.wq(format($q$SELECT public.worker_finish(%L, 'succeeded')$q$, :'b4'));

UPDATE public.connector SET consecutive_failures = 4 WHERE id = :'c';
SELECT is(pg_temp.wq(format($q$SELECT public.worker_finish(%L, 'failed', NULL, '{"kind":"bad_request"}'::jsonb)$q$, :'c1')),
  'failed', 'a failure that retrying will not fix');
SELECT is((SELECT (schedule_state, schedule_paused_reason, consecutive_failures)::text FROM public.connector WHERE id = :'c'),
  '(paused,failing,5)', 'five failures in a row pause the connector');

UPDATE public.ingest_task SET run_after = '2000-01-01', max_attempts = 2 WHERE id = :'a2';
SELECT is(pg_temp.lease() -> 'task' ->> 'id', :'a2', '(A''s retried task, on its last attempt)');
SELECT is(pg_temp.wq(format($q$SELECT public.worker_finish(%L, 'retry', NULL, '{"kind":"server_error"}'::jsonb)$q$, :'a2')), 'dead',
  'a transient failure on the last attempt is dead');
SELECT is((SELECT kind FROM public.ingest_alert WHERE dedupe_key = 'task_dead:' || :'a2'), 'task_dead', 'and raises an alert');

-- A window cancelled by a pause holds back "History loaded" until it is loaded too.
SELECT public.ingest_enqueue('org_wk', :'a', 'backfill', '2026-07-01', '2026-07-31', '2000-01-01 00:08Z') AS a_jul \gset
UPDATE public.ingest_task SET status = 'cancelled', finished_at = now() WHERE id = :'a_jul';
SELECT public.ingest_enqueue('org_wk', :'a', 'backfill', '2026-08-01', '2026-08-31', '2000-01-01 00:08Z') AS a3 \gset
SELECT is(pg_temp.lease() -> 'task' ->> 'id', :'a3', '(A''s running history window)');
SELECT pg_temp.wq(format($q$SELECT public.worker_finish(%L, 'succeeded')$q$, :'a3'));
SELECT is((SELECT count(*)::int FROM public.ingest_alert WHERE connector_id = :'a' AND kind = 'backfill_done'), 0,
  'a cancelled window still waiting means history is not loaded yet');
SELECT public.ingest_enqueue('org_wk', :'a', 'backfill', '2026-07-01', '2026-07-31', '2000-01-01 00:09Z') AS a4 \gset
SELECT is(pg_temp.lease() -> 'task' ->> 'id', :'a4', '(the cancelled window, queued again)');
SELECT pg_temp.wq(format($q$SELECT public.worker_finish(%L, 'succeeded')$q$, :'a4'));
SELECT is((SELECT (severity, consecutive_failures)::text FROM public.ingest_alert JOIN public.connector ON connector.id = ingest_alert.connector_id
           WHERE connector_id = :'a' AND kind = 'backfill_done'), '(info,0)',
  'once it is loaded, "history loaded" is raised, and success resets the failure count');

-- An expired key is never leased out, not even for "Sync now".
UPDATE public.connector SET credential_expires_at = now() - interval '1 minute' WHERE id = :'a';
SELECT public.ingest_enqueue('org_wk', :'a', 'manual', '2026-12-01', '2026-12-02', '2000-01-01 00:10Z') AS a5 \gset
SELECT is(pg_temp.lease(), NULL::jsonb, 'a task for a connector whose key expired is not leased');

SELECT * FROM finish();

SELECT extensions.dblink_disconnect('wk');
DELETE FROM public.organizations WHERE id IN ('org_wk', 'org_wk_out');
DELETE FROM auth.users WHERE id = 'e1e1e1e1-0000-0000-0000-000000000001';
