-- Seat-fee assignment after normaliser v3: the Anthropic primary pull has no
-- actor, so per-person usage comes from actor_attribution (assignment v0.2).
-- Covers: the split, no double counting with the primary rows, the fallback
-- for days the actor pull did not cover, revisions, and the other sources.
BEGIN;
CREATE EXTENSION IF NOT EXISTS pgtap WITH SCHEMA extensions;

SELECT plan(14);

INSERT INTO auth.users (id, email, raw_user_meta_data) VALUES
  ('c3c3c3c3-0000-0000-0000-000000000001', 'owner@seat.test', '{}');
INSERT INTO public.organizations (id, name) VALUES ('org_seat', 'Seat Org');
INSERT INTO public.org_members (org_id, user_id, role) VALUES ('org_seat', 'c3c3c3c3-0000-0000-0000-000000000001', 'owner');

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
-- One primary usage row (no actor) and the actor pull for the same day.
CREATE FUNCTION test_helpers.usage_row(d text, tokens int) RETURNS jsonb LANGUAGE sql AS $$
  SELECT jsonb_build_object('usage_date', d, 'tool', 'claude_app', 'product', 'chat', 'model', 'claude-sonnet',
    'service_tier', 'standard', 'actor_email', null, 'actor_subject', null, 'actor_kind', null,
    'input_tokens', tokens, 'output_tokens', 0, 'consumed_quantity', tokens::text, 'consumed_unit', 'tokens',
    'mapping_version', 3, 'attrs', '{}'::jsonb, 'dedupe_key', d || '|claude-sonnet|chat|||standard');
$$;
CREATE FUNCTION test_helpers.attr_row(d text, email text, input int, output int) RETURNS jsonb LANGUAGE sql AS $$
  SELECT jsonb_build_object('usage_date', d, 'tool', 'claude_app', 'product', 'chat', 'model', 'claude-sonnet',
    'actor_email', email, 'actor_subject', email, 'actor_kind', 'user', 'input_tokens', input, 'output_tokens', output,
    'mapping_version', 3, 'attrs', '{"actor_type":"user_actor"}'::jsonb, 'dedupe_key', d || '|' || email || '|claude-sonnet|chat||');
$$;
CREATE FUNCTION test_helpers.batch(sha text, usage jsonb, attribution jsonb) RETURNS jsonb LANGUAGE sql AS $$
  SELECT jsonb_build_object('family', 'claude_enterprise',
    'manifest', jsonb_build_object('sha256', sha, 'file_name', 'Anthropic API', 'period_start', '2026-10-01',
                                   'period_end', '2026-10-31', 'row_count', 1),
    'usage', usage, 'costs', '[]'::jsonb, 'attribution', attribution, 'complete_through', '2026-12-06T09:00:00Z');
$$;
CREATE FUNCTION test_helpers.split(run uuid) RETURNS text LANGUAGE sql AS $$
  SELECT string_agg(coalesce(p.email, '(unassigned)') || '=' || a.assigned_cost || '/' || coalesce(a.basis_qty::text, '-'),
                    ', ' ORDER BY p.email NULLS LAST)
  FROM public.cost_assignment a
  JOIN public.charge c ON c.org_id = a.org_id AND c.id = a.charge_id
  LEFT JOIN public.person p ON p.org_id = a.org_id AND p.id = a.person_id
  WHERE a.org_id = 'org_seat' AND a.run_id = run AND c.tool = 'claude_app';
$$;
GRANT EXECUTE ON ALL FUNCTIONS IN SCHEMA test_helpers TO authenticated;

SET LOCAL ROLE authenticated;
SELECT test_helpers.login('c3c3c3c3-0000-0000-0000-000000000001');

-- Invoice (seats $100) and seats for alice (Engineering) and bob (Sales).
SELECT is(public.pilot_ingest('org_seat', jsonb_build_object(
  'manifest', test_helpers.manifest('generic_invoice_csv', 'seat-inv'),
  'invoices', $j$[{"invoice_issuer":"Anthropic","invoice_number":"INV-SEAT-1","issued_on":"2026-11-01",
    "billing_period_start":"2026-10-01","billing_period_end":"2026-10-31","currency":"USD","total":"100.00","lines":[
     {"line_number":1,"description":"Claude Enterprise seats","charge_category":"Purchase","charge_frequency":"recurring",
      "price_type":"seat_fee","tool":"claude_app","plan_name":"Enterprise","publisher":"Anthropic",
      "pricing_quantity":"2","pricing_unit":"seat_month","unit_price":"50.00","billed_cost":"100.00"}]}]$j$::jsonb)) ->> 'status',
  'loaded', 'invoice loads');
SELECT is(public.pilot_ingest('org_seat', jsonb_build_object(
  'manifest', test_helpers.manifest('seat_inventory_csv', 'seat-seats'),
  'seats', $j$[
    {"vendor":"Anthropic","tool":"claude_app","plan_name":"Enterprise","email":"alice@seat.test","team":"Engineering","effective_from":"2026-09-01"},
    {"vendor":"Anthropic","tool":"claude_app","plan_name":"Enterprise","email":"bob@seat.test","team":"Sales","effective_from":"2026-09-01"}]$j$::jsonb))
  ->> 'seats', '2', 'seats load');

SELECT set_config('test.connector', public.connector_register('org_seat', 'anthropic', 'claude_enterprise', 'Seat Enterprise', 'api_key',
  'sk-ant-api01-…0000', repeat('e', 64), null, '[{"adapter":"analytics_usage","status":"ok"}]')::text, true);

-- Oct 3: primary 1000 tokens; actor pull alice 600+0, bob 200+0, contractor 200+0 (adds up to 1000).
SELECT is(public.connector_ingest('org_seat', current_setting('test.connector')::uuid, test_helpers.batch(repeat('1', 64),
  jsonb_build_array(test_helpers.usage_row('2026-10-03', 1000)),
  jsonb_build_array(test_helpers.attr_row('2026-10-03', 'alice@seat.test', 500, 100),
                    test_helpers.attr_row('2026-10-03', 'bob@seat.test', 150, 50),
                    test_helpers.attr_row('2026-10-03', 'contractor@other.test', 200, 0)))) ->> 'status',
  'loaded', 'v3 sync loads');
SELECT is((SELECT tool FROM public.actor_attribution WHERE org_id = 'org_seat' AND dedupe_key LIKE '2026-10-03|alice%'),
          'claude_app', 'attribution rows carry the tool');
SELECT ok((SELECT bool_and(identity_id IS NULL) FROM public.consumption WHERE org_id = 'org_seat' AND source_kind = 'anthropic_analytics_api'),
          'the primary rows name no person');

SELECT set_config('test.run1', public.run_assignment_v0('org_seat', '2026-10-01', '2026-10-31')::text, true);
SELECT is(test_helpers.split(current_setting('test.run1')::uuid),
          'alice@seat.test=60.00/600, bob@seat.test=20.00/200, (unassigned)=20.00/200',
          'the seat fee splits by the actor pull: 600/200 tokens to people, the unmatched contractor unassigned');
SELECT is((SELECT sum(basis_qty) FROM public.cost_assignment WHERE org_id = 'org_seat' AND run_id = current_setting('test.run1')::uuid),
          1000::numeric, 'the primary rows for a covered day are not counted again');
SELECT is((SELECT DISTINCT calc_version FROM public.cost_assignment WHERE org_id = 'org_seat' AND run_id = current_setting('test.run1')::uuid),
          'assign-v0.2', 'assignment is versioned v0.2');
SELECT is((SELECT DISTINCT a.team FROM public.cost_assignment a JOIN public.person p ON p.org_id = a.org_id AND p.id = a.person_id
           WHERE a.org_id = 'org_seat' AND a.run_id = current_setting('test.run1')::uuid AND p.email = 'bob@seat.test'),
          'Sales', 'the person''s team is carried onto the assignment');

-- Oct 4: primary 400 tokens and no actor rows (actor pull failed for that day).
SELECT is(public.connector_ingest('org_seat', current_setting('test.connector')::uuid, test_helpers.batch(repeat('2', 64),
  jsonb_build_array(test_helpers.usage_row('2026-10-04', 400)), '[]'::jsonb)) ->> 'status', 'loaded', 'a sync with no actor rows loads');
SELECT set_config('test.run2', public.run_assignment_v0('org_seat', '2026-10-01', '2026-10-31')::text, true);
SELECT is(test_helpers.split(current_setting('test.run2')::uuid),
          'alice@seat.test=42.86/600, bob@seat.test=14.28/200, (unassigned)=42.86/600',
          'a day the actor pull missed keeps its primary tokens, unassigned (200 contractor + 400 primary)');

-- A revised actor row replaces the old one in the basis.
SELECT is(public.connector_ingest('org_seat', current_setting('test.connector')::uuid, test_helpers.batch(repeat('3', 64),
  jsonb_build_array(test_helpers.usage_row('2026-10-03', 1000)),
  jsonb_build_array(test_helpers.attr_row('2026-10-03', 'alice@seat.test', 500, 100),
                    test_helpers.attr_row('2026-10-03', 'bob@seat.test', 350, 50),
                    test_helpers.attr_row('2026-10-03', 'contractor@other.test', 0, 0)))) ->> 'attribution_revised',
  '2', 'two actor rows are revised');
SELECT set_config('test.run3', public.run_assignment_v0('org_seat', '2026-10-01', '2026-10-31')::text, true);
SELECT is(test_helpers.split(current_setting('test.run3')::uuid),
          'alice@seat.test=42.86/600, bob@seat.test=28.57/400, (unassigned)=28.57/400',
          'only the current revision counts; a zero-token actor is left out');

-- Conservation still holds: every charge's assignments add up to the charge.
SELECT is((SELECT sum(assigned_cost) FROM public.cost_assignment WHERE org_id = 'org_seat' AND run_id = current_setting('test.run3')::uuid),
          100.00::numeric, 'the split adds up to the seat fee exactly');

SELECT * FROM finish();
ROLLBACK;
