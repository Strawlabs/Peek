-- Phase 1 W3.2: scope/day coverage, direct_target_for_cell and the B2a–c
-- checks. See 20270101000000_scope_day_coverage.sql.
-- Runs as REPEATABLE READ, as an allocation run does; the refusal under
-- READ COMMITTED is in scope_day_coverage_isolation.test.sql.
BEGIN ISOLATION LEVEL REPEATABLE READ;
CREATE EXTENSION IF NOT EXISTS pgtap WITH SCHEMA extensions;

SELECT plan(63);

-- ---------------------------------------------------------------------------
-- Fixtures (v3.2.1 §1.3, plus workspaces for B2a and B2c), loaded through the
-- real ingest path. November 2026:
--   W: 11-10 {K1, K2}; 11-20 {K1, K9}; 11-21 {K1, a cost row with no key}
--   V: 11-10 {K3}      U: 11-10 {K4}
-- ---------------------------------------------------------------------------
INSERT INTO auth.users (id, email, raw_user_meta_data) VALUES
  ('c1c1c1c1-0000-0000-0000-000000000001', 'owner@sd.test',    '{}'),
  ('c1c1c1c1-0000-0000-0000-000000000002', 'viewer@sd.test',   '{}'),
  ('c2c2c2c2-0000-0000-0000-000000000001', 'outsider@sd.test', '{}');
INSERT INTO public.organizations (id, name) VALUES ('org_sd', 'Coverage Org'), ('org_sd_out', 'Other Org');
INSERT INTO public.org_members (org_id, user_id, role) VALUES
  ('org_sd',     'c1c1c1c1-0000-0000-0000-000000000001', 'owner'),
  ('org_sd',     'c1c1c1c1-0000-0000-0000-000000000002', 'viewer'),
  ('org_sd_out', 'c2c2c2c2-0000-0000-0000-000000000001', 'owner');
INSERT INTO public.person (org_id, id, email, display_name) VALUES
  ('org_sd', 'c3c3c3c3-0000-0000-0000-000000000001', 'p@sd.test', 'P');

CREATE SCHEMA sd;
GRANT USAGE ON SCHEMA sd TO authenticated;
CREATE FUNCTION sd.login(uid text) RETURNS void LANGUAGE sql AS $$
  SELECT set_config('request.jwt.claims', json_build_object('sub', uid, 'role', 'authenticated')::text, true);
$$;
CREATE FUNCTION sd.cost(day text, ws text, k text, amount text) RETURNS jsonb LANGUAGE sql AS $$
  SELECT jsonb_build_object('usage_date', day, 'model', 'claude-test-model', 'product', 'messages_api', 'workspace_id', ws,
    'api_key_id', k, 'service_tier', 'standard', 'cost_type', 'tokens', 'amount', amount, 'currency', 'USD',
    'mapping_version', 3, 'dedupe_key', day || ws || coalesce(k, 'nokey'));
$$;
CREATE FUNCTION sd.usage(day text, ws text, k text) RETURNS jsonb LANGUAGE sql AS $$
  SELECT jsonb_build_object('usage_date', day, 'tool', 'api', 'product', 'messages_api', 'model', 'claude-test-model',
    'actor_subject', k, 'actor_kind', 'api_key', 'service_tier', 'standard', 'input_tokens', 10, 'output_tokens', 5,
    'cache_read_tokens', 0, 'cache_write_tokens', 0, 'cache_write_5m_tokens', 0, 'cache_write_1h_tokens', 0,
    'web_search_requests', 0, 'attrs', jsonb_build_object('workspace_id', ws, 'api_key_id', k),
    'dedupe_key', day || ws || k, 'mapping_version', 3);
$$;
-- [key or NULL, scope, every scope above it]
CREATE FUNCTION sd.chain(k uuid, ws uuid) RETURNS uuid[] LANGUAGE sql AS $$
  SELECT ARRAY[k] || array_agg(ancestor_id ORDER BY depth) FROM public.scope_ancestor WHERE org_id = 'org_sd' AND descendant_id = ws;
$$;
CREATE FUNCTION sd.types(ws uuid) RETURNS text[] LANGUAGE sql AS $$
  SELECT ARRAY['principal'] || array_agg('scope'::text) FROM public.scope_ancestor WHERE org_id = 'org_sd' AND descendant_id = ws;
$$;
-- An attested binding, written directly (the RPCs are tested in W3.1).
CREATE FUNCTION sd.bind(st text, sid uuid, tt text, tid uuid, m text) RETURNS uuid LANGUAGE sql AS $$
  INSERT INTO public.principal_binding (org_id, subject_type, subject_id, target_type, target_id, mode, state,
                                        valid_days, attested_by, attested_on)
  VALUES ('org_sd', st, sid, tt, tid, m, 'active', daterange('2026-11-01', '2026-12-01'),
          'c1c1c1c1-0000-0000-0000-000000000001', '2026-11-01')
  RETURNING id;
$$;
GRANT EXECUTE ON ALL FUNCTIONS IN SCHEMA sd TO authenticated;

SET LOCAL ROLE authenticated;
SELECT sd.login('c1c1c1c1-0000-0000-0000-000000000001');
SELECT public.connector_register('org_sd', 'anthropic', 'anthropic_console', 'Console', 'api_key', 'sk-ant-admin01-…cccc',
  repeat('c', 64), 'org_SD', '[{"adapter":"analytics_usage","status":"ok"},{"adapter":"analytics_cost","status":"ok"}]') AS conn \gset
SELECT public.connector_ingest('org_sd', :'conn', jsonb_build_object(
  'manifest', jsonb_build_object('sha256', repeat('2', 64), 'period_start', '2026-11-01', 'period_end', '2026-11-30'),
  'family', 'anthropic_console', 'runs', '[]'::jsonb,
  'usage', jsonb_build_array(
     sd.usage('2026-11-10', 'wrkspc_W', 'apikey_K1'), sd.usage('2026-11-10', 'wrkspc_W', 'apikey_K2'),
     sd.usage('2026-11-20', 'wrkspc_W', 'apikey_K1'), sd.usage('2026-11-20', 'wrkspc_W', 'apikey_K9'),
     sd.usage('2026-11-21', 'wrkspc_W', 'apikey_K1'),
     sd.usage('2026-11-10', 'wrkspc_V', 'apikey_K3'), sd.usage('2026-11-10', 'wrkspc_U', 'apikey_K4')),
  'costs', jsonb_build_array(
     sd.cost('2026-11-10', 'wrkspc_W', 'apikey_K1', '4.00'), sd.cost('2026-11-10', 'wrkspc_W', 'apikey_K2', '1.50'),
     sd.cost('2026-11-20', 'wrkspc_W', 'apikey_K1', '2.00'), sd.cost('2026-11-20', 'wrkspc_W', 'apikey_K9', '4.00'),
     sd.cost('2026-11-21', 'wrkspc_W', 'apikey_K1', '1.00'), sd.cost('2026-11-21', 'wrkspc_W', NULL, '0.75'),
     sd.cost('2026-11-10', 'wrkspc_V', 'apikey_K3', '3.00'), sd.cost('2026-11-10', 'wrkspc_U', 'apikey_K4', '2.50')))) IS NOT NULL AS loaded \gset
SELECT public.application_create('org_sd', 'App A') AS app_a \gset
SELECT public.application_create('org_sd', 'App B') AS app_b \gset
RESET ROLE;

SELECT id AS ws_w FROM public.provider_scope WHERE org_id = 'org_sd' AND external_id = 'wrkspc_W' \gset
SELECT id AS ws_v FROM public.provider_scope WHERE org_id = 'org_sd' AND external_id = 'wrkspc_V' \gset
SELECT id AS ws_u FROM public.provider_scope WHERE org_id = 'org_sd' AND external_id = 'wrkspc_U' \gset
SELECT id AS k1 FROM public.principal WHERE org_id = 'org_sd' AND external_subject = 'apikey_K1' \gset
SELECT id AS k2 FROM public.principal WHERE org_id = 'org_sd' AND external_subject = 'apikey_K2' \gset
SELECT id AS k3 FROM public.principal WHERE org_id = 'org_sd' AND external_subject = 'apikey_K3' \gset
SELECT id AS k4 FROM public.principal WHERE org_id = 'org_sd' AND external_subject = 'apikey_K4' \gset
SELECT id AS k9 FROM public.principal WHERE org_id = 'org_sd' AND external_subject = 'apikey_K9' \gset
SELECT 'c3c3c3c3-0000-0000-0000-000000000001'::uuid AS person_p \gset
SELECT 'c4c4c4c4-0000-0000-0000-00000000000a'::uuid AS agent_x \gset
SELECT 'a0a0a0a0-0000-0000-0000-000000000001'::uuid AS run1 \gset
SELECT 'a0a0a0a0-0000-0000-0000-000000000002'::uuid AS run2 \gset

-- W exclusive to application A with coverage {K1, K2}; K1 exclusive to agent X.
SELECT sd.bind('scope', :'ws_w', 'application', :'app_a', 'exclusive') AS b_w \gset
INSERT INTO public.principal_binding_coverage (org_id, binding_id, principal_id) VALUES
  ('org_sd', :'b_w', :'k1'), ('org_sd', :'b_w', :'k2');
SELECT sd.bind('principal', :'k1', 'agent', :'agent_x', 'exclusive') AS b_k1x \gset

-- ---------------------------------------------------------------------------
-- 1. principal_day_usage
-- ---------------------------------------------------------------------------
SELECT is((SELECT count(*)::int FROM public.principal_day_usage WHERE org_id = 'org_sd' AND scope_id = :'ws_w'), 6,
  'one row per day, scope and key with usage or usage cost in W (11-10 ×2, 11-20 ×2, 11-21 K1 and no key)');
SELECT is((SELECT count(*)::int FROM public.principal_day_usage WHERE org_id = 'org_sd' AND principal_id IS NULL), 1,
  'a cost row with no key appears with a NULL key');
SELECT ok(NOT has_table_privilege('authenticated', 'public.principal_day_usage', 'SELECT'),
  'the usage view is internal');

-- ---------------------------------------------------------------------------
-- 2. Coverage (prepare, inside REPEATABLE READ)
-- ---------------------------------------------------------------------------
SELECT is(public.prepare_scope_day_coverage('org_sd', :'run1', '2026-11-01', '2026-11-30', 'application'), 3,
  'prepare writes one row per scope binding and day with usage');
SELECT is(public.prepare_scope_day_coverage('org_sd', :'run1', '2026-11-01', '2026-11-30', 'agent'), 0,
  'no scope binding of type agent: no rows');
SELECT is((SELECT (status, used_principals, aggregate_rows)::text FROM public.scope_day_coverage
           WHERE alloc_run_id = :'run1' AND binding_id = :'b_w' AND day = '2026-11-10'), '(covered,2,f)',
  '11-10: both keys covered');
SELECT is((SELECT (status, uncovered_principals = ARRAY[:'k9'::uuid])::text FROM public.scope_day_coverage
           WHERE alloc_run_id = :'run1' AND binding_id = :'b_w' AND day = '2026-11-20'), '(uncovered,t)',
  '11-20: uncovered, naming K9');
SELECT is((SELECT (status, aggregate_rows)::text FROM public.scope_day_coverage
           WHERE alloc_run_id = :'run1' AND binding_id = :'b_w' AND day = '2026-11-21'), '(unknown,t)',
  '11-21: unknown because of a row with no key');
SELECT throws_ok($$SELECT public.prepare_scope_day_coverage('org_sd', 'a0a0a0a0-0000-0000-0000-000000000009', '2026-11-01', '2026-11-30', 'team')$$,
  '22023', NULL, 'an unknown target type is refused');
SELECT throws_ok($$SELECT public.prepare_scope_day_coverage('org_sd', 'a0a0a0a0-0000-0000-0000-000000000009', '2026-11-30', '2026-11-01', 'application')$$,
  '22023', NULL, 'a reversed range is refused');
SELECT throws_ok(format($$SELECT public.prepare_scope_day_coverage('org_sd', %L, '2026-11-01', '2026-11-30', 'application')$$, :'run1'),
  '23505', NULL, 'a run prepares each target type once');

-- ---------------------------------------------------------------------------
-- 3. T1: the eight cases of v3.2.1 §1.3
-- ---------------------------------------------------------------------------
SELECT is(public.direct_target_for_cell('org_sd', :'run1', '2026-11-10', sd.chain(:'k1', :'ws_w'), sd.types(:'ws_w'), 'application'),
  :'app_a'::uuid, '11-10, cell K1, application: A');
SELECT is(public.direct_target_for_cell('org_sd', :'run1', '2026-11-10', sd.chain(NULL, :'ws_w'), sd.types(:'ws_w'), 'application'),
  :'app_a'::uuid, '11-10, scope-total cell (no key), application: A');
SELECT is(public.direct_target_for_cell('org_sd', :'run1', '2026-11-20', sd.chain(:'k1', :'ws_w'), sd.types(:'ws_w'), 'application'),
  NULL, '11-20, cell K1 (itself covered): NULL, the scope is uncovered that day');
SELECT is(public.direct_target_for_cell('org_sd', :'run1', '2026-11-20', sd.chain(NULL, :'ws_w'), sd.types(:'ws_w'), 'application'),
  NULL, '11-20, scope-total cell: NULL, the v3.2 bypass is closed');
SELECT is(public.direct_target_for_cell('org_sd', :'run1', '2026-11-21', sd.chain(:'k1', :'ws_w'), sd.types(:'ws_w'), 'application'),
  NULL, '11-21, cell K1: NULL, unknown fails closed');
SELECT is(public.direct_target_for_cell('org_sd', :'run1', '2026-11-25', sd.chain(:'k1', :'ws_w'), sd.types(:'ws_w'), 'application'),
  NULL, '11-25, no usage and no coverage row: NULL');
SELECT is(public.direct_target_for_cell('org_sd', :'run1', '2026-11-20', sd.chain(:'k1', :'ws_w'), sd.types(:'ws_w'), 'agent'),
  :'agent_x'::uuid, '11-20, cell K1, agent: X (its own key binding, independent of the scope)');
SELECT is(public.direct_target_for_cell('org_sd', :'run1', '2026-11-10', sd.chain(:'k2', :'ws_w'), sd.types(:'ws_w'), 'agent'),
  NULL, '11-10, cell K2, agent: NULL, no agent binding');

-- ---------------------------------------------------------------------------
-- 4. T2 and the remaining rules
-- ---------------------------------------------------------------------------
SELECT throws_ok(format($$SELECT public.direct_target_for_cell('org_sd', %L, '2026-11-10', ARRAY[%L::uuid], ARRAY['principal'], 'team')$$, :'run1', :'k1'),
  '22023', NULL, 'T2: a target type outside application, person and agent raises 22023');
SELECT throws_ok(format($$SELECT public.direct_target_for_cell('org_sd', %L, '2026-11-10', ARRAY[%L::uuid], ARRAY['principal','scope'], 'application')$$, :'run1', :'k1'),
  '22023', NULL, 'chain and chain types must be the same length');
SELECT throws_ok(format($$SELECT public.direct_target_for_cell('org_sd', %L, '2026-11-10', ARRAY[%L::uuid], ARRAY['agent'], 'application')$$, :'run1', :'k1'),
  '22023', NULL, 'chain entries are principals or scopes');
SELECT is(public.direct_target_for_cell('org_sd', :'run2', '2026-11-10', sd.chain(:'k1', :'ws_w'), sd.types(:'ws_w'), 'application'),
  NULL, 'a run that did not prepare coverage gets nothing through a scope binding (fail closed)');
SELECT is(public.direct_target_for_cell('org_sd', :'run2', '2026-11-10', sd.chain(:'k1', :'ws_w'), sd.types(:'ws_w'), 'agent'),
  :'agent_x'::uuid, '…while a key binding needs no coverage row');

-- Person dimension: the recommended pattern, W shared to P, K2 exclusive to P.
SELECT sd.bind('scope', :'ws_w', 'person', :'person_p', 'shared') AS b_wp \gset
SELECT sd.bind('principal', :'k2', 'person', :'person_p', 'exclusive') AS b_k2p \gset
SELECT is(public.direct_target_for_cell('org_sd', :'run1', '2026-11-10', sd.chain(:'k2', :'ws_w'), sd.types(:'ws_w'), 'person'),
  :'person_p'::uuid, 'person: a shared scope plus an exclusive key gives the key''s cells to the person');
SELECT is(public.direct_target_for_cell('org_sd', :'run1', '2026-11-10', sd.chain(:'k1', :'ws_w'), sd.types(:'ws_w'), 'person'),
  NULL, 'person: a shared binding alone attributes nothing directly');
SELECT is(public.direct_target_for_cell('org_sd', :'run1', '2026-11-10', sd.chain(:'k1', :'ws_w'), sd.types(:'ws_w'), 'application'),
  :'app_a'::uuid, 'bindings of another target type never change the application result');

-- Rules 2 and 3 on V (K3 exclusive to B, V exclusive to A) and U (K4 shared to B, U exclusive to A).
SELECT sd.bind('scope', :'ws_v', 'application', :'app_a', 'exclusive') AS b_v \gset
INSERT INTO public.principal_binding_coverage (org_id, binding_id, principal_id) VALUES ('org_sd', :'b_v', :'k3');
SELECT sd.bind('principal', :'k3', 'application', :'app_b', 'exclusive') AS b_k3 \gset
SELECT sd.bind('scope', :'ws_u', 'application', :'app_a', 'exclusive') AS b_u \gset
INSERT INTO public.principal_binding_coverage (org_id, binding_id, principal_id) VALUES ('org_sd', :'b_u', :'k4');
SELECT sd.bind('principal', :'k4', 'application', :'app_b', 'shared') AS b_k4 \gset
SELECT is(public.prepare_scope_day_coverage('org_sd', :'run2', '2026-11-01', '2026-11-30', 'application'), 5,
  'a second run covers W (3 days), V and U');
SELECT is(public.direct_target_for_cell('org_sd', :'run2', '2026-11-10', sd.chain(:'k3', :'ws_v'), sd.types(:'ws_v'), 'application'),
  NULL, 'rule 2: two exclusive bindings on one chain to different targets: NULL');
SELECT is(public.direct_target_for_cell('org_sd', :'run2', '2026-11-10', sd.chain(:'k4', :'ws_u'), sd.types(:'ws_u'), 'application'),
  NULL, 'rule 3: a more specific shared binding to another target: NULL');
SELECT is(public.direct_target_for_cell('org_sd', :'run2', '2026-11-10', sd.chain(:'k1', :'ws_w'), sd.types(:'ws_w'), 'application'),
  :'app_a'::uuid, 'W is unaffected by V and U');

-- ---------------------------------------------------------------------------
-- 5. The checks
-- ---------------------------------------------------------------------------
-- Grandfathering: lowering the org maximum must not stop bindings becoming suspect.
UPDATE public.organizations SET binding_max_days = 1 WHERE id = 'org_sd';
SELECT public.binding_checks_run('org_sd', '2026-11-01', '2026-11-30') AS chk1 \gset
SELECT is((:'chk1'::jsonb ->> 'uncovered_principal')::int, 1, 'B2b: one uncovered scope-day (V and U list their keys)');
SELECT is((SELECT array_agg(day ORDER BY day)::text FROM public.binding_conflict WHERE binding_id = :'b_w' AND "check" = 'uncovered_principal'),
  '{2026-11-20}', 'B2b on W: 11-20 only; 11-21 (unknown) is not a conflict');
SELECT ok((SELECT detail -> 'uncovered_principals' ? :'k9' FROM public.binding_conflict WHERE binding_id = :'b_w' AND day = '2026-11-20'),
  'the conflict names the uncovered key');
SELECT is((SELECT count(*)::int FROM public.binding_conflict WHERE "check" = 'chain_conflict' AND binding_id IN (:'b_v', :'b_k3') AND day = '2026-11-10'), 2,
  'B2a: both V and K3 have a chain conflict on 11-10');
SELECT is((SELECT array_agg(binding_id ORDER BY binding_id)::text FROM public.binding_conflict WHERE "check" = 'specific_override'),
  (SELECT array_agg(x ORDER BY x)::text FROM unnest(ARRAY[:'b_u'::uuid, :'b_v'::uuid]) x),
  'B2c: U (shared K4 to B is more specific) and V (exclusive K3 to B) are overridden, nothing else');
SELECT is((SELECT count(*)::int FROM public.binding_conflict WHERE binding_id IN (:'b_k4', :'b_k1x', :'b_k2p', :'b_wp')), 0,
  'no conflict for the shared key, the agent key, or the person bindings');

SELECT is((SELECT (state, suspect_since, suspect_reason)::text FROM public.principal_binding WHERE id = :'b_w'),
  '(suspect,2026-11-20,uncovered_principal)', 'W is suspect from 11-20');
SELECT is((SELECT (state, suspect_since)::text FROM public.principal_binding WHERE id = :'b_k3'),
  '(suspect,2026-11-10)', 'K3 is suspect from 11-10 (B2a marks both)');
SELECT is((SELECT state FROM public.principal_binding WHERE id = :'b_u'), 'suspect', 'U is suspect (B2c)');
SELECT is((SELECT state FROM public.principal_binding WHERE id = :'b_k4'), 'active', 'the overriding shared binding stays active');
SELECT is((:'chk1'::jsonb ->> 'marked_suspect')::int, 4, 'four bindings marked suspect: W, V, K3, U');
SELECT is((SELECT count(*)::int FROM public.audit_events WHERE org_id = 'org_sd' AND action = 'binding.suspect'), 4,
  'each is audited');

-- Suspect is per day: W still attributes 11-10 in run1, not 11-20 onward.
SELECT is(public.direct_target_for_cell('org_sd', :'run1', '2026-11-10', sd.chain(:'k1', :'ws_w'), sd.types(:'ws_w'), 'application'),
  :'app_a'::uuid, 'a suspect binding still attributes days before suspect_since');
INSERT INTO public.scope_day_coverage (org_id, alloc_run_id, binding_id, day, status, used_principals, aggregate_rows)
VALUES ('org_sd', :'run1', :'b_w', '2026-11-22', 'covered', 1, false);
SELECT is(public.direct_target_for_cell('org_sd', :'run1', '2026-11-22', sd.chain(:'k1', :'ws_w'), sd.types(:'ws_w'), 'application'),
  NULL, '…and nothing from suspect_since on, even on a covered day');
-- A conflict row blocks its own day, for a binding that is otherwise usable.
INSERT INTO public.binding_conflict (org_id, binding_id, "check", day) VALUES ('org_sd', :'b_k1x', 'chain_conflict', '2026-11-15');
SELECT is(public.direct_target_for_cell('org_sd', :'run1', '2026-11-15', sd.chain(:'k1', :'ws_w'), sd.types(:'ws_w'), 'agent'),
  NULL, 'a conflict row blocks direct attribution that day');
SELECT is(public.direct_target_for_cell('org_sd', :'run1', '2026-11-14', sd.chain(:'k1', :'ws_w'), sd.types(:'ws_w'), 'agent'),
  :'agent_x'::uuid, '…and only that day');
DELETE FROM public.binding_conflict WHERE binding_id = :'b_k1x';

-- Idempotent, keeps only the latest check run's coverage, never touches allocation runs.
SELECT public.binding_checks_run('org_sd', '2026-11-01', '2026-11-30') AS chk2 \gset
SELECT is((:'chk2'::jsonb - 'check_run' - 'coverage_rows')::text,
  '{"chain_conflict": 0, "marked_suspect": 0, "specific_override": 0, "uncovered_principal": 0}', 'a second run finds nothing new');
SELECT is((SELECT count(DISTINCT alloc_run_id)::int FROM public.scope_day_coverage s
           WHERE org_id = 'org_sd' AND EXISTS (SELECT 1 FROM public.binding_check_run r WHERE r.id = s.alloc_run_id)), 1,
  'only the latest check run''s coverage is kept');
SELECT is((SELECT count(*)::int FROM public.scope_day_coverage WHERE alloc_run_id IN (:'run1', :'run2')), 9,
  'allocation-run coverage is untouched');
SELECT is((SELECT suspect_since FROM public.principal_binding WHERE id = :'b_w'), '2026-11-20'::date, 'suspect_since does not move later');

-- An earlier conflict (a backfill brings K9 usage on 11-05) moves suspect_since earlier.
SET LOCAL ROLE authenticated;
SELECT sd.login('c1c1c1c1-0000-0000-0000-000000000001');
SELECT public.connector_ingest('org_sd', :'conn', jsonb_build_object(
  'manifest', jsonb_build_object('sha256', repeat('3', 64), 'period_start', '2026-11-05', 'period_end', '2026-11-05'),
  'family', 'anthropic_console', 'runs', '[]'::jsonb,
  'usage', jsonb_build_array(sd.usage('2026-11-05', 'wrkspc_W', 'apikey_K9')),
  'costs', jsonb_build_array(sd.cost('2026-11-05', 'wrkspc_W', 'apikey_K9', '0.40')))) IS NOT NULL AS loaded2 \gset
RESET ROLE;
SELECT public.binding_checks_run('org_sd', '2026-11-01', '2026-11-30') AS chk3 \gset
SELECT is((SELECT (suspect_since, suspect_reason)::text FROM public.principal_binding WHERE id = :'b_w'),
  '(2026-11-05,uncovered_principal)', 'an earlier conflict moves suspect_since earlier');
SELECT is((SELECT count(*)::int FROM public.audit_events WHERE org_id = 'org_sd' AND action = 'binding.suspect'
           AND entity_id = :'b_w'), 2, 'and is audited again');

-- A key bound exclusively to the same target counts as covered (new bindings
-- obey the org maximum again, so restore it).
UPDATE public.organizations SET binding_max_days = 180 WHERE id = 'org_sd';
SELECT sd.bind('principal', :'k9', 'application', :'app_a', 'exclusive') AS b_k9 \gset
SELECT public.prepare_scope_day_coverage('org_sd', 'a0a0a0a0-0000-0000-0000-000000000003', '2026-11-01', '2026-11-30', 'application') AS n3 \gset
SELECT is((SELECT status FROM public.scope_day_coverage
           WHERE alloc_run_id = 'a0a0a0a0-0000-0000-0000-000000000003' AND binding_id = :'b_w' AND day = '2026-11-20'), 'covered',
  'K9 with its own exclusive binding to A covers 11-20');

-- ---------------------------------------------------------------------------
-- 6. When the checks run
-- ---------------------------------------------------------------------------
INSERT INTO public.ingest_task (org_id, connector_id, kind, window_start, window_end, priority, status, lease_until)
VALUES ('org_sd', :'conn', 'incremental', '2026-11-18', '2026-11-21', 1, 'leased', now() + interval '5 minutes')
RETURNING id AS task_id \gset
UPDATE public.ingest_task SET status = 'succeeded', lease_until = NULL, finished_at = now() WHERE id = :'task_id';
SELECT is((SELECT (from_day, to_day)::text FROM public.binding_check_run WHERE org_id = 'org_sd' AND trigger = 'sync'),
  '(2026-11-18,2026-11-21)', 'a successful sync window runs the checks over that window');
SELECT is(public.binding_checks_nightly('2026-12-01T03:00:00Z'), 1, 'the nightly run covers each org with live bindings');
SELECT is((SELECT (from_day, to_day)::text FROM public.binding_check_run WHERE org_id = 'org_sd' AND trigger = 'nightly'),
  '(2026-10-17,2026-12-01)', '…over the last 45 days');
SELECT is((SELECT schedule FROM cron.job WHERE jobname = 'peek-binding-checks'), '30 2 * * *', 'scheduled nightly at 02:30 UTC');
SELECT throws_ok($$SELECT public.binding_checks_run('org_sd', '2026-11-30', '2026-11-01')$$, '22023', NULL,
  'a reversed range is refused');

-- ---------------------------------------------------------------------------
-- 7. Access
-- ---------------------------------------------------------------------------
SELECT is((SELECT count(*)::int FROM unnest(ARRAY[
    'public.prepare_scope_day_coverage(text, uuid, date, date, text)',
    'public.scope_day_coverage_compute(text, uuid, date, date, text)',
    'public.direct_target_for_cell(text, uuid, date, uuid[], text[], text)',
    'public.binding_checks_run(text, date, date, text)',
    'public.binding_checks_nightly(timestamptz)']) f
  WHERE has_function_privilege('authenticated', f, 'EXECUTE') OR has_function_privilege('anon', f, 'EXECUTE')), 0,
  'users cannot run coverage, eligibility or the checks');
SELECT is((SELECT count(*)::int FROM unnest(ARRAY['scope_day_coverage', 'binding_check_run']) t, unnest(ARRAY['INSERT', 'UPDATE', 'DELETE']) p
           WHERE has_table_privilege('authenticated', 'public.' || t, p)), 0, 'nobody writes the new tables directly');
SET LOCAL ROLE authenticated;
SELECT sd.login('c1c1c1c1-0000-0000-0000-000000000002');
SELECT ok((SELECT count(*) FROM public.scope_day_coverage WHERE org_id = 'org_sd') > 0
      AND (SELECT count(*) FROM public.binding_check_run WHERE org_id = 'org_sd') > 0, 'members read coverage and check runs');
SELECT sd.login('c2c2c2c2-0000-0000-0000-000000000001');
SELECT is((SELECT count(*)::int FROM public.scope_day_coverage) + (SELECT count(*)::int FROM public.binding_check_run), 0,
  'other orgs see nothing');
RESET ROLE;

SELECT * FROM finish();
ROLLBACK;
