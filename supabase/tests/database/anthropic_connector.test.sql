-- Anthropic connector: RLS, RPC role checks, ingest revisions, source precedence.
BEGIN;
CREATE EXTENSION IF NOT EXISTS pgtap WITH SCHEMA extensions;

SELECT plan(39);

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

-- The batch the edge function sends (mapping version 3): two primary usage rows,
-- one cost row, one attribution row, one activity row, one summary, two checks.
CREATE FUNCTION test_helpers.batch(sha text, chat_tokens int) RETURNS jsonb LANGUAGE sql AS $$
  SELECT jsonb_build_object(
    'family', 'claude_enterprise',
    'manifest', jsonb_build_object('sha256', sha, 'file_name', 'Anthropic API 2026-10-01 to 2026-10-31',
                                   'period_start', '2026-10-01', 'period_end', '2026-10-31', 'row_count', 7),
    'usage', jsonb_build_array(
      jsonb_build_object('usage_date', '2026-10-03', 'tool', 'claude_app', 'product', 'chat', 'model', 'claude-sonnet',
        'service_tier', 'standard', 'actor_email', null, 'actor_subject', null, 'actor_kind', null,
        'input_tokens', chat_tokens, 'output_tokens', 50, 'consumed_quantity', (chat_tokens + 50)::text, 'consumed_unit', 'tokens',
        'mapping_version', 3, 'attrs', '{}'::jsonb, 'dedupe_key', '2026-10-03|claude-sonnet|chat|||standard'),
      jsonb_build_object('usage_date', '2026-10-03', 'tool', 'api', 'product', 'messages_api', 'model', 'claude-sonnet',
        'service_tier', 'batch', 'actor_email', null, 'actor_subject', 'apikey_01SEARCH', 'actor_kind', 'api_key',
        'input_tokens', 1000, 'output_tokens', 10, 'consumed_quantity', '1010', 'consumed_unit', 'tokens',
        'mapping_version', 3, 'attrs', '{"api_key_id":"apikey_01SEARCH"}'::jsonb,
        'dedupe_key', '2026-10-03|claude-sonnet|messages_api||apikey_01SEARCH|batch')),
    'costs', jsonb_build_array(
      jsonb_build_object('usage_date', '2026-10-03', 'model', 'claude-sonnet', 'product', 'messages_api', 'workspace_id', null,
        'api_key_id', 'apikey_01SEARCH', 'service_tier', 'batch', 'cost_type', 'tokens', 'amount', '50.000000',
        'list_amount', '100.000000', 'currency', 'USD', 'partial', false, 'mapping_version', 3,
        'dedupe_key', '2026-10-03|claude-sonnet|messages_api||apikey_01SEARCH|batch|tokens')),
    'attribution', jsonb_build_array(
      jsonb_build_object('usage_date', '2026-10-03', 'tool', 'claude_app', 'product', 'chat', 'model', 'claude-sonnet',
        'actor_email', 'Alice@Conn.test', 'actor_subject', 'alice@conn.test', 'actor_kind', 'user',
        'input_tokens', chat_tokens, 'output_tokens', 50, 'reported_cost', '0', 'reported_currency', 'USD',
        'mapping_version', 3, 'attrs', '{"actor_type":"user_actor"}'::jsonb, 'dedupe_key', '2026-10-03|alice|claude-sonnet|chat||')),
    'activity', jsonb_build_array(
      jsonb_build_object('usage_date', '2026-10-03', 'tool', 'claude_app', 'product', 'all', 'actor_email', 'alice@conn.test',
        'actor_subject', 'alice@conn.test', 'actor_kind', 'user', 'messages', 12, 'attrs', '{}'::jsonb, 'dedupe_key', '2026-10-03|user_01ALICE')),
    'summaries', jsonb_build_array(jsonb_build_object('summary_date', '2026-10-03', 'metrics', jsonb_build_object('assigned_seat_count', 5))),
    'checks', jsonb_build_array(
      jsonb_build_object('check', 'cost_type_vs_combined', 'window_start', '2026-10-01', 'window_end', '2026-10-31',
        'status', 'ok', 'groups_compared', 1, 'mismatch_count', 0, 'mismatches', '[]'::jsonb),
      jsonb_build_object('check', 'actor_vs_primary', 'window_start', '2026-10-01', 'window_end', '2026-10-31',
        'status', 'mismatch', 'groups_compared', 2, 'mismatch_count', 1,
        'mismatches', '[{"key":"2026-10-03|claude-sonnet|chat||","measure":"input_tokens","expected":"100","actual":"90"}]'::jsonb)),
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
SELECT is((SELECT string_agg(service_tier, ',' ORDER BY service_tier) FROM public.consumption
           WHERE org_id = 'org_conn' AND source_kind = 'anthropic_analytics_api' AND superseded_by IS NULL),
          'batch,standard', 'two primary usage rows, each with its service tier');
SELECT is((SELECT count(*) FROM public.consumption WHERE org_id = 'org_conn' AND source_kind = 'anthropic_enterprise_activity'),
          1::bigint, 'one activity row');
SELECT is((SELECT p.email FROM public.consumption c JOIN public.identity i ON i.org_id = c.org_id AND i.id = c.identity_id
           JOIN public.person p ON p.org_id = i.org_id AND p.id = i.person_id
           WHERE c.org_id = 'org_conn' AND c.dedupe_key = '2026-10-03|user_01ALICE'), 'alice@conn.test', 'user rows match a person by email');
SELECT is((SELECT kind || ':' || external_subject FROM public.identity WHERE org_id = 'org_conn' AND subject_key = 'apikey_01search'),
          'api_key:apikey_01SEARCH', 'API keys are api_key principals and keep their case');
SELECT is((SELECT count(*) FROM public.unmatched_identity WHERE org_id = 'org_conn'), 0::bigint, 'API keys are not listed as unmatched people');
SELECT isnt((SELECT superseded_by FROM public.consumption WHERE org_id = 'org_conn' AND dedupe_key = 'file-row-1'), NULL,
            'the Enterprise activity row supersedes the spend-export row for the same day and person');
SELECT is((SELECT service_tier || '/' || cost_type || '/' || amount FROM public.cost_fact WHERE org_id = 'org_conn'),
          'batch/tokens/50.000000', 'cost is stored per service tier and cost component');
SELECT is((SELECT count(*) FROM public.charge WHERE org_id = 'org_conn'), 0::bigint, 'reported cost never creates charges');
SELECT is((SELECT p.email FROM public.actor_attribution a JOIN public.principal i ON i.org_id = a.org_id AND i.id = a.principal_id
           JOIN public.person p ON p.org_id = i.org_id AND p.id = i.person_id WHERE a.org_id = 'org_conn'),
          'alice@conn.test', 'the actor pull lands in actor_attribution, matched to the person');
SELECT is((SELECT string_agg(check_kind || ':' || status, ',' ORDER BY check_kind) FROM public.reconciliation_check WHERE org_id = 'org_conn'),
          'actor_vs_primary:mismatch,cost_type_vs_combined:ok', 'reconciliation checks are recorded with their status');
SELECT is((SELECT (metrics ->> 'assigned_seat_count')::int FROM public.analytics_daily_summary WHERE org_id = 'org_conn'), 5, 'summary stored');

-- Same data again: unchanged, runs recorded as unchanged.
SELECT is(public.connector_ingest('org_conn', current_setting('test.connector')::uuid, test_helpers.batch(repeat('1', 64), 100)) ->> 'status',
          'unchanged', 'identical data is recognised as unchanged');
SELECT is((SELECT count(*) FROM public.sync_run WHERE org_id = 'org_conn' AND status = 'unchanged'), 1::bigint, 'unchanged run logged');
SELECT is((SELECT count(*) FROM public.reconciliation_check WHERE org_id = 'org_conn'), 4::bigint, 'checks are recorded on every sync, even unchanged');

-- Revised chat usage: new revision, old row superseded; attribution revised too.
SELECT is((SELECT concat_ws('/', r ->> 'consumption_revised', r ->> 'attribution_revised', r ->> 'cost_unchanged')
           FROM public.connector_ingest('org_conn', current_setting('test.connector')::uuid, test_helpers.batch(repeat('2', 64), 120)) AS t(r)),
          '1/1/1', 'one revised usage row, one revised attribution row, cost unchanged');
SELECT is((SELECT input_tokens FROM public.consumption WHERE org_id = 'org_conn'
           AND dedupe_key = '2026-10-03|claude-sonnet|chat|||standard' AND superseded_by IS NULL),
          120::bigint, 'current row has the revised tokens');
SELECT is((SELECT max(revision) FROM public.actor_attribution WHERE org_id = 'org_conn'), 2, 'attribution revision 2');
SELECT throws_ok($$SELECT public.connector_ingest('org_conn', current_setting('test.connector')::uuid,
                     test_helpers.batch(repeat('3', 64), 1) || '{"consumption":[{"usage_date":"2026-10-03"}]}')$$,
                 '22023', NULL, 'a batch in the version 2 shape is refused');

-- ---------------------------------------------------------------------------
-- 3. Isolation and the append-only log
-- ---------------------------------------------------------------------------
SELECT test_helpers.login('b2b2b2b2-0000-0000-0000-000000000001');
SELECT is((SELECT count(*) FROM public.connector WHERE org_id = 'org_conn'), 0::bigint, 'outsiders see no connectors');
SELECT is((SELECT count(*) FROM public.sync_run WHERE org_id = 'org_conn'), 0::bigint, 'outsiders see no sync runs');
SELECT is((SELECT count(*) FROM public.actor_attribution WHERE org_id = 'org_conn')
        + (SELECT count(*) FROM public.reconciliation_check WHERE org_id = 'org_conn'), 0::bigint,
          'outsiders see no attribution or checks');

SELECT test_helpers.login('a1a1a1a1-0000-0000-0000-000000000002');
SELECT is((SELECT count(*) FROM public.connector WHERE org_id = 'org_conn'), 1::bigint, 'members can read their connectors');
RESET ROLE;

SELECT throws_ok($$UPDATE public.sync_run SET status = 'ok' WHERE org_id = 'org_conn'$$, '42501', NULL, 'sync_run is append-only');
SELECT throws_ok($$UPDATE public.reconciliation_check SET status = 'ok' WHERE org_id = 'org_conn'$$, '42501', NULL,
                 'reconciliation checks are append-only');
SELECT throws_ok($$UPDATE public.actor_attribution SET input_tokens = 1 WHERE org_id = 'org_conn' AND superseded_by IS NULL$$,
                 '23514', NULL, 'attribution rows can only be superseded');

-- ---------------------------------------------------------------------------
-- One Claude Enterprise connection per workspace
-- ---------------------------------------------------------------------------
RESET ROLE;
INSERT INTO public.organizations (id, name) VALUES ('org_conn_two', 'Conn two');
INSERT INTO public.org_members (org_id, user_id, role) VALUES ('org_conn_two', 'a1a1a1a1-0000-0000-0000-000000000001', 'owner');
CREATE FUNCTION test_helpers.reg(p_family text, p_hash text, p_ext text) RETURNS text LANGUAGE plpgsql AS $$
DECLARE d text;
BEGIN
  RETURN public.connector_register('org_conn_two', 'anthropic', p_family, 'Ent ' || p_hash, 'api_key', 'sk-ant-…' || p_hash, repeat(p_hash, 64), p_ext, '[]');
EXCEPTION WHEN SQLSTATE 'PK409' THEN
  GET STACKED DIAGNOSTICS d = PG_EXCEPTION_DETAIL;
  RETURN 'refused:' || (d::jsonb ->> 'name') || ':' || (d::jsonb ->> 'different_organization');
END $$;
GRANT EXECUTE ON FUNCTION test_helpers.reg(text, text, text) TO authenticated;
SET LOCAL ROLE authenticated;
SELECT test_helpers.login('a1a1a1a1-0000-0000-0000-000000000001');
SELECT set_config('test.ent', test_helpers.reg('claude_enterprise', '1', NULL), true);
SELECT is(test_helpers.reg('claude_enterprise', '2', NULL), 'refused:Ent 1:false', 'a second Enterprise key is refused and names the connection it probably belongs to');
SELECT is((SELECT count(*) FROM public.connector WHERE org_id = 'org_conn_two'), 1::bigint, '... and leaves no second connection behind');
SELECT is(test_helpers.reg('claude_enterprise', '1', NULL), current_setting('test.ent'), 'the connected key itself still registers');
SELECT isnt(left(test_helpers.reg('anthropic_console', '3', 'org_console'), 7), 'refused', 'a Console key may join it');
SELECT is(test_helpers.reg('claude_enterprise', '1', 'org_ent'), current_setting('test.ent'), 'the connection learns its organization when Anthropic reports it');
SELECT is(test_helpers.reg('claude_enterprise', '4', 'org_other'), 'refused:Ent 1:true', 'a key known to be for another Enterprise organization is refused as such');
SELECT isnt(left(test_helpers.reg('claude_enterprise', '5', 'org_ent'), 7), 'refused', 'a second key known to be for the same organization is allowed');

SELECT * FROM finish();
ROLLBACK;
