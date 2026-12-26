-- Phase 1 W5.4: tenant offboarding (v3.1 §6.2). See 20270112000000_tenant_offboarding.sql.
-- After offboarding: no row of the org is left in any table (append-only and
-- immutable tables included); another org is untouched; the record that
-- outlives the tenant holds counts only; accounts with no other org are
-- named for deletion; only an owner naming the org exactly can ask; stored
-- files must be gone first.
BEGIN ISOLATION LEVEL REPEATABLE READ;
CREATE EXTENSION IF NOT EXISTS pgtap WITH SCHEMA extensions;

SELECT plan(12);

INSERT INTO auth.users (id, email, raw_user_meta_data) VALUES
  ('e8e8e8e8-0000-0000-0000-000000000001', 'owner@ob.test', '{}'),
  ('e8e8e8e8-0000-0000-0000-000000000002', 'shared@ob.test', '{}');
INSERT INTO public.organizations (id, name) VALUES ('org_ob', 'Leaving Org'), ('org_stay', 'Staying Org');
INSERT INTO public.org_members (org_id, user_id, role) VALUES
  ('org_ob', 'e8e8e8e8-0000-0000-0000-000000000001', 'owner'),
  ('org_ob', 'e8e8e8e8-0000-0000-0000-000000000002', 'admin'),
  ('org_stay', 'e8e8e8e8-0000-0000-0000-000000000002', 'owner');
INSERT INTO public.person (org_id, id, email, display_name) VALUES
  ('org_ob', 'e9e9e9e9-0000-0000-0000-000000000001', 'pat@ob.test', 'Pat'),
  ('org_stay', 'e9e9e9e9-0000-0000-0000-000000000002', 'kim@stay.test', 'Kim');

CREATE FUNCTION pg_temp.cost(day text, k text, amount text) RETURNS jsonb LANGUAGE sql AS $$
  SELECT jsonb_build_object('usage_date', day, 'model', 'claude-test-model', 'product', 'messages_api', 'workspace_id', 'wrkspc_W',
    'api_key_id', k, 'service_tier', 'standard', 'cost_type', 'tokens', 'amount', amount, 'currency', 'USD',
    'mapping_version', 3, 'dedupe_key', day || coalesce(k, 'nokey'));
$$;

-- Org being offboarded: connector, cost facts, an application,
-- a binding, an allocation run, a FinOps snapshot with person lines, audit events.
SELECT set_config('request.jwt.claims', json_build_object('sub', 'e8e8e8e8-0000-0000-0000-000000000001', 'role', 'authenticated')::text, true);
SET LOCAL ROLE authenticated;
SELECT public.connector_register('org_ob', 'anthropic', 'anthropic_console', 'Console', 'api_key', 'sk-ant-admin01-…e8e8',
  repeat('d', 64), 'org_OB', '[{"adapter":"analytics_usage","status":"ok"},{"adapter":"analytics_cost","status":"ok"}]') AS conn \gset
SELECT public.connector_ingest('org_ob', :'conn', jsonb_build_object(
    'manifest', jsonb_build_object('sha256', repeat('5', 64), 'period_start', '2026-11-01', 'period_end', '2026-11-30'),
    'family', 'anthropic_console', 'runs', '[]'::jsonb, 'usage', '[]'::jsonb, 'costs', jsonb_build_array(
      pg_temp.cost('2026-11-10', 'apikey_K1', '4.00'), pg_temp.cost('2026-11-10', 'apikey_K2', '1.50')))) IS NOT NULL AS loaded \gset
SELECT public.application_create('org_ob', 'App A') AS app_a \gset
RESET ROLE;
SELECT id AS k1 FROM public.principal WHERE org_id = 'org_ob' AND external_subject = 'apikey_K1' \gset
INSERT INTO public.principal_binding (org_id, subject_type, subject_id, target_type, target_id, mode, state, valid_days, attested_by, attested_on)
VALUES ('org_ob', 'principal', :'k1', 'person', 'e9e9e9e9-0000-0000-0000-000000000001', 'exclusive', 'active', daterange('2026-11-01', '2026-12-01'),
        'e8e8e8e8-0000-0000-0000-000000000001', '2026-11-01');
SELECT public.alloc_run_begin('org_ob', '2026-11-01', '2026-11-30', ARRAY['person'], 'alloc-v1.0') AS run \gset
SELECT public.prepare_scope_day_coverage('org_ob', :'run', '2026-11-01', '2026-11-30', 'person') IS NULL AS x \gset
SELECT public.alloc_rows_insert('org_ob', :'run', (
  SELECT jsonb_agg(jsonb_build_object('cell_key', e.cell_key, 'dimension', e.dimension,
    'target_type', CASE WHEN e.target_id IS NULL THEN 'unattributed' ELSE e.dimension END, 'target_id', e.target_id,
    'method', CASE WHEN e.target_id IS NULL THEN 'unattributed' ELSE 'direct_1to1' END, 'binding_id', e.binding_id,
    'amount', e.cost_usage, 'unrounded_amount', e.cost_usage, 'confidence', CASE WHEN e.target_id IS NULL THEN 'low' ELSE 'high' END,
    'reason', CASE WHEN e.target_id IS NULL THEN 'no eligible binding' END))
  FROM public.alloc_cell_eligibility('org_ob', :'run') e)) IS NOT NULL AS rows_in \gset
SELECT public.alloc_run_commit('org_ob', :'run') AS epoch \gset
SET LOCAL ROLE authenticated;
SELECT public.finops_snapshot_create('org_ob', '2026-11-01', '2026-11-30') AS snap \gset
RESET ROLE;
CREATE TEMP TABLE stay_before ON COMMIT DROP AS SELECT public.tenant_row_counts('org_stay') AS v;

-- ---------------------------------------------------------------------------
-- 1. Who may ask
-- ---------------------------------------------------------------------------
SET LOCAL ROLE authenticated;
SELECT ok(public.offboard_authorize('org_ob', 'Leaving Org'), 'an owner naming the organization exactly may ask');
SELECT throws_ok($$SELECT public.offboard_authorize('org_ob', 'leaving org')$$, '22023', NULL, 'the name must match exactly');
SELECT set_config('request.jwt.claims', json_build_object('sub', 'e8e8e8e8-0000-0000-0000-000000000002', 'role', 'authenticated')::text, true);
SELECT throws_ok($$SELECT public.offboard_authorize('org_ob', 'Leaving Org')$$, '42501', NULL, 'an admin may not');
SELECT throws_ok($$SELECT public.tenant_offboard('org_ob', gen_random_uuid(), now())$$, '42501', NULL, 'no signed-in user can run the deletion');
RESET ROLE;

-- ---------------------------------------------------------------------------
-- 2. Stored files first
-- ---------------------------------------------------------------------------
INSERT INTO storage.objects (bucket_id, name) VALUES ('pilot-files', 'org_ob/2026-11-30/file.csv');
SELECT set_config('request.jwt.claims', '{"role": "service_role"}', true);
SET LOCAL ROLE service_role;
SELECT throws_like($$SELECT public.tenant_offboard('org_ob', gen_random_uuid(), now())$$, '1 stored files of this organization are still present%',
  'it refuses while the organization still has stored files');
RESET ROLE;
UPDATE storage.objects SET name = 'removed-by-test/file.csv' WHERE bucket_id = 'pilot-files' AND name = 'org_ob/2026-11-30/file.csv';

-- ---------------------------------------------------------------------------
-- 3. The deletion
-- ---------------------------------------------------------------------------
SET LOCAL ROLE service_role;
CREATE TEMP TABLE result ON COMMIT DROP AS
  SELECT public.tenant_offboard('org_ob', 'eaeaeaea-0000-0000-0000-000000000001', '2026-12-01T09:00:00Z') AS r;
RESET ROLE;
SET CONSTRAINTS ALL IMMEDIATE;
SELECT is(public.tenant_row_counts('org_ob'), '{}'::jsonb, 'no row of the organization is left in any table');
SELECT ok((SELECT (r -> 'counts' ->> 'cost_fact')::int = 2 AND (r -> 'counts' ->> 'allocation')::int >= 1
                  AND (r -> 'counts' ->> 'report_snapshot_person_line')::int = 1 AND (r -> 'counts' ->> 'audit_events')::int > 0 FROM result),
  'including append-only facts, allocations, snapshot person lines and the audit trail');
SELECT is(public.tenant_row_counts('org_stay'), (SELECT v FROM stay_before), 'the other organization is untouched');
SELECT is((SELECT r -> 'accounts_to_delete' FROM result), '["e8e8e8e8-0000-0000-0000-000000000001"]'::jsonb,
  'only accounts with no other organization are named for deletion');
SELECT ok((SELECT org_id = 'org_ob' AND requested_at = '2026-12-01T09:00:00Z' AND position('pat@' IN counts::text) = 0
           FROM public.tenant_deletion WHERE tombstone_id = 'eaeaeaea-0000-0000-0000-000000000001'),
  'the record that outlives the tenant holds the org id, timestamps and counts');
SELECT ok(NOT has_table_privilege('authenticated', 'public.tenant_deletion', 'SELECT'), 'signed-in users cannot read it');
SET LOCAL ROLE service_role;
SELECT throws_ok($$SELECT public.tenant_offboard('org_ob', gen_random_uuid(), now())$$, 'P0002', NULL, 'an offboarded organization cannot be offboarded again');
RESET ROLE;

SELECT * FROM finish();
ROLLBACK;
