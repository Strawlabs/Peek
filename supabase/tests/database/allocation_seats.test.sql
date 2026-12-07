-- Phase 1 W3.4: seat charges → people in the allocation run (the S3 method,
-- assign-v0.2). See 20270104000000_allocation_seats.sql. Which charges a run
-- takes, the snapshot, the usage basis (the same as S3's), the row rules,
-- conservation and completeness, the summary, and charges that change
-- during a run. The engine's split itself: src/test/allocation/engine.test.ts.
BEGIN ISOLATION LEVEL REPEATABLE READ;
CREATE EXTENSION IF NOT EXISTS pgtap WITH SCHEMA extensions;

SELECT plan(32);

-- ---------------------------------------------------------------------------
-- Fixture: an October invoice from Anthropic with
--   1 seats  $100, no owner      → split by usage
--   2 seats   $50, owner alice   → alice
--   3 seats   $30, team Platform → Unattributed
--   4 seats   $40, owner ghost   → Unattributed (not a known person)
--   5 seat credit −$10           → not allocated (W3.5)
--   6 API usage $5               → not a seat charge
-- Seats for alice and bob; Oct 3 actor pull: alice 600, bob 200, an
-- unmatched contractor 200 tokens.
-- ---------------------------------------------------------------------------
INSERT INTO auth.users (id, email, raw_user_meta_data) VALUES ('c6c6c6c6-0000-0000-0000-000000000001', 'owner@as.test', '{}');
INSERT INTO public.organizations (id, name) VALUES ('org_as', 'Seat Allocation Org');
INSERT INTO public.org_members (org_id, user_id, role) VALUES ('org_as', 'c6c6c6c6-0000-0000-0000-000000000001', 'owner');

CREATE FUNCTION pg_temp.manifest(kind text, label text) RETURNS jsonb LANGUAGE sql AS $$
  SELECT jsonb_build_object('source_kind', kind, 'schema_version', kind || '.v1', 'file_name', label || '.csv',
                            'sha256', encode(extensions.digest(label, 'sha256'), 'hex'), 'byte_size', 100, 'row_count', 1);
$$;
CREATE FUNCTION pg_temp.attr_row(d text, email text, input int) RETURNS jsonb LANGUAGE sql AS $$
  SELECT jsonb_build_object('usage_date', d, 'tool', 'claude_app', 'product', 'chat', 'model', 'claude-sonnet',
    'actor_email', email, 'actor_subject', email, 'actor_kind', 'user', 'input_tokens', input, 'output_tokens', 0,
    'mapping_version', 3, 'attrs', '{"actor_type":"user_actor"}'::jsonb, 'dedupe_key', d || '|' || email || '|claude-sonnet|chat||');
$$;
CREATE FUNCTION pg_temp.line(n int, descr text, cat text, price text, cost text, extra jsonb DEFAULT '{}') RETURNS jsonb LANGUAGE sql AS $$
  SELECT jsonb_build_object('line_number', n, 'description', descr, 'charge_category', cat, 'charge_frequency', 'recurring',
    'price_type', price, 'tool', 'claude_app', 'plan_name', 'Enterprise', 'publisher', 'Anthropic', 'pricing_unit', 'seat_month',
    'unit_price', cost, 'billed_cost', cost) || extra;
$$;

SELECT set_config('request.jwt.claims', json_build_object('sub', 'c6c6c6c6-0000-0000-0000-000000000001', 'role', 'authenticated')::text, true);
SET LOCAL ROLE authenticated;
SELECT public.pilot_ingest('org_as', jsonb_build_object('manifest', pg_temp.manifest('generic_invoice_csv', 'as-inv'),
  'invoices', jsonb_build_array(jsonb_build_object('invoice_issuer', 'Anthropic', 'invoice_number', 'INV-AS-1', 'issued_on', '2026-11-01',
    'billing_period_start', '2026-10-01', 'billing_period_end', '2026-10-31', 'currency', 'USD', 'total', '215.00', 'lines', jsonb_build_array(
      pg_temp.line(1, 'Seats', 'Purchase', 'seat_fee', '100.00'),
      pg_temp.line(2, 'Seat alice', 'Purchase', 'seat_fee', '50.00', '{"owner_email":"Alice@as.test"}'),
      pg_temp.line(3, 'Seats Platform', 'Purchase', 'seat_fee', '30.00', '{"owner_team":"Platform"}'),
      pg_temp.line(4, 'Seat ghost', 'Purchase', 'seat_fee', '40.00', '{"owner_email":"ghost@as.test"}'),
      pg_temp.line(5, 'Seat credit', 'Credit', 'seat_fee', '-10.00', '{"unit_price":null}'),
      pg_temp.line(6, 'API usage', 'Usage', 'usage_rate', '5.00')))))) ->> 'status' AS inv \gset
SELECT public.pilot_ingest('org_as', jsonb_build_object('manifest', pg_temp.manifest('seat_inventory_csv', 'as-seats'),
  'seats', $j$[
    {"vendor":"Anthropic","tool":"claude_app","plan_name":"Enterprise","email":"alice@as.test","team":"Engineering","effective_from":"2026-09-01"},
    {"vendor":"Anthropic","tool":"claude_app","plan_name":"Enterprise","email":"bob@as.test","team":"Sales","effective_from":"2026-09-01"}]$j$::jsonb))
  ->> 'seats' AS seats \gset
SELECT public.connector_register('org_as', 'anthropic', 'claude_enterprise', 'AS Enterprise', 'api_key', 'sk-ant-api01-…0006',
  repeat('6', 64), null, '[{"adapter":"analytics_usage","status":"ok"}]') AS conn \gset
SELECT public.connector_ingest('org_as', :'conn', jsonb_build_object('family', 'claude_enterprise',
  'manifest', jsonb_build_object('sha256', repeat('7', 64), 'file_name', 'Anthropic API', 'period_start', '2026-10-01',
                                 'period_end', '2026-10-31', 'row_count', 1),
  'usage', '[]'::jsonb, 'costs', '[]'::jsonb, 'complete_through', '2026-12-06T09:00:00Z',
  'attribution', jsonb_build_array(pg_temp.attr_row('2026-10-03', 'alice@as.test', 600), pg_temp.attr_row('2026-10-03', 'bob@as.test', 200),
                                   pg_temp.attr_row('2026-10-03', 'contractor@other.test', 200)))) ->> 'status' AS synced \gset
-- The S3 path on the same data, for parity.
SELECT public.run_assignment_v0('org_as', '2026-10-01', '2026-10-31') AS s3_run \gset
RESET ROLE;

SELECT is(:'inv' || '/' || :'seats' || '/' || :'synced', 'loaded/2/loaded', 'the invoice, the seats and the actor pull load');
SELECT c.id AS ch1 FROM public.charge c WHERE c.org_id = 'org_as' AND c.line_number = 1 \gset
SELECT c.id AS ch2 FROM public.charge c WHERE c.org_id = 'org_as' AND c.line_number = 2 \gset
SELECT c.id AS ch3 FROM public.charge c WHERE c.org_id = 'org_as' AND c.line_number = 3 \gset
SELECT c.id AS ch4 FROM public.charge c WHERE c.org_id = 'org_as' AND c.line_number = 4 \gset
SELECT c.id AS ch5 FROM public.charge c WHERE c.org_id = 'org_as' AND c.line_number = 5 \gset
SELECT id AS alice FROM public.person WHERE org_id = 'org_as' AND email = 'alice@as.test' \gset
SELECT id AS bob FROM public.person WHERE org_id = 'org_as' AND email = 'bob@as.test' \gset

-- ---------------------------------------------------------------------------
-- 1. Which charges a run takes
-- ---------------------------------------------------------------------------
SELECT public.alloc_run_begin('org_as', '2026-10-01', '2026-10-31', ARRAY['application'], 'alloc-v1.0') AS run_app \gset
SELECT is((SELECT count(*)::int FROM public.alloc_seat_charge WHERE alloc_run_id = :'run_app'), 0,
  'a run that does not allocate people takes no seat charges');
SELECT is(public.alloc_run_commit('org_as', :'run_app'), 1::bigint, 'and commits');
SELECT is((SELECT summary ? 'seat_charges' FROM public.alloc_run WHERE id = :'run_app'), true, 'its summary still names the key');

SELECT public.alloc_run_begin('org_as', '2026-11-01', '2026-11-30', ARRAY['person'], 'alloc-v1.0') AS run_nov \gset
SELECT is((SELECT count(*)::int FROM public.alloc_seat_charge WHERE alloc_run_id = :'run_nov'), 0,
  'a run whose days miss the charge period takes none');
SELECT is(public.alloc_run_commit('org_as', :'run_nov'), 2::bigint, 'and commits');

SELECT public.alloc_run_begin('org_as', '2026-10-15', '2026-10-15', ARRAY['application', 'person'], 'alloc-v1.0') AS run \gset
SELECT is((SELECT array_agg(charge_id ORDER BY amount DESC)::text FROM public.alloc_seat_charge WHERE alloc_run_id = :'run'),
  format('{%s,%s,%s,%s}', :'ch1', :'ch2', :'ch4', :'ch3'),
  'a run whose days overlap the charge period takes the four seat fees: not the credit, not the usage line');
SELECT is((SELECT (charge_day, period_start, period_end, currency, amount, tool, charge_revision)::text
           FROM public.alloc_seat_charge WHERE alloc_run_id = :'run' AND charge_id = :'ch1'),
  '(2026-10-01,2026-10-01,2026-10-31,USD,100.000000,claude_app,1)', 'the snapshot keeps the charge''s period, amount, tool and revision');
SELECT is((SELECT (owner_person_id = :'alice'::uuid, owner_team, owner_unknown)::text FROM public.alloc_seat_charge
           WHERE alloc_run_id = :'run' AND charge_id = :'ch2'), '(t,,f)', 'an owner email is matched to the person');
SELECT is((SELECT (owner_person_id, owner_team, owner_unknown)::text FROM public.alloc_seat_charge
           WHERE alloc_run_id = :'run' AND charge_id = :'ch3'), '(,Platform,f)', 'a team is kept');
SELECT is((SELECT (owner_person_id, owner_team, owner_unknown)::text FROM public.alloc_seat_charge
           WHERE alloc_run_id = :'run' AND charge_id = :'ch4'), '(,,t)', 'an owner who is not a known person is marked');
SELECT throws_ok(format($$INSERT INTO public.alloc_seat_charge SELECT * FROM public.alloc_seat_charge WHERE alloc_run_id = %L LIMIT 1$$, :'run'),
  '42501', NULL, 'seat charges are snapshotted only by alloc_run_begin');

-- ---------------------------------------------------------------------------
-- 2. The usage basis: S3's, per person
-- ---------------------------------------------------------------------------
CREATE TEMP TABLE sb ON COMMIT DROP AS SELECT * FROM public.alloc_seat_basis('org_as', :'run');
SELECT is((SELECT count(*)::int FROM sb), 4, 'one row per seat charge');
SELECT ok((SELECT basis @> jsonb_build_array(jsonb_build_object('person_id', :'alice', 'unit', 'tokens', 'qty', '600'),
                                             jsonb_build_object('person_id', :'bob', 'unit', 'tokens', 'qty', '200'),
                                             jsonb_build_object('person_id', null, 'unit', 'tokens', 'qty', '200'))
                  AND jsonb_array_length(basis) = 3 FROM sb WHERE charge_id = :'ch1'),
  'the unowned charge''s basis is alice 600, bob 200, unmatched 200 tokens');
SELECT is((SELECT array_agg((p.email, a.basis_qty)::text ORDER BY p.email NULLS LAST)::text FROM public.cost_assignment a
           LEFT JOIN public.person p ON p.org_id = a.org_id AND p.id = a.person_id
           WHERE a.org_id = 'org_as' AND a.run_id = :'s3_run' AND a.charge_id = :'ch1'),
  '{"(alice@as.test,600)","(bob@as.test,200)","(,200)"}', 'which is exactly the basis S3 split the same charge by');

-- ---------------------------------------------------------------------------
-- 3. Row rules
-- ---------------------------------------------------------------------------
CREATE FUNCTION pg_temp.seat_row(ch uuid, target uuid, method text, amount text, qty text DEFAULT NULL, dim text DEFAULT 'person')
RETURNS jsonb LANGUAGE sql AS $$
  SELECT jsonb_build_object('source_kind', 'seat_charge', 'charge_id', ch, 'dimension', dim,
    'target_type', CASE WHEN target IS NULL THEN 'unattributed' ELSE 'person' END, 'target_id', target, 'method', method,
    'basis_qty', qty, 'basis_unit', CASE WHEN qty IS NOT NULL THEN 'tokens' END,
    'amount', amount, 'unrounded_amount', amount, 'confidence', 'low');
$$;
SELECT throws_ok(format($$SELECT public.alloc_rows_insert('org_as', %L, jsonb_build_array(pg_temp.seat_row(%L, %L, 'seat_usage_share', '50.00', '600')))$$,
  :'run', :'ch2', :'alice'), '23514', NULL, 'a charge whose line names its owner is not split by usage');
SELECT throws_ok(format($$SELECT public.alloc_rows_insert('org_as', %L, jsonb_build_array(pg_temp.seat_row(%L, NULL, 'unattributed', '50.00')))$$,
  :'run', :'ch2'), '23514', NULL, 'nor left Unattributed');
SELECT throws_ok(format($$SELECT public.alloc_rows_insert('org_as', %L, jsonb_build_array(pg_temp.seat_row(%L, %L, 'seat_owner', '50.00')))$$,
  :'run', :'ch2', :'bob'), '23514', NULL, 'it goes to its owner, not someone else');
SELECT throws_ok(format($$SELECT public.alloc_rows_insert('org_as', %L, jsonb_build_array(pg_temp.seat_row(%L, %L, 'seat_owner', '100.00')))$$,
  :'run', :'ch1', :'alice'), '23514', NULL, 'and an unowned charge has no owner row');
SELECT throws_ok(format($$SELECT public.alloc_rows_insert('org_as', %L, jsonb_build_array(pg_temp.seat_row(%L, %L, 'seat_usage_share', '30.00', '1')))$$,
  :'run', :'ch3', :'alice'), '23514', NULL, 'a team''s charge is not split by usage either');
SELECT throws_ok(format($$SELECT public.alloc_rows_insert('org_as', %L, jsonb_build_array(pg_temp.seat_row(%L, NULL, 'unattributed', '100.00', NULL, 'application')))$$,
  :'run', :'ch1'), '23514', NULL, 'seat charges are allocated to people only');
SELECT throws_ok(format($$SELECT public.alloc_rows_insert('org_as', %L, jsonb_build_array(pg_temp.seat_row(%L, NULL, 'unattributed', '10.00')))$$,
  :'run', :'ch5'), '23503', NULL, 'a charge the run did not take cannot be allocated');
SELECT throws_ok(format($$SELECT public.alloc_rows_insert('org_as', %L, jsonb_build_array(pg_temp.seat_row(%L, %L, 'seat_usage_share', '60.00')))$$,
  :'run', :'ch1', :'alice'), '23514', NULL, 'a usage share names its basis');

-- ---------------------------------------------------------------------------
-- 4. Rows, completeness, commit
-- ---------------------------------------------------------------------------
SELECT is(public.alloc_rows_insert('org_as', :'run', jsonb_build_array(
  pg_temp.seat_row(:'ch1', :'alice', 'seat_usage_share', '60.00', '600'), pg_temp.seat_row(:'ch1', :'bob', 'seat_usage_share', '20.00', '200'),
  pg_temp.seat_row(:'ch1', NULL, 'unattributed', '20.00', '200'), pg_temp.seat_row(:'ch2', :'alice', 'seat_owner', '50.00'),
  pg_temp.seat_row(:'ch3', NULL, 'unattributed', '30.00'))), 5, 'rows for three of the four charges go in');
SELECT is((SELECT (cell_day, currency, source_revision, calc_version, cell_key IS NULL)::text FROM public.allocation
           WHERE alloc_run_id = :'run' AND charge_id = :'ch2'), '(2026-10-01,USD,1,alloc-v1.0,t)',
  'derived columns come from the run and the snapshotted charge');
SELECT throws_ok(format($$SELECT public.alloc_run_commit('org_as', %L)$$, :'run'), '23514', NULL,
  'a run with a seat charge not allocated does not commit');
SELECT is(public.alloc_rows_insert('org_as', :'run', jsonb_build_array(pg_temp.seat_row(:'ch4', NULL, 'unattributed', '40.00'))), 1,
  'the fourth charge goes in');
SELECT is(public.alloc_run_commit('org_as', :'run'), 3::bigint, 'now the run commits');
SELECT is((SELECT summary -> 'seat_charges' FROM public.alloc_run WHERE id = :'run'),
  '{"amount": 220.000000, "charges": 4, "seat_owner": 50.000000, "unattributed": 90.000000, "seat_usage_share": 80.000000, "credits_not_allocated": 1}'::jsonb,
  'the summary: $50 to owners, $80 by usage, $90 Unattributed, one credit left for adjustments');

-- ---------------------------------------------------------------------------
-- 5. Access
-- ---------------------------------------------------------------------------
SELECT ok(has_function_privilege('peek_ingest_worker', 'public.alloc_seat_basis(text,uuid)', 'EXECUTE')
          AND NOT has_function_privilege('authenticated', 'public.alloc_seat_basis(text,uuid)', 'EXECUTE')
          AND NOT has_function_privilege('service_role', 'public.alloc_seat_basis(text,uuid)', 'EXECUTE')
          AND NOT has_function_privilege('peek_ingest_worker', 'public.alloc_seat_charges_in(text,date,date)', 'EXECUTE'),
  'only the worker reads the seat basis');
SELECT ok(has_table_privilege('authenticated', 'public.alloc_seat_charge', 'SELECT')
          AND NOT has_table_privilege('authenticated', 'public.alloc_seat_charge', 'INSERT')
          AND NOT has_table_privilege('peek_ingest_worker', 'public.alloc_seat_charge', 'SELECT'),
  'members read the snapshot; nobody writes it directly');

-- ---------------------------------------------------------------------------
-- 6. A charge that changes during the run
-- ---------------------------------------------------------------------------
SELECT public.alloc_run_begin('org_as', '2026-10-01', '2026-10-31', ARRAY['person'], 'alloc-v1.0') AS run4 \gset
SELECT public.alloc_rows_insert('org_as', :'run4', jsonb_build_array(
  pg_temp.seat_row(:'ch1', NULL, 'unattributed', '100.00', '1000'), pg_temp.seat_row(:'ch2', :'alice', 'seat_owner', '50.00'),
  pg_temp.seat_row(:'ch3', NULL, 'unattributed', '30.00'), pg_temp.seat_row(:'ch4', NULL, 'unattributed', '40.00'))) AS n4 \gset
UPDATE public.charge SET owner_team = 'Finance' WHERE org_id = 'org_as' AND id = :'ch3';
SELECT throws_ok(format($$SELECT public.alloc_run_commit('org_as', %L)$$, :'run4'), '40001', NULL,
  'a seat charge edited during the run makes the commit retryable');

SELECT * FROM finish();
ROLLBACK;
