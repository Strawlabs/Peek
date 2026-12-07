-- Early spend view: provisional usage (cost API) and estimated seats before the
-- invoice; invoice-backed figures, variance and history after it. Estimates
-- never become charges, and API cost is never added to invoice charges.
BEGIN;
CREATE EXTENSION IF NOT EXISTS pgtap WITH SCHEMA extensions;

SELECT plan(51);

INSERT INTO auth.users (id, email, raw_user_meta_data) VALUES
  ('d4d4d4d4-0000-0000-0000-000000000001', 'owner@sv.test',    '{}'),
  ('d4d4d4d4-0000-0000-0000-000000000002', 'analyst@sv.test',  '{}'),
  ('d4d4d4d4-0000-0000-0000-000000000003', 'viewer@sv.test',   '{}'),
  ('e5e5e5e5-0000-0000-0000-000000000001', 'outsider@sv.test', '{}');
INSERT INTO public.organizations (id, name) VALUES ('org_sv', 'SV Org'), ('org_sv2', 'SV Org 2'), ('org_out', 'Other');
INSERT INTO public.org_members (org_id, user_id, role) VALUES
  ('org_sv',  'd4d4d4d4-0000-0000-0000-000000000001', 'owner'),
  ('org_sv',  'd4d4d4d4-0000-0000-0000-000000000002', 'analyst'),
  ('org_sv',  'd4d4d4d4-0000-0000-0000-000000000003', 'viewer'),
  ('org_sv2', 'd4d4d4d4-0000-0000-0000-000000000001', 'owner'),
  ('org_out', 'e5e5e5e5-0000-0000-0000-000000000001', 'owner');

CREATE SCHEMA test_helpers;
GRANT USAGE ON SCHEMA test_helpers TO authenticated;
CREATE FUNCTION test_helpers.login(uid text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  PERFORM set_config('request.jwt.claims', json_build_object('sub', uid, 'role', 'authenticated')::text, true);
END $$;
CREATE FUNCTION test_helpers.manifest(kind text, label text) RETURNS jsonb LANGUAGE sql AS $$
  SELECT jsonb_build_object('source_kind', kind, 'schema_version', kind || '.v1', 'file_name', label || '.csv',
                            'sha256', encode(extensions.digest(label, 'sha256'), 'hex'), 'byte_size', 100, 'row_count', 1);
$$;
CREATE FUNCTION test_helpers.cost(d text, key text, amount text) RETURNS jsonb LANGUAGE sql AS $$
  SELECT jsonb_build_object('usage_date', d, 'model', 'claude-sonnet', 'product', 'messages_api', 'workspace_id', null,
    'api_key_id', key, 'service_tier', 'standard', 'cost_type', 'tokens', 'amount', amount, 'list_amount', CASE WHEN amount LIKE '-%' THEN NULL ELSE amount END,
    'currency', 'USD', 'partial', false, 'mapping_version', 3, 'dedupe_key', d || '|' || coalesce(key, '') || '|tokens');
$$;
CREATE FUNCTION test_helpers.batch(sha text, family text, costs jsonb, summaries jsonb) RETURNS jsonb LANGUAGE sql AS $$
  SELECT jsonb_build_object('family', family,
    'manifest', jsonb_build_object('sha256', sha, 'file_name', 'Anthropic API', 'period_start', '2026-10-01',
                                   'period_end', '2026-10-31', 'row_count', 1),
    'usage', '[]'::jsonb, 'costs', costs, 'attribution', '[]'::jsonb, 'summaries', summaries,
    'complete_through', '2026-11-02T09:00:00Z');
$$;
-- Lines of a snapshot as "class/category/source/amount", in line order.
CREATE FUNCTION test_helpers.lines(snap uuid) RETURNS text LANGUAGE sql AS $$
  SELECT string_agg(evidence_class || '/' || category || '/' || source || '/' || coalesce(amount::numeric(20,2)::text, '-'), ', ' ORDER BY line_no)
  FROM public.spend_view_line WHERE snapshot_id = snap;
$$;
GRANT EXECUTE ON ALL FUNCTIONS IN SCHEMA test_helpers TO authenticated;

SET LOCAL ROLE authenticated;
SELECT test_helpers.login('d4d4d4d4-0000-0000-0000-000000000001');

-- ---------------------------------------------------------------------------
-- 1. Day one: seats and API cost, no invoice
-- ---------------------------------------------------------------------------
SELECT is(public.pilot_ingest('org_sv', jsonb_build_object(
  'manifest', test_helpers.manifest('seat_inventory_csv', 'sv-seats'),
  'seats', $j$[
    {"vendor":"Anthropic","tool":"claude_app","plan_name":"Enterprise","email":"alice@sv.test","team":"Engineering","effective_from":"2026-10-01"},
    {"vendor":"Anthropic","tool":"claude_app","plan_name":"Enterprise","email":"bob@sv.test","team":"Sales","effective_from":"2026-10-01"}]$j$::jsonb))
  ->> 'seats', '2', 'the seat inventory loads before any invoice');
SELECT ok((SELECT billing_currency IS NULL FROM public.billing_account WHERE org_id = 'org_sv'),
          'the account a seat file creates has no currency until an invoice sets it');
SELECT throws_ok($$SELECT public.pilot_ingest('org_sv', jsonb_build_object(
    'manifest', test_helpers.manifest('claude_team_spend_csv', 'sv-usage-early'),
    'consumption', '[{"vendor":"Anthropic","usage_date":"2026-10-03","tool":"claude_app","actor_email":"alice@sv.test","dedupe_key":"x"}]'::jsonb))$$,
  'P0001', 'load Anthropic invoices first: the invoice is the authority for money', 'usage files still need the invoice first');

SELECT set_config('test.console', public.connector_register('org_sv', 'anthropic', 'anthropic_console', 'SV Console', 'api_key',
  'sk-ant-admin01-…0001', repeat('a', 64), null, '[{"adapter":"analytics_usage","status":"ok"},{"adapter":"analytics_cost","status":"ok"}]')::text, true);
SELECT is(public.connector_ingest('org_sv', current_setting('test.console')::uuid, test_helpers.batch(repeat('1', 64), 'anthropic_console',
  jsonb_build_array(test_helpers.cost('2026-10-03', 'apikey_A', '600.000000'), test_helpers.cost('2026-10-04', 'apikey_A', '400.000000'),
                    test_helpers.cost('2026-10-05', 'apikey_B', '-5.000000')), '[]'::jsonb)) ->> 'status', 'loaded', 'API cost loads');

-- ---------------------------------------------------------------------------
-- 2. Roles
-- ---------------------------------------------------------------------------
SELECT test_helpers.login('d4d4d4d4-0000-0000-0000-000000000003');
SELECT throws_ok($$SELECT public.build_spend_view('org_sv', '2026-10-15')$$, '42501', NULL, 'a viewer cannot refresh the view');
SELECT test_helpers.login('e5e5e5e5-0000-0000-0000-000000000001');
SELECT throws_ok($$SELECT public.build_spend_view('org_sv', '2026-10-15')$$, '42501', NULL, 'an outsider cannot build another org''s view');
SELECT test_helpers.login('d4d4d4d4-0000-0000-0000-000000000002');
SELECT throws_ok($$SELECT public.build_spend_view('org_sv', '2026-10-15')$$, '42501', NULL, 'an analyst cannot refresh the view');
SELECT throws_ok($$SELECT public.seat_price_add('org_sv', 'Anthropic', 'claude_app', 'Enterprise', '', 30, 'USD', 'contract', 'order form', '2026-10-01')$$,
                 '42501', NULL, 'an analyst cannot set seat prices');

-- ---------------------------------------------------------------------------
-- 3. First build: provisional usage, unpriced seats
-- ---------------------------------------------------------------------------
SELECT test_helpers.login('d4d4d4d4-0000-0000-0000-000000000001');
SELECT set_config('test.s1', public.build_spend_view('org_sv', '2026-10-15')::text, true);
SELECT is((SELECT period_start::text || '..' || period_end::text FROM public.spend_view_snapshot WHERE id = current_setting('test.s1')::uuid),
          '2026-10-01..2026-10-31', 'any day selects its calendar month');
SELECT is(test_helpers.lines(current_setting('test.s1')::uuid),
          'estimated/seats/seat_inventory/-, provisional/usage/anthropic_cost_api/1000.00',
          'before the invoice: seats estimated (no price yet) and usage provisional from the cost API');
SELECT is((SELECT quantity FROM public.spend_view_line WHERE snapshot_id = current_setting('test.s1')::uuid AND category = 'seats'),
          2::numeric, 'the seat count comes from the seat inventory');
SELECT matches((SELECT note FROM public.spend_view_line WHERE snapshot_id = current_setting('test.s1')::uuid AND category = 'seats'),
               '^no seat price', 'an unpriced seat line says why it has no amount');
SELECT is((SELECT data_through::text || ' ' || (source_ref ->> 'days') || ' ' || (source_ref ->> 'list_amount')
           FROM public.spend_view_line WHERE snapshot_id = current_setting('test.s1')::uuid AND category = 'usage'),
          '2026-10-04 2 1000.000000', 'provisional usage carries data-through date, days and list amount');
SELECT is((SELECT as_of FROM public.spend_view_line WHERE snapshot_id = current_setting('test.s1')::uuid AND category = 'usage'),
          '2026-11-02T09:00:00Z'::timestamptz, 'its as-of time is the connector''s complete-through time');
SELECT is((SELECT notes -> 0 ->> 'amount' FROM public.spend_view_snapshot WHERE id = current_setting('test.s1')::uuid),
          '-5.000000', 'a negative reported amount is noted, not counted');
SELECT is((SELECT totals FROM public.spend_view_snapshot WHERE id = current_setting('test.s1')::uuid),
          '{"estimated": {"amounts": {}, "unpriced_lines": 1}, "provisional": {"amounts": {"USD": 1000.000000}, "unpriced_lines": 0}}'::jsonb,
          'totals are kept per evidence class, never mixed');
SELECT is((SELECT count(*) FROM public.charge WHERE org_id = 'org_sv'), 0::bigint, 'nothing in the view creates a charge');

-- Viewer reads; outsider sees nothing.
SELECT test_helpers.login('d4d4d4d4-0000-0000-0000-000000000003');
SELECT is((SELECT count(*) FROM public.spend_view_line WHERE snapshot_id = current_setting('test.s1')::uuid), 2::bigint, 'a viewer can read the view');
SELECT test_helpers.login('e5e5e5e5-0000-0000-0000-000000000001');
SELECT is((SELECT count(*) FROM public.spend_view_snapshot WHERE org_id = 'org_sv'), 0::bigint, 'an outsider cannot');
SELECT is((SELECT count(*) FROM public.seat_price WHERE org_id = 'org_sv'), 0::bigint, '... nor the price book');

-- ---------------------------------------------------------------------------
-- 4. Price book: contract price, new snapshot, history kept
-- ---------------------------------------------------------------------------
SELECT test_helpers.login('d4d4d4d4-0000-0000-0000-000000000001');
SELECT set_config('test.price', public.seat_price_add('org_sv', 'Anthropic', 'claude_app', 'Enterprise', '', 30, 'usd', 'contract',
  'Order form 2026-09, section 3', '2026-10-01')::text, true);
SELECT throws_ok($$UPDATE public.seat_price SET unit_price = 1$$, '42501', NULL, 'seat prices cannot be updated directly');
SELECT throws_ok($$SELECT public.seat_price_add('org_sv', 'Anthropic', 'claude_app', '', '', 30, 'USD', 'contract', '  ', '2026-10-01')$$,
                 '23514', NULL, 'a price needs a source note');
SELECT throws_ok($$SELECT public.seat_price_add('org_sv', 'Anthropic', 'claude_app', '', '', 30, 'USD', 'guess', 'x', '2026-10-01')$$,
                 '23514', NULL, 'a price basis is contract or published list only');

SELECT set_config('test.s2', public.build_spend_view('org_sv', '2026-10-01')::text, true);
SELECT is(test_helpers.lines(current_setting('test.s2')::uuid),
          'estimated/seats/seat_inventory/60.00, provisional/usage/anthropic_cost_api/1000.00',
          'seats are estimated at count x contract price');
SELECT is((SELECT price_basis || ' ' || unit_price::numeric(10,2) || ' ' || currency FROM public.spend_view_line
           WHERE snapshot_id = current_setting('test.s2')::uuid AND category = 'seats'),
          'contract 30.00 USD', 'the price basis and price are recorded');
SELECT is((SELECT supersedes_id FROM public.spend_view_snapshot WHERE id = current_setting('test.s2')::uuid),
          current_setting('test.s1')::uuid, 'the new snapshot points at the one it supersedes');
SELECT is(test_helpers.lines(current_setting('test.s1')::uuid),
          'estimated/seats/seat_inventory/-, provisional/usage/anthropic_cost_api/1000.00', 'the earlier snapshot is unchanged');
SELECT is(public.build_spend_view('org_sv', '2026-10-20'), current_setting('test.s2')::uuid,
          'refreshing with nothing changed returns the same snapshot');
SELECT throws_ok($$UPDATE public.spend_view_line SET amount = 1$$, '42501', NULL, 'snapshot lines cannot be changed');
SELECT throws_ok($$DELETE FROM public.spend_view_snapshot$$, '42501', NULL, 'snapshots cannot be deleted');

-- ---------------------------------------------------------------------------
-- 5. The invoice arrives: reconciled, then replaces the early figures
-- ---------------------------------------------------------------------------
SELECT is(public.pilot_ingest('org_sv', jsonb_build_object(
  'manifest', test_helpers.manifest('generic_invoice_csv', 'sv-inv-oct'),
  'invoices', $j$[{"invoice_issuer":"Anthropic","account_external_id":"sv-acct","invoice_number":"SV-1","issued_on":"2026-11-03",
    "billing_period_start":"2026-10-01","billing_period_end":"2026-10-31","currency":"USD","total":"1120.00","lines":[
     {"line_number":1,"description":"Seats","charge_category":"Purchase","charge_frequency":"recurring","price_type":"seat_fee",
      "tool":"claude_app","plan_name":"Enterprise","pricing_quantity":"2","pricing_unit":"seat_month","unit_price":"30.00","billed_cost":"60.00"},
     {"line_number":2,"description":"API usage","charge_category":"Usage","charge_frequency":"usage_based","price_type":"usage_rate",
      "tool":"api","pricing_quantity":"1010","pricing_unit":"usd_metered","unit_price":"1","billed_cost":"1010.00"},
     {"line_number":3,"description":"Tax","charge_category":"Tax","charge_frequency":"one_time","billed_cost":"50.00"}]}]$j$::jsonb))
  ->> 'status', 'loaded', 'the invoice loads');
SET CONSTRAINTS ALL IMMEDIATE;   -- fire the deferred reconciliation as a commit would
SET CONSTRAINTS ALL DEFERRED;
SELECT is((SELECT count(*) || ' ' || max(billing_currency) || ' ' || max(external_id) FROM public.billing_account WHERE org_id = 'org_sv'),
          '1 USD sv-acct', 'the invoice adopts the seat file''s account and sets its currency');
SELECT is((SELECT string_agg(category || ':' || coalesce(early_class, '-') || ':' || coalesce(early_amount::numeric(20,2)::text, '-') || '>'
                  || coalesce(billed_amount::numeric(20,2)::text, '-') || ':' || coalesce(variance::numeric(20,2)::text, '-'), ', ' ORDER BY category)
           FROM public.spend_view_reconciliation WHERE org_id = 'org_sv'),
          'seats:estimated:60.00>60.00:0.00, tax:-:->50.00:-, usage:provisional:1000.00>1010.00:10.00',
          'the invoice is reconciled against the last early view: variance per category');
SELECT is((SELECT early_snapshot_id FROM public.spend_view_reconciliation WHERE org_id = 'org_sv' AND category = 'usage'),
          current_setting('test.s2')::uuid, 'against the latest snapshot that showed early figures');
SELECT is((SELECT variance_pct FROM public.spend_view_reconciliation WHERE org_id = 'org_sv' AND category = 'usage'),
          1.0000::numeric, 'and the variance as a percentage of the early figure');

SELECT set_config('test.s3', public.build_spend_view('org_sv', '2026-10-01')::text, true);
SELECT is(test_helpers.lines(current_setting('test.s3')::uuid),
          'billed/seats/invoice/60.00, billed/tax/invoice/50.00, billed/usage/invoice/1010.00',
          'after the invoice the vendor shows billed charges only: no provisional or estimated lines');
SELECT is((SELECT totals -> 'billed' -> 'amounts' ->> 'USD' FROM public.spend_view_snapshot WHERE id = current_setting('test.s3')::uuid),
          '1120.000000', 'billed total equals the invoice total; API cost is not added');
SELECT is((SELECT count(*) FROM public.spend_view_reconciliation WHERE org_id = 'org_sv'), 3::bigint,
          'refreshing does not reconcile twice');
SELECT is((SELECT sum(effective_cost) FROM public.charge WHERE org_id = 'org_sv'), 1120.00::numeric, 'charges are the invoice''s, nothing more');
SELECT is(test_helpers.lines(current_setting('test.s2')::uuid),
          'estimated/seats/seat_inventory/60.00, provisional/usage/anthropic_cost_api/1000.00', 'the early snapshot is still there');

-- A correcting invoice later: new reconciliation rows, old ones kept.
SELECT is(public.pilot_ingest('org_sv', jsonb_build_object(
  'manifest', test_helpers.manifest('generic_invoice_csv', 'sv-inv-oct-credit'),
  'invoices', $j$[{"invoice_issuer":"Anthropic","account_external_id":"sv-acct","invoice_number":"SV-1C","issued_on":"2026-11-20",
    "billing_period_start":"2026-10-01","billing_period_end":"2026-10-31","currency":"USD","total":"-10.00","lines":[
     {"line_number":1,"description":"Usage credit","charge_category":"Credit","charge_frequency":"one_time","billed_cost":"-10.00"}]}]$j$::jsonb))
  ->> 'status', 'loaded', 'a credit note for the month loads');
SET CONSTRAINTS ALL IMMEDIATE;
SET CONSTRAINTS ALL DEFERRED;
SELECT is((SELECT count(DISTINCT billed_hash) || ' ' || count(*) FROM public.spend_view_reconciliation WHERE org_id = 'org_sv'),
          '2 7', 'it adds a second reconciliation (4 rows, with credits) and keeps the first (3 rows)');
SELECT is((SELECT billed_amount FROM public.spend_view_reconciliation WHERE org_id = 'org_sv' AND category = 'credits_adjustments'),
          -10.000000::numeric, 'the credit shows as billed with no early figure');

-- ---------------------------------------------------------------------------
-- 6. The guard: billed and early lines for one vendor never share a snapshot
-- ---------------------------------------------------------------------------
RESET ROLE;
SELECT throws_ok($$
  INSERT INTO public.spend_view_line (org_id, snapshot_id, line_no, evidence_class, category, vendor_party_id, vendor_name, amount, currency, source)
  SELECT 'org_sv', current_setting('test.s3')::uuid, 99, 'provisional', 'usage', vendor_party_id, vendor_name, 1, 'USD', 'anthropic_cost_api'
  FROM public.spend_view_line WHERE snapshot_id = current_setting('test.s3')::uuid LIMIT 1;
  SET CONSTRAINTS spend_view_line_exclusive IMMEDIATE$$,
  '23514', NULL, 'a provisional line cannot join a vendor''s billed lines');
SET CONSTRAINTS ALL DEFERRED;
SET LOCAL ROLE authenticated;

-- ---------------------------------------------------------------------------
-- 7. Claude Enterprise seat count from the Analytics API (no seat file)
-- ---------------------------------------------------------------------------
SELECT test_helpers.login('d4d4d4d4-0000-0000-0000-000000000001');
SELECT set_config('test.ent', public.connector_register('org_sv2', 'anthropic', 'claude_enterprise', 'SV2 Enterprise', 'api_key',
  'sk-ant-api01-…0002', repeat('b', 64), null, '[{"adapter":"analytics_usage","status":"ok"}]')::text, true);
SELECT is(public.connector_ingest('org_sv2', current_setting('test.ent')::uuid, test_helpers.batch(repeat('2', 64), 'claude_enterprise',
  jsonb_build_array(test_helpers.cost('2026-10-03', null, '2.750000')),
  jsonb_build_array(jsonb_build_object('summary_date', '2026-10-30', 'metrics', '{"assigned_seat_count": 4}'::jsonb),
                    jsonb_build_object('summary_date', '2026-10-31', 'metrics', '{"assigned_seat_count": 5}'::jsonb)))) ->> 'status',
  'loaded', 'Enterprise sync with seat summaries loads');
SELECT set_config('test.e1', public.build_spend_view('org_sv2', '2026-10-01')::text, true);
SELECT is(test_helpers.lines(current_setting('test.e1')::uuid),
          'estimated/seats/anthropic_enterprise_seats/-, provisional/usage/anthropic_cost_api/2.75',
          'with no seat file, the seat count comes from Enterprise analytics');
SELECT is((SELECT quantity || ' ' || (source_ref ->> 'count_basis') FROM public.spend_view_line
           WHERE snapshot_id = current_setting('test.e1')::uuid AND category = 'seats'),
          '5 assigned seats on 2026-10-31', 'the latest day''s assigned seats, with its basis');
SELECT ok(public.seat_price_add('org_sv2', 'Anthropic', 'claude_app', '', '', 40, 'USD', 'published_list',
  'Published list price page, read 2026-12-07', '2026-01-01') IS NOT NULL, 'a published list price for any plan is added');
SELECT set_config('test.e2', public.build_spend_view('org_sv2', '2026-10-01')::text, true);
SELECT is((SELECT amount::numeric(20,2) || ' ' || price_basis FROM public.spend_view_line
           WHERE snapshot_id = current_setting('test.e2')::uuid AND category = 'seats'),
          '200.00 published_list', 'seats are estimated at 5 x the list price');
SELECT lives_ok(format($$SELECT public.seat_price_retire('org_sv2', %L)$$,
  (SELECT id FROM public.seat_price WHERE org_id = 'org_sv2')), 'a price can be retired');
SELECT is((SELECT amount FROM public.spend_view_line
           WHERE snapshot_id = public.build_spend_view('org_sv2', '2026-10-01') AND category = 'seats'),
          NULL::numeric, 'a retired price no longer applies');

SELECT * FROM finish();
ROLLBACK;
