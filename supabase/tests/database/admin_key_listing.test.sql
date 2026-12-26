-- Phase 1 W4.2: the Admin API listing of keys and workspaces, and the
-- suggestions the bindings screen reads. See 20270107000000_admin_key_listing.sql.
BEGIN;
CREATE EXTENSION IF NOT EXISTS pgtap WITH SCHEMA extensions;

SELECT plan(30);

INSERT INTO auth.users (id, email, raw_user_meta_data) VALUES
  ('c4c4c4c4-0000-0000-0000-000000000001', 'owner@kl.test',    '{}'),
  ('c4c4c4c4-0000-0000-0000-000000000002', 'viewer@kl.test',   '{}'),
  ('c4c4c4c4-0000-0000-0000-000000000003', 'outsider@kl.test', '{}');
INSERT INTO public.organizations (id, name) VALUES ('org_kl', 'Listing Org'), ('org_kl_out', 'Other Org');
INSERT INTO public.org_members (org_id, user_id, role) VALUES
  ('org_kl',     'c4c4c4c4-0000-0000-0000-000000000001', 'owner'),
  ('org_kl',     'c4c4c4c4-0000-0000-0000-000000000002', 'viewer'),
  ('org_kl_out', 'c4c4c4c4-0000-0000-0000-000000000003', 'owner');

CREATE SCHEMA kl;
GRANT USAGE ON SCHEMA kl TO authenticated;
CREATE FUNCTION kl.login(uid text) RETURNS void LANGUAGE sql AS $$
  SELECT set_config('request.jwt.claims', json_build_object('sub', uid, 'role', 'authenticated')::text, true);
$$;
CREATE FUNCTION kl.cost(day text, ws text, k text, amount text) RETURNS jsonb LANGUAGE sql AS $$
  SELECT jsonb_build_object('usage_date', day, 'model', 'claude-test-model', 'product', 'messages_api', 'workspace_id', ws,
    'api_key_id', k, 'service_tier', 'standard', 'cost_type', 'tokens', 'amount', amount, 'currency', 'USD',
    'mapping_version', 3, 'dedupe_key', day || ws || k);
$$;
CREATE FUNCTION kl.key(id text, status text, ws text, expires text) RETURNS jsonb LANGUAGE sql AS $$
  SELECT jsonb_build_object('id', id, 'name', 'name-' || id, 'partial_key_hint', 'sk-ant-api03-…' || right(id, 2),
    'status', status, 'workspace_id', ws, 'expires_at', expires, 'created_at', '2026-01-01T00:00:00Z', 'created_by_type', 'user');
$$;
GRANT EXECUTE ON ALL FUNCTIONS IN SCHEMA kl TO authenticated;

SET LOCAL ROLE authenticated;
SELECT kl.login('c4c4c4c4-0000-0000-0000-000000000001');
SELECT public.connector_register('org_kl', 'anthropic', 'anthropic_console', 'Console', 'api_key', 'sk-ant-admin01-…klkl',
  repeat('c', 64), 'org_KL', '[{"adapter":"analytics_usage","status":"ok"}]') AS conn \gset
-- Usage cost on K1 in workspace A (recent) only.
SELECT public.connector_ingest('org_kl', :'conn', jsonb_build_object(
  'manifest', jsonb_build_object('sha256', repeat('2', 64), 'period_start', ((now() AT TIME ZONE 'UTC')::date - 5)::text,
                                 'period_end', ((now() AT TIME ZONE 'UTC')::date - 5)::text),
  'family', 'anthropic_console', 'runs', '[]'::jsonb, 'usage', '[]'::jsonb,
  'costs', jsonb_build_array(kl.cost(((now() AT TIME ZONE 'UTC')::date - 5)::text, 'wrkspc_A', 'apikey_K1', '4.00')))) IS NOT NULL AS loaded \gset

-- 1. Access
SELECT throws_ok(format($$SELECT public.connector_ingest_admin_listing('org_kl_out', %L, '{}')$$, :'conn'), '42501', NULL,
  'an owner of another org cannot load a listing');
SELECT kl.login('c4c4c4c4-0000-0000-0000-000000000002');
SELECT throws_ok(format($$SELECT public.connector_ingest_admin_listing('org_kl', %L, '{}')$$, :'conn'), '42501', NULL,
  'a viewer cannot load a listing');
SELECT kl.login('c4c4c4c4-0000-0000-0000-000000000001');
RESET ROLE;
SELECT ok(NOT has_table_privilege('authenticated', 'public.provider_key_listing', 'INSERT')
      AND NOT has_table_privilege('authenticated', 'public.provider_key_listing', 'UPDATE')
      AND NOT has_table_privilege('authenticated', 'public.provider_key_listing', 'DELETE')
      AND NOT has_table_privilege('anon', 'public.provider_key_listing', 'SELECT'), 'nobody writes the listing directly; anon cannot read it');
SELECT ok((SELECT relrowsecurity FROM pg_class WHERE oid = 'public.provider_key_listing'::regclass), 'the listing has row level security');
SELECT ok(NOT has_function_privilege('authenticated', 'public.binding_live_summary(text, text, uuid)', 'EXECUTE'),
  'the live-binding helper is internal');
SET LOCAL ROLE authenticated;

-- 2. Validation
SELECT throws_ok(format($$SELECT public.connector_ingest_admin_listing('org_kl', %L, '{"keys": [{"id": "apikey_X", "status": "deleted"}]}')$$, :'conn'),
  '22023', 'key apikey_X has an unknown status deleted', 'an unknown key status is refused');
SELECT throws_ok(format($$SELECT public.connector_ingest_admin_listing('org_kl', %L, '{"keys": [{"status": "active"}]}')$$, :'conn'),
  '22023', 'a key has no id', 'a key without an id is refused');
SELECT throws_ok(format($$SELECT public.connector_ingest_admin_listing('org_kl', %L, '{"keys": {}}')$$, :'conn'),
  '22023', NULL, 'keys must be an array');
SELECT throws_ok(format($$SELECT public.connector_ingest_admin_listing('org_kl', %L, '{"runs": [{"adapter": "analytics_usage", "status": "ok"}]}')$$, :'conn'),
  '22023', NULL, 'only listing runs are recorded here');

-- 3. First listing
SELECT is(public.connector_ingest_admin_listing('org_kl', :'conn', jsonb_build_object(
  'workspaces', jsonb_build_array(
    jsonb_build_object('id', 'wrkspc_A', 'name', 'Alpha', 'archived_at', NULL),
    jsonb_build_object('id', 'wrkspc_B', 'name', 'Beta', 'archived_at', '2026-06-30T00:00:00Z')),
  'keys', jsonb_build_array(
    kl.key('apikey_K1', 'active', 'wrkspc_A', ((now() + interval '10 days') AT TIME ZONE 'UTC')::text || 'Z'),
    kl.key('apikey_K2', 'active', 'wrkspc_B', NULL),
    kl.key('apikey_K3', 'expired', NULL, '2026-03-01T00:00:00Z')),
  'runs', jsonb_build_array(
    jsonb_build_object('adapter', 'admin_workspaces', 'status', 'ok', 'pages', 1, 'rows_read', 2),
    jsonb_build_object('adapter', 'admin_api_keys', 'status', 'ok', 'pages', 1, 'rows_read', 3)))),
  '{"keys": 3, "keys_new": 3, "workspaces": 2, "keys_no_longer_listed": 0}'::jsonb, 'the first listing loads three keys and two workspaces');

SELECT is((SELECT array_agg(name || ':' || (archived_at IS NOT NULL)::text ORDER BY external_id) FROM public.provider_scope
           WHERE org_id = 'org_kl' AND kind = 'workspace'), ARRAY['Alpha:false', 'Beta:true'],
  'workspaces get their names and archive state; B is created by the listing alone');
SELECT is((SELECT p.id FROM public.provider_key_listing l JOIN public.principal p ON p.org_id = l.org_id AND p.id = l.principal_id
           WHERE l.org_id = 'org_kl' AND l.external_key_id = 'apikey_K1'),
          (SELECT id FROM public.principal WHERE org_id = 'org_kl' AND external_subject = 'apikey_K1'),
  'a listed key with usage links to the principal its usage created');
SELECT is((SELECT kind FROM public.principal WHERE org_id = 'org_kl' AND external_subject = 'apikey_K2'), 'api_key',
  'a key never used gets an api_key principal, so it can be bound before use');
SELECT is((SELECT s.external_id FROM public.provider_key_listing l JOIN public.provider_scope s ON s.org_id = l.org_id AND s.id = l.scope_id
           WHERE l.org_id = 'org_kl' AND l.external_key_id = 'apikey_K2'), 'wrkspc_B', 'the key is placed in its workspace');
SELECT is((SELECT scope_id FROM public.provider_key_listing WHERE org_id = 'org_kl' AND external_key_id = 'apikey_K3'), NULL,
  'an organization-scoped key has no workspace');
SELECT is((SELECT count(*)::int FROM public.sync_run WHERE org_id = 'org_kl' AND adapter IN ('admin_api_keys', 'admin_workspaces')), 2,
  'listing runs are recorded for the health page');
SELECT is((SELECT count(*)::int FROM public.audit_events WHERE org_id = 'org_kl' AND action = 'connector.listing_loaded'), 1, 'the load is audited');

-- 4. Second listing: K3 gone, K2 archived; workspaces not readable this time
SELECT is(public.connector_ingest_admin_listing('org_kl', :'conn', jsonb_build_object(
  'workspaces', NULL,
  'keys', jsonb_build_array(kl.key('apikey_K1', 'active', 'wrkspc_A', NULL), kl.key('apikey_K2', 'archived', 'wrkspc_B', NULL),
                            kl.key('apikey_K4', 'active', 'wrkspc_A', NULL)))),
  '{"keys": 3, "keys_new": 1, "workspaces": 0, "keys_no_longer_listed": 1}'::jsonb, 'a later listing updates two keys, adds one and drops one');
SELECT is((SELECT array_agg(external_key_id || ':' || status || ':' || listed::text ORDER BY external_key_id) FROM public.provider_key_listing WHERE org_id = 'org_kl'),
  ARRAY['apikey_K1:active:true', 'apikey_K2:archived:true', 'apikey_K3:expired:false', 'apikey_K4:active:true'],
  'statuses follow the provider; a key no longer listed is kept, marked not listed');
SELECT is((SELECT name FROM public.provider_scope WHERE org_id = 'org_kl' AND external_id = 'wrkspc_A'), 'Alpha',
  'an unreadable workspace list leaves workspaces as they were');
-- A null key list leaves keys alone.
SELECT is((public.connector_ingest_admin_listing('org_kl', :'conn', '{"keys": null}') ->> 'keys_no_longer_listed')::int, 0,
  'a null key list does not mark keys as gone');

-- 5. Suggestions
SELECT public.application_create('org_kl', 'Search') AS app \gset
SELECT id AS k2 FROM public.principal WHERE org_id = 'org_kl' AND external_subject = 'apikey_K2' \gset
SELECT public.binding_attest('org_kl', 'principal', :'k2', 'application', :'app', 'exclusive') IS NOT NULL AS bound \gset
SELECT public.binding_suggestions('org_kl') AS sug \gset
SELECT is((SELECT array_agg(k ->> 'external_id' ORDER BY ord) FROM jsonb_array_elements(:'sug'::jsonb -> 'keys') WITH ORDINALITY x(k, ord)),
  ARRAY['apikey_K1', 'apikey_K2', 'apikey_K3', 'apikey_K4'], 'keys are listed by spend: the used key first, then listed keys without usage');
SELECT is((SELECT k - 'principal_id' - 'scope_id' - 'last_seen' - 'expires_at' - 'covered_by' FROM jsonb_array_elements(:'sug'::jsonb -> 'keys') k WHERE k ->> 'external_id' = 'apikey_K2'),
  jsonb_build_object('external_id', 'apikey_K2', 'name', 'name-apikey_K2', 'partial_key_hint', 'sk-ant-api03-…K2', 'provider_status', 'archived',
    'listed', true, 'cost_90d', 0, 'bindings', (SELECT k -> 'bindings' FROM jsonb_array_elements(:'sug'::jsonb -> 'keys') k WHERE k ->> 'external_id' = 'apikey_K2')),
  'a key suggestion carries its name, hint and provider status');
SELECT is((SELECT jsonb_array_length(k -> 'bindings') FROM jsonb_array_elements(:'sug'::jsonb -> 'keys') k WHERE k ->> 'external_id' = 'apikey_K2'), 1,
  'and its live binding');
SELECT is((SELECT array_agg((w ->> 'name') || ':' || (w ->> 'cost_90d')::numeric::text ORDER BY ord) FROM jsonb_array_elements(:'sug'::jsonb -> 'workspaces') WITH ORDINALITY x(w, ord)),
  ARRAY['Alpha:4.000000', 'Beta:0'], 'workspaces are listed by spend, with names');

-- 6. The workspace confirmation step lists unused active keys Anthropic lists there
SELECT id AS ws_a FROM public.provider_scope WHERE org_id = 'org_kl' AND external_id = 'wrkspc_A' \gset
SELECT id AS ws_b FROM public.provider_scope WHERE org_id = 'org_kl' AND external_id = 'wrkspc_B' \gset
SELECT public.binding_coverage_candidates('org_kl', :'ws_a') AS cand_a \gset
SELECT is((SELECT array_agg((c ->> 'external_subject') || ':' || coalesce(c ->> 'name', '-') ORDER BY ord) FROM jsonb_array_elements(:'cand_a'::jsonb -> 'principals') WITH ORDINALITY x(c, ord)),
  ARRAY['apikey_K1:name-apikey_K1', 'apikey_K4:name-apikey_K4'], 'workspace A lists the used key and the listed unused key, with names');
SELECT is(jsonb_array_length(public.binding_coverage_candidates('org_kl', :'ws_b') -> 'principals'), 0,
  'an archived key without usage is not offered for coverage');
SELECT id AS k1 FROM public.principal WHERE org_id = 'org_kl' AND external_subject = 'apikey_K1' \gset
SELECT id AS k4 FROM public.principal WHERE org_id = 'org_kl' AND external_subject = 'apikey_K4' \gset
SELECT public.application_create('org_kl', 'Alpha app') AS app2 \gset
SELECT ok(public.binding_attest('org_kl', 'scope', :'ws_a', 'application', :'app2', 'exclusive', NULL, NULL,
  ARRAY[:'k1', :'k4']::uuid[], :'cand_a'::jsonb ->> 'list_token') IS NOT NULL, 'a workspace binding can cover a listed key before it is used');
SELECT is((SELECT array_agg(k ->> 'external_id' ORDER BY k ->> 'external_id') FROM jsonb_array_elements(public.binding_suggestions('org_kl') -> 'keys') k
           WHERE jsonb_array_length(k -> 'covered_by') = 1 AND k -> 'covered_by' -> 0 ->> 'target_id' = :'app2'),
  ARRAY['apikey_K1', 'apikey_K4'], 'suggestions show which keys a workspace binding covers');

SELECT kl.login('c4c4c4c4-0000-0000-0000-000000000003');
SELECT throws_ok($$SELECT public.binding_suggestions('org_kl')$$, '42501', NULL, 'a non-member cannot read suggestions');

SELECT * FROM finish();
ROLLBACK;
