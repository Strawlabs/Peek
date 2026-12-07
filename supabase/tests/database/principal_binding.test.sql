-- Phase 1 W3.1: bindings (v3.2 C2), coverage and the confirmation step,
-- applications, and access. See 20261231000000_principal_binding.sql.
-- The concurrency cases are in principal_binding_concurrency.test.sql.
BEGIN;
CREATE EXTENSION IF NOT EXISTS pgtap WITH SCHEMA extensions;

SELECT plan(58);

-- ---------------------------------------------------------------------------
-- Fixtures: an owner, a viewer and an outsider; one Console connector with
-- workspace A (keys K1, K2) and workspace B (key K3), loaded through the
-- real ingest path so scopes, principals and facts are as in production.
-- ---------------------------------------------------------------------------
INSERT INTO auth.users (id, email, raw_user_meta_data) VALUES
  ('b1b1b1b1-0000-0000-0000-000000000001', 'owner@bd.test',    '{}'),
  ('b1b1b1b1-0000-0000-0000-000000000002', 'viewer@bd.test',   '{}'),
  ('b2b2b2b2-0000-0000-0000-000000000001', 'outsider@bd.test', '{}');
INSERT INTO public.organizations (id, name) VALUES ('org_bd', 'Binding Org'), ('org_bd_out', 'Other Org');
INSERT INTO public.org_members (org_id, user_id, role) VALUES
  ('org_bd',     'b1b1b1b1-0000-0000-0000-000000000001', 'owner'),
  ('org_bd',     'b1b1b1b1-0000-0000-0000-000000000002', 'viewer'),
  ('org_bd_out', 'b2b2b2b2-0000-0000-0000-000000000001', 'owner');
INSERT INTO public.person (org_id, id, email, display_name) VALUES
  ('org_bd', 'b3b3b3b3-0000-0000-0000-000000000001', 'dev@bd.test', 'Dev');

CREATE SCHEMA bd;
GRANT USAGE ON SCHEMA bd TO authenticated;
CREATE FUNCTION bd.login(uid text) RETURNS void LANGUAGE sql AS $$
  SELECT set_config('request.jwt.claims', json_build_object('sub', uid, 'role', 'authenticated')::text, true);
$$;
CREATE FUNCTION bd.cost(day text, ws text, k text, amount text) RETURNS jsonb LANGUAGE sql AS $$
  SELECT jsonb_build_object('usage_date', day, 'model', 'claude-test-model', 'product', 'messages_api', 'workspace_id', ws,
    'api_key_id', k, 'service_tier', 'standard', 'cost_type', 'tokens', 'amount', amount, 'currency', 'USD',
    'mapping_version', 3, 'dedupe_key', day || ws || k);
$$;
CREATE FUNCTION bd.usage(day text, ws text, k text) RETURNS jsonb LANGUAGE sql AS $$
  SELECT jsonb_build_object('usage_date', day, 'tool', 'api', 'product', 'messages_api', 'model', 'claude-test-model',
    'actor_subject', k, 'actor_kind', 'api_key', 'service_tier', 'standard', 'input_tokens', 10, 'output_tokens', 5,
    'cache_read_tokens', 0, 'cache_write_tokens', 0, 'cache_write_5m_tokens', 0, 'cache_write_1h_tokens', 0,
    'web_search_requests', 0, 'attrs', jsonb_build_object('workspace_id', ws, 'api_key_id', k),
    'dedupe_key', day || ws || k, 'mapping_version', 3);
$$;
GRANT EXECUTE ON ALL FUNCTIONS IN SCHEMA bd TO authenticated;

SET LOCAL ROLE authenticated;
SELECT bd.login('b1b1b1b1-0000-0000-0000-000000000001');
SELECT public.connector_register('org_bd', 'anthropic', 'anthropic_console', 'Console', 'api_key', 'sk-ant-admin01-…bbbb',
  repeat('b', 64), 'org_BD', '[{"adapter":"analytics_usage","status":"ok"},{"adapter":"analytics_cost","status":"ok"}]') AS conn \gset
SELECT public.connector_ingest('org_bd', :'conn', jsonb_build_object(
  'manifest', jsonb_build_object('sha256', repeat('1', 64), 'period_start', '2026-11-01', 'period_end', '2026-11-30'),
  'family', 'anthropic_console', 'runs', '[]'::jsonb,
  'usage', jsonb_build_array(bd.usage('2026-11-10', 'wrkspc_A', 'apikey_K1'), bd.usage('2026-11-10', 'wrkspc_A', 'apikey_K2'),
                             bd.usage('2026-11-10', 'wrkspc_B', 'apikey_K3')),
  'costs', jsonb_build_array(bd.cost('2026-11-10', 'wrkspc_A', 'apikey_K1', '4.00'), bd.cost('2026-11-10', 'wrkspc_A', 'apikey_K2', '1.50'),
                             bd.cost('2026-11-10', 'wrkspc_B', 'apikey_K3', '2.00')))) IS NOT NULL AS loaded \gset
RESET ROLE;

SELECT id AS ws_a FROM public.provider_scope WHERE org_id = 'org_bd' AND external_id = 'wrkspc_A' \gset
SELECT id AS ws_b FROM public.provider_scope WHERE org_id = 'org_bd' AND external_id = 'wrkspc_B' \gset
SELECT id AS org_scope FROM public.provider_scope WHERE org_id = 'org_bd' AND kind = 'organization' \gset
SELECT id AS k1 FROM public.principal WHERE org_id = 'org_bd' AND external_subject = 'apikey_K1' \gset
SELECT id AS k2 FROM public.principal WHERE org_id = 'org_bd' AND external_subject = 'apikey_K2' \gset
SELECT id AS k3 FROM public.principal WHERE org_id = 'org_bd' AND external_subject = 'apikey_K3' \gset
SELECT (now() AT TIME ZONE 'UTC')::date AS today \gset

-- ---------------------------------------------------------------------------
-- 1. Shape, defaults and privileges
-- ---------------------------------------------------------------------------
SELECT is((SELECT count(*)::int FROM pg_class WHERE relnamespace = 'public'::regnamespace AND relrowsecurity
           AND relname IN ('application', 'principal_binding', 'principal_binding_coverage', 'binding_conflict')), 4,
  'all four tables have row level security');
SELECT is((SELECT count(*)::int FROM unnest(ARRAY['application', 'principal_binding', 'principal_binding_coverage', 'binding_conflict']) t,
                  unnest(ARRAY['INSERT', 'UPDATE', 'DELETE']) p
           WHERE has_table_privilege('authenticated', 'public.' || t, p) OR has_table_privilege('anon', 'public.' || t, p)), 0,
  'nobody writes these tables directly');
SELECT is((SELECT count(*)::int FROM unnest(ARRAY['application', 'principal_binding']) t WHERE has_table_privilege('anon', 'public.' || t, 'SELECT')), 0,
  'anon cannot read them');
SELECT is((SELECT (binding_max_days, binding_backdate_days)::text FROM public.organizations WHERE id = 'org_bd'), '(180,31)',
  'org defaults: 180 days, 31 days backdating');
SELECT ok(NOT has_function_privilege('authenticated', 'public.binding_candidates_internal(text, uuid)', 'EXECUTE'),
  'the unchecked candidate list is not callable by users');

-- ---------------------------------------------------------------------------
-- 2. Applications
-- ---------------------------------------------------------------------------
SET LOCAL ROLE authenticated;
SELECT bd.login('b1b1b1b1-0000-0000-0000-000000000001');
SELECT public.application_create('org_bd', '  Support bot ', 'Customer support') AS app_support \gset
SELECT public.application_create('org_bd', 'Search') AS app_search \gset
SELECT public.application_create('org_bd', 'Old tool') AS app_old \gset
SELECT throws_ok($$SELECT public.application_create('org_bd', 'support BOT')$$, '23505',
  'an application with this name already exists', 'names are unique per org, ignoring case and spaces');
SELECT public.application_archive('org_bd', :'app_old');
SELECT lives_ok($$SELECT public.application_create('org_bd', 'Old tool')$$, 'an archived name can be reused');
SELECT bd.login('b1b1b1b1-0000-0000-0000-000000000002');
SELECT throws_ok($$SELECT public.application_create('org_bd', 'Viewer app')$$, '42501', NULL, 'a viewer cannot add applications');
SELECT bd.login('b1b1b1b1-0000-0000-0000-000000000001');
RESET ROLE;
SELECT is((SELECT name FROM public.application WHERE id = :'app_support'), 'Support bot', 'the name is trimmed');

-- ---------------------------------------------------------------------------
-- 3. The listing step
-- ---------------------------------------------------------------------------
SET LOCAL ROLE authenticated;
SELECT public.binding_coverage_candidates('org_bd', :'ws_a') AS cand_a \gset
SELECT is(jsonb_array_length(:'cand_a'::jsonb -> 'principals'), 2, 'workspace A lists the two keys used in it');
SELECT is((:'cand_a'::jsonb -> 'principals' -> 0 ->> 'external_subject'), 'apikey_K1', 'highest spend first');
SELECT is((:'cand_a'::jsonb -> 'principals' -> 0 ->> 'cost_90d')::numeric, 4.00, 'with its spend in the last 90 days');
SELECT is(jsonb_array_length(public.binding_coverage_candidates('org_bd', :'org_scope') -> 'principals'), 3,
  'the organization scope lists the keys of every workspace under it');
SELECT bd.login('b1b1b1b1-0000-0000-0000-000000000002');
SELECT throws_ok($$SELECT public.binding_coverage_candidates('org_bd', '$$ || :'ws_a' || $$')$$, '42501', NULL,
  'a viewer cannot list keys for binding');
SELECT bd.login('b1b1b1b1-0000-0000-0000-000000000001');

-- ---------------------------------------------------------------------------
-- 4. Attest: key bindings and the overlap rules
-- ---------------------------------------------------------------------------
SELECT public.binding_attest('org_bd', 'principal', :'k1', 'application', :'app_support', 'exclusive') AS b_k1 \gset
RESET ROLE;
SELECT is((SELECT (state, lower(valid_days) = :'today'::date, upper(valid_days) = :'today'::date + 180, attested_on = :'today'::date,
                   attested_by::text)::text FROM public.principal_binding WHERE id = :'b_k1'),
  '(active,t,t,t,b1b1b1b1-0000-0000-0000-000000000001)', 'defaults: active from today for the org maximum, attested by the caller');
SET LOCAL ROLE authenticated;
SELECT throws_ok($$SELECT public.binding_attest('org_bd', 'principal', '$$ || :'k1' || $$', 'application', '$$ || :'app_search' || $$', 'exclusive')$$,
  '23P01', NULL, 'a second exclusive application binding for the same key and days is refused');
SELECT throws_ok($$SELECT public.binding_attest('org_bd', 'principal', '$$ || :'k1' || $$', 'application', '$$ || :'app_search' || $$', 'shared')$$,
  '23P01', NULL, 'so is a shared one overlapping it');
SELECT lives_ok($$SELECT public.binding_attest('org_bd', 'principal', '$$ || :'k1' || $$', 'person', 'b3b3b3b3-0000-0000-0000-000000000001', 'exclusive')$$,
  'a binding to another target type (person) is independent');
SELECT lives_ok($$SELECT public.binding_attest('org_bd', 'principal', '$$ || :'k3' || $$', 'application', '$$ || :'app_search' || $$', 'exclusive',
                  (now() AT TIME ZONE 'UTC')::date + 5, (now() AT TIME ZONE 'UTC')::date + 20)$$,
  'a binding can start in the future');
SELECT public.binding_attest('org_bd', 'principal', :'k2', 'application', :'app_support', 'shared') AS b_k2_s1 \gset
SELECT lives_ok($$SELECT public.binding_attest('org_bd', 'principal', '$$ || :'k2' || $$', 'application', '$$ || :'app_search' || $$', 'shared')$$,
  'a key can be shared by several applications');

-- Org limits
SELECT throws_ok($$SELECT public.binding_attest('org_bd', 'principal', '$$ || :'k3' || $$', 'application', '$$ || :'app_search' || $$', 'exclusive',
                   (now() AT TIME ZONE 'UTC')::date - 32)$$, '23514', 'exclusive binding backdated beyond 31 days',
  'an exclusive binding backdated beyond 31 days is refused');
SELECT throws_ok($$SELECT public.binding_attest('org_bd', 'principal', '$$ || :'k3' || $$', 'application', '$$ || :'app_search' || $$', 'exclusive',
                   NULL, (now() AT TIME ZONE 'UTC')::date + 181)$$, '23514', 'exclusive binding exceeds org maximum of 180 days',
  'and one longer than 180 days');
SELECT throws_ok($$SELECT public.binding_attest('org_bd', 'principal', '$$ || :'k3' || $$', 'application', '$$ || :'app_search' || $$', 'exclusive',
                   (now() AT TIME ZONE 'UTC')::date + 5, (now() AT TIME ZONE 'UTC')::date + 5)$$, '22023', 'the end must be after the start',
  'an empty range is refused');

-- Phase 1 limits and target checks
SELECT throws_ok($$SELECT public.binding_attest('org_bd', 'principal', '$$ || :'k3' || $$', 'agent', gen_random_uuid(), 'exclusive')$$,
  '22023', 'bind to an application or a person', 'agent bindings wait for Phase 2');
SELECT throws_ok($$SELECT public.binding_attest('org_bd', 'ingest_token', gen_random_uuid(), 'application', '$$ || :'app_search' || $$', 'exclusive')$$,
  '22023', 'bind an API key or a workspace', 'so do ingest-token subjects');
SELECT throws_ok($$SELECT public.binding_attest('org_bd', 'principal', gen_random_uuid(), 'application', '$$ || :'app_search' || $$', 'exclusive')$$,
  '22023', 'key not found', 'the key must exist in the org');
SELECT throws_ok($$SELECT public.binding_attest('org_bd', 'principal', '$$ || :'k3' || $$', 'application', '$$ || :'app_old' || $$', 'exclusive')$$,
  '22023', 'application not found or archived', 'an archived application takes no new bindings');

-- ---------------------------------------------------------------------------
-- 5. Exclusive workspace bindings need the confirmed key list
-- ---------------------------------------------------------------------------
SELECT throws_ok($$SELECT public.binding_attest('org_bd', 'scope', '$$ || :'ws_a' || $$', 'application', '$$ || :'app_search' || $$', 'exclusive')$$,
  '22023', 'confirm which keys in the workspace this binding covers', 'without a confirmed list it is refused');
SELECT throws_ok($$SELECT public.binding_attest('org_bd', 'scope', '$$ || :'ws_a' || $$', 'application', '$$ || :'app_search' || $$', 'exclusive',
                   NULL, NULL, ARRAY['$$ || :'k1' || $$']::uuid[], 'stale')$$,
  '40001', NULL, 'a list token that no longer matches is refused');
SELECT throws_ok(format($$SELECT public.binding_attest('org_bd', 'scope', %L, 'application', %L, 'exclusive', NULL, NULL, ARRAY[%L, %L]::uuid[], %L)$$,
                   :'ws_a', :'app_search', :'k1', :'k3', :'cand_a'::jsonb ->> 'list_token'),
  '22023', 'only keys from the listed workspace can be covered', 'a key from another workspace cannot be covered');
SELECT public.binding_attest('org_bd', 'scope', :'ws_a', 'application', :'app_search', 'exclusive', NULL, NULL,
  ARRAY[:'k1', :'k2', :'k2']::uuid[], :'cand_a'::jsonb ->> 'list_token') AS b_ws \gset
RESET ROLE;
SELECT is((SELECT array_agg(principal_id ORDER BY principal_id)::text FROM public.principal_binding_coverage WHERE binding_id = :'b_ws'),
          (SELECT array_agg(x ORDER BY x)::text FROM unnest(ARRAY[:'k1', :'k2']::uuid[]) x),
  'the confirmed keys are written to coverage once each');
SELECT lives_ok(format($$SELECT public.binding_attest('org_bd', 'scope', %L, 'person', 'b3b3b3b3-0000-0000-0000-000000000001', 'shared')$$, :'ws_b'),
  'a shared workspace binding needs no list');

-- A new key used in the workspace changes the list: the old token is stale.
SET LOCAL ROLE authenticated;
SELECT public.connector_ingest('org_bd', :'conn', jsonb_build_object(
  'manifest', jsonb_build_object('sha256', repeat('2', 64), 'period_start', '2026-11-01', 'period_end', '2026-11-30'),
  'family', 'anthropic_console', 'runs', '[]'::jsonb, 'usage', '[]'::jsonb,
  'costs', jsonb_build_array(bd.cost('2026-11-20', 'wrkspc_A', 'apikey_K9', '4.00')))) IS NOT NULL AS loaded2 \gset
SELECT isnt(public.binding_coverage_candidates('org_bd', :'ws_a') ->> 'list_token', :'cand_a'::jsonb ->> 'list_token',
  'a new key in the workspace changes the list token');

-- ---------------------------------------------------------------------------
-- 6. End and revoke
-- ---------------------------------------------------------------------------
SELECT throws_ok(format($$SELECT public.binding_revoke('org_bd', %L, ' ')$$, :'b_k2_s1'), '22023', 'give a reason', 'a reason is required');
SELECT public.binding_revoke('org_bd', :'b_k1', 'moved to the search team', ((now() AT TIME ZONE 'UTC')::date + 10));
RESET ROLE;
SELECT is((SELECT (state, upper(valid_days) = :'today'::date + 10, ended_reason)::text FROM public.principal_binding WHERE id = :'b_k1'),
  '(active,t,"moved to the search team")', 'ending keeps the binding for the days it applied and shortens it');
SET LOCAL ROLE authenticated;
SELECT throws_ok(format($$SELECT public.binding_revoke('org_bd', %L, 'x', %L)$$, :'b_k1', :'today'::date), '22023',
  'to end a binding before it starts, revoke it instead', 'it cannot end on or before its first day');
SELECT lives_ok(format($$SELECT public.binding_attest('org_bd', 'principal', %L, 'application', %L, 'exclusive', %L, %L)$$,
                  :'k1', :'app_search', :'today'::date + 10, :'today'::date + 100),
  'the key can be bound to another application from the end day');
SELECT public.binding_revoke('org_bd', :'b_k2_s1', 'attested by mistake');
RESET ROLE;
SELECT is((SELECT state FROM public.principal_binding WHERE id = :'b_k2_s1'), 'revoked', 'revoking without an end voids the binding');
SET LOCAL ROLE authenticated;
SELECT throws_ok(format($$SELECT public.binding_revoke('org_bd', %L, 'again')$$, :'b_k2_s1'), '22023',
  'this binding has already ended', 'a revoked binding cannot be changed again');
RESET ROLE;

-- Grandfathering: lowering the maximum does not stop a binding being ended.
UPDATE public.organizations SET binding_max_days = 30 WHERE id = 'org_bd';
SET LOCAL ROLE authenticated;
SELECT lives_ok(format($$SELECT public.binding_revoke('org_bd', %L, 'shorter', %L)$$, :'b_ws', :'today'::date + 90),
  'a binding longer than a lowered maximum can still be ended');
RESET ROLE;
SELECT is((SELECT count(*)::int FROM public.principal_binding WHERE org_id = 'org_bd' AND state = 'active'
           AND upper(valid_days) > lower(valid_days) + 30), 5, 'and existing bindings keep their range (grandfathered)');

-- ---------------------------------------------------------------------------
-- 7. The guard holds even for direct writes (as the table owner)
-- ---------------------------------------------------------------------------
SELECT throws_ok(format($$UPDATE public.principal_binding SET target_id = %L WHERE id = %L$$, :'app_old', :'b_ws'), '42501',
  'binding identity is immutable; create a new binding', 'the target cannot be changed');
SELECT throws_ok(format($$UPDATE public.principal_binding SET valid_days = daterange(lower(valid_days), upper(valid_days) + 1) WHERE id = %L$$, :'b_ws'),
  '42501', 'a binding range may only be shortened', 'a range cannot be extended');
SELECT throws_ok(format($$UPDATE public.principal_binding SET valid_days = daterange(lower(valid_days) + 1, upper(valid_days)) WHERE id = %L$$, :'b_ws'),
  '42501', 'a binding range may only be shortened', 'nor its start moved');
SELECT lives_ok(format($$UPDATE public.principal_binding SET state = 'suspect', suspect_since = %L, suspect_reason = 'test' WHERE id = %L$$,
                  :'today'::date, :'b_ws'), 'a binding longer than a lowered maximum can still be marked suspect');
SELECT throws_ok(format($$UPDATE public.principal_binding SET attested_on = attested_on + 1 WHERE id = %L$$, :'b_ws'), '42501',
  'attestation date is immutable', 'the attestation date cannot be moved');
SELECT throws_ok(format($$UPDATE public.principal_binding SET state = 'active', suspect_since = NULL WHERE id = %L$$, :'b_ws'), '42501',
  'suspect bindings are re-attested as a new binding', 'a suspect binding is not made active again');
SELECT throws_ok(format($$UPDATE public.principal_binding SET state = 'active' WHERE id = %L$$, :'b_k2_s1'), '42501',
  'binding is terminal', 'a revoked binding stays revoked');
SELECT throws_ok(format($$DELETE FROM public.principal_binding WHERE id = %L$$, :'b_ws'), '42501',
  'bindings are never deleted; revoke or end them', 'bindings are never deleted');
SELECT throws_ok(format($$DELETE FROM public.principal_binding_coverage WHERE binding_id = %L$$, :'b_ws'), '42501', NULL,
  'coverage is never deleted');
SELECT throws_ok(format($$UPDATE public.principal_binding_coverage SET principal_id = %L WHERE binding_id = %L$$, :'k3', :'b_ws'), '42501', NULL,
  'nor changed');
SELECT throws_ok($$INSERT INTO public.principal_binding (org_id, subject_type, subject_id, target_type, target_id, mode, state, valid_days)
                   VALUES ('org_bd', 'principal', gen_random_uuid(), 'application', gen_random_uuid(), 'exclusive', 'active', daterange('2026-12-01', '2026-12-31'))$$,
  '23514', NULL, 'an active binding must be attested');

-- ---------------------------------------------------------------------------
-- 8. Reading, isolation and audit
-- ---------------------------------------------------------------------------
SET LOCAL ROLE authenticated;
SELECT bd.login('b1b1b1b1-0000-0000-0000-000000000002');
SELECT ok((SELECT count(*) FROM public.principal_binding) > 0 AND (SELECT count(*) FROM public.principal_binding_coverage) = 2,
  'a viewer can read bindings and coverage');
SELECT bd.login('b2b2b2b2-0000-0000-0000-000000000001');
SELECT is((SELECT count(*)::int FROM public.principal_binding) + (SELECT count(*)::int FROM public.application), 0,
  'another org sees none of them');
SELECT throws_ok(format($$SELECT public.binding_attest('org_bd', 'principal', %L, 'application', %L, 'shared')$$, :'k3', :'app_search'),
  '42501', NULL, 'and cannot bind in this org');
RESET ROLE;
SELECT is((SELECT count(*)::int FROM public.audit_events WHERE org_id = 'org_bd' AND action = 'binding.attested'), 8,
  'each attestation is audited');
SELECT is((SELECT count(*)::int FROM public.audit_events WHERE org_id = 'org_bd' AND action IN ('binding.ended', 'binding.revoked')), 3,
  'and each end or revoke');
-- (org_bd has cost facts, which block deleting an org; use one that has only a binding)
INSERT INTO public.organizations (id, name) VALUES ('org_bd_x', 'Gone');
INSERT INTO public.principal_binding (org_id, subject_type, subject_id, target_type, target_id, mode, state, valid_days, attested_by, attested_on)
VALUES ('org_bd_x', 'principal', gen_random_uuid(), 'application', gen_random_uuid(), 'shared', 'active',
        daterange(:'today'::date, :'today'::date + 10), gen_random_uuid(), :'today'::date);
SELECT lives_ok($$DELETE FROM public.organizations WHERE id = 'org_bd_x'$$, 'deleting an organization removes its bindings');

SELECT * FROM finish();
ROLLBACK;
