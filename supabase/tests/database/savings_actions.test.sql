-- Act and prove. See 20270120000000_savings_actions.sql. Dates are relative to
-- today, because a change can only be dated within the last 90 days.
BEGIN;
CREATE EXTENSION IF NOT EXISTS pgtap WITH SCHEMA extensions;
SELECT plan(30);

INSERT INTO auth.users (id, email, raw_user_meta_data) VALUES
  ('5b5b5b5b-0000-0000-0000-000000000001', 'owner@sa.test', '{}'),
  ('5b5b5b5b-0000-0000-0000-000000000002', 'viewer@sa.test', '{}'),
  ('5b5b5b5b-0000-0000-0000-000000000003', 'outsider@sa.test', '{}');
INSERT INTO public.organizations (id, name) VALUES ('org_sa', 'Actions Org');
INSERT INTO public.org_members (org_id, user_id, role) VALUES
  ('org_sa', '5b5b5b5b-0000-0000-0000-000000000001', 'owner'),
  ('org_sa', '5b5b5b5b-0000-0000-0000-000000000002', 'viewer');

-- The change is dated 20 days ago. Each key has 1,000 requests a day before it:
--   A  $10 a day, then 500 a day at $2.50: unit cost halves while use halves
--   B  $10 a day, then 500 a day at $5.00: only use fell
--   C  $10 a day, then 1,000 a day at $20: dearer
--   D  $10 a day, then only 3 days of data
--   E  $10 a day for only 3 days before
CREATE TEMP TABLE fx ON COMMIT DROP AS
SELECT k, current_date - 20 + n AS d, product, req, cost FROM (
  SELECT k, n, 'messages_api' AS product, 1000 AS req, 10.00 AS cost FROM unnest(ARRAY['A','B','C','D','E']) k, generate_series(-30, -1) n WHERE k <> 'E' OR n >= -3
  UNION ALL
  -- A moved to batch: a different product and tier, still the same key.
  SELECT 'A', n, 'message_batches_api', 500, 2.50 FROM generate_series(1, 10) n
  UNION ALL SELECT 'B', n, 'messages_api', 500, 5.00 FROM generate_series(1, 10) n
  UNION ALL SELECT 'C', n, 'messages_api', 1000, 20.00 FROM generate_series(1, 10) n
  UNION ALL SELECT 'D', n, 'messages_api', 1000, 1.00 FROM generate_series(1, 3) n
  UNION ALL SELECT 'E', n, 'messages_api', 1000, 1.00 FROM generate_series(1, 10) n
  -- The day of the change itself, at a price that would show if it were counted.
  UNION ALL SELECT 'A', 0, 'messages_api', 1000, 500.00) x;
GRANT SELECT ON fx TO authenticated;

SELECT set_config('request.jwt.claims', json_build_object('sub', '5b5b5b5b-0000-0000-0000-000000000001', 'role', 'authenticated')::text, true);
SET LOCAL ROLE authenticated;
SELECT public.connector_register('org_sa', 'anthropic', 'anthropic_console', 'Console', 'api_key', 'sk-ant-admin01-…5b5b',
  repeat('b', 64), 'org_SA', '[{"adapter":"analytics_usage","status":"ok"},{"adapter":"analytics_cost","status":"ok"}]') AS conn \gset
SELECT public.connector_ingest('org_sa', :'conn', jsonb_build_object(
  'manifest', jsonb_build_object('sha256', repeat('b', 64), 'period_start', current_date - 50, 'period_end', current_date),
  'family', 'anthropic_console', 'runs', '[]'::jsonb,
  'usage', (SELECT jsonb_agg(jsonb_build_object('usage_date', d, 'actor_kind', 'api_key', 'actor_subject', 'apikey_' || k, 'tool', 'api', 'product', product,
      'model', 'claude-opus-5', 'attrs', jsonb_build_object('workspace_id', 'wrkspc_W', 'api_key_id', 'apikey_' || k),
      'service_tier', CASE product WHEN 'messages_api' THEN 'standard' ELSE 'batch' END, 'input_tokens', req * 1000, 'output_tokens', 0,
      'cache_read_tokens', 0, 'cache_write_5m_tokens', 0, 'cache_write_1h_tokens', 0, 'requests', req,
      'consumed_quantity', (req * 1000)::text, 'consumed_unit', 'tokens', 'mapping_version', 3, 'dedupe_key', 'u' || k || d)) FROM fx),
  'costs', (SELECT jsonb_agg(jsonb_build_object('usage_date', d, 'model', 'claude-opus-5', 'product', product, 'workspace_id', 'wrkspc_W',
      'api_key_id', 'apikey_' || k, 'service_tier', CASE product WHEN 'messages_api' THEN 'standard' ELSE 'batch' END, 'cost_type', 'tokens',
      'amount', cost::text, 'currency', 'USD', 'mapping_version', 3, 'dedupe_key', 'c' || k || d)) FROM fx)
)) IS NOT NULL AS loaded \gset
RESET ROLE;
CREATE TEMP TABLE ids ON COMMIT DROP AS
SELECT right(p.external_subject, 1) AS k, p.id, (SELECT s.id FROM public.provider_scope s WHERE s.org_id = 'org_sa' AND s.external_id = 'wrkspc_W') AS scope
FROM public.principal p WHERE p.org_id = 'org_sa';
GRANT SELECT ON ids TO authenticated;
CREATE FUNCTION pg_temp.act(p_k text, p_rule text, p_day integer DEFAULT -20) RETURNS uuid LANGUAGE sql AS $$
  SELECT public.savings_action_record('org_sa', current_date - 50, current_date - 21, p_rule, i.id, i.scope, 'claude-opus-5', current_date + p_day)
  FROM ids i WHERE i.k = p_k;
$$;
CREATE FUNCTION pg_temp.res(p_k text) RETURNS jsonb LANGUAGE sql AS $$
  SELECT e FROM jsonb_array_elements(public.savings_results('org_sa')) e WHERE e ->> 'label' = 'apikey_' || p_k;
$$;

SET LOCAL ROLE authenticated;
SELECT is(public.savings_results('org_sa'), '[]'::jsonb, 'nothing recorded, nothing claimed');
SELECT pg_temp.act('A', 'batch') AS a_batch \gset
SELECT ok(count(pg_temp.act(k, 'batch')) = 4, 'a finding can be marked as done') FROM unnest(ARRAY['B', 'C', 'D', 'E']) k;

SELECT is(pg_temp.res('A') ->> 'status', 'lower', 'A: cost per request fell');
SELECT is((pg_temp.res('A') #>> '{before,per_request}')::numeric, 0.01, 'A before: $300 over 30,000 requests');
SELECT is((pg_temp.res('A') #>> '{after,per_request}')::numeric, 0.005, 'A after: $25 over 5,000 requests, batches included, the day of the change left out');
SELECT is((pg_temp.res('A') ->> 'saved')::numeric, 25.00, 'A saved: 5,000 requests at half a cent less, not the drop in use');
SELECT is((pg_temp.res('A') ->> 'change')::numeric, -0.5, 'A: 50% less per request');
SELECT is(pg_temp.res('B') ->> 'status', 'same', 'B: spend halved because use did, so nothing was saved');
SELECT is(pg_temp.res('B') -> 'saved', 'null'::jsonb, 'B claims no amount');
SELECT is(pg_temp.res('C') ->> 'status', 'higher', 'C: dearer');
SELECT is((pg_temp.res('C') ->> 'saved')::numeric, -100.00, 'C: the extra cost is shown as negative');
SELECT is(pg_temp.res('D') ->> 'status', 'waiting', 'D: three days is too early');
SELECT is(pg_temp.res('D') -> 'saved', 'null'::jsonb, 'D claims no amount yet');
SELECT is(pg_temp.res('E') ->> 'status', 'no_baseline', 'E: too little data before the change to compare');

-- Two changes on one key are one comparison.
SELECT pg_temp.act('A', 'model', -15) AS a_model \gset
SELECT is(jsonb_array_length(pg_temp.res('A') -> 'actions'), 2, 'a second change joins the comparison');
SELECT is((SELECT count(*) FROM jsonb_array_elements(public.savings_results('org_sa')) e WHERE e ->> 'label' = 'apikey_A'), 1::bigint, 'so the key has one result');
SELECT is((pg_temp.res('A') ->> 'saved')::numeric, 25.00, 'and the saving is counted once');

SELECT throws_ok($$SELECT pg_temp.act('A', 'batch', -20)$$, '23505', NULL, 'the same change is not recorded twice');
SELECT throws_ok($$SELECT pg_temp.act('A', 'cache', -30)$$, '22023', NULL, 'an earlier date than the recorded change is refused');
SELECT throws_ok($$SELECT pg_temp.act('B', 'cache')$$, '22023', NULL, 'a finding that is not listed is refused');
SELECT throws_ok($$SELECT pg_temp.act('B', 'model', 1)$$, '22023', NULL, 'so is a future date');
SELECT throws_ok($$SELECT pg_temp.act('B', 'model', -91)$$, '22023', NULL, 'and one more than 90 days back');

SELECT lives_ok(format('SELECT public.savings_action_undo(%L, %L)', 'org_sa', :'a_batch'), 'a change can be undone');
SELECT is(pg_temp.res('A') ->> 'started_on', (current_date - 15)::text, 'the comparison then starts at the change that is left');
SELECT throws_ok(format('SELECT public.savings_action_undo(%L, %L)', 'org_sa', :'a_batch'), '22023', NULL, 'but only once');
SELECT throws_ok($$SELECT * FROM public.savings_action$$, '42501', NULL, 'the table is reached only through its functions');

SELECT set_config('request.jwt.claims', json_build_object('sub', '5b5b5b5b-0000-0000-0000-000000000002', 'role', 'authenticated')::text, true) AS c \gset
SELECT is(jsonb_array_length(public.savings_results('org_sa')), 5, 'a viewer sees the results');
SELECT throws_ok($$SELECT pg_temp.act('B', 'model')$$, '42501', NULL, 'but cannot record a change');
SELECT set_config('request.jwt.claims', json_build_object('sub', '5b5b5b5b-0000-0000-0000-000000000003', 'role', 'authenticated')::text, true) AS c \gset
SELECT throws_ok($$SELECT public.savings_results('org_sa')$$, '42501', NULL, 'an outsider sees nothing');
RESET ROLE;
SELECT is((SELECT count(*) FROM public.audit_events WHERE org_id = 'org_sa' AND action LIKE 'savings_action.%'), 7::bigint, 'six records and one undo are in the audit trail');
SELECT * FROM finish();
ROLLBACK;
