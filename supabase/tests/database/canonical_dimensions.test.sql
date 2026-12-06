-- Phase 1 W1 (PRs 1.1, 1.2): provider accounts, scopes, model and price
-- catalogue, principals. See supabase/migrations/20261222000000_canonical_dimensions.sql.
BEGIN;
CREATE EXTENSION IF NOT EXISTS pgtap WITH SCHEMA extensions;

SELECT plan(44);

-- ---------------------------------------------------------------------------
-- Fixtures
-- ---------------------------------------------------------------------------
INSERT INTO auth.users (id, email, raw_user_meta_data) VALUES
  ('c1c1c1c1-0000-0000-0000-000000000001', 'owner@dim.test',    '{}'),
  ('c1c1c1c1-0000-0000-0000-000000000002', 'viewer@dim.test',   '{}'),
  ('d2d2d2d2-0000-0000-0000-000000000001', 'outsider@dim.test', '{}');
INSERT INTO public.organizations (id, name) VALUES ('org_dim', 'Dim Org'), ('org_dim_other', 'Other Org');
INSERT INTO public.org_members (org_id, user_id, role) VALUES
  ('org_dim',       'c1c1c1c1-0000-0000-0000-000000000001', 'owner'),
  ('org_dim',       'c1c1c1c1-0000-0000-0000-000000000002', 'viewer'),
  ('org_dim_other', 'd2d2d2d2-0000-0000-0000-000000000001', 'owner');

CREATE SCHEMA dim_helpers;
GRANT USAGE ON SCHEMA dim_helpers TO authenticated;
CREATE FUNCTION dim_helpers.login(uid text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  PERFORM set_config('request.jwt.claims', json_build_object('sub', uid, 'role', 'authenticated')::text, true);
END $$;
CREATE FUNCTION dim_helpers.reg(sha_char text, ext text) RETURNS uuid LANGUAGE sql AS $$
  SELECT public.connector_register('org_dim', 'anthropic', 'anthropic_console', 'Console', 'api_key',
    'sk-ant-admin01-…' || sha_char, repeat(sha_char, 64), ext,
    '[{"adapter":"analytics_usage","status":"ok"},{"adapter":"analytics_cost","status":"ok"}]');
$$;
-- One analytics row per workspace given.
CREATE FUNCTION dim_helpers.batch(sha text, workspaces text[]) RETURNS jsonb LANGUAGE sql AS $$
  SELECT jsonb_build_object(
    'manifest', jsonb_build_object('sha256', sha, 'period_start', '2026-10-01', 'period_end', '2026-10-31'),
    'family', 'anthropic_console',
    'consumption', (SELECT jsonb_agg(jsonb_build_object(
        'usage_date', '2026-10-03', 'tool', 'api', 'product', 'messages_api', 'model', 'claude-sonnet',
        'actor_subject', 'apikey_01' || w, 'actor_kind', 'api_key', 'input_tokens', 10, 'output_tokens', 1,
        'attrs', jsonb_build_object('workspace_id', w), 'dedupe_key', '2026-10-03|' || w))
      FROM unnest(workspaces) AS w),
    'runs', '[]'::jsonb);
$$;
GRANT EXECUTE ON ALL FUNCTIONS IN SCHEMA dim_helpers TO authenticated;

-- ---------------------------------------------------------------------------
-- 1. Shape and privileges
-- ---------------------------------------------------------------------------
SELECT has_table('public', 'principal', 'identity is renamed to principal');
SELECT has_view('public', 'identity', 'identity remains as a compatibility view');
SELECT is((SELECT count(*) FROM pg_class
           WHERE relnamespace = 'public'::regnamespace AND relrowsecurity
             AND relname IN ('provider_account', 'provider_scope', 'scope_ancestor', 'model', 'provider_model', 'price_entry', 'principal')),
          7::bigint, 'row level security is on for every new table and principal');
SELECT is((SELECT count(*) FROM unnest(ARRAY['provider_account', 'provider_scope', 'scope_ancestor', 'model',
                                              'provider_model', 'price_entry', 'principal', 'identity']) t,
                                unnest(ARRAY['SELECT', 'INSERT', 'UPDATE', 'DELETE']) p
           WHERE has_table_privilege('anon', 'public.' || t, p)),
          0::bigint, 'anon has no privileges on the new tables, principal or identity');
SELECT is((SELECT count(*) FROM unnest(ARRAY['provider_account', 'provider_scope', 'scope_ancestor', 'model',
                                              'provider_model', 'price_entry']) t,
                                unnest(ARRAY['INSERT', 'UPDATE', 'DELETE']) p
           WHERE has_table_privilege('authenticated', 'public.' || t, p)),
          0::bigint, 'signed-in users cannot write accounts, scopes or the catalogue directly');

-- ---------------------------------------------------------------------------
-- 2. Connectors and provider accounts
-- ---------------------------------------------------------------------------
SET LOCAL ROLE authenticated;
SELECT dim_helpers.login('c1c1c1c1-0000-0000-0000-000000000001');

SELECT set_config('t.c1', dim_helpers.reg('1', 'org_A')::text, true);
SELECT set_config('t.acc_a', (SELECT provider_account_id::text FROM public.connector WHERE id = current_setting('t.c1')::uuid), true);
SELECT isnt(current_setting('t.acc_a'), '', 'a new connector is linked to a provider account');
SELECT is((SELECT external_account_id FROM public.provider_account WHERE id = current_setting('t.acc_a')::uuid),
          'org_A', 'the account carries the provider''s organization ID');
SELECT is((SELECT kind || ':' || external_id FROM public.provider_scope
           WHERE provider_account_id = current_setting('t.acc_a')::uuid),
          'organization:org_A', 'the account starts with its organization scope, and only that');
SELECT is((SELECT count(*) FROM public.scope_ancestor a JOIN public.provider_scope s ON s.org_id = a.org_id AND s.id = a.descendant_id
           WHERE s.provider_account_id = current_setting('t.acc_a')::uuid AND a.depth = 0),
          1::bigint, 'the root scope is its own ancestor at depth 0');
SELECT is((SELECT payload ->> 'provider_account_id' FROM public.audit_events
           WHERE org_id = 'org_dim' AND action = 'connector.probed' AND entity_id = current_setting('t.c1') ORDER BY seq DESC LIMIT 1),
          current_setting('t.acc_a'), 'the probe audit event names the account');

SELECT set_config('t.c2', dim_helpers.reg('2', 'org_A')::text, true);
SELECT is((SELECT provider_account_id::text FROM public.connector WHERE id = current_setting('t.c2')::uuid),
          current_setting('t.acc_a'), 'a second key for the same organization shares the account');

SELECT set_config('t.c3', dim_helpers.reg('3', NULL)::text, true);
SELECT set_config('t.acc_3', (SELECT provider_account_id::text FROM public.connector WHERE id = current_setting('t.c3')::uuid), true);
SELECT isnt(current_setting('t.acc_3'), current_setting('t.acc_a'), 'a key with no known organization gets its own account');
SELECT is(dim_helpers.reg('3', 'org_B')::text, current_setting('t.c3'), 're-registering the key keeps the connector');
SELECT is((SELECT a.external_account_id || '/' || s.external_id FROM public.provider_account a
           JOIN public.provider_scope s ON s.org_id = a.org_id AND s.provider_account_id = a.id AND s.kind = 'organization'
           WHERE a.id = current_setting('t.acc_3')::uuid),
          'org_B/org_B', 'the account and its root scope learn the organization ID later');

SELECT set_config('t.c4', dim_helpers.reg('4', NULL)::text, true);
SELECT is(dim_helpers.reg('4', 'org_A')::text, current_setting('t.c4'), 'a key may later report an organization another account holds');
SELECT is((SELECT coalesce(a.external_account_id, '(none)') || ' ' || (a.id::text = current_setting('t.acc_a'))::text
           FROM public.connector c JOIN public.provider_account a ON a.org_id = c.org_id AND a.id = c.provider_account_id
           WHERE c.id = current_setting('t.c4')::uuid),
          '(none) false', 'that ID is not taken over and the connector keeps its own account (accounts are merged by hand)');

SELECT throws_ok($$SELECT dim_helpers.reg('2', 'org_Z')$$, '23514', NULL,
                 'a key that reports a different organization is refused, not remapped');
SELECT is((SELECT external_org_id FROM public.connector WHERE key_sha256 = repeat('2', 64)), 'org_A',
          'the refused registration changed nothing');

-- ---------------------------------------------------------------------------
-- 3. Workspaces from synced usage
-- ---------------------------------------------------------------------------
SELECT is(public.connector_ingest('org_dim', current_setting('t.c1')::uuid,
            dim_helpers.batch(repeat('a', 64), ARRAY['wrkspc_1', 'wrkspc_2'])) ->> 'status', 'loaded', 'sync loads');
SELECT is((SELECT string_agg(external_id, ',' ORDER BY external_id) FROM public.provider_scope
           WHERE provider_account_id = current_setting('t.acc_a')::uuid AND kind = 'workspace'),
          'wrkspc_1,wrkspc_2', 'reported workspaces become scopes of the connector''s account');
SELECT is((SELECT string_agg(a.depth::text || ':' || anc.kind, ',' ORDER BY a.depth)
           FROM public.provider_scope s
           JOIN public.scope_ancestor a ON a.org_id = s.org_id AND a.descendant_id = s.id
           JOIN public.provider_scope anc ON anc.org_id = a.org_id AND anc.id = a.ancestor_id
           WHERE s.provider_account_id = current_setting('t.acc_a')::uuid AND s.external_id = 'wrkspc_1'),
          '0:workspace,1:organization', 'a workspace''s ancestors are itself and the organization');
SELECT is(public.connector_ingest('org_dim', current_setting('t.c1')::uuid,
            dim_helpers.batch(repeat('b', 64), ARRAY['wrkspc_1', 'wrkspc_3'])) ->> 'status', 'loaded', 'a later sync loads');
SELECT is((SELECT count(*) FROM public.provider_scope
           WHERE provider_account_id = current_setting('t.acc_a')::uuid AND kind = 'workspace'),
          3::bigint, 'workspaces are not duplicated across syncs');

SELECT dim_helpers.login('c1c1c1c1-0000-0000-0000-000000000002');
SELECT is((SELECT count(*) FROM public.provider_scope WHERE org_id = 'org_dim'), 6::bigint,
          'members read their scopes (3 roots, 3 workspaces)');
SELECT dim_helpers.login('d2d2d2d2-0000-0000-0000-000000000001');
SELECT is((SELECT count(*) FROM public.provider_account WHERE org_id = 'org_dim')
        + (SELECT count(*) FROM public.provider_scope WHERE org_id = 'org_dim')
        + (SELECT count(*) FROM public.scope_ancestor WHERE org_id = 'org_dim'),
          0::bigint, 'outsiders see no accounts, scopes or ancestry');
RESET ROLE;

SELECT is(public.backfill_reported_workspaces('org_dim'), 0, 'the workspace backfill is idempotent');

-- ---------------------------------------------------------------------------
-- 4. Scope and account invariants
-- ---------------------------------------------------------------------------
SELECT throws_ok($$INSERT INTO public.provider_scope (org_id, provider_account_id, kind, external_id, parent_id)
                   SELECT 'org_dim', current_setting('t.acc_3')::uuid, 'workspace', 'wrkspc_x', s.id
                   FROM public.provider_scope s WHERE s.provider_account_id = current_setting('t.acc_a')::uuid AND s.kind = 'organization'$$,
                 '23514', NULL, 'a scope''s parent must be in the same account');
SELECT throws_ok($$INSERT INTO public.provider_scope (org_id, provider_account_id, kind, external_id)
                   VALUES ('org_dim', current_setting('t.acc_a')::uuid, 'organization', 'org_A2')$$,
                 '23505', NULL, 'an account has exactly one organization scope');
SELECT throws_ok($$INSERT INTO public.provider_scope (org_id, provider_account_id, kind, parent_id)
                   SELECT 'org_dim', current_setting('t.acc_a')::uuid, 'workspace', s.id
                   FROM public.provider_scope s WHERE s.provider_account_id = current_setting('t.acc_a')::uuid AND s.kind = 'organization'$$,
                 '23514', NULL, 'a workspace needs its provider ID');
SELECT throws_ok($$UPDATE public.provider_scope SET parent_id = NULL, kind = 'organization'
                   WHERE provider_account_id = current_setting('t.acc_a')::uuid AND external_id = 'wrkspc_1'$$,
                 '23514', NULL, 'scopes cannot move');
SELECT lives_ok($$UPDATE public.provider_scope SET name = 'Platform'
                  WHERE provider_account_id = current_setting('t.acc_a')::uuid AND external_id = 'wrkspc_1'$$,
                'a scope can be renamed');
SELECT throws_ok($$UPDATE public.provider_account SET external_account_id = 'org_C' WHERE id = current_setting('t.acc_a')::uuid$$,
                 '23514', NULL, 'an account''s provider ID cannot change once known');

-- ---------------------------------------------------------------------------
-- 5. Price entries: versioned, sourced, never overlapping
-- ---------------------------------------------------------------------------
-- Test values only; no real price is asserted here.
INSERT INTO public.model (id, vendor, display_name) VALUES ('test-model', 'anthropic', 'Test model');
INSERT INTO public.provider_model (provider, provider_model_id, model_id) VALUES ('anthropic', 'test-model-20260101', 'test-model');
SELECT lives_ok($$INSERT INTO public.price_entry (model_id, measure, unit_price, per_quantity, currency, effective, source_url, retrieved_on)
                  VALUES ('test-model', 'input_tokens', 1, 1000000, 'USD', '[2026-01-01,)', 'https://example.test/pricing', '2026-12-01')$$,
                'a sourced price entry is accepted');
SELECT throws_ok($$INSERT INTO public.price_entry (model_id, measure, unit_price, per_quantity, currency, effective, source_url, retrieved_on)
                   VALUES ('test-model', 'input_tokens', 2, 1000000, 'USD', '[2026-06-01,)', 'https://example.test/pricing', '2026-12-01')$$,
                 '23P01', NULL, 'overlapping prices for the same model, measure, tier and currency are refused');
SELECT throws_ok($$UPDATE public.price_entry SET unit_price = 3 WHERE model_id = 'test-model'$$,
                 '23514', NULL, 'a price cannot be edited');
SELECT lives_ok($$UPDATE public.price_entry SET effective = '[2026-01-01,2026-06-01)' WHERE model_id = 'test-model'$$,
                'an open range can be closed');
SELECT lives_ok($$INSERT INTO public.price_entry (model_id, measure, unit_price, per_quantity, currency, effective, source_url, retrieved_on)
                  VALUES ('test-model', 'input_tokens', 2, 1000000, 'USD', '[2026-06-01,)', 'https://example.test/pricing', '2026-12-01')$$,
                'the next version starts where the last one ends');
SELECT throws_ok($$UPDATE public.price_entry SET effective = '[2026-01-01,2026-03-01)' WHERE upper(effective) = '2026-06-01'$$,
                 '23514', NULL, 'a closed range cannot be changed');
SELECT throws_ok($$DELETE FROM public.price_entry WHERE model_id = 'test-model'$$, '23514', NULL, 'price entries are never deleted');
SELECT throws_ok($$INSERT INTO public.price_entry (model_id, measure, unit_price, per_quantity, currency, effective, source_url, retrieved_on)
                   VALUES ('test-model', 'output_tokens', 1, 1000000, 'USD', '[2026-01-01,)', 'http://example.test', '2026-12-01')$$,
                 '23514', NULL, 'a price entry must cite an https source');

-- ---------------------------------------------------------------------------
-- 6. Principals through the compatibility view
-- ---------------------------------------------------------------------------
SELECT throws_ok($$INSERT INTO public.identity (org_id, party_id, external_subject, kind)
                   SELECT 'org_dim', id, 'legacy', 'shared_key' FROM public.party WHERE org_id = 'org_dim' AND name = 'Anthropic'$$,
                 '23514', NULL, 'the retired shared_key kind is refused');
SELECT lives_ok($$INSERT INTO public.identity (org_id, party_id, external_subject, kind)
                  SELECT 'org_dim', id, 'repo:acme/app', 'workload_identity' FROM public.party WHERE org_id = 'org_dim' AND name = 'Anthropic'
                  ON CONFLICT (org_id, party_id, subject_key) DO UPDATE SET confidence = 'low'$$,
                'workload principals insert through the view');
SELECT lives_ok($$INSERT INTO public.identity (org_id, party_id, external_subject, kind)
                  SELECT 'org_dim', id, 'repo:acme/app', 'workload_identity' FROM public.party WHERE org_id = 'org_dim' AND name = 'Anthropic'
                  ON CONFLICT (org_id, party_id, subject_key) DO UPDATE SET confidence = 'low'$$,
                'ON CONFLICT works through the view');
SELECT is((SELECT kind || ':' || confidence FROM public.principal WHERE org_id = 'org_dim' AND external_subject = 'repo:acme/app'),
          'workload_identity:low', 'one principal, updated by the conflict clause');

SELECT * FROM finish();
ROLLBACK;
