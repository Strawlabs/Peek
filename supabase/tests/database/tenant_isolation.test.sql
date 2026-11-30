-- S1 exit-gate tests: tenant isolation, roles and RPCs.
-- Run with: supabase test db   (needs Docker; runs in CI job supabase-db-tests)

BEGIN;
CREATE EXTENSION IF NOT EXISTS pgtap WITH SCHEMA extensions;

SELECT plan(51);

-- ---------------------------------------------------------------------------
-- Fixtures (as postgres, which bypasses RLS)
-- ---------------------------------------------------------------------------
INSERT INTO auth.users (id, email, raw_user_meta_data) VALUES
  ('aaaaaaaa-0000-0000-0000-000000000001', 'owner-a@test.local',  '{}'),
  ('aaaaaaaa-0000-0000-0000-000000000002', 'viewer-a@test.local', '{}'),
  ('bbbbbbbb-0000-0000-0000-000000000001', 'owner-b@test.local',  '{}'),
  ('cccccccc-0000-0000-0000-000000000001', 'outsider@test.local', '{"org_id":"org_a"}');

INSERT INTO public.organizations (id, name) VALUES ('org_a', 'Org A'), ('org_b', 'Org B');

INSERT INTO public.org_members (org_id, user_id, role) VALUES
  ('org_a', 'aaaaaaaa-0000-0000-0000-000000000001', 'owner'),
  ('org_a', 'aaaaaaaa-0000-0000-0000-000000000002', 'viewer'),
  ('org_b', 'bbbbbbbb-0000-0000-0000-000000000001', 'owner');

INSERT INTO public.users (id, org_id, name, email, role, status) VALUES
  ('aaaaaaaa-0000-0000-0000-000000000001', 'org_a', 'Owner A',  'owner-a@test.local',  'Super Admin', 'Active'),
  ('aaaaaaaa-0000-0000-0000-000000000002', 'org_a', 'Viewer A', 'viewer-a@test.local', 'Viewer',      'Active'),
  ('bbbbbbbb-0000-0000-0000-000000000001', 'org_b', 'Owner B',  'owner-b@test.local',  'Super Admin', 'Active');

INSERT INTO public.providers (id, org_id, name, status, models) VALUES
  ('openai', 'org_a', 'OpenAI', 'connected', '{}'),
  ('openai', 'org_b', 'OpenAI', 'connected', '{}');
INSERT INTO public.policies (id, org_id, name, description, type, active, action) VALUES
  ('pol-pii', 'org_a', 'PII', 'd', 'data_leakage', true, 'block'),
  ('pol-pii', 'org_b', 'PII', 'd', 'data_leakage', true, 'block'),
  ('pol-a-only', 'org_a', 'A only', 'd', 'model_restriction', true, 'flag');
INSERT INTO public.budgets (team, org_id, limit_amount, spent) VALUES
  ('Engineering', 'org_a', 100, 0),
  ('Engineering', 'org_b', 100, 0);
INSERT INTO public.recommendations (id, org_id, title, category, suggestion, savings, confidence, status, evidence) VALUES
  ('rec-1', 'org_a', 't', 'cost', 's', 1, 1, 'active', 'e'),
  ('rec-1', 'org_b', 't', 'cost', 's', 1, 1, 'active', 'e');
INSERT INTO public.outcomes (id, org_id, workflow, department, metric_name, volume, cost_per_outcome, roi_score, necessity) VALUES
  ('out-1', 'org_a', 'w', 'd', 'm', 1, 1, 'High', 'Hybrid'),
  ('out-1', 'org_b', 'w', 'd', 'm', 1, 1, 'High', 'Hybrid');
INSERT INTO public.requests (id, org_id, provider, model, tokens_in, tokens_out, cost, latency, timestamp, team, project, department, workflow, customer, prompt, response, status) VALUES
  ('req-a', 'org_a', 'openai', 'gpt', 1, 1, 0.1, 0.1, 1, 'Engineering', 'p', 'd', 'w', 'c', NULL, NULL, 'Optimal'),
  ('req-b', 'org_b', 'openai', 'gpt', 1, 1, 0.1, 0.1, 1, 'Engineering', 'p', 'd', 'w', 'c', NULL, NULL, 'Optimal');
INSERT INTO public.api_keys (id, org_id, team, name, key_prefix, key_hash, active) VALUES
  ('key-b', 'org_b', 'Engineering', 'b', 'pk_live_bbbbbbbb', repeat('b', 64), true);
INSERT INTO public.usage_connectors (id, org_id, name, provider, tool_type, status) VALUES
  ('con-b', 'org_b', 'c', 'openai', 'api', 'connected');

-- Helpers live in a throwaway schema (rolled back with the test).
CREATE SCHEMA test_helpers;
GRANT USAGE ON SCHEMA test_helpers TO anon, authenticated;

-- Runs a statement as the current role and returns the number of rows it touched.
CREATE FUNCTION test_helpers.affected(sql text) RETURNS integer LANGUAGE plpgsql AS $$
DECLARE n integer;
BEGIN
  EXECUTE sql;
  GET DIAGNOSTICS n = ROW_COUNT;
  RETURN n;
END $$;

-- Switches to an authenticated user (claims as PostgREST would set them).
CREATE FUNCTION test_helpers.login(uid text, meta text DEFAULT '{}') RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  PERFORM set_config('request.jwt.claims',
    json_build_object('sub', uid, 'role', 'authenticated', 'user_metadata', meta::json)::text, true);
END $$;
GRANT EXECUTE ON ALL FUNCTIONS IN SCHEMA test_helpers TO anon, authenticated;

-- ---------------------------------------------------------------------------
-- 1. anon has no access at all
-- ---------------------------------------------------------------------------
SET LOCAL ROLE anon;
SELECT throws_ok($$SELECT count(*) FROM public.providers$$,     '42501', NULL, 'anon cannot read providers');
SELECT throws_ok($$SELECT count(*) FROM public.requests$$,      '42501', NULL, 'anon cannot read requests');
SELECT throws_ok($$SELECT count(*) FROM public.organizations$$, '42501', NULL, 'anon cannot read organizations');
SELECT throws_ok($$INSERT INTO public.policies (id, org_id, name, description, type, action) VALUES ('x','org_a','x','x','x','flag')$$,
                 '42501', NULL, 'anon cannot insert policies');
SELECT throws_ok($$SELECT public.create_organization('x')$$,    '42501', NULL, 'anon cannot call create_organization');
RESET ROLE;

-- ---------------------------------------------------------------------------
-- 2. Owner of org A cannot see org B, on every tenant table
-- ---------------------------------------------------------------------------
SET LOCAL ROLE authenticated;
SELECT test_helpers.login('aaaaaaaa-0000-0000-0000-000000000001');

SELECT is((SELECT count(*) FROM public.organizations    WHERE id = 'org_b'),     0::bigint, 'A cannot see org B');
SELECT is((SELECT count(*) FROM public.org_members      WHERE org_id = 'org_b'), 0::bigint, 'A cannot see B members');
SELECT is((SELECT count(*) FROM public.providers        WHERE org_id = 'org_b'), 0::bigint, 'A cannot see B providers');
SELECT is((SELECT count(*) FROM public.policies         WHERE org_id = 'org_b'), 0::bigint, 'A cannot see B policies');
SELECT is((SELECT count(*) FROM public.budgets          WHERE org_id = 'org_b'), 0::bigint, 'A cannot see B budgets');
SELECT is((SELECT count(*) FROM public.recommendations  WHERE org_id = 'org_b'), 0::bigint, 'A cannot see B recommendations');
SELECT is((SELECT count(*) FROM public.outcomes         WHERE org_id = 'org_b'), 0::bigint, 'A cannot see B outcomes');
SELECT is((SELECT count(*) FROM public.users            WHERE org_id = 'org_b'), 0::bigint, 'A cannot see B users');
SELECT is((SELECT count(*) FROM public.requests         WHERE org_id = 'org_b'), 0::bigint, 'A cannot see B requests');
SELECT is((SELECT count(*) FROM public.api_keys         WHERE org_id = 'org_b'), 0::bigint, 'A cannot see B api_keys');
SELECT is((SELECT count(*) FROM public.usage_connectors WHERE org_id = 'org_b'), 0::bigint, 'A cannot see B connectors');

-- ...but can see its own data
SELECT is((SELECT count(*) FROM public.providers WHERE org_id = 'org_a'), 1::bigint, 'A sees own providers');
SELECT is((SELECT count(*) FROM public.users     WHERE org_id = 'org_a'), 2::bigint, 'A sees own users');

-- Cross-tenant writes
SELECT throws_ok($$INSERT INTO public.policies (id, org_id, name, description, type, action) VALUES ('evil','org_b','x','x','x','flag')$$,
                 '42501', NULL, 'A cannot insert into org B');
SELECT throws_ok($$INSERT INTO public.requests (id, org_id, provider, model, tokens_in, tokens_out, cost, latency, timestamp, team, project, department, workflow, customer, status)
                   VALUES ('evil','org_b','x','x',1,1,1,1,1,'t','p','d','w','c','s')$$,
                 '42501', NULL, 'A cannot write requests into org B');
SELECT is(test_helpers.affected($$UPDATE public.policies        SET active = false WHERE org_id = 'org_b'$$), 0, 'A cannot update B policies');
SELECT is(test_helpers.affected($$UPDATE public.budgets         SET spent = 999    WHERE org_id = 'org_b'$$), 0, 'A cannot update B budgets');
SELECT is(test_helpers.affected($$UPDATE public.api_keys        SET active = false WHERE org_id = 'org_b'$$), 0, 'A cannot revoke B keys');
SELECT is(test_helpers.affected($$UPDATE public.organizations   SET name = 'pwned' WHERE id = 'org_b'$$),     0, 'A cannot rename org B');
SELECT is(test_helpers.affected($$DELETE FROM public.providers  WHERE org_id = 'org_b'$$),                    0, 'A cannot delete B providers');
SELECT is(test_helpers.affected($$DELETE FROM public.users      WHERE org_id = 'org_b'$$),                    0, 'A cannot delete B users');
SELECT throws_ok($$UPDATE public.policies SET org_id = 'org_b' WHERE id = 'pol-a-only'$$,
                 '42501', NULL, 'A cannot move a row into org B');

-- Membership cannot be self-granted
SELECT throws_ok($$INSERT INTO public.org_members (org_id, user_id, role) VALUES ('org_b', 'aaaaaaaa-0000-0000-0000-000000000001', 'owner')$$,
                 '42501', NULL, 'A cannot add itself to org B');

-- Owner can write in its own org
SELECT is(test_helpers.affected($$UPDATE public.policies SET active = false WHERE org_id = 'org_a'$$), 2, 'A owner can update own policies');

-- ---------------------------------------------------------------------------
-- 3. Viewer is read-only
-- ---------------------------------------------------------------------------
SELECT test_helpers.login('aaaaaaaa-0000-0000-0000-000000000002');
SELECT is((SELECT count(*) FROM public.policies WHERE org_id = 'org_a'), 2::bigint, 'viewer reads own org');
SELECT is(test_helpers.affected($$UPDATE public.policies SET active = true WHERE org_id = 'org_a'$$), 0, 'viewer cannot update policies');
SELECT is(test_helpers.affected($$UPDATE public.budgets SET limit_amount = 1 WHERE org_id = 'org_a'$$), 0, 'viewer cannot update budgets');
SELECT throws_ok($$INSERT INTO public.policies (id, org_id, name, description, type, action) VALUES ('v','org_a','x','x','x','flag')$$,
                 '42501', NULL, 'viewer cannot insert policies');
SELECT is(test_helpers.affected($$UPDATE public.users SET role = 'Super Admin' WHERE id = 'aaaaaaaa-0000-0000-0000-000000000002'$$), 0,
          'viewer cannot promote itself');
SELECT throws_ok($$SELECT public.create_virtual_key('org_a', 'Engineering', 'v')$$, '42501', NULL, 'viewer cannot issue keys');

-- ---------------------------------------------------------------------------
-- 4. Spoofed user_metadata.org_id gives nothing (F3)
-- ---------------------------------------------------------------------------
SELECT test_helpers.login('cccccccc-0000-0000-0000-000000000001', '{"org_id":"org_a"}');
SELECT is((SELECT count(*) FROM public.providers),     0::bigint, 'outsider with spoofed metadata sees no providers');
SELECT is((SELECT count(*) FROM public.organizations), 0::bigint, 'outsider sees no organizations');
SELECT is(public.get_my_org_id(), NULL::text, 'get_my_org_id ignores metadata and has no default');
SELECT throws_ok($$SELECT public.create_virtual_key('org_a', 'Engineering', 'x')$$, '42501', NULL, 'outsider cannot issue keys');

-- Outsider can create its own org and becomes owner
SELECT ok(public.create_organization('Outsider Co') LIKE 'org-%', 'create_organization returns an org id');
SELECT is((SELECT role FROM public.org_members WHERE user_id = 'cccccccc-0000-0000-0000-000000000001'), 'owner',
          'creator is owner of the new org');
SELECT is((SELECT count(*) FROM public.organizations), 1::bigint, 'outsider now sees exactly its own org');

-- ---------------------------------------------------------------------------
-- 5. Virtual keys: random, hashed, scoped
-- ---------------------------------------------------------------------------
SELECT test_helpers.login('aaaaaaaa-0000-0000-0000-000000000001');
SELECT throws_ok($$SELECT public.create_virtual_key('org_b', 'Engineering', 'x')$$, '42501', NULL, 'A cannot issue keys for org B');
SELECT set_config('test.key', public.create_virtual_key('org_a', 'Engineering', 'ci')::text, true);
SELECT throws_ok($$INSERT INTO public.api_keys (id, org_id, team, name, key_prefix, key_hash) VALUES ('k','org_a','t','n','p','h')$$,
                 '42501', NULL, 'keys cannot be inserted directly');
RESET ROLE;

SELECT matches(current_setting('test.key')::json ->> 'key', '^pk_live_[0-9a-f]{48}$', 'key is pk_live_ + 48 hex chars');
SELECT is((SELECT key_hash FROM public.api_keys WHERE id = current_setting('test.key')::json ->> 'id'),
          encode(extensions.digest(current_setting('test.key')::json ->> 'key', 'sha256'), 'hex'),
          'stored hash is sha256 of the returned key');
SELECT is((SELECT count(*) FROM public.api_keys WHERE key_hash = current_setting('test.key')::json ->> 'key'), 0::bigint,
          'raw key is not stored');

-- ---------------------------------------------------------------------------
-- 6. Role sync and service-only RPCs
-- ---------------------------------------------------------------------------
SET LOCAL ROLE authenticated;
SELECT test_helpers.login('aaaaaaaa-0000-0000-0000-000000000001');
SELECT is(test_helpers.affected($$UPDATE public.users SET role = 'Governance Manager' WHERE id = 'aaaaaaaa-0000-0000-0000-000000000002'$$), 1,
          'owner can change a member role');
SELECT throws_ok($$UPDATE public.users SET role = 'Viewer' WHERE id = 'aaaaaaaa-0000-0000-0000-000000000001'$$,
                 '42501', NULL, 'last owner cannot be demoted');
SELECT throws_ok($$SELECT public.increment_budget_spent('org_a', 'Engineering', 1)$$, '42501', NULL,
                 'authenticated cannot call increment_budget_spent');
RESET ROLE;

SELECT is((SELECT role FROM public.org_members WHERE user_id = 'aaaaaaaa-0000-0000-0000-000000000002'), 'analyst',
          'users.role change syncs to org_members');

SELECT * FROM finish();
ROLLBACK;
