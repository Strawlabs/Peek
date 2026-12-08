-- Phase 1 W5.3: restore parity check. See 20270113000000_restore_parity.sql.
-- A clean org passes; a restore that altered an audit event, a snapshot's
-- content or a person line fails the matching check; only the service role
-- can run it. Replaying a tenant tombstone on a restored organization
-- whose deletion record survived is counted, not refused.
BEGIN ISOLATION LEVEL REPEATABLE READ;
CREATE EXTENSION IF NOT EXISTS pgtap WITH SCHEMA extensions;

SELECT plan(14);

INSERT INTO auth.users (id, email, raw_user_meta_data) VALUES
  ('e7e7e7e7-0000-0000-0000-000000000001', 'owner@rp.test', '{}');
INSERT INTO public.organizations (id, name) VALUES ('org_rp', 'Restored Org');
INSERT INTO public.org_members (org_id, user_id, role) VALUES ('org_rp', 'e7e7e7e7-0000-0000-0000-000000000001', 'owner');
INSERT INTO public.person (org_id, id, email, display_name) VALUES
  ('org_rp', 'e6e6e6e6-0000-0000-0000-000000000001', 'pat@rp.test', 'Pat');

CREATE FUNCTION pg_temp.cost(day text, k text, amount text) RETURNS jsonb LANGUAGE sql AS $$
  SELECT jsonb_build_object('usage_date', day, 'model', 'claude-test-model', 'product', 'messages_api', 'workspace_id', 'wrkspc_W',
    'api_key_id', k, 'service_tier', 'standard', 'cost_type', 'tokens', 'amount', amount, 'currency', 'USD',
    'mapping_version', 3, 'dedupe_key', day || coalesce(k, 'nokey'));
$$;

SELECT set_config('request.jwt.claims', json_build_object('sub', 'e7e7e7e7-0000-0000-0000-000000000001', 'role', 'authenticated')::text, true);
SET LOCAL ROLE authenticated;
SELECT public.connector_register('org_rp', 'anthropic', 'anthropic_console', 'Console', 'api_key', 'sk-ant-admin01-…e7e7',
  repeat('e', 64), 'org_RP', '[{"adapter":"analytics_usage","status":"ok"},{"adapter":"analytics_cost","status":"ok"}]') AS conn \gset
SELECT public.connector_ingest('org_rp', :'conn', jsonb_build_object(
    'manifest', jsonb_build_object('sha256', repeat('6', 64), 'period_start', '2026-11-01', 'period_end', '2026-11-30'),
    'family', 'anthropic_console', 'runs', '[]'::jsonb, 'usage', '[]'::jsonb, 'costs', jsonb_build_array(
      pg_temp.cost('2026-11-10', 'apikey_K1', '4.00'), pg_temp.cost('2026-11-10', 'apikey_K2', '1.50')))) IS NOT NULL AS loaded \gset
RESET ROLE;
SELECT id AS k1 FROM public.principal WHERE org_id = 'org_rp' AND external_subject = 'apikey_K1' \gset
INSERT INTO public.principal_binding (org_id, subject_type, subject_id, target_type, target_id, mode, state, valid_days, attested_by, attested_on)
VALUES ('org_rp', 'principal', :'k1', 'person', 'e6e6e6e6-0000-0000-0000-000000000001', 'exclusive', 'active', daterange('2026-11-01', '2026-12-01'),
        'e7e7e7e7-0000-0000-0000-000000000001', '2026-11-01');
SELECT public.alloc_run_begin('org_rp', '2026-11-01', '2026-11-30', ARRAY['person'], 'alloc-v1.0') AS run \gset
SELECT public.prepare_scope_day_coverage('org_rp', :'run', '2026-11-01', '2026-11-30', 'person') IS NULL AS x \gset
SELECT public.alloc_rows_insert('org_rp', :'run', (
  SELECT jsonb_agg(jsonb_build_object('cell_key', e.cell_key, 'dimension', e.dimension,
    'target_type', CASE WHEN e.target_id IS NULL THEN 'unattributed' ELSE e.dimension END, 'target_id', e.target_id,
    'method', CASE WHEN e.target_id IS NULL THEN 'unattributed' ELSE 'direct_1to1' END, 'binding_id', e.binding_id,
    'amount', e.cost_usage, 'unrounded_amount', e.cost_usage, 'confidence', CASE WHEN e.target_id IS NULL THEN 'low' ELSE 'high' END,
    'reason', CASE WHEN e.target_id IS NULL THEN 'no eligible binding' END))
  FROM public.alloc_cell_eligibility('org_rp', :'run') e)) IS NOT NULL AS rows_in \gset
SELECT public.alloc_run_commit('org_rp', :'run') AS epoch \gset
SET LOCAL ROLE authenticated;
SELECT public.finops_snapshot_create('org_rp', '2026-11-01', '2026-11-30') AS snap \gset
RESET ROLE;

CREATE FUNCTION pg_temp.failed(p_check text) RETURNS integer LANGUAGE sql AS $$
  SELECT jsonb_array_length(c -> 'failures') FROM jsonb_array_elements(public.restore_parity('org_rp') -> 'checks') c
  WHERE c ->> 'check' = p_check;
$$;

-- ---------------------------------------------------------------------------
-- 1. Who may run it
-- ---------------------------------------------------------------------------
SET LOCAL ROLE authenticated;
SELECT throws_ok($$SELECT public.restore_parity('org_rp')$$, '42501', NULL, 'a signed-in user may not run the parity check');
SELECT throws_ok($$SELECT public.restore_org_ids()$$, '42501', NULL, 'nor list every organization');
RESET ROLE;
SET LOCAL ROLE anon;
SELECT throws_ok($$SELECT public.restore_parity('org_rp')$$, '42501', NULL, 'anon may not run it');
RESET ROLE;

-- ---------------------------------------------------------------------------
-- 2. A clean restore passes
-- ---------------------------------------------------------------------------
SELECT set_config('request.jwt.claims', '{"role": "service_role"}', true);
SET LOCAL ROLE service_role;
SELECT ok('org_rp' IN (SELECT public.restore_org_ids()), 'the service role lists the restored organizations');
SELECT ok((public.restore_parity('org_rp') ->> 'ok')::boolean, 'an intact organization passes');
SELECT ok((SELECT bool_and((c ->> 'checked')::int > 0) FROM jsonb_array_elements(public.restore_parity('org_rp') -> 'checks') c
           WHERE c ->> 'check' IN ('audit_chain', 'snapshot_hashes', 'persons_totals')),
  'the audit chain, snapshot hashes and person totals were actually checked');
RESET ROLE;

-- ---------------------------------------------------------------------------
-- 3. Damage is caught (simulating a bad restore: guards bypassed as superuser)
-- ---------------------------------------------------------------------------
SET LOCAL session_replication_role = replica;
UPDATE public.audit_events SET payload = payload || '{"x": 1}'
WHERE org_id = 'org_rp' AND seq = (SELECT min(seq) FROM public.audit_events WHERE org_id = 'org_rp');
SET LOCAL session_replication_role = origin;
SELECT is(pg_temp.failed('audit_chain'), 1, 'an altered audit event breaks the chain');

SET LOCAL session_replication_role = replica;
UPDATE public.report_snapshot SET report = report || '{"tampered": true}' WHERE id = :'snap';
SET LOCAL session_replication_role = origin;
SELECT is(pg_temp.failed('snapshot_hashes'), 1, 'altered snapshot content fails its hash');

SET LOCAL session_replication_role = replica;
UPDATE public.report_snapshot_person_line SET amount = amount + 1
WHERE snapshot_id = :'snap' AND line_kind = 'person' AND person_id = 'e6e6e6e6-0000-0000-0000-000000000001';
SET LOCAL session_replication_role = origin;
SELECT is(pg_temp.failed('persons_totals'), 1, 'altered person lines no longer sum to the snapshot total');
SELECT ok(NOT (SELECT (f ->> 'person_ok')::boolean FROM jsonb_array_elements(
             (SELECT c -> 'failures' FROM jsonb_array_elements(public.restore_parity('org_rp') -> 'checks') c WHERE c ->> 'check' = 'snapshot_hashes')) f),
  'and fail the person-detail hash');
SELECT ok(NOT (public.restore_parity('org_rp') ->> 'ok')::boolean, 'the organization fails parity');

-- ---------------------------------------------------------------------------
-- 4. Tenant tombstone replay
-- ---------------------------------------------------------------------------
INSERT INTO public.organizations (id, name) VALUES ('org_rp_gone', 'Gone Org');
SELECT set_config('request.jwt.claims', '{"role": "service_role"}', true);
SET LOCAL ROLE service_role;
SELECT public.tenant_offboard('org_rp_gone', 'e5e5e5e5-0000-0000-0000-000000000001', '2026-11-25') IS NOT NULL AS first \gset
RESET ROLE;
INSERT INTO public.organizations (id, name) VALUES ('org_rp_gone', 'Gone Org');  -- brought back by a restore
SET LOCAL ROLE service_role;
SELECT lives_ok($$SELECT public.tenant_offboard('org_rp_gone', 'e5e5e5e5-0000-0000-0000-000000000001', '2026-11-25')$$,
  'replaying the original tombstone deletes the restored organization again');
RESET ROLE;
SELECT is((SELECT replays FROM public.tenant_deletion WHERE tombstone_id = 'e5e5e5e5-0000-0000-0000-000000000001'), 1,
  'and is counted on the surviving deletion record');
INSERT INTO public.organizations (id, name) VALUES ('org_rp_other', 'Other Org');
SET LOCAL ROLE service_role;
SELECT throws_ok($$SELECT public.tenant_offboard('org_rp_other', 'e5e5e5e5-0000-0000-0000-000000000001', '2026-11-25')$$,
  '23505', NULL, 'one tombstone cannot record a second organization');
RESET ROLE;

SELECT * FROM finish();
ROLLBACK;
