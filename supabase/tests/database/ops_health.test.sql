-- The operator health check. Each case is judged at a time far in the future,
-- so real or demo activity in the database never counts as recent.
BEGIN;
CREATE EXTENSION IF NOT EXISTS pgtap WITH SCHEMA extensions;
SELECT plan(22);

SELECT ok(NOT has_function_privilege('authenticated', 'public.ops_health(timestamptz)', 'EXECUTE'), 'customers cannot call it');
SELECT ok(NOT has_function_privilege('anon', 'public.ops_health(timestamptz)', 'EXECUTE'), 'nor can visitors');
SELECT ok(has_function_privilege('service_role', 'public.ops_health(timestamptz)', 'EXECUTE'), 'the edge function can');

-- Only this test's connectors count below.
UPDATE public.connector SET credential_status = 'none' WHERE credential_status = 'stored';
DELETE FROM public.ingest_task WHERE status IN ('queued', 'leased');

INSERT INTO auth.users (id, email) VALUES ('0e0e0e0e-0000-0000-0000-000000000001', 'owner@ops.test');
INSERT INTO public.organizations (id, name) VALUES ('org_ops', 'Ops Org');
INSERT INTO public.org_members (org_id, user_id, role) VALUES ('org_ops', '0e0e0e0e-0000-0000-0000-000000000001', 'owner');
SELECT set_config('request.jwt.claims', '{"sub":"0e0e0e0e-0000-0000-0000-000000000001","role":"authenticated"}', true);
SET LOCAL ROLE authenticated;
SELECT public.connector_register('org_ops', 'anthropic', 'anthropic_console', 'Ops Console', 'api_key', 'sk-ant-admin01-…oooo',
  encode(extensions.digest('ops', 'sha256'), 'hex'), 'ant-ops', '[{"adapter":"analytics_usage","status":"ok"}]'::jsonb) AS con \gset
RESET ROLE;
UPDATE public.connector SET credential_status = 'stored', credential_stored_at = '2099-01-01 00:00Z' WHERE id = :'con';

CREATE FUNCTION pg_temp.ok_at(k text, t timestamptz DEFAULT '2099-01-01 12:00Z') RETURNS boolean LANGUAGE sql AS
$$ SELECT (public.ops_health(t) #>> ARRAY['checks', k, 'ok'])::boolean $$;
CREATE FUNCTION pg_temp.status_at(t timestamptz DEFAULT '2099-01-01 12:00Z') RETURNS text LANGUAGE sql AS
$$ SELECT public.ops_health(t) ->> 'status' $$;
CREATE FUNCTION pg_temp.ran(p_job text, p_status text, p_at timestamptz) RETURNS void LANGUAGE sql AS $$
  INSERT INTO cron.job_run_details (jobid, runid, status, start_time, end_time)
  SELECT jobid, (SELECT coalesce(max(runid), 0) + 1 FROM cron.job_run_details), p_status, p_at, p_at FROM cron.job WHERE jobname = p_job $$;

-- Scheduler
SELECT ok(NOT pg_temp.ok_at('scheduler'), 'no recent plan: the scheduler is down');
SELECT is(pg_temp.status_at(), 'down', 'and so is Peek');
SELECT pg_temp.ran('peek-ingest-plan', 'failed', '2099-01-01 11:58Z');
SELECT ok(NOT pg_temp.ok_at('scheduler'), 'a failed run does not count');
SELECT pg_temp.ran('peek-ingest-plan', 'succeeded', '2099-01-01 11:55Z');
SELECT ok(pg_temp.ok_at('scheduler'), 'a run 5 minutes ago is fine');
SELECT ok(NOT pg_temp.ok_at('scheduler', '2099-01-01 12:11Z'), 'after 15 minutes without one it is not');

-- Nightly checks
SELECT is(pg_temp.status_at(), 'attention', 'missing nightly checks need attention but are not an outage');
SELECT pg_temp.ran('peek-binding-checks', 'succeeded', '2099-01-01 02:30Z');
SELECT is(pg_temp.status_at(), 'ok', 'everything healthy');
SELECT pg_temp.ran('peek-binding-checks', 'failed', '2099-01-01 02:31Z');
SELECT ok(NOT pg_temp.ok_at('nightly_checks'), 'a failed night shows');
SELECT pg_temp.ran('peek-binding-checks', 'succeeded', '2099-01-01 02:32Z');

-- Worker
INSERT INTO public.ingest_task (org_id, connector_id, kind, window_start, window_end, priority, run_after)
VALUES ('org_ops', :'con', 'incremental', '2098-12-30', '2098-12-31', 1, '2099-01-01 11:40Z');
SELECT ok(pg_temp.ok_at('worker'), 'a task waiting 20 minutes is fine');
SELECT is(pg_temp.status_at('2099-01-01 12:10:00Z'), 'down', 'waiting 30 minutes with an idle worker is an outage');
INSERT INTO public.ingest_task (org_id, connector_id, kind, window_start, window_end, priority, status, started_at, finished_at)
VALUES ('org_ops', :'con', 'backfill', '2098-01-01', '2098-01-31', 2, 'succeeded', '2099-01-01 11:59Z', '2099-01-01 12:05Z');
SELECT ok(pg_temp.ok_at('worker', '2099-01-01 12:10Z'), 'waiting behind a busy worker is not');
UPDATE public.connector SET schedule_state = 'paused', schedule_paused_reason = 'by_user' WHERE id = :'con';
SELECT ok(pg_temp.ok_at('worker', '2099-01-01 13:00Z'), 'a paused connection''s task is not the worker''s fault');
SELECT ok(pg_temp.ok_at('paused_connections'), 'a customer''s own pause is not a problem');
UPDATE public.connector SET schedule_paused_reason = 'key_rejected' WHERE id = :'con';
SELECT ok(NOT pg_temp.ok_at('paused_connections'), 'a rejected key is');
UPDATE public.connector SET schedule_state = 'active', schedule_paused_reason = NULL WHERE id = :'con';

-- Stale data (Console refreshes every 6 hours: 13 hours allowed)
SELECT ok(pg_temp.ok_at('stale_connections', '2099-01-01 12:59Z'), 'a new key has two refreshes to bring data');
SELECT ok(NOT pg_temp.ok_at('stale_connections', '2099-01-01 13:01Z'), 'then it is stale: history alone does not count');
UPDATE public.ingest_task SET status = 'succeeded', finished_at = '2099-01-01 12:30Z' WHERE org_id = 'org_ops' AND kind = 'incremental';
SELECT ok(pg_temp.ok_at('stale_connections', '2099-01-01 13:01Z'), 'a finished refresh clears it');

-- Failures
UPDATE public.ingest_task SET status = 'dead' WHERE org_id = 'org_ops' AND kind = 'incremental';
SELECT is(public.ops_health('2099-01-01 13:00Z') #>> '{checks,failed_tasks_24h,count}', '1', 'a task that gave up is counted');
SELECT ok(public.ops_health('2099-01-01 13:00Z')::text !~ 'org_ops|Ops|ant-ops', 'the answer names no customer');

SELECT * FROM finish();
ROLLBACK;
