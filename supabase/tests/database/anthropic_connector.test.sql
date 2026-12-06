-- Anthropic connector: RLS, RPC role checks, ingest revisions, source precedence.
BEGIN;
CREATE EXTENSION IF NOT EXISTS pgtap WITH SCHEMA extensions;

SELECT plan(24);

-- ---------------------------------------------------------------------------
-- Fixtures
-- ---------------------------------------------------------------------------
INSERT INTO auth.users (id, email, raw_user_meta_data) VALUES
  ('a1a1a1a1-0000-0000-0000-000000000001', 'owner@conn.test',    '{}'),
  ('a1a1a1a1-0000-0000-0000-000000000002', 'viewer@conn.test',   '{}'),
  ('b2b2b2b2-0000-0000-0000-000000000001', 'outsider@conn.test', '{}');
INSERT INTO public.organizations (id, name) VALUES ('org_conn', 'Conn Org'), ('org_other', 'Other Org');
INSERT INTO public.org_members (org_id, user_id, role) VALUES
  ('org_conn',  'a1a1a1a1-0000-0000-0000-000000000001', 'owner'),
  ('org_conn',  'a1a1a1a1-0000-0000-0000-000000000002', 'viewer'),
  ('org_other', 'b2b2b2b2-0000-0000-0000-000000000001', 'owner');

-- A person and one Claude Team spend-export row for alice on 2026-10-03.
INSERT INTO public.person (org_id, email, team) VALUES ('org_conn', 'alice@conn.test', 'Engineering');
INSERT INTO public.party (org_id, name, roles) VALUES ('org_conn', 'Anthropic', ARRAY['provider', 'invoice_issuer']);
INSERT INTO public.raw_manifest (org_id, id, source_kind, schema_version, file_name, sha256, status)
VALUES ('org_conn', 'c0c0c0c0-0000-0000-0000-000000000001', 'claude_team_spend_csv', 'claude_team_spend.v1', 'spend.csv', repeat('a', 64), 'loaded');
INSERT INTO public.consumption (org_id, usage_date, source_kind, raw_id, vendor_party_id, tool, actor_subject,
                                input_tokens, output_tokens, consumed_quantity, consumed_unit, dedupe_key, content_hash)
SELECT 'org_conn', '2026-10-03', 'claude_team_spend_csv', 'c0c0c0c0-0000-0000-0000-000000000001', p.id, 'claude_app',
       'alice@conn.test', 100, 50, 150, 'tokens', 'file-row-1', 'h'
FROM public.party p WHERE p.org_id = 'org_conn' AND p.name = 'Anthropic';

CREATE SCHEMA test_helpers;
GRANT USAGE ON SCHEMA test_helpers TO anon, authenticated;
CREATE FUNCTION test_helpers.login(uid text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  PERFORM set_config('request.jwt.claims', json_build_object('sub', uid, 'role', 'authenticated')::text, true);
END $$;
GRANT EXECUTE ON ALL FUNCTIONS IN SCHEMA test_helpers TO anon, authenticated;

-- The batch the edge function sends (two analytics rows, one activity row, one summary).
CREATE FUNCTION test_helpers.batch(sha text, alice_tokens int) RETURNS jsonb LANGUAGE sql AS $$
  SELECT jsonb_build_object(
    'family', 'claude_enterprise',
    'manifest', jsonb_build_object('sha256', sha, 'file_name', 'Anthropic API 2026-10-01 to 2026-10-31',
                                   'period_start', '2026-10-01', 'period_end', '2026-10-31', 'row_count', 4),
    'consumption', jsonb_build_array(
      jsonb_build_object('usage_date', '2026-10-03', 'tool', 'claude_app', 'product', 'chat', 'model', 'claude-sonnet',
        'actor_email', 'Alice@Conn.test', 'actor_subject', 'alice@conn.test', 'actor_kind', 'user',
        'input_tokens', alice_tokens, 'output_tokens', 50, 'consumed_quantity', (alice_tokens + 50)::text, 'consumed_unit', 'tokens',
        'reported_cost', '0', 'reported_currency', 'USD', 'attrs', '{}'::jsonb, 'dedupe_key', '2026-10-03|alice'),
      jsonb_build_object('usage_date', '2026-10-03', 'tool', 'api', 'product', 'messages_api', 'model', 'claude-sonnet',
        'actor_email', null, 'actor_subject', 'apikey_01SEARCH', 'actor_kind', 'shared_key',
        'input_tokens', 1000, 'output_tokens', 10, 'consumed_quantity', '1010', 'consumed_unit', 'tokens',
        'reported_cost', '50', 'reported_currency', 'USD', 'attrs', '{}'::jsonb, 'dedupe_key', '2026-10-03|apikey')),
    'activity', jsonb_build_array(
      jsonb_build_object('usage_date', '2026-10-03', 'tool', 'claude_app', 'product', 'all', 'actor_email', 'alice@conn.test',
        'actor_subject', 'alice@conn.test', 'actor_kind', 'user', 'messages', 12, 'attrs', '{}'::jsonb, 'dedupe_key', '2026-10-03|user_01ALICE')),
    'summaries', jsonb_build_array(jsonb_build_object('summary_date', '2026-10-03', 'metrics', jsonb_build_object('assigned_seat_count', 5))),
    'runs', jsonb_build_array(jsonb_build_object('adapter', 'analytics_usage', 'window_start', '2026-10-01', 'window_end', '2026-10-31',
                                                 'status', 'ok', 'pages', 1, 'rows_read', 2)),
    'complete_through', '2026-12-06T09:00:00Z');
$$;
GRANT EXECUTE ON ALL FUNCTIONS IN SCHEMA test_helpers TO authenticated;

-- ---------------------------------------------------------------------------
-- 1. Role checks
-- ---------------------------------------------------------------------------
SET LOCAL ROLE authenticated;
SELECT test_helpers.login('a1a1a1a1-0000-0000-0000-000000000002');
SELECT throws_ok($$SELECT public.connector_register('org_conn','anthropic','claude_enterprise','x','api_key','sk-ant-api01-…0000', repeat('c',64), null, '[]')$$,
                 '42501', NULL, 'a viewer cannot register a connector');

SELECT test_helpers.login('b2b2b2b2-0000-0000-0000-000000000001');
SELECT throws_ok($$SELECT public.connector_register('org_conn','anthropic','claude_enterprise','x','api_key','sk-ant-api01-…0000', repeat('c',64), null, '[]')$$,
                 '42501', NULL, 'an outsider cannot register a connector in another org');

-- ---------------------------------------------------------------------------
-- 2. Owner registers and syncs
-- ---------------------------------------------------------------------------
SELECT test_helpers.login('a1a1a1a1-0000-0000-0000-000000000001');
SELECT set_config('test.connector', public.connector_register('org_conn', 'anthropic', 'claude_enterprise', 'Acme Enterprise', 'api_key',
  'sk-ant-api01-…0000', repeat('c', 64), null,
  '[{"adapter":"analytics_usage","status":"ok"},{"adapter":"analytics_cost","status":"ok"}]')::text, true);
SELECT is((SELECT status FROM public.connector WHERE id = current_setting('test.connector')::uuid), 'connected', 'connector is connected');
SELECT is(public.connector_register('org_conn', 'anthropic', 'claude_enterprise', 'Acme Enterprise', 'api_key',
  'sk-ant-api01-…0000', repeat('c', 64), null, '[{"adapter":"analytics_usage","status":"ok"},{"adapter":"analytics_cost","status":"forbidden"}]')::text,
  current_setting('test.connector'), 'the same key re-registers the same connector');
SELECT is((SELECT status FROM public.connector WHERE id = current_setting('test.connector')::uuid), 'limited', 'a missing adapter marks it limited');
SELECT throws_ok($$INSERT INTO public.connector (org_id, provider, family, name, auth_type, key_fingerprint, key_sha256)
                   VALUES ('org_conn','anthropic','claude_enterprise','x','api_key','f', repeat('d',64))$$,
                 '42501', NULL, 'connectors cannot be inserted directly');

SELECT is(public.connector_ingest('org_conn', current_setting('test.connector')::uuid, test_helpers.batch(repeat('1', 64), 100)) ->> 'status',
          'loaded', 'first sync loads');
SELECT is((SELECT count(*) FROM public.consumption WHERE org_id = 'org_conn' AND source_kind = 'anthropic_analytics_api' AND superseded_by IS NULL),
          2::bigint, 'two analytics rows');
SELECT is((SELECT count(*) FROM public.consumption WHERE org_id = 'org_conn' AND source_kind = 'anthropic_enterprise_activity'),
          1::bigint, 'one activity row');
SELECT is((SELECT p.email FROM public.consumption c JOIN public.identity i ON i.org_id = c.org_id AND i.id = c.identity_id
           JOIN public.person p ON p.org_id = i.org_id AND p.id = i.person_id
           WHERE c.org_id = 'org_conn' AND c.dedupe_key = '2026-10-03|alice'), 'alice@conn.test', 'user rows match a person by email');
SELECT is((SELECT kind || ':' || external_subject FROM public.identity WHERE org_id = 'org_conn' AND subject_key = 'apikey_01search'),
          'shared_key:apikey_01SEARCH', 'API keys are shared-key identities and keep their case');
SELECT is((SELECT count(*) FROM public.unmatched_identity WHERE org_id = 'org_conn'), 0::bigint, 'API keys are not listed as unmatched people');
SELECT isnt((SELECT superseded_by FROM public.consumption WHERE org_id = 'org_conn' AND dedupe_key = 'file-row-1'), NULL,
            'the API row supersedes the spend-export row for the same day and person');
SELECT is((SELECT count(*) FROM public.charge WHERE org_id = 'org_conn'), 0::bigint, 'reported cost never creates charges');
SELECT is((SELECT (metrics ->> 'assigned_seat_count')::int FROM public.analytics_daily_summary WHERE org_id = 'org_conn'), 5, 'summary stored');

-- Same data again: unchanged, runs recorded as unchanged.
SELECT is(public.connector_ingest('org_conn', current_setting('test.connector')::uuid, test_helpers.batch(repeat('1', 64), 100)) ->> 'status',
          'unchanged', 'identical data is recognised as unchanged');
SELECT is((SELECT count(*) FROM public.sync_run WHERE org_id = 'org_conn' AND status = 'unchanged'), 1::bigint, 'unchanged run logged');

-- Revised data for alice: new revision, old row superseded.
SELECT is((public.connector_ingest('org_conn', current_setting('test.connector')::uuid, test_helpers.batch(repeat('2', 64), 120)) ->> 'consumption_revised')::int,
          1, 'one revised row');
SELECT is((SELECT input_tokens FROM public.consumption WHERE org_id = 'org_conn' AND dedupe_key = '2026-10-03|alice' AND superseded_by IS NULL),
          120::bigint, 'current row has the revised tokens');
SELECT is((SELECT max(revision) FROM public.consumption WHERE org_id = 'org_conn' AND dedupe_key = '2026-10-03|alice'), 2, 'revision 2');

-- ---------------------------------------------------------------------------
-- 3. Isolation and the append-only log
-- ---------------------------------------------------------------------------
SELECT test_helpers.login('b2b2b2b2-0000-0000-0000-000000000001');
SELECT is((SELECT count(*) FROM public.connector WHERE org_id = 'org_conn'), 0::bigint, 'outsiders see no connectors');
SELECT is((SELECT count(*) FROM public.sync_run WHERE org_id = 'org_conn'), 0::bigint, 'outsiders see no sync runs');

SELECT test_helpers.login('a1a1a1a1-0000-0000-0000-000000000002');
SELECT is((SELECT count(*) FROM public.connector WHERE org_id = 'org_conn'), 1::bigint, 'members can read their connectors');
RESET ROLE;

SELECT throws_ok($$UPDATE public.sync_run SET status = 'ok' WHERE org_id = 'org_conn'$$, '42501', NULL, 'sync_run is append-only');

SELECT * FROM finish();
ROLLBACK;
