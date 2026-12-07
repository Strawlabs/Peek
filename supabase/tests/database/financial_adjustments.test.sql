-- Phase 1 W3.5: financial adjustments and the invoice reconciler. See
-- 20270105000000_financial_adjustments.sql. The v3.1 §2.5 worked example end
-- to end (proposals, confirmation, the variance row, the gross and net
-- views), restatement, seat fees and refunds, caps and unapplied credit,
-- in_reported discounts, and who may do what.
BEGIN ISOLATION LEVEL REPEATABLE READ;
CREATE EXTENSION IF NOT EXISTS pgtap WITH SCHEMA extensions;

SELECT plan(76);

-- ---------------------------------------------------------------------------
-- Fixture (v3.1 §2.5). Anthropic Console org org_FA, 2026-11-10 usage at list
-- price: K1 $4,000 (Support), K2 $3,000 (Coding), K3 $1,500 (Sales), no key
-- $1,500 (Unattributed). Invoice INV-FA-1, November, total $10,823.40:
--   1 API usage            10,017.40  usage
--   2 Enterprise discount     −500.00  discount
--   3 Promotional credit      −300.00  credit
--   4 SLA credit               −50.00  credit
--   5 GST 18%                1,656.00  tax
-- The invoice's usage line is $17.40 above reported usage: the variance.
-- ---------------------------------------------------------------------------
INSERT INTO auth.users (id, email, raw_user_meta_data) VALUES
  ('fafafafa-0000-0000-0000-000000000001', 'owner@fa.test', '{}'),
  ('fafafafa-0000-0000-0000-000000000002', 'member@fa.test', '{}'),
  ('fafafafa-0000-0000-0000-000000000003', 'outsider@fa.test', '{}');
INSERT INTO public.organizations (id, name) VALUES ('org_fa', 'Finance Org');
INSERT INTO public.org_members (org_id, user_id, role) VALUES
  ('org_fa', 'fafafafa-0000-0000-0000-000000000001', 'owner'),
  ('org_fa', 'fafafafa-0000-0000-0000-000000000002', 'analyst');
INSERT INTO public.person (org_id, id, email, display_name) VALUES
  ('org_fa', 'fbfbfbfb-0000-0000-0000-000000000001', 'alice@fa.test', 'Alice');

CREATE FUNCTION pg_temp.cost(day text, k text, amount text) RETURNS jsonb LANGUAGE sql AS $$
  SELECT jsonb_build_object('usage_date', day, 'model', 'claude-test-model', 'product', 'messages_api', 'workspace_id', 'wrkspc_W',
    'api_key_id', k, 'service_tier', 'standard', 'cost_type', 'tokens', 'amount', amount, 'currency', 'USD',
    'mapping_version', 3, 'dedupe_key', day || coalesce(k, 'nokey'));
$$;
CREATE FUNCTION pg_temp.manifest(label text) RETURNS jsonb LANGUAGE sql AS $$
  SELECT jsonb_build_object('source_kind', 'generic_invoice_csv', 'schema_version', 'generic_invoice.v1', 'file_name', label || '.csv',
                            'sha256', encode(extensions.digest(label, 'sha256'), 'hex'), 'byte_size', 100, 'row_count', 1);
$$;
CREATE FUNCTION pg_temp.line(n int, descr text, cat text, ctype text, cost text, extra jsonb DEFAULT '{}') RETURNS jsonb LANGUAGE sql AS $$
  SELECT jsonb_build_object('line_number', n, 'description', descr, 'charge_category', cat, 'charge_type', ctype,
    'charge_frequency', CASE WHEN cat = 'Usage' THEN 'usage_based' ELSE 'one_time' END, 'billed_cost', cost) || extra;
$$;
CREATE FUNCTION pg_temp.invoice(label text, num text, acct text, pstart text, pend text, total text, lines jsonb) RETURNS text LANGUAGE sql AS $$
  SELECT public.pilot_ingest('org_fa', jsonb_build_object('manifest', pg_temp.manifest(label), 'invoices', jsonb_build_array(
    jsonb_build_object('invoice_issuer', 'Anthropic', 'account_external_id', acct, 'invoice_number', num, 'issued_on', pend,
      'billing_period_start', pstart, 'billing_period_end', pend, 'currency', 'USD', 'total', total, 'lines', lines)))) ->> 'status';
$$;

SELECT set_config('request.jwt.claims', json_build_object('sub', 'fafafafa-0000-0000-0000-000000000001', 'role', 'authenticated')::text, true);
SET LOCAL ROLE authenticated;
SELECT public.connector_register('org_fa', 'anthropic', 'anthropic_console', 'Console', 'api_key', 'sk-ant-admin01-…fafa',
  repeat('f', 64), 'org_FA', '[{"adapter":"analytics_usage","status":"ok"},{"adapter":"analytics_cost","status":"ok"}]') AS conn \gset
SELECT public.connector_ingest('org_fa', :'conn', jsonb_build_object(
    'manifest', jsonb_build_object('sha256', repeat('a', 64), 'period_start', '2026-11-01', 'period_end', '2026-11-30'),
    'family', 'anthropic_console', 'runs', '[]'::jsonb, 'usage', '[]'::jsonb, 'costs', jsonb_build_array(
      pg_temp.cost('2026-11-10', 'apikey_K1', '4000.00'), pg_temp.cost('2026-11-10', 'apikey_K2', '3000.00'),
      pg_temp.cost('2026-11-10', 'apikey_K3', '1500.00'), pg_temp.cost('2026-11-10', NULL, '1500.00')))) IS NOT NULL AS loaded \gset
SELECT public.application_create('org_fa', 'Support') AS app_support \gset
SELECT public.application_create('org_fa', 'Coding') AS app_coding \gset
SELECT public.application_create('org_fa', 'Sales') AS app_sales \gset
SELECT pg_temp.invoice('fa-inv-1', 'INV-FA-1', 'org_FA', '2026-11-01', '2026-11-30', '10823.40', jsonb_build_array(
  pg_temp.line(1, 'API usage', 'Usage', 'usage', '10017.40'),
  pg_temp.line(2, 'Enterprise discount 5%', 'Credit', 'discount', '-500.00'),
  pg_temp.line(3, 'Promotional credit', 'Credit', 'credit', '-300.00'),
  pg_temp.line(4, 'SLA credit', 'Credit', 'credit', '-50.00'),
  pg_temp.line(5, 'GST 18%', 'Tax', 'tax', '1656.00'))) AS inv1_status \gset
RESET ROLE;

-- The example assumes usage reported at list price (reported_basis = list).
SET CONSTRAINTS ALL IMMEDIATE;
ALTER TABLE public.cost_fact DISABLE TRIGGER cost_fact_guard;
UPDATE public.cost_fact SET reported_basis = 'list' WHERE org_id = 'org_fa';
ALTER TABLE public.cost_fact ENABLE TRIGGER cost_fact_guard;
SET CONSTRAINTS ALL DEFERRED;

SELECT id AS pa FROM public.provider_account WHERE org_id = 'org_fa' \gset
SELECT id AS inv1 FROM public.invoice WHERE org_id = 'org_fa' AND invoice_number = 'INV-FA-1' \gset
SELECT id AS ch_usage FROM public.charge WHERE org_id = 'org_fa' AND invoice_id = :'inv1' AND line_number = 1 \gset
SELECT id AS ch_disc FROM public.charge WHERE org_id = 'org_fa' AND invoice_id = :'inv1' AND line_number = 2 \gset
SELECT id AS ch_promo FROM public.charge WHERE org_id = 'org_fa' AND invoice_id = :'inv1' AND line_number = 3 \gset
SELECT id AS ch_sla FROM public.charge WHERE org_id = 'org_fa' AND invoice_id = :'inv1' AND line_number = 4 \gset
SELECT id AS ch_tax FROM public.charge WHERE org_id = 'org_fa' AND invoice_id = :'inv1' AND line_number = 5 \gset

-- Bindings and a committed application run: Support, Coding, Sales, Unattributed.
INSERT INTO public.principal_binding (org_id, subject_type, subject_id, target_type, target_id, mode, state, valid_days, attested_by, attested_on)
SELECT 'org_fa', 'principal', p.id, 'application', x.app, 'exclusive', 'active', daterange('2026-11-01', '2026-12-01'),
       'fafafafa-0000-0000-0000-000000000001', '2026-11-01'
FROM (VALUES ('apikey_K1', :'app_support'::uuid), ('apikey_K2', :'app_coding'::uuid), ('apikey_K3', :'app_sales'::uuid)) x(k, app)
JOIN public.principal p ON p.org_id = 'org_fa' AND p.external_subject = x.k;
SELECT public.alloc_run_begin('org_fa', '2026-11-01', '2026-11-30', ARRAY['application'], 'alloc-v1.0') AS run_app \gset
SELECT public.prepare_scope_day_coverage('org_fa', :'run_app', '2026-11-01', '2026-11-30', 'application') AS cov \gset
SELECT public.alloc_rows_insert('org_fa', :'run_app', jsonb_agg(jsonb_build_object('cell_key', e.cell_key, 'dimension', e.dimension,
    'target_type', CASE WHEN e.target_id IS NULL THEN 'unattributed' ELSE e.dimension END, 'target_id', e.target_id,
    'method', CASE WHEN e.target_id IS NULL THEN 'unattributed' ELSE 'direct_1to1' END, 'binding_id', e.binding_id,
    'amount', e.cost_usage, 'unrounded_amount', e.cost_usage, 'confidence', CASE WHEN e.target_id IS NULL THEN 'low' ELSE 'high' END)))
  AS rows_in FROM public.alloc_cell_eligibility('org_fa', :'run_app') e \gset
SELECT public.alloc_run_commit('org_fa', :'run_app') AS epoch_app \gset

SELECT is(:'inv1_status' || '/' || :'rows_in', 'loaded/4', 'the usage, the invoice and a four-row application allocation load');
SELECT is((SELECT array_agg(charge_type ORDER BY line_number)::text FROM public.charge WHERE org_id = 'org_fa' AND invoice_id = :'inv1'),
  '{usage,discount,credit,credit,tax}', 'each line keeps the charge_type the file gave');

-- ---------------------------------------------------------------------------
-- 1. Proposals
-- ---------------------------------------------------------------------------
SELECT set_config('request.jwt.claims', json_build_object('sub', 'fafafafa-0000-0000-0000-000000000001', 'role', 'authenticated')::text, true);
SET LOCAL ROLE authenticated;
SELECT public.reconcile_propose('org_fa', :'inv1') AS p1 \gset
RESET ROLE;
SELECT is((:'p1'::jsonb - 'invoice_id')::text,
  jsonb_build_object('status', 'proposed', 'provider_account_id', :'pa', 'proposed', 4, 'unchanged', 0, 'usage_lines', 1)::text,
  'four proposals, one usage line, and the account linked by its external id');
SELECT is((SELECT provider_account_id FROM public.billing_account ba JOIN public.invoice i ON i.billing_account_id = ba.id AND i.org_id = ba.org_id
           WHERE i.id = :'inv1'), :'pa'::uuid, 'the billing account is now linked to the provider account');
SELECT is((SELECT array_agg((category, suggested_treatment, treatment, status, scope ->> 'level')::text ORDER BY invoice_line_ref)
           FROM public.financial_adjustment WHERE org_id = 'org_fa' AND invoice_id = :'inv1')::text,
  '{"(discount,allocate_with_usage,org_level,proposed,usage)","(credit_service,org_level,org_level,proposed,org)","(credit_service,org_level,org_level,proposed,org)","(tax,excluded,org_level,proposed,org)"}',
  'discount → spread with usage; credits → service credits at org level; tax → excluded; every proposal is inert (org_level)');
SELECT is((SELECT reason FROM public.financial_adjustment WHERE org_id = 'org_fa' AND charge_id = :'ch_disc'),
  'reported usage is at list price: spread the discount with usage', 'the discount''s reason names the reported basis');
SELECT is((SELECT (service_period, amount, currency)::text FROM public.financial_adjustment WHERE org_id = 'org_fa' AND charge_id = :'ch_tax'),
  '("[2026-11-01,2026-12-01)",1656.00,USD)', 'a proposal carries the line''s period, amount and currency');

SELECT set_config('request.jwt.claims', json_build_object('sub', 'fafafafa-0000-0000-0000-000000000001', 'role', 'authenticated')::text, true);
SET LOCAL ROLE authenticated;
SELECT is(public.reconcile_propose('org_fa', :'inv1') ->> 'unchanged', '4', 'proposing again changes nothing');
SELECT is(public.reconciliation_status('org_fa', :'inv1') ->> 'status', 'needs_review', 'the invoice needs review');
SELECT throws_ok(format($$SELECT public.reconcile_close('org_fa', %L)$$, :'inv1'), '55000', NULL,
  'it cannot be closed while lines are only proposed');
RESET ROLE;

SELECT throws_ok(format($$UPDATE public.financial_adjustment SET amount = 0 WHERE org_id = 'org_fa' AND charge_id = %L$$, :'ch_tax'),
  '23514', NULL, 'an adjustment is never edited');
SELECT throws_ok(format($$DELETE FROM public.financial_adjustment WHERE org_id = 'org_fa' AND charge_id = %L$$, :'ch_tax'),
  '42501', NULL, 'nor deleted');
SELECT throws_ok($$INSERT INTO public.financial_adjustment (org_id, provider_account_id, service_period, category, amount, currency, scope,
    treatment, suggested_treatment, status) VALUES ('org_fa', (SELECT id FROM public.provider_account WHERE org_id = 'org_fa'),
    '[2026-11-01,2026-12-01)', 'discount', -1, 'USD', '{"level":"usage","filter":{}}', 'allocate_with_usage', NULL, 'proposed')$$,
  '23514', NULL, 'a proposal cannot be allocate_with_usage (v3.1: only confirmed adjustments reach agents)');

-- ---------------------------------------------------------------------------
-- 2. Confirmation
-- ---------------------------------------------------------------------------
SELECT id AS adj_disc FROM public.financial_adjustment WHERE org_id = 'org_fa' AND charge_id = :'ch_disc' \gset
SELECT id AS adj_promo FROM public.financial_adjustment WHERE org_id = 'org_fa' AND charge_id = :'ch_promo' \gset
SELECT id AS adj_sla FROM public.financial_adjustment WHERE org_id = 'org_fa' AND charge_id = :'ch_sla' \gset
SELECT id AS adj_tax FROM public.financial_adjustment WHERE org_id = 'org_fa' AND charge_id = :'ch_tax' \gset

SELECT set_config('request.jwt.claims', json_build_object('sub', 'fafafafa-0000-0000-0000-000000000002', 'role', 'authenticated')::text, true);
SET LOCAL ROLE authenticated;
SELECT throws_ok(format($$SELECT public.adjustment_confirm('org_fa', %L)$$, :'adj_disc'), '42501', NULL, 'an analyst cannot confirm');
SELECT throws_ok(format($$SELECT public.reconcile_propose('org_fa', %L)$$, :'inv1'), '42501', NULL, 'nor propose');
SELECT is(public.reconciliation_status('org_fa', :'inv1') ->> 'status', 'needs_review', 'but can read the status');
SELECT set_config('request.jwt.claims', json_build_object('sub', 'fafafafa-0000-0000-0000-000000000001', 'role', 'authenticated')::text, true);

SELECT throws_ok(format($$SELECT public.adjustment_confirm('org_fa', %L, NULL, 'allocate_with_usage')$$, :'adj_tax'), '22023', NULL,
  'tax is never spread with usage');
SELECT throws_ok(format($$SELECT public.adjustment_confirm('org_fa', %L, 'seat')$$, :'adj_sla'), '22023', NULL,
  'a line that is not a seat fee cannot be a seat adjustment');
SELECT throws_ok(format($$SELECT public.adjustment_confirm('org_fa', %L, 'refund')$$, :'adj_sla'), '22023', NULL,
  'a line that corrects nothing cannot be a refund');
SELECT throws_ok(format($$SELECT public.adjustment_confirm('org_fa', %L, NULL, NULL, '{"level":"usage","filter":{"team":["x"]}}')$$, :'adj_disc'),
  '22023', NULL, 'a usage scope filters by model or workspace only');

SELECT public.adjustment_confirm('org_fa', :'adj_disc') AS c_disc \gset
SELECT public.adjustment_confirm('org_fa', :'adj_promo', 'credit_promotional') AS c_promo \gset
SELECT public.adjustment_confirm('org_fa', :'adj_sla') AS c_sla \gset
SELECT public.adjustment_confirm('org_fa', :'adj_tax') AS c_tax \gset
SELECT is(public.adjustment_confirm('org_fa', :'c_tax'), :'c_tax'::uuid, 'confirming a confirmed adjustment again changes nothing');
SELECT throws_ok(format($$SELECT public.adjustment_confirm('org_fa', %L)$$, :'adj_tax'), '55000', NULL,
  'a superseded adjustment cannot be confirmed');
SELECT is(public.reconciliation_status('org_fa', :'inv1') ->> 'status', 'ready', 'every line confirmed: ready to reconcile');
RESET ROLE;

SELECT is((SELECT array_agg((category, treatment, status, revision, confirmed_by = 'fafafafa-0000-0000-0000-000000000001'::uuid)::text ORDER BY invoice_line_ref)
           FROM public.financial_adjustment WHERE org_id = 'org_fa' AND invoice_id = :'inv1' AND superseded_by IS NULL)::text,
  '{"(discount,allocate_with_usage,confirmed,2,t)","(credit_promotional,org_level,confirmed,2,t)","(credit_service,org_level,confirmed,2,t)","(tax,excluded,confirmed,2,t)"}',
  'confirmed revisions: the suggestion applied, the promotional credit reclassified, each by the signed-in owner');
SELECT is((SELECT superseded_by FROM public.financial_adjustment WHERE org_id = 'org_fa' AND id = :'adj_disc'), :'c_disc'::uuid,
  'the proposal is superseded by its confirmation');

-- ---------------------------------------------------------------------------
-- 3. Closing: the variance row and the status (§2.4)
-- ---------------------------------------------------------------------------
SET LOCAL ROLE authenticated;
SELECT public.reconcile_close('org_fa', :'inv1') AS close1 \gset
RESET ROLE;
SELECT is((:'close1'::jsonb - 'reconciliation_id' - 'variance_adjustment_id')::text, jsonb_build_object(
    'status', 'reconciled', 'unchanged', false, 'restated', false, 'revision', 1, 'invoice_total', 10823.40,
    'reported_usage', 10000.00, 'reported_basis', 'list', 'adjustments_total', 806.00, 'in_reported_total', 0.00,
    'excluded_total', 1656.00, 'variance', 17.40, 'tolerance', 54.117, 'variance_owner', NULL, 'other_currency_facts', 0)::text,
  '10,823.40 = 10,000 reported + 806 adjustments + 17.40 variance, within max(0.5%, $25) = $54.117: reconciled');
SELECT is((SELECT (category, amount, treatment, status, scope, charge_id IS NULL, service_period)::text FROM public.financial_adjustment
           WHERE org_id = 'org_fa' AND id = (:'close1'::jsonb ->> 'variance_adjustment_id')::uuid),
  '(unexplained_variance,17.40,org_level,confirmed,"{""level"": ""org""}",t,"[2026-11-01,2026-12-01)")',
  'the variance is stored as an org-level adjustment for the billing period');
SET LOCAL ROLE authenticated;
SELECT throws_ok(format($$SELECT public.adjustment_confirm('org_fa', %L, NULL, 'allocate_with_usage')$$,
  :'close1'::jsonb ->> 'variance_adjustment_id'), '22023', NULL, 'the variance is never confirmed into a spread');
SELECT is(public.reconciliation_status('org_fa', :'inv1') ->> 'status', 'reconciled', 'status: reconciled');
SELECT is(public.reconcile_close('org_fa', :'inv1') ->> 'unchanged', 'true', 'closing again with nothing changed writes nothing');

-- ---------------------------------------------------------------------------
-- 4. The financial view (§2.5)
-- ---------------------------------------------------------------------------
CREATE TEMP TABLE fv_gross ON COMMIT DROP AS SELECT * FROM public.financial_view('org_fa', :'inv1', 'application');
CREATE TEMP TABLE fv_net ON COMMIT DROP AS SELECT * FROM public.financial_view('org_fa', :'inv1', 'application', 'net');
RESET ROLE;
CREATE FUNCTION pg_temp.app_name(t text, id uuid) RETURNS text LANGUAGE sql AS $$
  SELECT CASE WHEN t = 'unattributed' THEN 'Unattributed' ELSE (SELECT name FROM public.application WHERE id = $2) END;
$$;
SELECT is((SELECT array_agg((pg_temp.app_name(target_type, target_id), usage, share, total)::text ORDER BY total DESC, pg_temp.app_name(target_type, target_id))
           FROM (SELECT target_type, target_id, sum(amount) FILTER (WHERE line_kind = 'usage') AS usage,
                        sum(amount) FILTER (WHERE line_kind = 'adjustment_share') AS share, sum(amount) AS total
                 FROM fv_gross WHERE target_type IS NOT NULL GROUP BY 1, 2) x)::text,
  '{"(Support,4000.000000,-200.00,3800.000000)","(Coding,3000.000000,-150.00,2850.000000)","(Sales,1500.000000,-75.00,1425.000000)","(Unattributed,1500.000000,-75.00,1425.000000)"}',
  'gross: the discount is spread pro rata, Unattributed included (§2.5: 3,800 / 2,850 / 1,425 / 1,425)');
SELECT is((SELECT array_agg((line_kind, category, amount)::text ORDER BY line_kind, amount) FROM fv_gross WHERE target_type IS NULL)::text,
  '{"(excluded,tax,1656.00)","(org_level,credit_promotional,-300.00)","(org_level,credit_service,-50.00)","(variance,unexplained_variance,17.40)"}',
  'org level: the promotional and SLA credits and the variance; tax excluded');
SELECT is((SELECT (sum(amount) FILTER (WHERE line_kind <> 'excluded'), sum(amount))::text FROM fv_gross),
  '(9167.400000,10823.400000)', 'AI spend excl. recoverable tax is 9,167.40; with tax, the invoice total');
SELECT is((SELECT array_agg((pg_temp.app_name(target_type, target_id), amount)::text ORDER BY amount, pg_temp.app_name(target_type, target_id))
           FROM fv_net WHERE category = 'credit_promotional')::text,
  '{"(Support,-120.00)","(Coding,-90.00)","(Sales,-45.00)","(Unattributed,-45.00)"}',
  'net: the promotional credit is spread −120 / −90 / −45 / −45');
SELECT is((SELECT (count(*) FILTER (WHERE line_kind = 'variance' AND target_type IS NULL), sum(amount))::text FROM fv_net),
  '(1,10823.400000)', 'net: the variance stays at org level, and the view still sums to the invoice');

-- ---------------------------------------------------------------------------
-- 5. Restatement: a tighter tolerance needs an owner
-- ---------------------------------------------------------------------------
UPDATE public.organizations SET recon_tolerance_pct = 0.1, recon_tolerance_floor = '{}' WHERE id = 'org_fa';
SET LOCAL ROLE authenticated;
SELECT is(public.reconciliation_status('org_fa', :'inv1') ->> 'status', 'stale', 'a changed tolerance makes the reconciliation stale');
SELECT throws_ok(format($$SELECT * FROM public.financial_view('org_fa', %L, 'application')$$, :'inv1'), '55000', NULL,
  'the financial view is not served from a stale reconciliation');
SELECT throws_ok(format($$SELECT public.reconcile_close('org_fa', %L)$$, :'inv1'), '22023', NULL,
  'a variance outside tolerance needs an owner');
SELECT public.reconcile_close('org_fa', :'inv1', 'FinOps') AS close2 \gset
RESET ROLE;
SELECT is((:'close2'::jsonb ->> 'status') || '/' || (:'close2'::jsonb ->> 'revision') || '/' || (:'close2'::jsonb ->> 'restated')
          || '/' || (:'close2'::jsonb ->> 'tolerance'), 'reconciled_with_variance/2/true/10.8234',
  'restated as revision 2: $17.40 is above 0.1% ($10.8234), owned by FinOps');
SELECT is(:'close2'::jsonb ->> 'variance_adjustment_id', :'close1'::jsonb ->> 'variance_adjustment_id',
  'the variance row is unchanged, so it is kept');
SELECT is((SELECT (superseded_by = (:'close2'::jsonb ->> 'reconciliation_id')::uuid)::text FROM public.invoice_reconciliation
           WHERE id = (:'close1'::jsonb ->> 'reconciliation_id')::uuid), 'true', 'revision 1 is kept, superseded');
SELECT throws_ok(format($$UPDATE public.billing_account SET provider_account_id = NULL WHERE id = (SELECT billing_account_id FROM public.invoice WHERE id = %L)$$,
  :'inv1'), '23514', NULL, 'a billing account with a reconciliation cannot be relinked');
UPDATE public.organizations SET recon_tolerance_pct = 0.5, recon_tolerance_floor = '{"USD": 25}' WHERE id = 'org_fa';

-- ---------------------------------------------------------------------------
-- 6. Seat fees, refunds, caps and unapplied credit. Invoice INV-FA-2,
-- December, account acct-2 (no provider account has that id):
--   1 Claude seat, owner alice      100.00  seat fee
--   2 refund of INV-FA-1 line 1  −12,000.00 (more than November's usage)
--   3 Goodwill credit                −5.00  credit
--   4 Volume discount               −10.00  discount (no December usage)
-- Then INV-FA-3 refunds $40 of INV-FA-2's seat fee.
-- ---------------------------------------------------------------------------
SELECT set_config('request.jwt.claims', json_build_object('sub', 'fafafafa-0000-0000-0000-000000000001', 'role', 'authenticated')::text, true);
SET LOCAL ROLE authenticated;
SELECT pg_temp.invoice('fa-inv-2', 'INV-FA-2', 'acct-2', '2026-12-01', '2026-12-31', '-11915.00', jsonb_build_array(
  pg_temp.line(1, 'Claude seat', 'Purchase', 'seat_fee', '100.00', '{"price_type":"seat_fee","tool":"claude_app","plan_name":"Team","pricing_quantity":"1","pricing_unit":"seat_month","unit_price":"100.00","owner_email":"alice@fa.test"}'),
  pg_temp.line(2, 'Usage refund', 'Credit', 'credit', '-12000.00', '{"corrects_invoice_number":"INV-FA-1","corrects_line_number":"1"}'),
  pg_temp.line(3, 'Goodwill credit', 'Credit', 'credit', '-5.00'),
  pg_temp.line(4, 'Volume discount', 'Credit', 'discount', '-10.00'))) AS inv2_status \gset
SELECT id AS inv2 FROM public.invoice WHERE org_id = 'org_fa' AND invoice_number = 'INV-FA-2' \gset
SELECT public.reconcile_propose('org_fa', :'inv2') AS p2 \gset
SELECT is((:'p2'::jsonb ->> 'status') || '/' || (:'p2'::jsonb ->> 'matching_provider_accounts'), 'not_linked/0',
  'an invoice whose account id matches no provider account is not linked, and nothing is proposed');
SELECT is(public.reconciliation_status('org_fa', :'inv2') ->> 'status', 'not_linked', 'status: not_linked');
SELECT public.billing_account_link('org_fa', (SELECT billing_account_id FROM public.invoice WHERE id = :'inv2'), :'pa') AS linked \gset
SELECT is(public.reconcile_propose('org_fa', :'inv2') ->> 'proposed', '4', 'linked by an admin, its four lines are proposed');
RESET ROLE;
SELECT id AS ch2_seat FROM public.charge WHERE org_id = 'org_fa' AND invoice_id = :'inv2' AND line_number = 1 \gset
SELECT is((SELECT array_agg((category, suggested_treatment, scope ->> 'level', refunds_charge_id = :'ch_usage'::uuid, service_period)::text ORDER BY invoice_line_ref)
           FROM public.financial_adjustment WHERE org_id = 'org_fa' AND invoice_id = :'inv2')::text,
  '{"(seat,allocate_with_seats,seat_pool,,\"[2026-12-01,2027-01-01)\")","(refund,allocate_with_usage,usage,t,\"[2026-11-01,2026-12-01)\")","(credit_service,org_level,org,,\"[2026-12-01,2027-01-01)\")","(discount,allocate_with_usage,usage,,\"[2026-12-01,2027-01-01)\")"}',
  'a seat fee → the seat pool; a refund of a usage line → spread with usage in the original (November) period');
SELECT is((SELECT reason FROM public.financial_adjustment WHERE org_id = 'org_fa' AND invoice_id = :'inv2' AND invoice_line_ref = '4'),
  'reported basis is none: confirm that reported cost does not already include this discount',
  'with no reported usage for the period, the discount''s reason says so');

-- A December person run allocates the seat fee to its owner.
SELECT public.alloc_run_begin('org_fa', '2026-12-01', '2026-12-31', ARRAY['person'], 'alloc-v1.0') AS run_dec \gset
SELECT public.alloc_rows_insert('org_fa', :'run_dec', jsonb_build_array(jsonb_build_object('source_kind', 'seat_charge',
  'charge_id', :'ch2_seat', 'dimension', 'person', 'target_type', 'person', 'target_id', 'fbfbfbfb-0000-0000-0000-000000000001',
  'method', 'seat_owner', 'amount', '100.00', 'unrounded_amount', '100.00', 'confidence', 'high'))) AS seat_rows \gset
SELECT public.alloc_run_commit('org_fa', :'run_dec') AS epoch_dec \gset

SET LOCAL ROLE authenticated;
SELECT count(public.adjustment_confirm('org_fa', id)) AS n_conf FROM public.financial_adjustment
WHERE org_id = 'org_fa' AND invoice_id = :'inv2' AND superseded_by IS NULL \gset
SELECT public.reconcile_close('org_fa', :'inv2') AS close3 \gset
SELECT is((:'close3'::jsonb ->> 'status') || '/' || (:'close3'::jsonb ->> 'reported_usage') || '/' || (:'close3'::jsonb ->> 'variance'),
  'reconciled/0.00/0.00', 'December: no reported usage, every line explained, no variance');
CREATE TEMP TABLE fv2_app ON COMMIT DROP AS SELECT * FROM public.financial_view('org_fa', :'inv2', 'application');
CREATE TEMP TABLE fv2_person ON COMMIT DROP AS SELECT * FROM public.financial_view('org_fa', :'inv2', 'person');
RESET ROLE;
SELECT is((SELECT array_agg((pg_temp.app_name(target_type, target_id), amount)::text ORDER BY amount, pg_temp.app_name(target_type, target_id))
           FROM fv2_app WHERE category = 'refund' AND line_kind = 'adjustment_share')::text,
  '{"(Support,-4000.00)","(Coding,-3000.00)","(Sales,-1500.00)","(Unattributed,-1500.00)"}',
  'the refund is spread over November''s usage, capped at it: no target goes below zero');
SELECT is((SELECT array_agg((line_kind, category, amount)::text ORDER BY amount) FROM fv2_app WHERE target_type IS NULL)::text,
  '{"(unapplied_credit,refund,-2000.00)","(unapplied_credit,discount,-10.00)","(org_level,credit_service,-5.00)","(variance,unexplained_variance,0.00)","(not_in_dimension,seat,100.00)"}',
  'the excess is unapplied credit; a discount with no usage in scope is too; seat money is outside the application dimension');
SELECT is((SELECT sum(amount) FROM fv2_app), -11915.00, 'the application view sums to the invoice');
SELECT is((SELECT array_agg((line_kind, target_type, amount)::text ORDER BY amount) FROM fv2_person WHERE category IN ('seat', 'refund'))::text,
  '{"(adjustment_share,not_allocated,-10000.00)","(unapplied_credit,,-2000.00)","(seat,person,100.000000)"}',
  'person view: the seat fee goes to alice; November''s usage has no person run, so the refund is spread over not_allocated');
SELECT is((SELECT sum(amount) FROM fv2_person), -11915.00, 'the person view sums to the invoice');

SELECT set_config('request.jwt.claims', json_build_object('sub', 'fafafafa-0000-0000-0000-000000000001', 'role', 'authenticated')::text, true);
SET LOCAL ROLE authenticated;
SELECT pg_temp.invoice('fa-inv-3', 'INV-FA-3', 'acct-2', '2026-12-01', '2026-12-31', '-40.00', jsonb_build_array(
  pg_temp.line(1, 'Seat refund', 'Credit', 'credit', '-40.00', '{"corrects_invoice_number":"INV-FA-2","corrects_line_number":"1"}'))) AS inv3_status \gset
SELECT id AS inv3 FROM public.invoice WHERE org_id = 'org_fa' AND invoice_number = 'INV-FA-3' \gset
SELECT is(public.reconcile_propose('org_fa', :'inv3') ->> 'proposed', '1', 'the seat refund is proposed (the account is already linked)');
SELECT is((SELECT (category, suggested_treatment, scope = (SELECT scope FROM public.financial_adjustment x WHERE x.org_id = 'org_fa' AND x.charge_id = :'ch2_seat' AND x.superseded_by IS NULL),
                   refunds_adjustment = (SELECT id FROM public.financial_adjustment x WHERE x.org_id = 'org_fa' AND x.charge_id = :'ch2_seat' AND x.superseded_by IS NULL))::text
           FROM public.financial_adjustment WHERE org_id = 'org_fa' AND invoice_id = :'inv3'),
  '(refund,allocate_with_seats,t,t)', 'a refund of a seat fee takes that fee''s scope and treatment, and names its adjustment');
SELECT count(public.adjustment_confirm('org_fa', id)) AS n_conf3 FROM public.financial_adjustment
WHERE org_id = 'org_fa' AND invoice_id = :'inv3' AND superseded_by IS NULL \gset
SELECT public.reconcile_close('org_fa', :'inv3') ->> 'status' AS close4 \gset
SELECT is((SELECT array_agg((line_kind, target_type, target_id, amount)::text) FROM public.financial_view('org_fa', :'inv3', 'person')
           WHERE category = 'refund')::text,
  '{"(adjustment_share,person,fbfbfbfb-0000-0000-0000-000000000001,-40.00)"}', 'the seat refund comes off alice''s seat');
RESET ROLE;

-- ---------------------------------------------------------------------------
-- 7. A discount the provider already reports net of (contracted basis)
-- ---------------------------------------------------------------------------
SET CONSTRAINTS ALL IMMEDIATE;
ALTER TABLE public.cost_fact DISABLE TRIGGER cost_fact_guard;
UPDATE public.cost_fact SET reported_basis = 'contracted' WHERE org_id = 'org_fa';
ALTER TABLE public.cost_fact ENABLE TRIGGER cost_fact_guard;
SET CONSTRAINTS ALL DEFERRED;
SET LOCAL ROLE authenticated;
SELECT pg_temp.invoice('fa-inv-4', 'INV-FA-4', 'org_FA', '2026-11-01', '2026-11-30', '9500.00', jsonb_build_array(
  pg_temp.line(1, 'API usage at list', 'Usage', NULL, '10000.00'),
  pg_temp.line(2, 'Negotiated discount', 'Adjustment', 'discount', '-500.00'))) AS inv4_status \gset
SELECT id AS inv4 FROM public.invoice WHERE org_id = 'org_fa' AND invoice_number = 'INV-FA-4' \gset
SELECT public.reconcile_propose('org_fa', :'inv4') AS p4 \gset
SELECT is((SELECT (category, suggested_treatment, reason)::text FROM public.financial_adjustment WHERE org_id = 'org_fa' AND invoice_id = :'inv4'),
  '(discount,in_reported,"the provider reports usage after negotiated discounts (contracted), so this discount is already in reported cost")',
  'with contracted reported usage, the discount is proposed as already in reported cost');
SELECT count(public.adjustment_confirm('org_fa', id)) AS n_conf4 FROM public.financial_adjustment
WHERE org_id = 'org_fa' AND invoice_id = :'inv4' AND superseded_by IS NULL \gset
SELECT public.reconcile_close('org_fa', :'inv4', 'FinOps') AS close5 \gset
SELECT is((:'close5'::jsonb ->> 'adjustments_total') || '/' || (:'close5'::jsonb ->> 'in_reported_total') || '/' || (:'close5'::jsonb ->> 'variance'),
  '0.00/-500.00/-500.00', 'an in_reported discount is listed but not added again');
SELECT is((SELECT count(*)::int FROM public.financial_view('org_fa', :'inv4', 'application') WHERE category = 'discount'), 0,
  'and it adds nothing to the financial view');
RESET ROLE;

-- An edited line (charges are client-editable) needs review again.
UPDATE public.charge SET effective_cost = -400.00 WHERE org_id = 'org_fa' AND invoice_id = :'inv4' AND line_number = 2;
SELECT id AS adj4 FROM public.financial_adjustment WHERE org_id = 'org_fa' AND invoice_id = :'inv4' AND category = 'discount' AND superseded_by IS NULL \gset
SET LOCAL ROLE authenticated;
SELECT is(public.reconciliation_status('org_fa', :'inv4') -> 'lines' ->> 'changed', '1', 'an edited line shows as changed');
SELECT throws_ok(format($$SELECT public.adjustment_confirm('org_fa', %L, NULL, 'org_level')$$, :'adj4'), '55000', NULL,
  'its adjustment cannot be reconfirmed until it is proposed again');
SELECT is(public.reconcile_propose('org_fa', :'inv4') ->> 'proposed', '1', 'proposing again replaces it');
RESET ROLE;
SELECT is((SELECT (amount, status, revision, left(reason, 47))::text FROM public.financial_adjustment
           WHERE org_id = 'org_fa' AND invoice_id = :'inv4' AND category = 'discount' AND superseded_by IS NULL),
  '(-400.00,proposed,3,"the line changed since its last adjustment; the")', 'with a new proposal for the new amount, saying why');

-- ---------------------------------------------------------------------------
-- 8. The operational view and the split helper
-- ---------------------------------------------------------------------------
SET LOCAL ROLE authenticated;
SELECT is((SELECT array_agg((target_type, amount)::text ORDER BY amount DESC, target_type) FROM public.operational_view('org_fa', '2026-11-01', '2026-11-30', 'application'))::text,
  '{"(application,4000.000000)","(application,3000.000000)","(application,1500.000000)","(unattributed,1500.000000)"}',
  'operational: reported usage as allocated now, unreconciled');
SELECT is((SELECT array_agg((target_type, amount)::text) FROM public.operational_view('org_fa', '2026-11-01', '2026-11-30', 'person'))::text,
  '{"(not_allocated,10000.000000)"}', 'a dimension no run has allocated shows as not_allocated');
RESET ROLE;
SELECT is((SELECT array_agg((key, share)::text ORDER BY key) FROM public.recon_split(100, ARRAY['1|a', '1|b', '2'], ARRAY[1, 1, 1]::numeric[]))::text,
  '{"(1|a,33.34)","(1|b,33.33)","(2,33.33)"}', 'largest remainder: a tie goes to the lower key, Unattributed last');
SELECT is((SELECT array_agg((key, share)::text ORDER BY key) FROM public.recon_split(-0.05, ARRAY['1|a', '1|b'], ARRAY[1, 1]::numeric[]))::text,
  '{"(1|a,-0.03)","(1|b,-0.02)"}', 'a negative amount splits the same way');
SELECT is((SELECT sum(share) FROM public.recon_split(10.005, ARRAY['1|a', '1|b', '1|c'], ARRAY[7, 11, 13]::numeric[])), 10.005,
  'at the amount''s own scale when it is finer than cents');

-- ---------------------------------------------------------------------------
-- 9. Access
-- ---------------------------------------------------------------------------
SELECT ok(NOT bool_or(has_function_privilege('anon', f, 'EXECUTE')), 'anon calls none of the reconciliation functions')
FROM unnest(ARRAY['public.reconcile_propose(text,uuid)', 'public.adjustment_confirm(text,uuid,text,text,jsonb)',
                  'public.reconcile_close(text,uuid,text)', 'public.reconciliation_status(text,uuid)',
                  'public.financial_view(text,uuid,text,text)', 'public.operational_view(text,date,date,text)',
                  'public.billing_account_link(text,uuid,uuid)']) f;
SELECT ok(NOT bool_or(has_function_privilege(r, f, 'EXECUTE')), 'no API role calls the internal helpers')
FROM unnest(ARRAY['anon', 'authenticated', 'service_role']) r,
     unnest(ARRAY['public.recon_split(numeric,text[],numeric[])', 'public.recon_cell_usage(text,uuid,text,date,date,text,jsonb)',
                  'public.recon_terms(text,uuid,text)', 'public.recon_spread(numeric,text[],uuid[],numeric[])',
                  'public.recon_lines(text,uuid)']) f;
SELECT ok(NOT has_table_privilege('authenticated', 'public.financial_adjustment', 'INSERT')
          AND NOT has_table_privilege('authenticated', 'public.invoice_reconciliation', 'INSERT'),
  'clients write adjustments and reconciliations only through the functions');

SELECT set_config('request.jwt.claims', json_build_object('sub', 'fafafafa-0000-0000-0000-000000000002', 'role', 'authenticated')::text, true);
SET LOCAL ROLE authenticated;
SELECT is((SELECT count(*)::int FROM public.financial_view('org_fa', :'inv2', 'application')) > 0, true, 'an analyst reads the financial view');
SELECT is(public.reconciliation_status('org_fa', :'inv1') ->> 'status', 'stale',
  'INV-FA-1 went stale when the reported basis changed (section 7): the basis is one of its inputs');
SELECT throws_ok(format($$SELECT public.reconcile_close('org_fa', %L, 'x')$$, :'inv1'), '42501', NULL, 'but cannot close');
SELECT set_config('request.jwt.claims', json_build_object('sub', 'fafafafa-0000-0000-0000-000000000003', 'role', 'authenticated')::text, true);
SELECT throws_ok(format($$SELECT public.reconciliation_status('org_fa', %L)$$, :'inv1'), '42501', NULL, 'an outsider reads nothing');
SELECT is((SELECT count(*)::int FROM public.financial_adjustment), 0, 'and sees no adjustments');
RESET ROLE;

SELECT * FROM finish();
ROLLBACK;
