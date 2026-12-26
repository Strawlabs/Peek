-- Cancelled history and month-close windows are queued again when the
-- connector is planned again (resume, a new key), and only then.
BEGIN;
CREATE EXTENSION IF NOT EXISTS pgtap WITH SCHEMA extensions;

SELECT plan(21);

INSERT INTO auth.users (id, email, raw_user_meta_data) VALUES ('f1f1f1f1-0000-0000-0000-000000000001', 'owner@rp.test', '{}');
INSERT INTO public.organizations (id, name) VALUES ('org_rp', 'Replan Org');
INSERT INTO public.org_members (org_id, user_id, role) VALUES ('org_rp', 'f1f1f1f1-0000-0000-0000-000000000001', 'owner');
SELECT set_config('request.jwt.claims', json_build_object('sub', 'f1f1f1f1-0000-0000-0000-000000000001', 'role', 'authenticated',
  'amr', json_build_array(json_build_object('method', 'password', 'timestamp', floor(extract(epoch FROM now()))::bigint - 10)))::text, true);
SET LOCAL ROLE authenticated;
SELECT public.connector_register('org_rp', 'anthropic', 'claude_enterprise', 'RP', 'api_key', 'sk-ant-admin01-…rrrr',
  encode(extensions.digest('rp', 'sha256'), 'hex'), 'ant-rp', '[{"adapter":"analytics_usage","status":"ok"}]') AS cid \gset
SELECT public.credential_store('org_rp', :'cid', gen_random_uuid(), jsonb_build_object('scheme', 'peek.envelope.v1', 'kek_ref', 'local:dev',
  'wrapped_dek', encode(extensions.gen_random_bytes(384), 'base64'), 'nonce', encode(extensions.gen_random_bytes(12), 'base64'),
  'ciphertext', encode(extensions.gen_random_bytes(40), 'base64')), 'fp', encode(extensions.digest('rp', 'sha256'), 'hex'), 'ant-rp') IS NOT NULL AS ok \gset
RESET ROLE;
SET CONSTRAINTS public.connector_credential_schedule IMMEDIATE;

-- A known starting point: 9 December, so the month close for November is due.
DELETE FROM public.ingest_task WHERE connector_id = :'cid';
UPDATE public.connector SET next_run_at = NULL WHERE id = :'cid';
SELECT is(public.ingest_plan_connector('org_rp', :'cid', '2026-12-09 15:00Z'), 13, '11 history windows, incremental, month close');
UPDATE public.ingest_task SET status = 'succeeded', finished_at = now()
WHERE connector_id = :'cid' AND kind = 'backfill' AND window_start = '2026-01-01';

-- Paused while history loads: the rest is cancelled.
SELECT set_config('request.jwt.claims', current_setting('request.jwt.claims'), true);
SET LOCAL ROLE authenticated;
SELECT public.ingest_set_schedule('org_rp', :'cid', false);
RESET ROLE;
SELECT is((SELECT count(*)::int FROM public.ingest_task WHERE connector_id = :'cid' AND kind = 'backfill' AND status = 'cancelled'), 10,
  'pausing cancels the 10 windows not yet loaded');
SELECT is(public.ingest_plan_connector('org_rp', :'cid', '2026-12-09 15:05Z'), 0, 'while paused, nothing is planned');

-- Resumed: the cancelled windows and the month close come back; the loaded one does not.
UPDATE public.connector SET schedule_state = 'active', schedule_paused_reason = NULL WHERE id = :'cid';
SELECT is(public.ingest_plan_connector('org_rp', :'cid', '2026-12-09 15:10Z'), 11, 'planning again queues 10 windows and the month close');
SELECT is((SELECT count(*)::int FROM public.ingest_task WHERE connector_id = :'cid' AND kind = 'backfill' AND status = 'queued'), 10,
  'the 10 cancelled windows are queued again');
SELECT is((SELECT count(*)::int FROM public.ingest_task WHERE connector_id = :'cid' AND kind = 'backfill' AND window_start = '2026-01-01'), 1,
  'the loaded window is not queued again');
SELECT is((SELECT count(*)::int FROM public.ingest_task WHERE connector_id = :'cid' AND kind = 'revision' AND status = 'queued'), 1,
  'the cancelled month close is queued again');
SELECT is(public.ingest_plan_connector('org_rp', :'cid', '2026-12-09 15:15Z'), 0, 'and planning again adds nothing more');

-- A window that failed (not cancelled) stays failed: it raised an alert and is not retried forever.
UPDATE public.ingest_task SET status = 'failed', finished_at = now()
WHERE connector_id = :'cid' AND kind = 'backfill' AND window_start = '2026-02-01' AND status = 'queued';
UPDATE public.ingest_task SET status = 'cancelled', finished_at = now() WHERE connector_id = :'cid' AND status = 'queued';
SELECT is(public.ingest_plan_connector('org_rp', :'cid', '2026-12-09 15:20Z'), 10,
  'after another cancel, 9 windows and the month close return; the failed window does not');

-- The expiry warning names the time in UTC (a bare UTC date reads as a day
-- off next to the badge, which shows the viewer's local date).
UPDATE public.connector SET credential_expires_at = '2026-12-12 18:29:59Z' WHERE id = :'cid';
SELECT public.ingest_plan('2026-12-09 15:25Z') IS NOT NULL AS planned \gset
SELECT is((SELECT message FROM public.ingest_alert WHERE connector_id = :'cid' AND kind = 'key_expiring'),
  'The stored key for RP expires on 2026-12-12 18:29 UTC. Replace it before then to keep refreshing.',
  'the expiry warning gives the time in UTC');

-- Expired: paused, the warning gives way to the expired alert, and neither
-- Sync now nor resume is accepted until the key is replaced.
UPDATE public.connector SET credential_expires_at = now() - interval '1 minute' WHERE id = :'cid';
SELECT public.ingest_plan() IS NOT NULL AS planned2 \gset
SELECT is((SELECT (schedule_state, schedule_paused_reason)::text FROM public.connector WHERE id = :'cid'), '(paused,key_expired)',
  'an expired key pauses the schedule');
SELECT is((SELECT severity FROM public.ingest_alert WHERE connector_id = :'cid' AND kind = 'key_expired' AND resolved_at IS NULL), 'critical',
  'and raises a critical alert');
SELECT ok((SELECT resolved_at IS NOT NULL FROM public.ingest_alert WHERE connector_id = :'cid' AND kind = 'key_expiring'),
  'the earlier expiry warning is resolved by it');
SET LOCAL ROLE authenticated;
SELECT throws_ok($$SELECT public.ingest_request_sync('org_rp', '$$ || :'cid' || $$', '2026-12-01', '2026-12-02')$$, '22023',
  'the stored key has expired; replace it to sync', 'Sync now is refused for an expired key');
SELECT throws_ok($$SELECT public.ingest_set_schedule('org_rp', '$$ || :'cid' || $$', true)$$, '22023',
  'the stored key has expired; replace it to resume', 'and so is resuming');
RESET ROLE;

-- Alerts are resolved when their cause is dealt with, and reopen if it returns.
SELECT public.ingest_alert_raise('org_rp', :'cid', 'connector_paused', 'critical', 'rejected', 'paused:key_rejected:rp:1', '{}');
SELECT public.ingest_alert_raise('org_rp', :'cid', 'task_dead', 'warning', 'stopped', 'task_dead:rp', '{}');
UPDATE public.connector SET schedule_state = 'paused', schedule_paused_reason = 'key_rejected' WHERE id = :'cid';
SET LOCAL ROLE authenticated;
SELECT public.ingest_set_schedule('org_rp', :'cid', true);
RESET ROLE;
SELECT ok((SELECT resolved_at IS NOT NULL FROM public.ingest_alert WHERE dedupe_key = 'paused:key_rejected:rp:1'),
  'resuming resolves the pause alert');
SELECT public.ingest_alert_raise('org_rp', :'cid', 'connector_paused', 'critical', 'rejected again', 'paused:key_rejected:rp:1', '{}');
SELECT ok((SELECT resolved_at IS NULL AND message = 'rejected again' FROM public.ingest_alert WHERE dedupe_key = 'paused:key_rejected:rp:1'),
  'the same cause again reopens it');

SET LOCAL ROLE authenticated;
SELECT public.credential_store('org_rp', :'cid', gen_random_uuid(), jsonb_build_object('scheme', 'peek.envelope.v1', 'kek_ref', 'local:dev',
  'wrapped_dek', encode(extensions.gen_random_bytes(384), 'base64'), 'nonce', encode(extensions.gen_random_bytes(12), 'base64'),
  'ciphertext', encode(extensions.gen_random_bytes(40), 'base64')), 'fp', encode(extensions.digest('rp', 'sha256'), 'hex'), 'ant-rp') IS NOT NULL AS ok2 \gset
RESET ROLE;
SELECT is((SELECT count(*)::int FROM public.ingest_alert WHERE connector_id = :'cid' AND kind IN ('connector_paused', 'key_expiring') AND resolved_at IS NULL), 0,
  'a new key resolves the pause and the expiry warning');
SELECT ok((SELECT resolved_at IS NULL FROM public.ingest_alert WHERE dedupe_key = 'task_dead:rp'), 'but not a stopped task');

SET LOCAL ROLE authenticated;
SELECT public.credential_revoke('org_rp', :'cid');
RESET ROLE;
SELECT ok((SELECT resolved_at IS NOT NULL FROM public.ingest_alert WHERE dedupe_key = 'task_dead:rp'), 'disconnecting resolves what is left');
SELECT throws_ok($$ SET LOCAL ROLE authenticated; SELECT public.ingest_alert_resolve('org_rp', NULL, ARRAY['task_dead']) $$, '42501', NULL,
  'members cannot resolve alerts directly');
RESET ROLE;

SELECT * FROM finish();
ROLLBACK;
