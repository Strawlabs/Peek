-- S3 tests: RLS on the pilot ledger tables, the conservation invariants,
-- assignment v0 and the pilot report.
-- Run with: supabase test db   (needs Docker; runs in CI job supabase-db-tests)

BEGIN;
CREATE EXTENSION IF NOT EXISTS pgtap WITH SCHEMA extensions;

SELECT plan(97);

-- ---------------------------------------------------------------------------
-- Fixtures (as postgres)
-- ---------------------------------------------------------------------------
INSERT INTO auth.users (id, email, raw_user_meta_data) VALUES
  ('aaaaaaaa-0000-0000-0000-000000000001', 'owner-a@test.local',  '{}'),
  ('aaaaaaaa-0000-0000-0000-000000000002', 'viewer-a@test.local', '{}'),
  ('aaaaaaaa-0000-0000-0000-000000000003', 'analyst-a@test.local', '{}'),
  ('bbbbbbbb-0000-0000-0000-000000000001', 'owner-b@test.local',  '{}');
INSERT INTO public.organizations (id, name) VALUES ('org_a', 'Org A'), ('org_b', 'Org B');
INSERT INTO public.org_members (org_id, user_id, role) VALUES
  ('org_a', 'aaaaaaaa-0000-0000-0000-000000000001', 'owner'),
  ('org_a', 'aaaaaaaa-0000-0000-0000-000000000002', 'viewer'),
  ('org_a', 'aaaaaaaa-0000-0000-0000-000000000003', 'analyst'),
  ('org_b', 'bbbbbbbb-0000-0000-0000-000000000001', 'owner');

CREATE SCHEMA test_helpers;
GRANT USAGE ON SCHEMA test_helpers TO anon, authenticated;
CREATE FUNCTION test_helpers.affected(sql text) RETURNS integer LANGUAGE plpgsql AS $$
DECLARE n integer;
BEGIN
  EXECUTE sql;
  GET DIAGNOSTICS n = ROW_COUNT;
  RETURN n;
END $$;
CREATE FUNCTION test_helpers.login(uid text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  PERFORM set_config('request.jwt.claims',
    json_build_object('sub', uid, 'role', 'authenticated')::text, true);
END $$;
-- Minimal batch the edge function would send; sha is derived from a label.
CREATE FUNCTION test_helpers.manifest(kind text, label text) RETURNS jsonb LANGUAGE sql AS $$
  SELECT jsonb_build_object('source_kind', kind, 'schema_version', kind || '.v1', 'file_name', label || '.csv',
                            'sha256', encode(extensions.digest(label, 'sha256'), 'hex'), 'byte_size', 100, 'row_count', 1);
$$;
GRANT EXECUTE ON ALL FUNCTIONS IN SCHEMA test_helpers TO anon, authenticated;

-- ---------------------------------------------------------------------------
-- 1. Loading order and authority
-- ---------------------------------------------------------------------------
SET LOCAL ROLE authenticated;
SELECT test_helpers.login('aaaaaaaa-0000-0000-0000-000000000001');

SELECT is(public.pilot_ingest('org_a', jsonb_build_object(
      'manifest', test_helpers.manifest('seat_inventory_csv', 'seats-before-invoice'),
      'seats', '[{"vendor":"Anthropic","tool":"claude_app","plan_name":"Team Standard","email":"alice@acme.test","effective_from":"2026-09-01"}]'::jsonb))
  ->> 'seats', '1', 'seat files load before the vendor''s invoices (they are not money); the account has no currency yet');

SELECT throws_ok(
  $$SELECT public.pilot_ingest('org_a', jsonb_build_object(
      'manifest', test_helpers.manifest('generic_invoice_csv', 'unbalanced'),
      'invoices', '[{"invoice_issuer":"Anthropic","invoice_number":"BAD-1","issued_on":"2026-11-01",
                     "billing_period_start":"2026-10-01","billing_period_end":"2026-10-31","currency":"USD","total":"100.00",
                     "lines":[{"line_number":1,"charge_category":"Usage","charge_frequency":"usage_based","billed_cost":"99.99"}]}]'::jsonb))$$,
  '23514', 'invoice BAD-1 does not balance: charges sum to 99.99, invoice total is 100.00',
  'an invoice whose lines do not add up to its total is rejected');

-- Anthropic invoice: seats (split by usage), API usage owned by a team, tax.
SELECT is(public.pilot_ingest('org_a', jsonb_build_object(
  'manifest', test_helpers.manifest('generic_invoice_csv', 'inv-anthropic-oct'),
  'invoices', $j$[{"invoice_issuer":"Anthropic","account_external_id":"acme-team","invoice_number":"INV-ANT-1001",
    "issued_on":"2026-11-01","billing_period_start":"2026-10-01","billing_period_end":"2026-10-31",
    "currency":"USD","total":"1290.00","lines":[
     {"line_number":1,"description":"Claude Team Standard seats","charge_category":"Purchase","charge_frequency":"recurring",
      "price_type":"seat_fee","tool":"claude_app","plan_name":"Team Standard","publisher":"Anthropic",
      "pricing_quantity":"5","pricing_unit":"seat_month","unit_price":"30.00","billed_cost":"150.00"},
     {"line_number":2,"description":"API usage","charge_category":"Usage","charge_frequency":"usage_based",
      "price_type":"usage_rate","tool":"api","model":"claude-sonnet","publisher":"Anthropic","owner_team":"Platform",
      "pricing_quantity":"1000","pricing_unit":"usd_metered","unit_price":"1","list_cost":"1250.00","billed_cost":"1000.00"},
     {"line_number":3,"description":"Sales tax","charge_category":"Tax","charge_frequency":"one_time","billed_cost":"140.00"}]}]$j$::jsonb))
  ->> 'status', 'loaded', 'owner loads a balanced invoice');

SELECT is(public.pilot_ingest('org_a', jsonb_build_object(
  'manifest', test_helpers.manifest('generic_invoice_csv', 'inv-anthropic-oct'), 'invoices', '[]'::jsonb)) ->> 'status',
  'duplicate', 'the same file (by sha256) loads only once');

SELECT throws_ok(
  $$SELECT public.pilot_ingest('org_a', jsonb_build_object(
      'manifest', test_helpers.manifest('generic_invoice_csv', 'inv-anthropic-oct-again'),
      'invoices', '[{"invoice_issuer":"Anthropic","invoice_number":"INV-ANT-1001","issued_on":"2026-11-01",
                     "billing_period_start":"2026-10-01","billing_period_end":"2026-10-31","currency":"USD","total":"0",
                     "lines":[]}]'::jsonb))$$,
  '23505', NULL, 'an invoice number cannot be loaded twice');

-- OpenAI invoice: ChatGPT seats only.
SELECT is(public.pilot_ingest('org_a', jsonb_build_object(
  'manifest', test_helpers.manifest('generic_invoice_csv', 'inv-openai-oct'),
  'invoices', $j$[{"invoice_issuer":"OpenAI","invoice_number":"INV-OAI-77","issued_on":"2026-11-02",
    "billing_period_start":"2026-10-01","billing_period_end":"2026-10-31","currency":"USD","total":"100.00","lines":[
     {"line_number":1,"description":"ChatGPT Business seats","charge_category":"Purchase","charge_frequency":"recurring",
      "price_type":"seat_fee","tool":"chatgpt","plan_name":"Business","publisher":"OpenAI",
      "pricing_quantity":"4","pricing_unit":"seat_month","unit_price":"25.00","billed_cost":"100.00"}]}]$j$::jsonb))
  ->> 'status', 'loaded', 'second vendor invoice loads');

SELECT is(public.pilot_ingest('org_a', jsonb_build_object(
  'manifest', test_helpers.manifest('seat_inventory_csv', 'seats-oct'),
  'seats', $j$[
    {"vendor":"Anthropic","tool":"claude_app","plan_name":"Team Standard","email":"Alice@Acme.test","name":"Alice","team":"Engineering","effective_from":"2026-09-01"},
    {"vendor":"Anthropic","tool":"claude_app","plan_name":"Team Standard","email":"bob@acme.test","team":"Engineering","effective_from":"2026-09-01"},
    {"vendor":"Anthropic","tool":"claude_app","plan_name":"Team Standard","email":"carol@acme.test","team":"Data","effective_from":"2026-09-01"},
    {"vendor":"Anthropic","tool":"claude_app","plan_name":"Team Standard","email":"dave@acme.test","team":"Data","effective_from":"2026-09-01"},
    {"vendor":"Anthropic","tool":"claude_app","plan_name":"Team Standard","email":"erin@acme.test","team":"Sales","effective_from":"2026-09-01"},
    {"vendor":"OpenAI","tool":"chatgpt","plan_name":"Business","email":"alice@acme.test","effective_from":"2026-09-01"},
    {"vendor":"OpenAI","tool":"chatgpt","plan_name":"Business","email":"carol@acme.test","effective_from":"2026-09-01"},
    {"vendor":"OpenAI","tool":"chatgpt","plan_name":"Business","email":"frank@acme.test","team":"Sales","effective_from":"2026-09-01"},
    {"vendor":"OpenAI","tool":"chatgpt","plan_name":"Business","email":"gina@acme.test","team":"Sales","effective_from":"2026-09-01"}]$j$::jsonb))
  ->> 'seats', '9', 'seat inventory loads after the invoices');

-- Claude usage: alice 3000 tokens, bob 1000, carol explicit zero, dave unknown (NULL), one unmatched user 1000.
SELECT is(public.pilot_ingest('org_a', jsonb_build_object(
  'manifest', test_helpers.manifest('claude_team_spend_csv', 'claude-oct'),
  'consumption', $j$[
    {"vendor":"Anthropic","usage_date":"2026-10-03","tool":"claude_app","publisher":"Anthropic","model":"claude-sonnet","actor_email":"alice@acme.test","input_tokens":"2000","output_tokens":"1000","consumed_quantity":"3000","consumed_unit":"tokens","reported_cost":"4.10","reported_currency":"USD","dedupe_key":"2026-10-03|alice@acme.test|claude-sonnet|"},
    {"vendor":"Anthropic","usage_date":"2026-10-03","tool":"claude_app","publisher":"Anthropic","model":"claude-sonnet","actor_email":"bob@acme.test","input_tokens":"600","output_tokens":"400","consumed_quantity":"1000","consumed_unit":"tokens","dedupe_key":"2026-10-03|bob@acme.test|claude-sonnet|"},
    {"vendor":"Anthropic","usage_date":"2026-10-04","tool":"claude_app","publisher":"Anthropic","model":"claude-sonnet","actor_email":"carol@acme.test","input_tokens":"0","output_tokens":"0","consumed_quantity":"0","consumed_unit":"tokens","dedupe_key":"2026-10-04|carol@acme.test|claude-sonnet|"},
    {"vendor":"Anthropic","usage_date":"2026-10-04","tool":"claude_app","publisher":"Anthropic","model":"claude-sonnet","actor_email":"dave@acme.test","dedupe_key":"2026-10-04|dave@acme.test|claude-sonnet|"},
    {"vendor":"Anthropic","usage_date":"2026-10-05","tool":"claude_app","publisher":"Anthropic","model":"claude-sonnet","actor_email":"contractor@other.test","input_tokens":"500","output_tokens":"500","consumed_quantity":"1000","consumed_unit":"tokens","dedupe_key":"2026-10-05|contractor@other.test|claude-sonnet|"}]$j$::jsonb))
  ->> 'new_unmatched_identities', '1', 'usage loads; one identity is not matched');

-- ChatGPT usage: one message each for alice, frank and gina (forces a rounding remainder).
SELECT is(public.pilot_ingest('org_a', jsonb_build_object(
  'manifest', test_helpers.manifest('chatgpt_workspace_users_csv', 'chatgpt-oct'),
  'consumption', $j$[
    {"vendor":"OpenAI","usage_date":"2026-10-02","tool":"chatgpt","publisher":"OpenAI","actor_email":"alice@acme.test","messages":"1","consumed_quantity":"1","consumed_unit":"messages","dedupe_key":"2026-10-02|alice@acme.test"},
    {"vendor":"OpenAI","usage_date":"2026-10-02","tool":"chatgpt","publisher":"OpenAI","actor_email":"frank@acme.test","messages":"1","consumed_quantity":"1","consumed_unit":"messages","dedupe_key":"2026-10-02|frank@acme.test"},
    {"vendor":"OpenAI","usage_date":"2026-10-02","tool":"chatgpt","publisher":"OpenAI","actor_email":"gina@acme.test","messages":"1","consumed_quantity":"1","consumed_unit":"messages","dedupe_key":"2026-10-02|gina@acme.test"}]$j$::jsonb))
  ->> 'consumption_rows', '3', 'ChatGPT usage loads');

-- Re-sending an overlapping export: identical rows are skipped, changed rows become a new revision.
SELECT is(public.pilot_ingest('org_a', jsonb_build_object(
  'manifest', test_helpers.manifest('chatgpt_workspace_users_csv', 'chatgpt-oct-reexport'),
  'consumption', $j$[
    {"vendor":"OpenAI","usage_date":"2026-10-02","tool":"chatgpt","publisher":"OpenAI","actor_email":"alice@acme.test","messages":"1","consumed_quantity":"1","consumed_unit":"messages","dedupe_key":"2026-10-02|alice@acme.test"}]$j$::jsonb))
  ->> 'consumption_unchanged', '1', 'an identical consumption row is not loaded twice');

-- ---------------------------------------------------------------------------
-- 2. What was stored
-- ---------------------------------------------------------------------------
SELECT is((SELECT sum(billed_cost) FROM public.charge c JOIN public.invoice i ON i.org_id = c.org_id AND i.id = c.invoice_id
           WHERE i.invoice_number = 'INV-ANT-1001'), 1290.00::numeric, 'invoice charges sum to the invoice total');
SELECT is((SELECT count(*) FROM public.charge WHERE org_id = 'org_a' AND billed_cost <> effective_cost), 0::bigint,
          'S3 has no amortisation: effective cost equals billed cost');
SELECT is((SELECT list_cost FROM public.charge WHERE org_id = 'org_a' AND line_number = 2 AND tool = 'api'), 1250.00::numeric,
          'list cost is kept beside billed cost');
SELECT is((SELECT array_agg(r ORDER BY r) FROM public.party p, unnest(p.roles) r WHERE p.org_id = 'org_a' AND p.name = 'Anthropic'),
          ARRAY['invoice_issuer', 'provider', 'publisher'], 'Anthropic is issuer, provider and publisher');
SELECT is((SELECT type || ':' || rate FROM public.price_component WHERE org_id = 'org_a' AND unit = 'seat_month' AND currency = 'USD' AND rate = 30),
          'seat_fee:30.00', 'seat price component derived from the invoice');
SELECT is((SELECT count(*) FROM public.person WHERE org_id = 'org_a'), 7::bigint, 'people from the seat file, emails lowercased');
SELECT is((SELECT count(*) FROM public.entitlement WHERE org_id = 'org_a'), 9::bigint, 'one entitlement per seat');
SELECT ok((SELECT input_tokens = 0 AND consumed_quantity = 0 FROM public.consumption WHERE org_id = 'org_a' AND actor_subject = 'carol@acme.test'),
          'an explicit zero is stored as zero');
SELECT ok((SELECT input_tokens IS NULL AND consumed_quantity IS NULL FROM public.consumption WHERE org_id = 'org_a' AND actor_subject = 'dave@acme.test'),
          'a missing measure is stored as NULL, not zero');
SELECT is((SELECT array_agg(external_subject) FROM public.unmatched_identity WHERE org_id = 'org_a'),
          ARRAY['contractor@other.test'], 'unmatched identities are listed');

-- ---------------------------------------------------------------------------
-- 3. Assignment v0 and its conservation
-- ---------------------------------------------------------------------------
SELECT throws_ok($$SELECT public.run_assignment_v0('org_b', '2026-10-01', '2026-10-31')$$, '42501', NULL,
                 'cannot run assignment for another org');

CREATE TEMP TABLE run AS SELECT public.run_assignment_v0('org_a', '2026-10-01', '2026-10-31') AS id;

SELECT is((SELECT count(*) FROM (
             SELECT c.id FROM public.charge c
             JOIN public.cost_assignment a ON a.org_id = c.org_id AND a.charge_id = c.id AND a.run_id = (SELECT id FROM run)
             WHERE c.org_id = 'org_a' GROUP BY c.id, c.effective_cost HAVING sum(a.assigned_cost) <> c.effective_cost) x),
          0::bigint, 'every charge''s assignments sum to the charge');
SELECT is((SELECT count(DISTINCT charge_id) FROM public.cost_assignment WHERE run_id = (SELECT id FROM run)), 4::bigint,
          'every charge in the period is covered');
SELECT is((SELECT assigned_cost FROM public.cost_assignment a JOIN public.person p ON p.org_id = a.org_id AND p.id = a.person_id
           JOIN public.charge c ON c.org_id = a.org_id AND c.id = a.charge_id
           WHERE a.run_id = (SELECT id FROM run) AND p.email = 'alice@acme.test' AND c.tool = 'claude_app'),
          90.00::numeric, 'Claude seats: alice gets 3000/5000 of 150.00');
SELECT is((SELECT assigned_cost FROM public.cost_assignment a JOIN public.person p ON p.org_id = a.org_id AND p.id = a.person_id
           JOIN public.charge c ON c.org_id = a.org_id AND c.id = a.charge_id
           WHERE a.run_id = (SELECT id FROM run) AND p.email = 'bob@acme.test' AND c.tool = 'claude_app'),
          30.00::numeric, 'Claude seats: bob gets 1000/5000');
SELECT is((SELECT assigned_cost || ':' || method FROM public.cost_assignment a JOIN public.charge c ON c.org_id = a.org_id AND c.id = a.charge_id
           WHERE a.run_id = (SELECT id FROM run) AND c.tool = 'claude_app' AND a.person_id IS NULL),
          '30.00:unassigned', 'the unmatched user''s share of seats stays unassigned');
SELECT is((SELECT array_agg(assigned_cost ORDER BY assigned_cost) FROM public.cost_assignment a JOIN public.charge c ON c.org_id = a.org_id AND c.id = a.charge_id
           WHERE a.run_id = (SELECT id FROM run) AND c.tool = 'chatgpt'),
          ARRAY[33.33, 33.33, 33.34]::numeric[], 'a three-way split of 100.00 rounds by largest remainder');
SELECT is((SELECT method || ':' || target_type || ':' || team FROM public.cost_assignment a JOIN public.charge c ON c.org_id = a.org_id AND c.id = a.charge_id
           WHERE a.run_id = (SELECT id FROM run) AND c.tool = 'api'),
          'direct:team:Platform', 'a line naming its team is assigned directly');
SELECT is((SELECT method FROM public.cost_assignment a JOIN public.charge c ON c.org_id = a.org_id AND c.id = a.charge_id
           WHERE a.run_id = (SELECT id FROM run) AND c.charge_category = 'Tax'),
          'unassigned', 'tax has no v0 rule and is unassigned');
SELECT is((SELECT count(DISTINCT calc_version) FROM public.cost_assignment WHERE run_id = (SELECT id FROM run)), 1::bigint,
          'one calc_version per run');

-- Re-running gives the same amounts (determinism).
CREATE TEMP TABLE run2 AS SELECT public.run_assignment_v0('org_a', '2026-10-01', '2026-10-31') AS id;
SELECT is(
  (SELECT array_agg(a.charge_id::text || coalesce(a.person_id::text, '-') || a.assigned_cost ORDER BY 1)
   FROM public.cost_assignment a WHERE a.run_id = (SELECT id FROM run)),
  (SELECT array_agg(a.charge_id::text || coalesce(a.person_id::text, '-') || a.assigned_cost ORDER BY 1)
   FROM public.cost_assignment a WHERE a.run_id = (SELECT id FROM run2)),
  'assignment v0 is deterministic');

-- Direct writes that break conservation are refused. The triggers are
-- deferred to commit; this test never commits, so check them per statement.
SET CONSTRAINTS ALL IMMEDIATE;
SELECT throws_ok(
  $$INSERT INTO public.cost_assignment (org_id, run_id, calc_version, charge_id, method, target_type, assigned_cost, currency, confidence)
    SELECT 'org_a', gen_random_uuid(), 'manual', id, 'unassigned', 'unattributed', effective_cost - 0.01, billing_currency, 'low'
    FROM public.charge WHERE org_id = 'org_a' AND tool = 'api'$$,
  '23514', NULL, 'assignments that do not sum to the charge are refused');
SELECT throws_ok(
  $$UPDATE public.charge SET billed_cost = billed_cost + 1, effective_cost = effective_cost + 1 WHERE org_id = 'org_a' AND tool = 'api'$$,
  '23514', NULL, 'changing a charge so its invoice no longer balances is refused');
SELECT throws_ok(
  $$UPDATE public.invoice SET total = total + 0.01 WHERE org_id = 'org_a' AND invoice_number = 'INV-ANT-1001'$$,
  '23514', NULL, 'changing an invoice total without its lines is refused');
SELECT throws_ok(
  $$INSERT INTO public.invoice (org_id, billing_account_id, invoice_issuer_party_id, invoice_number, issued_on,
                                billing_period_start, billing_period_end, total, currency, evidence_raw_id)
    SELECT org_id, billing_account_id, invoice_issuer_party_id, 'EMPTY-1', issued_on, billing_period_start,
           billing_period_end, 5, currency, evidence_raw_id
    FROM public.invoice WHERE org_id = 'org_a' AND invoice_number = 'INV-OAI-77'$$,
  '23514', NULL, 'an invoice with a total but no charges is refused');

SET CONSTRAINTS ALL DEFERRED;

-- A correction line references the charge it corrects.
SELECT is(public.pilot_ingest('org_a', jsonb_build_object(
  'manifest', test_helpers.manifest('generic_invoice_csv', 'inv-openai-nov'),
  'invoices', $j$[{"invoice_issuer":"OpenAI","invoice_number":"INV-OAI-78","issued_on":"2026-12-02",
    "billing_period_start":"2026-11-01","billing_period_end":"2026-11-30","currency":"USD","total":"75.00","lines":[
     {"line_number":1,"charge_category":"Purchase","charge_frequency":"recurring","price_type":"seat_fee","tool":"chatgpt",
      "plan_name":"Business","pricing_quantity":"4","pricing_unit":"seat_month","unit_price":"25.00","billed_cost":"100.00"},
     {"line_number":2,"description":"Seat removed in October","charge_category":"Credit","charge_frequency":"one_time",
      "corrects_invoice_number":"INV-OAI-77","corrects_line_number":"1","billed_cost":"-25.00"}]}]$j$::jsonb))
  ->> 'charges', '2', 'an invoice with a correction line loads');
SELECT is((SELECT c.charge_class FROM public.charge c WHERE c.org_id = 'org_a' AND c.corrects_charge_id IS NOT NULL),
          'Correction', 'the correction is linked to the charge it corrects');

-- ---------------------------------------------------------------------------
-- 4. Report
-- ---------------------------------------------------------------------------
CREATE TEMP TABLE rep_id AS
  SELECT public.build_pilot_report('org_a', '2026-10-01', '2026-10-31', (SELECT id FROM run),
                                   'tickets resolved', 400, NULL) AS id;
CREATE TEMP TABLE rep AS SELECT report FROM public.report_snapshot WHERE id = (SELECT id FROM rep_id);

SELECT is((SELECT (report -> 'totals' ->> 'invoice_total')::numeric FROM rep), 1390.00::numeric, 'report invoice total');
SELECT is((SELECT (report -> 'totals' ->> 'billed_cost')::numeric FROM rep), 1390.00::numeric, 'report charge total');
SELECT is((SELECT (report -> 'gate' ->> 'reconciled_to_the_cent')::boolean FROM rep), true, 'report reconciles to the invoices');
SELECT is((SELECT report -> 'by_vendor' FROM rep),
          '[{"cost": 1290.00, "vendor": "Anthropic"}, {"cost": 100.00, "vendor": "OpenAI"}]'::jsonb, 'spend by vendor');
SELECT is((SELECT report -> 'by_model_maker' FROM rep),
          '[{"cost": 1150.00, "publisher": "Anthropic"}, {"cost": 140.00, "publisher": "Not stated"}, {"cost": 100.00, "publisher": "OpenAI"}]'::jsonb,
          'spend by model maker');
SELECT is((SELECT (report -> 'unassigned' ->> 'cost')::numeric FROM rep), 170.00::numeric, 'unassigned = tax + unmatched seat share');
SELECT is((SELECT (report -> 'unassigned' ->> 'share')::numeric FROM rep), 0.1223::numeric, 'unassigned share');
SELECT is((SELECT (report -> 'gate' ->> 'unassigned_share_at_most_20pct')::boolean FROM rep), true, 'unassigned gate passes');
SELECT is((SELECT sum((t ->> 'cost')::numeric) FROM rep, jsonb_array_elements(report -> 'by_team') t), 1390.00::numeric,
          'team totals add up to total spend');
SELECT is((SELECT (t ->> 'cost')::numeric FROM rep, jsonb_array_elements(report -> 'by_team') t WHERE t ->> 'team' = 'Platform'),
          1000.00::numeric, 'Platform team cost');
SELECT is((SELECT array_agg(x ->> 'email' || ':' || (x ->> 'tool') || ':' || (x ->> 'status') ORDER BY 1)
           FROM rep, jsonb_array_elements(report -> 'idle_seats') x),
          ARRAY['carol@acme.test:chatgpt:idle', 'carol@acme.test:claude_app:idle', 'erin@acme.test:claude_app:idle'],
          'idle seats: explicit zero and no rows count; NULL measures do not');
SELECT is((SELECT (report -> 'coverage' ->> 'identities_seen')::int FROM rep), 8, 'identities seen in usage (one per vendor account)');
SELECT is((SELECT (report -> 'coverage' ->> 'identities_matched')::int FROM rep), 7, 'identities matched by email');
SELECT is((SELECT (report -> 'coverage' ->> 'spend_with_usage_data')::numeric FROM rep), 250.00::numeric,
          'coverage counts spend on tools that have usage data');
SELECT is((SELECT (report -> 'unit_metric' ->> 'marginal_per_unit')::numeric FROM rep), 2.5000::numeric, 'marginal cost per unit');
SELECT is((SELECT (report -> 'unit_metric' ->> 'fully_loaded_per_unit')::numeric FROM rep), 3.4750::numeric, 'fully loaded cost per unit');

SELECT is((SELECT bool_and((c ->> 'pass')::boolean) FROM jsonb_array_elements(
             public.pilot_conservation_check('org_a', '2026-10-01', '2026-10-31', (SELECT id FROM run)) -> 'checks') c),
          true, 'conservation check passes for the October run');
SELECT is((SELECT jsonb_array_length(public.pilot_conservation_check('org_a', '2026-10-01', '2026-10-31', (SELECT id FROM run)) -> 'checks')),
          3, 'three invariants are checked');
SELECT is((SELECT c ->> 'pass' FROM jsonb_array_elements(
             public.pilot_conservation_check('org_a', '2026-10-01', '2026-11-30', (SELECT id FROM run)) -> 'checks') c
           WHERE c ->> 'invariant' = 'run_covers_every_charge'),
          'false', 'a run that misses charges in the period fails the coverage check');

SELECT throws_ok($$SELECT public.build_pilot_report('org_a', '2026-10-01', '2026-11-30', (SELECT id FROM run))$$,
                 '22023', NULL, 'a report refuses a run that does not cover every charge in its period');

-- ---------------------------------------------------------------------------
-- 5. Audit log and snapshots are append-only
-- ---------------------------------------------------------------------------
SELECT ok((SELECT count(*) >= 8 FROM public.audit_events WHERE org_id = 'org_a'), 'loads, runs and reports are audited');
SELECT is(public.verify_audit_chain('org_a'), NULL::bigint, 'audit chain verifies');
SELECT throws_ok($$UPDATE public.audit_events SET action = 'x' WHERE org_id = 'org_a'$$, '42501', NULL, 'owner cannot edit audit events');
SELECT throws_ok($$DELETE FROM public.audit_events WHERE org_id = 'org_a'$$, '42501', NULL, 'owner cannot delete audit events');
SELECT throws_ok($$INSERT INTO public.audit_events (org_id, seq, action, entity_type, hash) VALUES ('org_a', 99, 'x', 'x', 'x')$$,
                 '42501', NULL, 'audit events cannot be inserted directly');
SELECT throws_ok($$UPDATE public.report_snapshot SET report = '{}' WHERE org_id = 'org_a'$$, '42501', NULL, 'report snapshots cannot be edited');
RESET ROLE;
SELECT throws_ok($$UPDATE public.audit_events SET action = 'x' WHERE org_id = 'org_a'$$, '42501', NULL,
                 'even the table owner cannot edit audit events');
ALTER TABLE public.audit_events DISABLE TRIGGER audit_events_append_only;
UPDATE public.audit_events SET payload = '{"tampered":true}' WHERE org_id = 'org_a' AND seq = 2;
ALTER TABLE public.audit_events ENABLE TRIGGER audit_events_append_only;
SELECT is(public.verify_audit_chain('org_a'), 2::bigint, 'tampering is detected at the edited row');

-- ---------------------------------------------------------------------------
-- 6. RLS: other tenants, viewers, analysts, anon
-- ---------------------------------------------------------------------------
SET LOCAL ROLE authenticated;
SELECT test_helpers.login('bbbbbbbb-0000-0000-0000-000000000001');
SELECT is((SELECT count(*) FROM public.raw_manifest    WHERE org_id = 'org_a'), 0::bigint, 'B cannot see A raw_manifest');
SELECT is((SELECT count(*) FROM public.party           WHERE org_id = 'org_a'), 0::bigint, 'B cannot see A party');
SELECT is((SELECT count(*) FROM public.billing_account WHERE org_id = 'org_a'), 0::bigint, 'B cannot see A billing_account');
SELECT is((SELECT count(*) FROM public.contract        WHERE org_id = 'org_a'), 0::bigint, 'B cannot see A contract');
SELECT is((SELECT count(*) FROM public.offering        WHERE org_id = 'org_a'), 0::bigint, 'B cannot see A offering');
SELECT is((SELECT count(*) FROM public.price_component WHERE org_id = 'org_a'), 0::bigint, 'B cannot see A price_component');
SELECT is((SELECT count(*) FROM public.person          WHERE org_id = 'org_a'), 0::bigint, 'B cannot see A person');
SELECT is((SELECT count(*) FROM public.identity        WHERE org_id = 'org_a'), 0::bigint, 'B cannot see A identity');
SELECT is((SELECT count(*) FROM public.entitlement     WHERE org_id = 'org_a'), 0::bigint, 'B cannot see A entitlement');
SELECT is((SELECT count(*) FROM public.invoice         WHERE org_id = 'org_a'), 0::bigint, 'B cannot see A invoice');
SELECT is((SELECT count(*) FROM public.charge          WHERE org_id = 'org_a'), 0::bigint, 'B cannot see A charge');
SELECT is((SELECT count(*) FROM public.consumption     WHERE org_id = 'org_a'), 0::bigint, 'B cannot see A consumption');
SELECT is((SELECT count(*) FROM public.cost_assignment WHERE org_id = 'org_a'), 0::bigint, 'B cannot see A cost_assignment');
SELECT is((SELECT count(*) FROM public.report_snapshot WHERE org_id = 'org_a'), 0::bigint, 'B cannot see A report_snapshot');
SELECT is((SELECT count(*) FROM public.audit_events    WHERE org_id = 'org_a'), 0::bigint, 'B cannot see A audit_events');
SELECT is((SELECT count(*) FROM public.unmatched_identity WHERE org_id = 'org_a'), 0::bigint, 'B cannot see A unmatched identities');

SELECT throws_ok($$INSERT INTO public.party (org_id, name) VALUES ('org_a', 'Evil')$$, '42501', NULL, 'B cannot write into org A');
SELECT is(test_helpers.affected($$UPDATE public.charge SET description = 'x' WHERE org_id = 'org_a'$$), 0, 'B cannot update A charges');
SELECT is(test_helpers.affected($$DELETE FROM public.invoice WHERE org_id = 'org_a'$$), 0, 'B cannot delete A invoices');
SELECT throws_ok($$SELECT public.pilot_ingest('org_a', jsonb_build_object('manifest', test_helpers.manifest('seat_inventory_csv', 'b-into-a')))$$,
                 '42501', NULL, 'B cannot load files into org A');
SELECT throws_ok($$SELECT public.verify_audit_chain('org_a')$$, '42501', NULL, 'B cannot read A''s audit chain');
SELECT throws_ok($$SELECT public.pilot_conservation_check('org_a', '2026-10-01', '2026-10-31')$$, '42501', NULL,
                 'B cannot run A''s conservation check');
-- Composite keys: a row in org B cannot point at a row in org A even with a known id.
RESET ROLE;
SELECT set_config('test.a_party', (SELECT id::text FROM public.party WHERE org_id = 'org_a' AND name = 'Anthropic'), true);
SET LOCAL ROLE authenticated;
SELECT throws_ok(
  $$INSERT INTO public.billing_account (org_id, invoice_issuer_party_id, billing_currency)
    VALUES ('org_b', current_setting('test.a_party')::uuid, 'USD')$$,
  '23503', NULL, 'B cannot reference an org A party by id');
RESET ROLE;

SET LOCAL ROLE authenticated;
SELECT test_helpers.login('aaaaaaaa-0000-0000-0000-000000000002');
SELECT ok((SELECT count(*) > 0 FROM public.charge WHERE org_id = 'org_a'), 'viewer reads charges');
SELECT ok((SELECT count(*) > 0 FROM public.report_snapshot WHERE org_id = 'org_a'), 'viewer reads reports');
SELECT throws_ok($$INSERT INTO public.person (org_id, email) VALUES ('org_a', 'x@acme.test')$$, '42501', NULL, 'viewer cannot write');
SELECT throws_ok($$SELECT public.run_assignment_v0('org_a', '2026-10-01', '2026-10-31')$$, '42501', NULL, 'viewer cannot run assignment');

SELECT test_helpers.login('aaaaaaaa-0000-0000-0000-000000000003');
SELECT throws_ok($$SELECT public.build_pilot_report('org_a', '2026-10-01', '2026-10-31', gen_random_uuid())$$, '42501', NULL,
                 'analyst cannot build reports');
RESET ROLE;

SET LOCAL ROLE anon;
SELECT throws_ok($$SELECT count(*) FROM public.charge$$, '42501', NULL, 'anon cannot read charges');
SELECT throws_ok($$SELECT public.pilot_ingest('org_a', '{}')$$, '42501', NULL, 'anon cannot call pilot_ingest');
RESET ROLE;

SELECT is((SELECT count(*) FROM pg_policies WHERE schemaname = 'public' AND tablename = 'requests' AND cmd = 'DELETE'), 0::bigint,
          'the demo-reset delete policy on requests is gone');

-- A FinOps snapshot of the same period (newer) is not a pilot report's predecessor.
INSERT INTO public.report_snapshot (org_id, period_start, period_end, kind, calc_version, report, content_hash, currency, persons_total, created_at)
VALUES ('org_a', '2026-10-01', '2026-10-31', 'finops', 'finops-test', '{}', encode(extensions.digest('{}', 'sha256'), 'hex'), 'USD', 0,
        now() + interval '1 hour');
SET LOCAL ROLE authenticated;
SELECT test_helpers.login('aaaaaaaa-0000-0000-0000-000000000001');
CREATE TEMP TABLE rep_again AS
  SELECT public.build_pilot_report('org_a', '2026-10-01', '2026-10-31', (SELECT id FROM run), 'tickets resolved', 400, NULL) AS id;
RESET ROLE;
SELECT is((SELECT p.kind FROM public.report_snapshot s JOIN public.report_snapshot p ON p.id = s.supersedes_id
           WHERE s.id = (SELECT id FROM rep_again)), 'pilot',
          'a rebuilt pilot report supersedes a pilot report, never a FinOps snapshot');

SELECT * FROM finish();
ROLLBACK;
