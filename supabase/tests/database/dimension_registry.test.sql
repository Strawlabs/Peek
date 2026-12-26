-- Phase 1 W1, PR 1.4: dimension registry, measure definitions, FX rates.
-- See supabase/migrations/20261224000000_dimension_registry.sql.
BEGIN;
CREATE EXTENSION IF NOT EXISTS pgtap WITH SCHEMA extensions;

SELECT plan(32);

-- ---------------------------------------------------------------------------
-- 1. Privileges
-- ---------------------------------------------------------------------------
SELECT is((SELECT count(*) FROM unnest(ARRAY['dimension_def', 'dimension_storage', 'dimension_mapping', 'measure_def',
                                              'measure_storage', 'measure_mapping', 'fx_rate', 'attrs_unregistered']) t,
                                unnest(ARRAY['SELECT', 'INSERT', 'UPDATE', 'DELETE']) p
           WHERE has_table_privilege('anon', 'public.' || t, p)), 0::bigint, 'anon has no privileges on the registry');
SELECT is((SELECT count(*) FROM unnest(ARRAY['dimension_def', 'dimension_storage', 'dimension_mapping', 'measure_def',
                                              'measure_storage', 'measure_mapping', 'fx_rate']) t,
                                unnest(ARRAY['INSERT', 'UPDATE', 'DELETE']) p
           WHERE has_table_privilege('authenticated', 'public.' || t, p)), 0::bigint, 'signed-in users cannot change the registry');
SELECT is((SELECT count(*) FROM pg_class WHERE relnamespace = 'public'::regnamespace AND relrowsecurity
             AND relname IN ('dimension_def', 'dimension_storage', 'dimension_mapping', 'measure_def', 'measure_storage',
                             'measure_mapping', 'fx_rate')), 7::bigint, 'row level security is on for every registry table');

-- ---------------------------------------------------------------------------
-- 2. The registry matches the schema
-- ---------------------------------------------------------------------------
SELECT is((SELECT count(*) FROM (
             SELECT grain::text AS grain, substr(location, 8) AS col FROM public.dimension_storage WHERE location LIKE 'column:%'
             UNION ALL
             SELECT grain::text, substr(location, 8) FROM public.measure_storage WHERE location LIKE 'column:%') s
           WHERE NOT EXISTS (SELECT 1 FROM information_schema.columns c
                             WHERE c.table_schema = 'public' AND c.table_name = s.grain AND c.column_name = s.col)),
          0::bigint, 'every registered column exists in its fact');
SELECT is((SELECT count(*) FROM information_schema.columns c
           WHERE c.table_schema = 'public' AND c.table_name = 'usage_fact'
             AND c.column_name IN ('input_tokens', 'output_tokens', 'cache_read_tokens', 'cache_write_5m_tokens',
                                   'cache_write_1h_tokens', 'cache_write_tokens', 'web_search_requests', 'requests', 'messages')
             AND NOT EXISTS (SELECT 1 FROM public.measure_storage m
                             WHERE m.grain = 'usage_fact' AND m.location = 'column:' || c.column_name)),
          0::bigint, 'every token, request and message column of usage_fact is a registered measure');
SELECT is((SELECT count(*) FROM public.dimension_mapping m
           WHERE NOT EXISTS (SELECT 1 FROM public.dimension_storage s
                             WHERE s.dimension_key = m.dimension_key AND s.dimension_version = m.dimension_version)),
          0::bigint, 'every mapped dimension has somewhere to be stored');
SELECT is((SELECT count(*) FROM public.measure_mapping m
           WHERE NOT EXISTS (SELECT 1 FROM public.measure_storage s WHERE s.measure_key = m.measure_key)),
          0::bigint, 'every mapped measure has somewhere to be stored');
SELECT is((SELECT count(*) FROM public.dimension_def WHERE scope <> 'standard' AND scope <> 'provider:anthropic'),
          0::bigint, 'Phase 1 registers the standard set and Anthropic keys only');
SELECT is((SELECT array_agg(DISTINCT mapping_version) FROM (
             SELECT mapping_version FROM public.dimension_mapping UNION ALL SELECT mapping_version FROM public.measure_mapping) v),
          ARRAY[2, 3], 'mappings describe mapping versions 2 and 3');
SELECT is((SELECT count(*) FROM public.dimension_mapping
           WHERE mapping_version = 3 AND source_kind = 'anthropic_analytics_api' AND source_path LIKE 'group.actor%'),
          0::bigint, 'the version 3 primary pull maps no actor');
SELECT is((SELECT string_agg(dimension_key, ',' ORDER BY dimension_key) FROM public.dimension_mapping
           WHERE mapping_version = 3 AND source_kind = 'anthropic_analytics_api' AND source_path IN ('group.service_tier', 'group.cost_type')),
          'cost_type,service_tier', 'the version 3 primary pull maps service tier and cost component');

-- ---------------------------------------------------------------------------
-- 3. Definitions are typed and safe to aggregate
-- ---------------------------------------------------------------------------
SELECT throws_ok($$INSERT INTO public.dimension_def (key, scope, data_type, cardinality, pii_class, effective_from, description)
                   VALUES ('inference_geo', 'provider:anthropic', 'string', 'low', 'none', '2026-12-06', 'x')$$,
                 '23514', NULL, 'provider dimensions are namespaced by their provider');
SELECT throws_ok($$INSERT INTO public.dimension_def (key, scope, data_type, cardinality, pii_class, effective_from, description)
                   VALUES ('anthropic.speed', 'provider:anthropic', 'enum', 'low', 'none', '2026-12-06', 'x')$$,
                 '23514', NULL, 'an enum needs its values');
SELECT throws_ok($$INSERT INTO public.dimension_def (key, scope, data_type, cardinality, pii_class, roles, effective_from, description)
                   VALUES ('anthropic.session_id', 'provider:anthropic', 'string', 'high', 'none', '{groupable}', '2026-12-06', 'x')$$,
                 '23514', NULL, 'high-cardinality dimensions cannot be grouped by');
SELECT throws_ok($$INSERT INTO public.dimension_def (key, scope, data_type, cardinality, pii_class, effective_from, description)
                   VALUES ('agent', 'standard', 'id_ref', 'medium', 'none', '2026-12-06', 'x')$$,
                 '23514', NULL, 'an id_ref says what it refers to');
SELECT throws_ok($$INSERT INTO public.measure_def (key, unit, additivity, aggregations, description)
                   VALUES ('p95_latency', 'seconds', 'non_additive', '{sum,p95}', 'x')$$,
                 '23514', NULL, 'a non-additive measure cannot be summed');
SELECT lives_ok($$INSERT INTO public.measure_def (key, unit, additivity, aggregations, description)
                  VALUES ('p95_latency', 'seconds', 'non_additive', '{p95,max}', 'x')$$,
                'a non-additive measure with valid aggregations is accepted');
SELECT throws_ok($$INSERT INTO public.measure_storage (measure_key, grain, location) VALUES ('p95_latency', 'span', 'column:latency')$$,
                 '23514', NULL, 'storage is only in a known fact');
SELECT throws_ok($$INSERT INTO public.measure_storage (measure_key, grain, location) VALUES ('p95_latency', 'usage_fact', 'attrs:Bad Key')$$,
                 '23514', NULL, 'storage locations are column:<name> or attrs:<key>');
SELECT throws_ok($$INSERT INTO public.dimension_mapping (source_kind, mapping_version, source_path, dimension_key, dimension_version, transform, effective_from)
                   VALUES ('anthropic_analytics_api', 2, 'group.speed', 'anthropic.speed', 1, 'identity', '2026-12-06')$$,
                 '23503', NULL, 'a mapping must target a registered dimension');
SELECT throws_ok($$INSERT INTO public.dimension_mapping (source_kind, mapping_version, source_path, dimension_key, dimension_version, transform, effective_from)
                   VALUES ('anthropic_analytics_api', 3, 'group.product', 'product', 1, 'eval(x)', '2026-12-06')$$,
                 '23514', NULL, 'transforms come from a fixed vocabulary');

-- ---------------------------------------------------------------------------
-- 4. FX rates: sourced, positive, never edited
-- ---------------------------------------------------------------------------
-- Test values only; no real rate is asserted.
SELECT lives_ok($$INSERT INTO public.fx_rate (rate_date, from_currency, to_currency, rate, source, retrieved_at)
                  VALUES ('2026-10-03', 'USD', 'INR', 80, 'test_source', now())$$, 'a sourced rate is accepted');
SELECT throws_ok($$INSERT INTO public.fx_rate (rate_date, from_currency, to_currency, rate, source, retrieved_at)
                   VALUES ('2026-10-03', 'USD', 'INR', 81, 'test_source', now())$$,
                 '23505', NULL, 'one rate per day, pair and source');
SELECT lives_ok($$INSERT INTO public.fx_rate (rate_date, from_currency, to_currency, rate, source, retrieved_at)
                  VALUES ('2026-10-03', 'USD', 'INR', 81, 'other_source', now())$$, 'another source may publish its own rate');
SELECT throws_ok($$INSERT INTO public.fx_rate (rate_date, from_currency, to_currency, rate, source, retrieved_at)
                   VALUES ('2026-10-03', 'USD', 'USD', 1, 'test_source', now())$$, '23514', NULL, 'no rate from a currency to itself');
SELECT throws_ok($$INSERT INTO public.fx_rate (rate_date, from_currency, to_currency, rate, source, retrieved_at)
                   VALUES ('2026-10-04', 'USD', 'EUR', 0, 'test_source', now())$$, '23514', NULL, 'rates are positive');
SELECT throws_ok($$UPDATE public.fx_rate SET rate = 82 WHERE source = 'test_source'$$, '42501', NULL, 'rates are never edited');
SELECT throws_ok($$DELETE FROM public.fx_rate WHERE source = 'test_source'$$, '42501', NULL, 'rates are never deleted');

-- ---------------------------------------------------------------------------
-- 5. Unregistered attrs keys are visible per organization
-- ---------------------------------------------------------------------------
INSERT INTO auth.users (id, email, raw_user_meta_data) VALUES
  ('a7a7a7a7-0000-0000-0000-000000000001', 'owner@reg.test', '{}'),
  ('b8b8b8b8-0000-0000-0000-000000000001', 'outsider@reg.test', '{}');
INSERT INTO public.organizations (id, name) VALUES ('org_reg', 'Reg Org'), ('org_reg_other', 'Other');
INSERT INTO public.org_members (org_id, user_id, role) VALUES
  ('org_reg', 'a7a7a7a7-0000-0000-0000-000000000001', 'owner'),
  ('org_reg_other', 'b8b8b8b8-0000-0000-0000-000000000001', 'owner');

SET LOCAL ROLE authenticated;
SELECT set_config('request.jwt.claims', '{"sub":"a7a7a7a7-0000-0000-0000-000000000001","role":"authenticated"}', true);
SELECT set_config('t.conn', public.connector_register('org_reg', 'anthropic', 'claude_enterprise', 'E', 'api_key',
  'sk-ant-api01-…eeee', repeat('e', 64), 'org_R', '[{"adapter":"analytics_usage","status":"ok"}]')::text, true);
-- Rows carrying every attrs key the mapping-v3 normaliser can write.
SELECT is(public.connector_ingest('org_reg', current_setting('t.conn')::uuid, jsonb_build_object(
  'manifest', jsonb_build_object('sha256', repeat('a', 64)), 'runs', '[]'::jsonb,
  'usage', jsonb_build_array(
    jsonb_build_object('usage_date', '2026-10-03', 'tool', 'api', 'product', 'messages_api', 'model', 'claude-r',
      'service_tier', 'standard', 'actor_subject', 'apikey_R', 'actor_kind', 'api_key', 'input_tokens', 1, 'output_tokens', 1,
      'mapping_version', 3,
      'attrs', jsonb_build_object('source', 'anthropic_analytics_api', 'workspace_id', 'wrkspc_R', 'api_key_id', 'apikey_R',
                                  'partial', true),
      'dedupe_key', 'u1')),
  'costs', jsonb_build_array(
    jsonb_build_object('usage_date', '2026-10-03', 'model', 'claude-r', 'product', 'messages_api', 'workspace_id', 'wrkspc_R',
      'api_key_id', 'apikey_R', 'service_tier', 'standard', 'cost_type', 'tokens', 'amount', '0.5', 'list_amount', '0.5',
      'currency', 'USD', 'partial', true, 'mapping_version', 3, 'dedupe_key', 'u1|tokens')),
  'attribution', jsonb_build_array(
    jsonb_build_object('usage_date', '2026-10-03', 'tool', 'api', 'product', 'claude_code', 'model', 'claude-r',
      'actor_email', 'gone@reg.test', 'actor_kind', 'user', 'input_tokens', 1, 'output_tokens', 1, 'mapping_version', 3,
      'reported_cost', '0.5', 'reported_currency', 'USD',
      'attrs', jsonb_build_object('source', 'anthropic_actor_attribution', 'workspace_id', 'wrkspc_R', 'api_key_id', 'apikey_R',
                                  'actor_type', 'user_actor', 'user_id', 'user_R', 'actor_deleted', true, 'partial', true),
      'dedupe_key', 'x1'),
    jsonb_build_object('usage_date', '2026-10-03', 'tool', 'api', 'product', 'messages_api', 'model', 'claude-r',
      'actor_subject', 'apikey_R', 'actor_kind', 'api_key', 'mapping_version', 3, 'reported_cost', '0.1', 'reported_currency', 'USD',
      'attrs', jsonb_build_object('source', 'anthropic_actor_attribution', 'api_key_id', 'apikey_R', 'actor_type', 'api_actor',
                                  'usage_missing', true),
      'dedupe_key', 'x2')),
  'activity', jsonb_build_array(
    jsonb_build_object('usage_date', '2026-10-03', 'tool', 'claude_app', 'product', 'all', 'actor_email', 'gone@reg.test',
      'actor_kind', 'user', 'messages', 4, 'mapping_version', 3,
      'attrs', jsonb_build_object('source', 'anthropic_enterprise_activity', 'user_id', 'user_R', 'rbac_group_name', 'Eng',
                                  'web_search_count', 2, 'claude_code', jsonb_build_object('commits', 1, 'sessions', 1)),
      'dedupe_key', 'a1')))) ->> 'status', 'loaded', 'a sync with every normaliser attrs key loads');
SELECT is((SELECT count(*) FROM public.attrs_unregistered WHERE org_id = 'org_reg'), 0::bigint,
          'every attrs key the normaliser and ingest write is registered');
RESET ROLE;

-- A file-pilot row with a key nobody registered.
INSERT INTO public.consumption (org_id, usage_date, source_kind, raw_id, vendor_party_id, tool, dedupe_key, content_hash, attrs)
SELECT c.org_id, c.usage_date, 'claude_team_spend_csv', c.raw_id, c.vendor_party_id, 'claude_app', 'file-1', 'h',
       '{"department": "Eng"}'::jsonb
FROM public.consumption c WHERE c.org_id = 'org_reg' AND c.dedupe_key = 'a1';

SET LOCAL ROLE authenticated;
SELECT is((SELECT grain || ':' || source_kind || ':' || attr_key || ':' || row_count FROM public.attrs_unregistered WHERE org_id = 'org_reg'),
          'usage_fact:claude_team_spend_csv:department:1', 'an unregistered key is counted, not dropped');
SELECT set_config('request.jwt.claims', '{"sub":"b8b8b8b8-0000-0000-0000-000000000001","role":"authenticated"}', true);
SELECT is((SELECT count(*) FROM public.attrs_unregistered WHERE org_id = 'org_reg'), 0::bigint,
          'outsiders cannot see another organization''s keys');
RESET ROLE;

SELECT * FROM finish();
ROLLBACK;
