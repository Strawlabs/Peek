-- Scheduled refresh (W2.3): the planner turns the cadence into tasks, a
-- stored key starts the schedule at commit, owners and admins can sync now
-- and pause, expired leases go back to the queue, key expiry is warned about
-- and enforced, and nothing here lets anyone but the worker role run tasks.
-- The worker's own path (lease, begin, finish) is in ingestion_worker.test.sql,
-- because it needs a real login as peek_ingest_worker.
BEGIN;
CREATE EXTENSION IF NOT EXISTS pgtap WITH SCHEMA extensions;

SELECT plan(69);

INSERT INTO auth.users (id, email, raw_user_meta_data) VALUES
  ('d1d1d1d1-0000-0000-0000-000000000001', 'owner@rt.test',    '{}'),
  ('d1d1d1d1-0000-0000-0000-000000000002', 'analyst@rt.test',  '{}'),
  ('d1d1d1d1-0000-0000-0000-000000000003', 'outsider@rt.test', '{}');
INSERT INTO public.organizations (id, name) VALUES ('org_rt', 'Runtime Org'), ('org_rt_out', 'Other');
INSERT INTO public.org_members (org_id, user_id, role) VALUES
  ('org_rt',     'd1d1d1d1-0000-0000-0000-000000000001', 'owner'),
  ('org_rt',     'd1d1d1d1-0000-0000-0000-000000000002', 'analyst'),
  ('org_rt_out', 'd1d1d1d1-0000-0000-0000-000000000003', 'owner');

CREATE SCHEMA rt_helpers;
GRANT USAGE ON SCHEMA rt_helpers TO authenticated;
CREATE FUNCTION rt_helpers.login(uid text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  PERFORM set_config('request.jwt.claims', json_build_object('sub', uid, 'role', 'authenticated',
    'amr', json_build_array(json_build_object('method', 'password',
                            'timestamp', floor(extract(epoch FROM now()))::bigint - 10)))::text, true);
END $$;
CREATE FUNCTION rt_helpers.env(tag text) RETURNS jsonb LANGUAGE sql AS $$
  SELECT jsonb_build_object('scheme', 'peek.envelope.v1', 'kek_ref', 'local:dev',
    'wrapped_dek', encode(extensions.digest(tag, 'sha512') || extensions.gen_random_bytes(320), 'base64'),
    'nonce', encode(extensions.gen_random_bytes(12), 'base64'),
    'ciphertext', encode(convert_to('sealed:' || tag, 'UTF8') || extensions.gen_random_bytes(16), 'base64'));
$$;
CREATE FUNCTION rt_helpers.sha(t text) RETURNS text LANGUAGE sql AS $$ SELECT encode(extensions.digest(t, 'sha256'), 'hex') $$;
GRANT EXECUTE ON ALL FUNCTIONS IN SCHEMA rt_helpers TO authenticated;

-- Two connectors, registered as the owner: Console (every 6 hours) and
-- Enterprise (daily at 14:00, data up to yesterday).
SELECT rt_helpers.login('d1d1d1d1-0000-0000-0000-000000000001');
SET LOCAL ROLE authenticated;
SELECT public.connector_register('org_rt', 'anthropic', 'anthropic_console', 'RT Console', 'api_key',
  'sk-ant-admin01-…cccc', rt_helpers.sha('rt-console'), 'ant-rt-1',
  '[{"adapter":"analytics_usage","status":"ok"},{"adapter":"analytics_cost","status":"ok"}]'::jsonb) AS con \gset
SELECT public.connector_register('org_rt', 'anthropic', 'claude_enterprise', 'RT Enterprise', 'api_key',
  'sk-ant-admin01-…eeee', rt_helpers.sha('rt-enterprise'), 'ant-rt-2',
  '[{"adapter":"analytics_usage","status":"ok"},{"adapter":"analytics_cost","status":"ok"}]'::jsonb) AS ent \gset
RESET ROLE;

-- ---------------------------------------------------------------------------
-- 1. Slots
-- ---------------------------------------------------------------------------
SELECT is(public.ingest_next_slot('2026-12-07 10:00Z', '1 day', '14:00'), '2026-12-07 14:00Z'::timestamptz,
  'daily at 14:00: before 14:00, the slot is today');
SELECT is(public.ingest_next_slot('2026-12-07 14:00Z', '1 day', '14:00'), '2026-12-08 14:00Z'::timestamptz,
  'a slot is strictly after now');
SELECT is(public.ingest_next_slot('2026-12-07 06:00Z', '6 hours', '00:00'), '2026-12-07 12:00Z'::timestamptz,
  'every 6 hours: 06:00 runs next at 12:00');
SELECT is(public.ingest_next_slot('2026-12-07 13:59Z', '6 hours', '00:00'), '2026-12-07 18:00Z'::timestamptz,
  'every 6 hours: 13:59 runs next at 18:00');
SELECT is(public.ingest_next_slot('2026-12-07 23:30Z', '6 hours', '00:00'), '2026-12-08 00:00Z'::timestamptz,
  'every 6 hours: the last slot of the day rolls to midnight');

-- ---------------------------------------------------------------------------
-- 2. Nothing is planned without a stored key
-- ---------------------------------------------------------------------------
SELECT is(public.ingest_plan_connector('org_rt', :'con', now()), 0, 'a connector without a stored key is not planned');
SELECT is((SELECT count(*)::int FROM public.ingest_task WHERE org_id = 'org_rt'), 0, 'no tasks yet');

-- ---------------------------------------------------------------------------
-- 3. Storing a key starts the schedule when the transaction commits
-- ---------------------------------------------------------------------------
SELECT rt_helpers.login('d1d1d1d1-0000-0000-0000-000000000001');
SET LOCAL ROLE authenticated;
SELECT (public.credential_store('org_rt', :'con', gen_random_uuid(), rt_helpers.env('c'), 'fp',
  rt_helpers.sha('rt-console'), 'ant-rt-1')) IS NOT NULL AS stored \gset
RESET ROLE;
SELECT is((SELECT count(*)::int FROM public.ingest_task WHERE org_id = 'org_rt'), 0,
  'planning waits for commit (the trigger is deferred)');
SET CONSTRAINTS public.connector_credential_schedule IMMEDIATE;
SELECT ok((SELECT count(*) FROM public.ingest_task WHERE org_id = 'org_rt' AND connector_id = :'con' AND kind = 'backfill') > 0,
  'at commit, the history is queued');
SELECT is((SELECT count(*)::int FROM public.ingest_task WHERE org_id = 'org_rt' AND connector_id = :'con' AND kind = 'incremental'), 1,
  'and one incremental refresh');
SELECT is((SELECT (window_start, window_end)::text FROM public.ingest_task
           WHERE org_id = 'org_rt' AND connector_id = :'con' AND kind = 'incremental'),
          (SELECT (greatest(date '2026-01-01', current_date - 2), current_date)::text),
  'Console: the incremental covers the last 3 days up to today');
SELECT is((SELECT (extract(hour FROM next_run_at AT TIME ZONE 'UTC')::int % 6, extract(minute FROM next_run_at)::int)::text
           FROM public.connector WHERE id = :'con'), '(0,0)', 'the next Console run is on a 6-hour slot');
SELECT is((SELECT min(window_start) FROM public.ingest_task WHERE connector_id = :'con' AND kind = 'backfill'),
          greatest(date '2026-01-01', current_date - 364), 'history starts at 2026-01-01 or 364 days back');
SELECT is((SELECT max(window_end) FROM public.ingest_task WHERE connector_id = :'con' AND kind = 'backfill'),
          current_date - 1, 'Console history runs to yesterday');
SELECT is((SELECT sum(window_end - window_start + 1)::int FROM public.ingest_task WHERE connector_id = :'con' AND kind = 'backfill'),
          (current_date - 1) - greatest(date '2026-01-01', current_date - 364) + 1,
  'history windows cover every day once');
SELECT is((SELECT max(window_end - window_start + 1) FROM public.ingest_task WHERE connector_id = :'con' AND kind = 'backfill'),
          31, 'history windows are at most 31 days');

-- ---------------------------------------------------------------------------
-- 4. The planner on a fixed clock (Enterprise: daily 14:00, data to yesterday)
-- ---------------------------------------------------------------------------
SELECT rt_helpers.login('d1d1d1d1-0000-0000-0000-000000000001');
SET LOCAL ROLE authenticated;
SELECT (public.credential_store('org_rt', :'ent', gen_random_uuid(), rt_helpers.env('e'), 'fp',
  rt_helpers.sha('rt-enterprise'), 'ant-rt-2')) IS NOT NULL AS stored \gset
RESET ROLE;
SET CONSTRAINTS public.connector_credential_schedule IMMEDIATE;
-- Start from a clean slate, then plan at a known time.
DELETE FROM public.ingest_task WHERE connector_id = :'ent';
UPDATE public.connector SET next_run_at = NULL WHERE id = :'ent';
SELECT is(public.ingest_plan_connector('org_rt', :'ent', '2026-12-09 15:00Z'), 13,
  'on 9 December: 11 history windows, 1 incremental, 1 month close');
SELECT is((SELECT count(*)::int FROM public.ingest_task WHERE connector_id = :'ent' AND kind = 'backfill'), 11,
  '2026-01-01 to 2026-12-07 is 11 windows of up to 31 days');
SELECT is((SELECT (min(window_start), max(window_end))::text FROM public.ingest_task WHERE connector_id = :'ent' AND kind = 'backfill'),
          '(2026-01-01,2026-12-07)', 'Enterprise history ends the day before yesterday (one day of lag)');
SELECT is((SELECT (window_start, window_end)::text FROM public.ingest_task WHERE connector_id = :'ent' AND kind = 'incremental'),
          '(2026-12-06,2026-12-08)', 'the incremental is the last 3 days up to yesterday');
SELECT is((SELECT (window_start, window_end)::text FROM public.ingest_task WHERE connector_id = :'ent' AND kind = 'revision'),
          '(2026-11-01,2026-11-30)', 'from day 8, November is pulled again');
SELECT is((SELECT next_run_at FROM public.connector WHERE id = :'ent'), '2026-12-10 14:00Z'::timestamptz,
  'the next Enterprise run is tomorrow at 14:00');
SELECT is((SELECT array_agg(DISTINCT priority ORDER BY priority) FROM public.ingest_task WHERE connector_id = :'ent'),
          ARRAY[1, 2, 3]::smallint[], 'incremental runs before month close, before history');
SELECT is(public.ingest_plan_connector('org_rt', :'ent', '2026-12-09 15:05Z'), 0,
  'planning again before the next slot adds nothing');
SELECT is(public.ingest_plan_connector('org_rt', :'ent', '2026-12-10 14:00Z'), 1,
  'at the next slot, one new incremental (history and month close are not repeated)');
SELECT is((SELECT count(*)::int FROM public.ingest_task WHERE connector_id = :'ent' AND kind = 'revision'), 1,
  'the month close runs once per month');
SELECT is(public.ingest_enqueue('org_rt', :'ent', 'incremental', '2026-12-07', '2026-12-09', now()), NULL::uuid,
  'the same open window is never queued twice');
SELECT is(public.ingest_plan_connector('org_rt', :'ent', '2026-12-05 15:00Z'), 0,
  'before the next slot and before day 8, nothing is added');

-- ---------------------------------------------------------------------------
-- 5. Sync now
-- ---------------------------------------------------------------------------
SELECT rt_helpers.login('d1d1d1d1-0000-0000-0000-000000000002');
SET LOCAL ROLE authenticated;
SELECT throws_ok(format($$SELECT public.ingest_request_sync('org_rt', %L, '2026-11-01', '2026-11-30')$$, :'con'),
  '42501', NULL, 'an analyst cannot start a sync');
SELECT is((SELECT count(*)::int FROM public.ingest_task WHERE org_id = 'org_rt') > 0, true,
  'an analyst can see the org''s tasks');
SELECT is((SELECT count(*)::int FROM public.ingest_cadence), 3, 'members can read the cadence');
RESET ROLE;
SELECT rt_helpers.login('d1d1d1d1-0000-0000-0000-000000000003');
SET LOCAL ROLE authenticated;
SELECT throws_ok(format($$SELECT public.ingest_request_sync('org_rt', %L, '2026-11-01', '2026-11-30')$$, :'con'),
  '42501', NULL, 'another org''s owner cannot start a sync');
SELECT is((SELECT count(*)::int FROM public.ingest_task WHERE org_id = 'org_rt'), 0, 'nor see the tasks');
SELECT is((SELECT count(*)::int FROM public.ingest_alert WHERE org_id = 'org_rt'), 0, 'nor the alerts');
RESET ROLE;
SELECT rt_helpers.login('d1d1d1d1-0000-0000-0000-000000000001');
SET LOCAL ROLE authenticated;
SELECT throws_ok(format($$SELECT public.ingest_request_sync('org_rt', %L, '2025-12-01', '2026-01-31')$$, :'con'),
  '22023', NULL, 'no dates before 2026-01-01');
SELECT throws_ok(format($$SELECT public.ingest_request_sync('org_rt', %L, '2026-01-01', '2026-06-30')$$, :'con'),
  '22023', NULL, 'at most 93 days');
SELECT throws_ok(format($$SELECT public.ingest_request_sync('org_rt', %L, current_date, current_date + 1)$$, :'con'),
  '22023', NULL, 'not past today');
SELECT throws_ok(format($$SELECT public.ingest_request_sync('org_rt', %L, NULL, NULL)$$, :'con'),
  '22023', NULL, 'dates are required for usage and cost');
SELECT public.ingest_request_sync('org_rt', :'con', '2026-11-01', '2026-11-30') AS manual \gset
SELECT throws_ok(format($$SELECT public.ingest_request_sync('org_rt', %L, '2026-11-01', '2026-11-30')$$, :'con'),
  '23505', 'this sync is already queued', 'the same sync is not queued twice');
RESET ROLE;
SELECT is((SELECT (kind, priority, requested_by::text)::text FROM public.ingest_task WHERE id = :'manual'),
          '(manual,0,d1d1d1d1-0000-0000-0000-000000000001)', 'a manual sync goes first and records who asked');
SELECT is((SELECT count(*)::int FROM public.audit_events WHERE org_id = 'org_rt' AND action = 'ingest.sync_requested'), 1,
  'and is audited');

-- ---------------------------------------------------------------------------
-- 6. Pause and resume
-- ---------------------------------------------------------------------------
SELECT rt_helpers.login('d1d1d1d1-0000-0000-0000-000000000002');
SET LOCAL ROLE authenticated;
SELECT throws_ok(format($$SELECT public.ingest_set_schedule('org_rt', %L, false)$$, :'con'),
  '42501', NULL, 'an analyst cannot pause');
RESET ROLE;
SELECT rt_helpers.login('d1d1d1d1-0000-0000-0000-000000000001');
SET LOCAL ROLE authenticated;
SELECT public.ingest_set_schedule('org_rt', :'con', false);
RESET ROLE;
SELECT is((SELECT (schedule_state, schedule_paused_reason)::text FROM public.connector WHERE id = :'con'), '(paused,by_user)',
  'the owner pauses');
SELECT is((SELECT count(*)::int FROM public.ingest_task WHERE connector_id = :'con' AND status = 'queued'), 0,
  'pausing cancels what is queued, the manual sync included');
SELECT is(public.ingest_plan_connector('org_rt', :'con', now() + interval '1 day'), 0, 'a paused connector is not planned');
SELECT rt_helpers.login('d1d1d1d1-0000-0000-0000-000000000001');
SET LOCAL ROLE authenticated;
SELECT public.ingest_set_schedule('org_rt', :'con', true);
RESET ROLE;
SELECT is((SELECT (schedule_state, schedule_paused_reason, consecutive_failures)::text FROM public.connector WHERE id = :'con'),
          '(active,,0)', 'resuming clears the reason and the failure count');
SELECT is((SELECT count(*)::int FROM public.ingest_task WHERE connector_id = :'con' AND status = 'queued' AND kind = 'incremental'), 1,
  'and plans the next refresh at once');
SELECT is((SELECT count(*)::int FROM public.audit_events WHERE org_id = 'org_rt' AND action IN ('ingest.paused', 'ingest.resumed')), 2,
  'pause and resume are audited');

-- ---------------------------------------------------------------------------
-- 7. Expired leases
-- ---------------------------------------------------------------------------
UPDATE public.ingest_task SET status = 'leased', attempts = 1, lease_until = now() - interval '1 minute', leased_by = 'w-gone'
WHERE id = (SELECT id FROM public.ingest_task WHERE connector_id = :'ent' AND kind = 'backfill' ORDER BY window_start LIMIT 1)
RETURNING id AS lost \gset
UPDATE public.ingest_task SET status = 'leased', attempts = 5, lease_until = now() - interval '1 minute', leased_by = 'w-gone'
WHERE id = (SELECT id FROM public.ingest_task WHERE connector_id = :'ent' AND kind = 'backfill' ORDER BY window_start DESC LIMIT 1)
RETURNING id AS spent \gset
SELECT ok((public.ingest_plan(now()) ->> 'requeued')::int >= 1, 'the planner reports requeued leases');
SELECT is((SELECT (status, leased_by, last_error ->> 'kind')::text FROM public.ingest_task WHERE id = :'lost'),
          '(queued,,lease_expired)', 'a lease that ran out goes back to the queue');
SELECT is((SELECT status FROM public.ingest_task WHERE id = :'spent'), 'dead', 'unless it used all its attempts');
SELECT is((SELECT kind FROM public.ingest_alert WHERE dedupe_key = 'task_dead:' || :'spent'), 'task_dead', 'which raises an alert');

-- ---------------------------------------------------------------------------
-- 8. Key expiry
-- ---------------------------------------------------------------------------
UPDATE public.connector SET credential_expires_at = now() + interval '5 days' WHERE id = :'ent';
SELECT public.ingest_plan(now());
SELECT public.ingest_plan(now());
SELECT is((SELECT count(*)::int FROM public.ingest_alert WHERE connector_id = :'ent' AND kind = 'key_expiring'), 1,
  'a key that expires within 7 days is warned about once');
SELECT is((SELECT (severity, dedupe_key LIKE '%:7')::text FROM public.ingest_alert WHERE connector_id = :'ent' AND kind = 'key_expiring'),
          '(warning,t)', '(the 7-day warning)');
UPDATE public.connector SET credential_expires_at = now() + interval '12 hours' WHERE id = :'ent';
SELECT public.ingest_plan(now());
SELECT is((SELECT severity FROM public.ingest_alert WHERE connector_id = :'ent' AND kind = 'key_expiring' AND dedupe_key LIKE '%:1'),
          'critical', 'the last day is critical');
UPDATE public.connector SET credential_expires_at = now() - interval '1 minute' WHERE id = :'ent';
SELECT public.ingest_plan(now());
SELECT is((SELECT (schedule_state, schedule_paused_reason)::text FROM public.connector WHERE id = :'ent'), '(paused,key_expired)',
  'an expired key pauses the schedule');
SELECT is((SELECT severity FROM public.ingest_alert WHERE connector_id = :'ent' AND kind = 'key_expired'), 'critical',
  'with a critical alert');
SELECT rt_helpers.login('d1d1d1d1-0000-0000-0000-000000000001');
SET LOCAL ROLE authenticated;
SELECT throws_ok(format($$SELECT public.ingest_set_schedule('org_rt', %L, true)$$, :'ent'),
  '22023', 'the stored key has expired; replace it to resume', 'it cannot be resumed until the key is replaced');
RESET ROLE;

-- ---------------------------------------------------------------------------
-- 9. Revoking stops the schedule
-- ---------------------------------------------------------------------------
SELECT rt_helpers.login('d1d1d1d1-0000-0000-0000-000000000001');
SET LOCAL ROLE authenticated;
SELECT public.credential_revoke('org_rt', :'con');
RESET ROLE;
SET CONSTRAINTS public.connector_credential_schedule IMMEDIATE;
SELECT is((SELECT count(*)::int FROM public.ingest_task WHERE connector_id = :'con' AND status = 'queued'), 0,
  'revoking the key cancels what is queued');
SELECT is((SELECT next_run_at FROM public.connector WHERE id = :'con'), NULL::timestamptz, 'and clears the next run');
SELECT is(public.ingest_plan_connector('org_rt', :'con', now() + interval '1 day'), 0, 'and nothing more is planned');

-- ---------------------------------------------------------------------------
-- 10. Only the worker role runs tasks
-- ---------------------------------------------------------------------------
SELECT throws_ok($$SELECT public.worker_lease('w', 300)$$, '42501', 'only the ingestion worker leases tasks',
  'the database owner''s session cannot lease');
SELECT throws_ok(format($$SELECT public.worker_begin(%L, 'local')$$, :'lost'), '42501', NULL, 'nor bind a task');
SELECT throws_ok(format($$SELECT public.worker_finish(%L, 'succeeded')$$, :'lost'), '42501', NULL, 'nor finish one');
SELECT ok(NOT has_function_privilege('authenticated', 'public.worker_lease(text, integer)', 'EXECUTE')
      AND NOT has_function_privilege('authenticated', 'public.worker_finish(uuid, text, jsonb, jsonb)', 'EXECUTE')
      AND NOT has_function_privilege('authenticated', 'public.ingest_plan(timestamptz)', 'EXECUTE')
      AND NOT has_function_privilege('authenticated', 'public.ingest_enqueue(text, uuid, text, date, date, timestamptz, uuid)', 'EXECUTE')
      AND NOT has_function_privilege('anon', 'public.ingest_request_sync(text, uuid, date, date)', 'EXECUTE'),
  'API roles cannot call the worker or planner functions');
SELECT ok(NOT has_function_privilege('peek_ingest_worker', 'public.ingest_plan(timestamptz)', 'EXECUTE')
      AND NOT has_function_privilege('peek_ingest_worker', 'public.credential_store(text, uuid, uuid, jsonb, text, text, text, timestamptz)', 'EXECUTE')
      AND NOT has_table_privilege('peek_ingest_worker', 'public.connector_credential', 'SELECT')
      AND NOT has_table_privilege('peek_ingest_worker', 'public.ingest_task', 'SELECT')
      AND NOT has_table_privilege('peek_ingest_worker', 'public.cost_fact', 'SELECT'),
  'the worker has no table privileges and cannot plan or store keys');
-- Setting the task GUC is not enough: the session must be the worker's login.
SELECT set_config('peek.worker_task', :'lost', true);
SELECT is(public.worker_task_org(), NULL, 'outside the worker login, no task context');
SELECT rt_helpers.login('d1d1d1d1-0000-0000-0000-000000000002');
SELECT ok(NOT public.has_org_role('org_rt', ARRAY['owner', 'admin']) AND public.has_org_role('org_rt', ARRAY['analyst']),
  'members are checked as before');
SELECT rt_helpers.login('d1d1d1d1-0000-0000-0000-000000000003');
SELECT ok(NOT public.has_org_role('org_rt', ARRAY['owner', 'admin']), 'and other orgs'' owners still fail');

SELECT * FROM finish();
ROLLBACK;
