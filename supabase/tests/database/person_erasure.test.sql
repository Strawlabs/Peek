-- Phase 1 W5.2: person erasure (v3.2 C5, v3.2.1 §3, test T7). See
-- 20270111000000_person_erasure.sql. After an erasure: no reference to the
-- person and none of their identifiers remain; money totals are unchanged;
-- the snapshot core and its hash are unchanged and its person detail still
-- adds up; the keyed hashes are kept for suppression; only the service role
-- can erase, only an owner can ask; an incomplete erasure does not commit.
BEGIN ISOLATION LEVEL REPEATABLE READ;
CREATE EXTENSION IF NOT EXISTS pgtap WITH SCHEMA extensions;

SELECT plan(22);

-- Fixture: November 2026. K1 $4.00 bound to person Pat (pat@rs.test, also a
-- user principal) and to App A; K2 $1.50 unattributed. Invoice ER-11 has a
-- line owned by pat@rs.test and was closed with Pat as variance owner. One
-- allocation run and a FinOps snapshot.
INSERT INTO auth.users (id, email, raw_user_meta_data) VALUES
  ('e3e3e3e3-0000-0000-0000-000000000001', 'owner@er.test', '{}'),
  ('e3e3e3e3-0000-0000-0000-000000000002', 'admin@er.test', '{}');
INSERT INTO public.organizations (id, name) VALUES ('org_er', 'Erasure Org');
INSERT INTO public.org_members (org_id, user_id, role) VALUES
  ('org_er', 'e3e3e3e3-0000-0000-0000-000000000001', 'owner'),
  ('org_er', 'e3e3e3e3-0000-0000-0000-000000000002', 'admin');
INSERT INTO public.person (org_id, id, email, display_name, team) VALUES
  ('org_er', 'e4e4e4e4-0000-0000-0000-000000000001', 'pat@rs.test', 'Pat Example', 'Platform'),
  ('org_er', 'e4e4e4e4-0000-0000-0000-000000000002', 'sam@rs.test', 'Sam Other', 'Platform');

CREATE FUNCTION pg_temp.cost(day text, k text, amount text) RETURNS jsonb LANGUAGE sql AS $$
  SELECT jsonb_build_object('usage_date', day, 'model', 'claude-test-model', 'product', 'messages_api', 'workspace_id', 'wrkspc_W',
    'api_key_id', k, 'service_tier', 'standard', 'cost_type', 'tokens', 'amount', amount, 'currency', 'USD',
    'mapping_version', 3, 'dedupe_key', day || coalesce(k, 'nokey'));
$$;
-- Every uuid column of every org table that holds this id.
CREATE FUNCTION pg_temp.uuid_refs(p uuid) RETURNS text[] LANGUAGE plpgsql AS $$
DECLARE c record; n bigint; out text[] := '{}';
BEGIN
  FOR c IN SELECT col.table_name t, col.column_name k FROM information_schema.columns col
           JOIN information_schema.tables tb USING (table_schema, table_name)
           WHERE col.table_schema = 'public' AND tb.table_type = 'BASE TABLE' AND col.data_type = 'uuid' LOOP
    EXECUTE format('SELECT count(*) FROM public.%I WHERE %I = $1', c.t, c.k) INTO n USING p;
    IF n > 0 THEN out := out || (c.t || '.' || c.k); END IF;
  END LOOP;
  RETURN out;
END $$;

SELECT set_config('request.jwt.claims', json_build_object('sub', 'e3e3e3e3-0000-0000-0000-000000000001', 'role', 'authenticated')::text, true);
SET LOCAL ROLE authenticated;
SELECT public.connector_register('org_er', 'anthropic', 'anthropic_console', 'Console', 'api_key', 'sk-ant-admin01-…e3e3',
  repeat('f', 64), 'org_ER', '[{"adapter":"analytics_usage","status":"ok"},{"adapter":"analytics_cost","status":"ok"}]') AS conn \gset
SELECT public.connector_ingest('org_er', :'conn', jsonb_build_object(
    'manifest', jsonb_build_object('sha256', repeat('9', 64), 'period_start', '2026-11-01', 'period_end', '2026-11-30'),
    'family', 'anthropic_console', 'runs', '[]'::jsonb, 'usage', '[]'::jsonb, 'costs', jsonb_build_array(
      pg_temp.cost('2026-11-10', 'apikey_K1', '4.00'), pg_temp.cost('2026-11-10', 'apikey_K2', '1.50')))) IS NOT NULL AS loaded \gset
SELECT public.application_create('org_er', 'App A') AS app_a \gset
SELECT public.pilot_ingest('org_er', jsonb_build_object(
  'manifest', jsonb_build_object('source_kind', 'generic_invoice_csv', 'schema_version', 'generic_invoice.v1', 'file_name', 'er.csv',
    'sha256', repeat('a', 64), 'byte_size', 100, 'row_count', 1),
  'invoices', jsonb_build_array(jsonb_build_object('invoice_issuer', 'Anthropic', 'account_external_id', 'org_ER', 'invoice_number', 'ER-11',
    'issued_on', '2026-11-30', 'billing_period_start', '2026-11-01', 'billing_period_end', '2026-11-30', 'currency', 'USD', 'total', '10.00',
    'lines', jsonb_build_array(jsonb_build_object('line_number', 1, 'description', 'API usage', 'charge_category', 'Usage',
      'charge_type', 'usage', 'charge_frequency', 'usage_based', 'billed_cost', '10.00', 'owner_email', 'pat@rs.test')))))) ->> 'status' AS inv \gset
SELECT id AS inv_id FROM public.invoice WHERE org_id = 'org_er' AND invoice_number = 'ER-11' \gset
SELECT public.reconcile_propose('org_er', :'inv_id') ->> 'status' AS proposed \gset
SELECT public.reconcile_close('org_er', :'inv_id', 'pat@rs.test') ->> 'status' AS closed \gset
RESET ROLE;

SELECT id AS k1 FROM public.principal WHERE org_id = 'org_er' AND external_subject = 'apikey_K1' \gset
SELECT party_id AS anth FROM public.principal WHERE org_id = 'org_er' AND id = :'k1' \gset
INSERT INTO public.principal (org_id, id, person_id, party_id, external_subject, kind, evidence, confidence)
VALUES ('org_er', 'e5e5e5e5-0000-0000-0000-000000000001', 'e4e4e4e4-0000-0000-0000-000000000001', :'anth', 'pat@rs.test', 'user', 'email', 'high');
INSERT INTO public.principal_binding (org_id, subject_type, subject_id, target_type, target_id, mode, state, valid_days, attested_by, attested_on)
VALUES ('org_er', 'principal', :'k1', 'application', :'app_a', 'exclusive', 'active', daterange('2026-11-01', '2026-12-01'), 'e3e3e3e3-0000-0000-0000-000000000001', '2026-11-01'),
       ('org_er', 'principal', :'k1', 'person', 'e4e4e4e4-0000-0000-0000-000000000001', 'exclusive', 'active', daterange('2026-11-01', '2026-12-01'), 'e3e3e3e3-0000-0000-0000-000000000001', '2026-11-01');
SELECT public.alloc_run_begin('org_er', '2026-11-01', '2026-11-30', ARRAY['application', 'person'], 'alloc-v1.0') AS run \gset
SELECT public.prepare_scope_day_coverage('org_er', :'run', '2026-11-01', '2026-11-30', 'application') IS NULL AS x1 \gset
SELECT public.prepare_scope_day_coverage('org_er', :'run', '2026-11-01', '2026-11-30', 'person') IS NULL AS x2 \gset
SELECT public.alloc_rows_insert('org_er', :'run', (
  SELECT jsonb_agg(jsonb_build_object('cell_key', e.cell_key, 'dimension', e.dimension,
    'target_type', CASE WHEN e.target_id IS NULL THEN 'unattributed' ELSE e.dimension END, 'target_id', e.target_id,
    'method', CASE WHEN e.target_id IS NULL THEN 'unattributed' ELSE 'direct_1to1' END, 'binding_id', e.binding_id,
    'amount', e.cost_usage, 'unrounded_amount', e.cost_usage, 'confidence', CASE WHEN e.target_id IS NULL THEN 'low' ELSE 'high' END,
    'reason', CASE WHEN e.target_id IS NULL THEN 'no eligible binding' END))
  FROM public.alloc_cell_eligibility('org_er', :'run') e)) IS NOT NULL AS rows_in \gset
SELECT public.alloc_run_commit('org_er', :'run') AS epoch \gset
SET LOCAL ROLE authenticated;
SELECT public.finops_snapshot_create('org_er', '2026-11-01', '2026-11-30') AS snap \gset
CREATE TEMP TABLE before_view ON COMMIT DROP AS SELECT public.finops_snapshot('org_er', :'snap') AS v;
RESET ROLE;
CREATE TEMP TABLE before_alloc ON COMMIT DROP AS
  SELECT alloc_run_id, dimension, sum(amount) AS amount, count(*) AS n FROM public.allocation WHERE org_id = 'org_er' GROUP BY 1, 2;

-- ---------------------------------------------------------------------------
-- 1. Who may ask, who may erase
-- ---------------------------------------------------------------------------
SET LOCAL ROLE authenticated;
SELECT ok(public.erasure_authorize('org_er', 'e4e4e4e4-0000-0000-0000-000000000001'), 'an owner may ask for an erasure');
SELECT set_config('request.jwt.claims', json_build_object('sub', 'e3e3e3e3-0000-0000-0000-000000000002', 'role', 'authenticated')::text, true);
SELECT throws_ok($$SELECT public.erasure_authorize('org_er', 'e4e4e4e4-0000-0000-0000-000000000001')$$, '42501', NULL, 'an admin may not');
SELECT throws_ok($$SELECT public.person_erase('org_er', 'e4e4e4e4-0000-0000-0000-000000000001', gen_random_uuid(), ARRAY[repeat('1', 64)], now())$$,
  '42501', NULL, 'no signed-in user can run the erasure itself');
SELECT throws_ok($$SELECT * FROM public.erasure_identifiers('org_er')$$, '42501', NULL, 'or read the identifier index');
RESET ROLE;

-- ---------------------------------------------------------------------------
-- 2. What gets hashed
-- ---------------------------------------------------------------------------
SELECT set_config('request.jwt.claims', '{"role": "service_role"}', true);
SET LOCAL ROLE service_role;
SELECT is((SELECT array_agg(identifier ORDER BY identifier) FROM public.erasure_identifiers('org_er', 'e4e4e4e4-0000-0000-0000-000000000001')),
  ARRAY['email:pat@rs.test'], 'the identifiers to hash: email, and the user principal by email (deduplicated)');

-- ---------------------------------------------------------------------------
-- 3. The self-check refuses an incomplete erasure
-- ---------------------------------------------------------------------------
RESET ROLE;
UPDATE public.application SET name = 'Owned by pat@rs.test' WHERE org_id = 'org_er' AND id = :'app_a';
SELECT set_config('request.jwt.claims', '{"role": "service_role"}', true);
SET LOCAL ROLE service_role;
SELECT throws_like($$SELECT public.person_erase('org_er', 'e4e4e4e4-0000-0000-0000-000000000001', gen_random_uuid(), ARRAY[repeat('1', 64)], now())$$,
  'erasure incomplete: identifiers remain in %application%', 'an identifier left in a free-text field stops the erasure');
SELECT ok(EXISTS (SELECT 1 FROM public.person WHERE org_id = 'org_er' AND id = 'e4e4e4e4-0000-0000-0000-000000000001'), 'and nothing was erased');
RESET ROLE;
UPDATE public.application SET name = 'App A' WHERE org_id = 'org_er' AND id = :'app_a';

-- ---------------------------------------------------------------------------
-- 4. The erasure
-- ---------------------------------------------------------------------------
SELECT set_config('request.jwt.claims', '{"role": "service_role"}', true);
SET LOCAL ROLE service_role;
SELECT public.person_erase('org_er', 'e4e4e4e4-0000-0000-0000-000000000001', 'e6e6e6e6-0000-0000-0000-000000000001',
  ARRAY[repeat('a', 64), repeat('b', 64)], '2026-12-01T09:00:00Z', 'e3e3e3e3-0000-0000-0000-000000000001', 'DSAR-42') AS result \gset
RESET ROLE;
SELECT is(pg_temp.uuid_refs('e4e4e4e4-0000-0000-0000-000000000001'), '{}'::text[], 'no reference to the person remains in any table');
SELECT is((SELECT array_agg(table_name || '.' || column_name) FROM public.erasure_residue('org_er', ARRAY['pat@rs.test'], ARRAY['Pat Example'])
           WHERE table_name <> 'audit_events'), NULL, 'none of their identifiers remain in any table');
SELECT is((SELECT (external_subject, kind)::text FROM public.principal WHERE org_id = 'org_er' AND id = 'e5e5e5e5-0000-0000-0000-000000000001'),
  '(erased:e5e5e5e5-0000-0000-0000-000000000001,user)', 'their user principal keeps no subject');
SELECT ok((SELECT person_id = public.erased_person_bucket('org_er') FROM public.principal WHERE org_id = 'org_er' AND id = 'e5e5e5e5-0000-0000-0000-000000000001'),
  'and belongs to the erased_person bucket');
SELECT is((SELECT (email, display_name, kind)::text FROM public.person WHERE org_id = 'org_er' AND kind = 'erased_bucket'),
  '(,"Erased person",erased_bucket)', 'the bucket is a person with no identifier');
SELECT ok(EXISTS (SELECT 1 FROM public.person WHERE org_id = 'org_er' AND id = 'e4e4e4e4-0000-0000-0000-000000000002'), 'other people are untouched');
SELECT is((SELECT count(*) FROM public.person_directory WHERE org_id = 'org_er'), 1::bigint, 'people lists leave the bucket out');

-- Money
SELECT is((SELECT array_agg((a.alloc_run_id, a.dimension, a.amount, a.n)::text ORDER BY a.dimension) FROM (
             SELECT alloc_run_id, dimension, sum(amount) AS amount, count(*) AS n FROM public.allocation WHERE org_id = 'org_er' GROUP BY 1, 2) a),
  (SELECT array_agg((b.alloc_run_id, b.dimension, b.amount, b.n)::text ORDER BY b.dimension) FROM before_alloc b),
  'allocation totals are unchanged');
SELECT is((SELECT target_id FROM public.allocation WHERE org_id = 'org_er' AND dimension = 'person' AND target_type = 'person'),
  public.erased_person_bucket('org_er'), 'the person''s allocation now goes to the bucket');
SELECT is((SELECT target_id FROM public.principal_binding WHERE org_id = 'org_er' AND target_type = 'person'),
  public.erased_person_bucket('org_er'), 'and so does the binding');

-- Snapshot
SET LOCAL ROLE authenticated;
SELECT set_config('request.jwt.claims', json_build_object('sub', 'e3e3e3e3-0000-0000-0000-000000000001', 'role', 'authenticated')::text, true);
CREATE TEMP TABLE after_view ON COMMIT DROP AS SELECT public.finops_snapshot('org_er', :'snap') AS v;
RESET ROLE;
SELECT ok((SELECT a.v ->> 'core_hash' = b.v ->> 'core_hash' AND (a.v ->> 'core_hash_ok')::boolean FROM after_view a, before_view b),
  'the snapshot core and its hash are unchanged');
SELECT ok((SELECT (v ->> 'person_hash_ok')::boolean AND (v ->> 'persons_total_ok')::boolean AND v #>> '{people,0,label}' = 'Erased person'
                  AND (v ->> 'erasures')::int = 1 AND v -> 'variance_owners' ->> :'inv_id' = 'Erased person' FROM after_view),
  'its person detail adds up under a new hash, reads "Erased person", and so does the variance owner');

-- Records
SELECT is((SELECT array_agg(subject_hmac ORDER BY subject_hmac) FROM public.erasure_suppressed('org_er', ARRAY[repeat('A', 64), repeat('c', 64)])),
  ARRAY[repeat('a', 64)], 'the keyed hashes are kept for suppression');
SELECT ok((SELECT controller_ref = 'DSAR-42' AND (counts ->> 'principals')::int = 1 AND (counts ->> 'allocations')::int = 1
                  AND position('pat' IN counts::text) = 0 FROM public.erasure_request WHERE org_id = 'org_er'),
  'the request is recorded with counts and no identifier');
SELECT set_config('request.jwt.claims', '{"role": "service_role"}', true);
SET LOCAL ROLE service_role;
SELECT throws_ok($$SELECT public.person_erase('org_er', 'e4e4e4e4-0000-0000-0000-000000000001', gen_random_uuid(), ARRAY[repeat('1', 64)], now())$$,
  'P0002', NULL, 'an erased person cannot be found again');
RESET ROLE;

SELECT * FROM finish();
ROLLBACK;
