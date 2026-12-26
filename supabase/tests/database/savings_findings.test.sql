-- Savings findings. See 20270119000000_savings_findings.sql. Every expected
-- figure is worked by hand from the published prices in the comments.
BEGIN;
CREATE EXTENSION IF NOT EXISTS pgtap WITH SCHEMA extensions;
SELECT plan(26);

INSERT INTO auth.users (id, email, raw_user_meta_data) VALUES
  ('5a5a5a5a-0000-0000-0000-000000000001', 'owner@sv.test', '{}'),
  ('5a5a5a5a-0000-0000-0000-000000000002', 'viewer@sv.test', '{}'),
  ('5a5a5a5a-0000-0000-0000-000000000003', 'outsider@sv.test', '{}');
INSERT INTO public.organizations (id, name) VALUES ('org_sv', 'Savings Org');
INSERT INTO public.org_members (org_id, user_id, role) VALUES
  ('org_sv', '5a5a5a5a-0000-0000-0000-000000000001', 'owner'),
  ('org_sv', '5a5a5a5a-0000-0000-0000-000000000002', 'viewer');

-- key, model, tier, input, output, cache read, requests, cost
CREATE TEMP TABLE fx (k text, model text, tier text, tin bigint, tout bigint, cr bigint, req bigint, cost text) ON COMMIT DROP;
INSERT INTO fx VALUES
  -- Opus 5.6 $4/$20: 10M in ($40) + 2M out ($40). 5,000 in and 1,000 out per request.
  ('apikey_A', 'claude-opus-5-6', 'standard', 10000000, 2000000, 0, 2000, '80.00'),
  -- Opus 5 $5/$25: 2M in ($10) + 400k out ($10) = $20, less a 10% discount. 1,000 in, 200 out.
  ('apikey_B', 'claude-opus-5', 'standard', 2000000, 400000, 0, 2000, '18.00'),
  -- Opus 4.6 $5/$25, older tokenizer: 1M in + 200k out = $10.
  ('apikey_C', 'claude-opus-4-6', 'standard', 1000000, 200000, 0, 1000, '10.00'),
  -- Already in batch: nothing to find.
  ('apikey_D', 'claude-opus-5', 'batch', 2000000, 0, 0, 2000, '5.00'),
  -- Cost without token detail: batch only.
  ('apikey_E', 'claude-opus-5', 'standard', NULL, NULL, NULL, NULL, '4.00'),
  -- Large prompts that already read half from the cache: no caching finding.
  ('apikey_F', 'claude-sonnet-5-6', 'standard', 1000000, 0, 1000000, 100, '2.10'),
  -- Below 1% of spend: noise.
  ('apikey_G', 'claude-opus-5', 'standard', 100000, 0, 0, 10, '0.50');

SELECT set_config('request.jwt.claims', json_build_object('sub', '5a5a5a5a-0000-0000-0000-000000000001', 'role', 'authenticated')::text, true);
GRANT SELECT ON fx TO authenticated;
SET LOCAL ROLE authenticated;
SELECT public.connector_register('org_sv', 'anthropic', 'anthropic_console', 'Console', 'api_key', 'sk-ant-admin01-…5a5a',
  repeat('5', 64), 'org_SV', '[{"adapter":"analytics_usage","status":"ok"},{"adapter":"analytics_cost","status":"ok"}]') AS conn \gset
SELECT public.connector_ingest('org_sv', :'conn', jsonb_build_object(
  'manifest', jsonb_build_object('sha256', repeat('5', 64), 'period_start', '2026-11-01', 'period_end', '2026-11-30'),
  'family', 'anthropic_console', 'runs', '[]'::jsonb,
  'usage', (SELECT jsonb_agg(jsonb_build_object('usage_date', '2026-11-10', 'actor_kind', 'api_key', 'actor_subject', k, 'tool', 'api', 'product', 'messages_api',
      'model', model, 'attrs', jsonb_build_object('workspace_id', 'wrkspc_W', 'api_key_id', k), 'service_tier', tier, 'input_tokens', tin, 'output_tokens', tout,
      'cache_read_tokens', cr, 'cache_write_5m_tokens', 0, 'cache_write_1h_tokens', 0, 'requests', req,
      'consumed_quantity', (tin + tout)::text, 'consumed_unit', 'tokens', 'mapping_version', 3, 'dedupe_key', 'u' || k)) FROM fx WHERE tin IS NOT NULL),
  'costs', (SELECT jsonb_agg(jsonb_build_object('usage_date', '2026-11-10', 'model', model, 'product', 'messages_api', 'workspace_id', 'wrkspc_W',
      'api_key_id', k, 'service_tier', tier, 'cost_type', 'tokens', 'amount', cost, 'currency', 'USD', 'mapping_version', 3, 'dedupe_key', 'c' || k)) FROM fx)
    -- Web search is not token spend, and batch does not discount it here.
    || jsonb_build_array(jsonb_build_object('usage_date', '2026-11-10', 'model', 'claude-opus-5-6', 'product', 'messages_api', 'workspace_id', 'wrkspc_W',
      'api_key_id', 'apikey_A', 'service_tier', 'standard', 'cost_type', 'web_search', 'amount', '3.00', 'currency', 'USD', 'mapping_version', 3, 'dedupe_key', 'ws'))
)) IS NOT NULL AS loaded \gset
SELECT public.application_create('org_sv', 'Support agent') AS app \gset
RESET ROLE;
INSERT INTO public.principal_binding (org_id, subject_type, subject_id, target_type, target_id, mode, state, valid_days, attested_by, attested_on)
SELECT 'org_sv', 'principal', p.id, 'application', :'app', 'shared', 'active', daterange('2026-11-01', NULL), '5a5a5a5a-0000-0000-0000-000000000001', '2026-11-01'
FROM public.principal p WHERE p.org_id = 'org_sv' AND p.external_subject = 'apikey_A';
-- C got its owner after the period: nobody's in November, but someone can act now.
INSERT INTO public.principal_binding (org_id, subject_type, subject_id, target_type, target_id, mode, state, valid_days, attested_by, attested_on)
SELECT 'org_sv', 'principal', p.id, 'application', :'app', 'shared', 'active', daterange('2026-12-07', NULL), '5a5a5a5a-0000-0000-0000-000000000001', '2026-12-07'
FROM public.principal p WHERE p.org_id = 'org_sv' AND p.external_subject = 'apikey_C';

SET LOCAL ROLE authenticated;
CREATE TEMP TABLE s ON COMMIT DROP AS SELECT public.finops_savings('org_sv', '2026-11-01', '2026-11-30') AS r;
CREATE FUNCTION pg_temp.f(p_rule text) RETURNS jsonb LANGUAGE sql AS $$
  SELECT e FROM s, jsonb_array_elements(r -> 'findings') e WHERE e ->> 'rule' = p_rule;
$$;
CREATE FUNCTION pg_temp.i(p_rule text, k text) RETURNS jsonb LANGUAGE sql AS $$
  SELECT i FROM jsonb_array_elements(pg_temp.f(p_rule) -> 'items') i WHERE i ->> 'label' = k;
$$;

SELECT is((SELECT (r ->> 'reported_usage')::numeric FROM s), 122.60, 'usage spend is the report''s figure');
SELECT is((SELECT (r ->> 'assessed')::numeric FROM s), 114.60, 'assessed: standard Messages API token cost only (no batch, no web search)');
SELECT is((SELECT (r ->> 'without_tokens')::numeric FROM s), 4.00, 'cost with no token detail is reported as such');

SELECT is((pg_temp.i('batch', 'apikey_A') ->> 'max_saving')::numeric, 40.00, 'batch: half of the token cost, web search left out');
SELECT is((pg_temp.i('batch', 'apikey_B') ->> 'max_saving')::numeric, 9.00, 'batch: half of the discounted cost');
SELECT is((pg_temp.i('batch', 'apikey_E') ->> 'max_saving')::numeric, 2.00, 'batch needs no token detail');
SELECT is(pg_temp.i('batch', 'apikey_D'), NULL, 'usage already in batch is left out');
SELECT is(pg_temp.i('batch', 'apikey_G'), NULL, 'a saving under 1% of spend is left out');
SELECT is((pg_temp.f('batch') ->> 'max_saving')::numeric, 56.00, 'batch total: 40 + 9 + 5 + 2; F saves 1.05, under 1%');

-- Input is $40 of the $80; a cache read on Opus 5.6 costs 5% of it.
SELECT is((pg_temp.i('cache', 'apikey_A') ->> 'max_saving')::numeric, 38.00, 'cache: input cost less the cache read price');
SELECT is((pg_temp.i('cache', 'apikey_A') ->> 'input_per_request')::numeric, 5000::numeric, 'and shows the prompt size behind it');
SELECT is(pg_temp.i('cache', 'apikey_B'), NULL, 'short prompts are not a caching finding');
SELECT is(pg_temp.i('cache', 'apikey_F'), NULL, 'nor is a key that already reads from the cache');
SELECT is(pg_temp.i('cache', 'apikey_E'), NULL, 'nor is cost without token detail');

-- Sonnet 5.6 is $2/$10: B would cost 4 + 4 = 8 of 20, so 60% of $18.
SELECT is((pg_temp.i('model', 'apikey_B') ->> 'max_saving')::numeric, 10.80, 'model: the same tokens at Sonnet 5.6 prices, discount kept');
-- C: $10 becomes $4, times 1.3 for the newer tokenizer.
SELECT is((pg_temp.i('model', 'apikey_C') ->> 'max_saving')::numeric, 4.80, 'model: the newer tokenizer''s extra tokens are counted');
SELECT is(pg_temp.i('model', 'apikey_A'), NULL, 'long answers are not a model finding');
SELECT is(pg_temp.i('model', 'apikey_F'), NULL, 'a model with no known cheaper alternative is not one either');

SELECT is(pg_temp.i('batch', 'apikey_A') -> 'owners', '["Support agent"]'::jsonb, 'a finding names the owner');
SELECT is(pg_temp.i('batch', 'apikey_B') -> 'owners', '[]'::jsonb, 'or says there is none');
SELECT is(pg_temp.i('batch', 'apikey_C') -> 'owners', '["Support agent"]'::jsonb, 'an owner assigned after the period is named: they can act now');
SELECT is(pg_temp.i('unowned', 'apikey_C'), NULL, 'and that key is not listed as unowned');
SELECT is((pg_temp.f('unowned') ->> 'spend')::numeric, 29.60, 'unowned: every key but A and C');
SELECT is(pg_temp.f('unowned') -> 'max_saving', 'null'::jsonb, 'unowned spend claims no saving');

SELECT set_config('request.jwt.claims', json_build_object('sub', '5a5a5a5a-0000-0000-0000-000000000002', 'role', 'authenticated')::text, true) AS c \gset
SELECT lives_ok($$SELECT public.finops_savings('org_sv', '2026-11-01', '2026-11-30')$$, 'a viewer can read it');
SELECT set_config('request.jwt.claims', json_build_object('sub', '5a5a5a5a-0000-0000-0000-000000000003', 'role', 'authenticated')::text, true) AS c \gset
SELECT throws_ok($$SELECT public.finops_savings('org_sv', '2026-11-01', '2026-11-30')$$, '42501', NULL, 'an outsider cannot');
RESET ROLE;
SELECT * FROM finish();
ROLLBACK;
