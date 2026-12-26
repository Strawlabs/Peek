-- Phase 1 W1, PR 1.3: usage facts (consumption) and cost facts.
-- See supabase/migrations/20261223000000_usage_and_cost_facts.sql.
BEGIN;
CREATE EXTENSION IF NOT EXISTS pgtap WITH SCHEMA extensions;

SELECT plan(46);

-- ---------------------------------------------------------------------------
-- Fixtures
-- ---------------------------------------------------------------------------
INSERT INTO auth.users (id, email, raw_user_meta_data) VALUES
  ('e1e1e1e1-0000-0000-0000-000000000001', 'owner@fact.test',    '{}'),
  ('e1e1e1e1-0000-0000-0000-000000000002', 'viewer@fact.test',   '{}'),
  ('f2f2f2f2-0000-0000-0000-000000000001', 'outsider@fact.test', '{}');
INSERT INTO public.organizations (id, name) VALUES ('org_fact', 'Fact Org'), ('org_fact_other', 'Other Org');
INSERT INTO public.org_members (org_id, user_id, role) VALUES
  ('org_fact',       'e1e1e1e1-0000-0000-0000-000000000001', 'owner'),
  ('org_fact',       'e1e1e1e1-0000-0000-0000-000000000002', 'viewer'),
  ('org_fact_other', 'f2f2f2f2-0000-0000-0000-000000000001', 'owner');

CREATE SCHEMA fact_helpers;
GRANT USAGE ON SCHEMA fact_helpers TO authenticated;
CREATE FUNCTION fact_helpers.login(uid text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  PERFORM set_config('request.jwt.claims', json_build_object('sub', uid, 'role', 'authenticated')::text, true);
END $$;
-- One analytics group with its usage and cost together. fact_helpers.batch
-- splits it into the mapping-v3 usage[] and costs[] arrays (tier standard,
-- cost component tokens), as the normaliser sends them.
CREATE FUNCTION fact_helpers.row(key text, ws text, apikey text, input int, cw5 int, cw1 int,
                                 cost text, list text, usage_missing boolean DEFAULT false) RETURNS jsonb
LANGUAGE sql AS $$
  SELECT jsonb_strip_nulls(jsonb_build_object(
    'usage_date', '2026-10-03', 'tool', 'api', 'product', 'messages_api', 'model', 'claude-test-model',
    'actor_subject', apikey, 'actor_kind', 'api_key',
    'input_tokens', CASE WHEN NOT usage_missing THEN input END,
    'output_tokens', CASE WHEN NOT usage_missing THEN 5 END,
    'cache_read_tokens', CASE WHEN NOT usage_missing THEN 1 END,
    'cache_write_tokens', CASE WHEN NOT usage_missing THEN cw5 + cw1 END,
    'cache_write_5m_tokens', CASE WHEN NOT usage_missing THEN cw5 END,
    'cache_write_1h_tokens', CASE WHEN NOT usage_missing THEN cw1 END,
    'web_search_requests', CASE WHEN NOT usage_missing THEN 0 END,
    'reported_cost', cost, 'reported_currency', CASE WHEN cost IS NOT NULL THEN 'USD' END, 'list_cost', list,
    'attrs', jsonb_strip_nulls(jsonb_build_object('workspace_id', ws, 'api_key_id', apikey,
                                                  'usage_missing', CASE WHEN usage_missing THEN true END)),
    'dedupe_key', key, 'mapping_version', 3));
$$;
CREATE FUNCTION fact_helpers.batch(sha text, rows jsonb) RETURNS jsonb LANGUAGE sql AS $$
  SELECT jsonb_build_object(
    'manifest', jsonb_build_object('sha256', sha, 'period_start', '2026-10-01', 'period_end', '2026-10-31'),
    'family', 'anthropic_console', 'runs', '[]'::jsonb,
    'usage', coalesce((SELECT jsonb_agg((r - 'reported_cost' - 'reported_currency' - 'list_cost')
                                        || jsonb_build_object('service_tier', 'standard',
                                                              'attrs', (r -> 'attrs') - 'usage_missing'))
                       FROM jsonb_array_elements(rows) r
                       WHERE NOT coalesce((r -> 'attrs' ->> 'usage_missing')::boolean, false)), '[]'::jsonb),
    'costs', coalesce((SELECT jsonb_agg(jsonb_strip_nulls(jsonb_build_object(
                         'usage_date', r ->> 'usage_date', 'model', r ->> 'model', 'product', r ->> 'product',
                         'workspace_id', r -> 'attrs' ->> 'workspace_id', 'api_key_id', r -> 'attrs' ->> 'api_key_id',
                         'service_tier', 'standard', 'cost_type', 'tokens', 'amount', r ->> 'reported_cost',
                         'list_amount', r ->> 'list_cost', 'currency', r ->> 'reported_currency',
                         'mapping_version', 3, 'dedupe_key', r ->> 'dedupe_key')))
                       FROM jsonb_array_elements(rows) r WHERE r ->> 'reported_cost' IS NOT NULL), '[]'::jsonb));
$$;
CREATE FUNCTION fact_helpers.ingest(sha_char text, rows jsonb) RETURNS jsonb LANGUAGE sql AS $$
  SELECT public.connector_ingest('org_fact', current_setting('t.conn')::uuid, fact_helpers.batch(repeat(sha_char, 64), rows));
$$;
GRANT EXECUTE ON ALL FUNCTIONS IN SCHEMA fact_helpers TO authenticated;

-- ---------------------------------------------------------------------------
-- 1. Shape and privileges
-- ---------------------------------------------------------------------------
SELECT has_table('public', 'cost_fact', 'cost_fact exists');
SELECT has_view('public', 'usage_fact', 'usage_fact is a view over consumption');
SELECT hasnt_column('public', 'usage_fact', 'reported_cost', 'usage_fact carries no money');
SELECT is((SELECT relrowsecurity FROM pg_class WHERE oid = 'public.cost_fact'::regclass), true, 'cost_fact has row level security');
SELECT is((SELECT count(*) FROM unnest(ARRAY['cost_fact', 'usage_fact']) t, unnest(ARRAY['SELECT', 'INSERT', 'UPDATE', 'DELETE']) p
           WHERE has_table_privilege('anon', 'public.' || t, p)), 0::bigint, 'anon has no privileges on the facts');
SELECT is((SELECT count(*) FROM unnest(ARRAY['INSERT', 'UPDATE', 'DELETE']) p
           WHERE has_table_privilege('authenticated', 'public.cost_fact', p)), 0::bigint, 'signed-in users cannot write cost facts');

-- ---------------------------------------------------------------------------
-- 2. A first sync splits usage from cost
-- ---------------------------------------------------------------------------
SET LOCAL ROLE authenticated;
SELECT fact_helpers.login('e1e1e1e1-0000-0000-0000-000000000001');
SELECT set_config('t.conn', public.connector_register('org_fact', 'anthropic', 'anthropic_console', 'Console', 'api_key',
  'sk-ant-admin01-…ffff', repeat('f', 64), 'org_F',
  '[{"adapter":"analytics_usage","status":"ok"},{"adapter":"analytics_cost","status":"ok"}]')::text, true);
SELECT set_config('t.acc', (SELECT provider_account_id::text FROM public.connector WHERE id = current_setting('t.conn')::uuid), true);

SELECT is(fact_helpers.ingest('1', jsonb_build_array(
            fact_helpers.row('k1', 'wrkspc_A', 'apikey_01One', 100, 3, 2, '1.250000', '1.500000'),
            fact_helpers.row('k2', 'wrkspc_A', 'apikey_01Two', 200, 0, 0, '2.5', '3'),
            fact_helpers.row('k3', NULL,       'apikey_01Two', 10,  0, 0, NULL, NULL)))
          - 'sync_id' - 'raw_id',
          '{"status": "loaded", "cost_new": 2, "summary_days": 0, "cost_revised": 0, "cost_unchanged": 0, "consumption_new": 3,
            "consumption_revised": 0, "consumption_unchanged": 0, "export_rows_superseded": 0, "new_unmatched_identities": 0,
            "attribution_new": 0, "attribution_revised": 0, "attribution_unchanged": 0, "older_mapping_superseded": 0,
            "checks": 0, "checks_mismatched": 0}'::jsonb,
          'first sync: three usage rows, two cost facts');
SELECT is((SELECT count(*) FROM public.consumption WHERE org_id = 'org_fact' AND reported_cost IS NOT NULL), 0::bigint,
          'API usage rows hold no money');
SELECT is((SELECT sum(amount) FROM public.cost_fact WHERE org_id = 'org_fact' AND superseded_by IS NULL), 3.75::numeric,
          'reported cost lands in cost_fact');
SELECT is((SELECT amount::text || '/' || list_amount::text || '/' || currency || '/' || reported_basis || '/' || is_usage::text
           FROM public.cost_fact WHERE org_id = 'org_fact' AND dedupe_key = 'k1'),
          '1.250000/1.500000/USD/contracted/true', 'amount, list amount, currency, basis (post-discount, pre-credit) and usage flag');
SELECT is((SELECT cache_write_5m_tokens || '+' || cache_write_1h_tokens || '=' || cache_write_tokens || ' ws=' || web_search_requests
                  || ' v' || mapping_version || ' ' || evidence_class
           FROM public.consumption WHERE org_id = 'org_fact' AND dedupe_key = 'k1'),
          '3+2=5 ws=0 v3 reported', 'cache writes are kept by lifetime; mapping version and evidence class are stamped');
SELECT is((SELECT s.kind || ':' || s.external_id FROM public.consumption c JOIN public.provider_scope s ON s.org_id = c.org_id AND s.id = c.scope_id
           WHERE c.org_id = 'org_fact' AND c.dedupe_key = 'k1'),
          'workspace:wrkspc_A', 'usage is keyed to its workspace scope');
SELECT is((SELECT s.kind FROM public.consumption c JOIN public.provider_scope s ON s.org_id = c.org_id AND s.id = c.scope_id
           WHERE c.org_id = 'org_fact' AND c.dedupe_key = 'k3'),
          'organization', 'usage with no workspace is keyed to the organization');
SELECT is((SELECT count(*) FROM public.cost_fact f JOIN public.consumption c
             ON c.org_id = f.org_id AND c.dedupe_key = f.dedupe_key AND c.superseded_by IS NULL
           WHERE f.org_id = 'org_fact' AND f.scope_id = c.scope_id AND f.principal_id = c.identity_id
             AND f.provider_account_id = c.provider_account_id AND f.provider_model_id = c.model),
          2::bigint, 'cost facts carry the same scope, principal, account and model as their usage');
SELECT is((SELECT cell_key FROM public.cost_fact WHERE org_id = 'org_fact' AND dedupe_key = 'k1'),
          'anthropic|' || current_setting('t.acc') || '|2026-10-03|day,workspace_id,api_key_id,model,product,service_tier,cost_type|wrkspc_A|apikey_01One|claude-test-model|messages_api|standard|tokens',
          'the cell key names provider, account, day, grain and every pricing dimension, service tier and cost type included');
SELECT is((SELECT provider_model_id || ':' || coalesce(model_id, 'unmapped') FROM public.usage_fact
           WHERE org_id = 'org_fact' AND dedupe_key = 'k1'),
          'claude-test-model:unmapped', 'a new model ID is recorded but never mapped by guesswork');
SELECT is((SELECT principal_id = (SELECT id FROM public.principal WHERE org_id = 'org_fact' AND external_subject = 'apikey_01One')
           FROM public.usage_fact WHERE org_id = 'org_fact' AND dedupe_key = 'k1'),
          true, 'usage_fact exposes the principal');

-- ---------------------------------------------------------------------------
-- 3. Usage and cost are revised independently
-- ---------------------------------------------------------------------------
SELECT is((fact_helpers.ingest('2', jsonb_build_array(
             fact_helpers.row('k1', 'wrkspc_A', 'apikey_01One', 100, 3, 2, '1.25', '1.5'),
             fact_helpers.row('k2', 'wrkspc_A', 'apikey_01Two', 200, 0, 0, '2.5', '3'),
             fact_helpers.row('k3', NULL,       'apikey_01Two', 10,  0, 0, NULL, NULL))) ->> 'cost_unchanged')::int
          + 0, 2, 'the same figures in a new pull are unchanged (amounts compared as numbers)');
SELECT is((SELECT count(*) FROM public.consumption WHERE org_id = 'org_fact'), 3::bigint, 'no usage revisions for identical usage');

SELECT is(fact_helpers.ingest('3', jsonb_build_array(
            fact_helpers.row('k1', 'wrkspc_A', 'apikey_01One', 100, 3, 2, '1.40', '1.5')))
          - 'sync_id' - 'raw_id' - 'status' - 'summary_days' - 'export_rows_superseded' - 'new_unmatched_identities'
          - 'cost_new' - 'consumption_new' - 'attribution_new' - 'attribution_revised' - 'attribution_unchanged'
          - 'older_mapping_superseded' - 'checks' - 'checks_mismatched',
          '{"cost_revised": 1, "cost_unchanged": 0, "consumption_revised": 0, "consumption_unchanged": 1}'::jsonb,
          'a change in cost alone revises the cost fact, not the usage');
SELECT is((SELECT string_agg(revision || ':' || amount::text || ':' || (superseded_by IS NULL)::text, ',' ORDER BY revision)
           FROM public.cost_fact WHERE org_id = 'org_fact' AND dedupe_key = 'k1'),
          '1:1.250000:false,2:1.400000:true', 'the old cost is kept and superseded by the new revision');

SELECT is(fact_helpers.ingest('4', jsonb_build_array(
            fact_helpers.row('k1', 'wrkspc_A', 'apikey_01One', 150, 3, 2, '1.40', '1.5')))
          - 'sync_id' - 'raw_id' - 'status' - 'summary_days' - 'export_rows_superseded' - 'new_unmatched_identities'
          - 'cost_new' - 'consumption_new' - 'attribution_new' - 'attribution_revised' - 'attribution_unchanged'
          - 'older_mapping_superseded' - 'checks' - 'checks_mismatched',
          '{"cost_revised": 0, "cost_unchanged": 1, "consumption_revised": 1, "consumption_unchanged": 0}'::jsonb,
          'a change in usage alone revises the usage, not the cost');

SELECT is(fact_helpers.ingest('5', jsonb_build_array(
            fact_helpers.row('k4', 'wrkspc_B', 'apikey_01One', 0, 0, 0, '0.075', NULL, true))) ->> 'consumption_new',
          '0', 'cost reported without usage creates no usage row');
SELECT is((SELECT amount::text || ' list=' || coalesce(list_amount::text, 'null') FROM public.cost_fact
           WHERE org_id = 'org_fact' AND dedupe_key = 'k4'),
          '0.075000 list=null', '... only a cost fact, with no list amount when none was reported');

SELECT is(fact_helpers.ingest('6', jsonb_build_array(
            fact_helpers.row('k5', 'wrkspc_B', 'apikey_01One', 1, 0, 0, '-0.50', NULL))) ->> 'cost_new',
          '1', 'a negative amount is stored');
SELECT is((SELECT is_usage FROM public.cost_fact WHERE org_id = 'org_fact' AND dedupe_key = 'k5'), false,
          '... but is not usage, so it never enters a reconciliation cell');
SELECT throws_ok($$SELECT fact_helpers.ingest('7', jsonb_build_array(
                     fact_helpers.row('k6', 'wrkspc_B', 'apikey_01One', 1, 0, 0, '1', NULL) - 'reported_currency'))$$,
                 '22023', NULL, 'a cost without a currency is refused');

SELECT is((SELECT sum(amount) FROM public.cost_fact WHERE org_id = 'org_fact' AND superseded_by IS NULL AND is_usage),
          3.975::numeric, 'current usage cost: 1.40 + 2.50 + 0.075');
SELECT is((SELECT count(*) FROM (SELECT dedupe_key FROM public.cost_fact WHERE org_id = 'org_fact' AND superseded_by IS NULL
                                 GROUP BY dedupe_key HAVING count(*) > 1) d),
          0::bigint, 'never two current revisions of one group');

-- ---------------------------------------------------------------------------
-- 4. Isolation
-- ---------------------------------------------------------------------------
SELECT fact_helpers.login('e1e1e1e1-0000-0000-0000-000000000002');
SELECT is((SELECT count(*) FROM public.cost_fact WHERE org_id = 'org_fact'), 5::bigint, 'members read their cost facts (k1 twice, k2, k4, k5)');
SELECT is((SELECT count(*) FROM public.usage_fact WHERE org_id = 'org_fact'), 5::bigint, 'members read their usage facts');
SELECT throws_ok($$SELECT fact_helpers.ingest('8', '[]'::jsonb)$$, '42501', NULL, 'a viewer cannot sync');
SELECT fact_helpers.login('f2f2f2f2-0000-0000-0000-000000000001');
SELECT is((SELECT count(*) FROM public.cost_fact WHERE org_id = 'org_fact')
        + (SELECT count(*) FROM public.usage_fact WHERE org_id = 'org_fact'), 0::bigint, 'outsiders see no facts');
RESET ROLE;

-- ---------------------------------------------------------------------------
-- 5. Invariants
-- ---------------------------------------------------------------------------
SELECT throws_ok($$UPDATE public.cost_fact SET amount = 9 WHERE org_id = 'org_fact' AND dedupe_key = 'k2'$$,
                 '23514', NULL, 'a cost fact cannot be edited');
SELECT throws_ok($$DELETE FROM public.cost_fact WHERE org_id = 'org_fact' AND dedupe_key = 'k2'$$,
                 '23514', NULL, 'a cost fact cannot be deleted');
SELECT throws_ok($$UPDATE public.cost_fact SET superseded_by = id WHERE org_id = 'org_fact' AND dedupe_key = 'k1' AND revision = 1$$,
                 '23514', NULL, 'a superseded cost fact cannot be re-pointed');
SELECT throws_ok($$INSERT INTO public.cost_fact (org_id, source_kind, raw_id, provider, provider_account_id, cost_date, scope_id,
                     cell_grain, amount, currency, reported_basis, is_usage, mapping_version, dedupe_key, content_hash)
                   SELECT org_id, source_kind, raw_id, provider, provider_account_id, cost_date, scope_id,
                          cell_grain, -1, currency, reported_basis, true, 2, 'neg', 'h'
                   FROM public.cost_fact WHERE org_id = 'org_fact' AND dedupe_key = 'k2'$$,
                 '23514', NULL, 'a negative amount cannot be marked as usage');
SELECT throws_ok($$INSERT INTO public.consumption (org_id, usage_date, source_kind, raw_id, vendor_party_id, tool, dedupe_key,
                     content_hash, provider, provider_account_id, scope_id, reported_cost, reported_currency)
                   SELECT org_id, usage_date, source_kind, raw_id, vendor_party_id, tool, 'money', 'h',
                          provider, provider_account_id, scope_id, 1, 'USD'
                   FROM public.consumption WHERE org_id = 'org_fact' AND dedupe_key = 'k2'$$,
                 '23514', NULL, 'API usage rows cannot carry money');
SELECT throws_ok($$INSERT INTO public.consumption (org_id, usage_date, source_kind, raw_id, vendor_party_id, tool, dedupe_key, content_hash)
                   SELECT org_id, usage_date, source_kind, raw_id, vendor_party_id, tool, 'nokeys', 'h'
                   FROM public.consumption WHERE org_id = 'org_fact' AND dedupe_key = 'k2'$$,
                 '23514', NULL, 'API usage rows need their account, scope and provider');
SELECT throws_ok($$UPDATE public.consumption SET cache_write_tokens = 6 WHERE org_id = 'org_fact' AND dedupe_key = 'k1' AND superseded_by IS NULL$$,
                 '23514', NULL, 'the cache-write total must equal its parts');
SELECT throws_ok($$INSERT INTO public.provider_model (provider, provider_model_id) VALUES ('anthropic', ' ')$$,
                 '23514', NULL, 'blank model IDs are refused');
SELECT is(public.iso_date('2026-10-03'), '2026-10-03', 'cell dates are ISO whatever the DateStyle');
SET LOCAL datestyle = 'SQL, DMY';
SELECT is((SELECT count(*) FROM public.cost_fact WHERE org_id = 'org_fact' AND cell_key LIKE '%|2026-10-03|%'), 5::bigint,
          'stored cell keys do not depend on the session DateStyle');

-- ---------------------------------------------------------------------------
-- 6. Rows from an older mapping are retired when version 3 re-pulls their day
-- ---------------------------------------------------------------------------
RESET datestyle;
-- A version 2 (actor-keyed) usage row and cost fact for the same day.
INSERT INTO public.consumption (org_id, usage_date, source_kind, raw_id, vendor_party_id, tool, product, model, input_tokens,
                                provider, provider_account_id, scope_id, mapping_version, dedupe_key, content_hash, attrs)
SELECT org_id, usage_date, source_kind, raw_id, vendor_party_id, tool, product, model, 1,
       provider, provider_account_id, scope_id, 2, 'v2|alice', 'h', '{}'
FROM public.consumption WHERE org_id = 'org_fact' AND dedupe_key = 'k2';
INSERT INTO public.cost_fact (org_id, source_kind, raw_id, provider, provider_account_id, cost_date, scope_id,
                              cell_grain, amount, currency, reported_basis, is_usage, mapping_version, dedupe_key, content_hash)
SELECT org_id, source_kind, raw_id, provider, provider_account_id, cost_date, scope_id,
       'day,workspace_id,api_key_id,model,product', 9, currency, reported_basis, true, 2, 'v2|alice', 'h'
FROM public.cost_fact WHERE org_id = 'org_fact' AND dedupe_key = 'k2';
SET LOCAL ROLE authenticated;
SELECT fact_helpers.login('e1e1e1e1-0000-0000-0000-000000000001');
SELECT is((fact_helpers.ingest('9', jsonb_build_array(
             fact_helpers.row('k2', 'wrkspc_A', 'apikey_01Two', 200, 0, 0, '2.5', '3'))) ->> 'older_mapping_superseded')::int,
          2, 'a version 3 pull of the day supersedes the version 2 usage row and cost fact');
RESET ROLE;
SELECT is((SELECT count(*) FROM public.consumption WHERE org_id = 'org_fact' AND superseded_by IS NULL AND mapping_version < 3)
        + (SELECT count(*) FROM public.cost_fact WHERE org_id = 'org_fact' AND superseded_by IS NULL AND mapping_version < 3),
          0::bigint, 'no older-mapping row stays current, so the day is never counted twice');
SELECT is((SELECT sum(amount) FROM public.cost_fact WHERE org_id = 'org_fact' AND superseded_by IS NULL AND is_usage),
          3.975::numeric, 'current usage cost is unchanged by the retired version 2 fact');

SELECT * FROM finish();
ROLLBACK;
