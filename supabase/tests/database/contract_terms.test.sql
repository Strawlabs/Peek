-- Phase 1 W3.6: the contract-terms form backend. See
-- 20270106000000_contract_terms.sql. Saving and amending an order form, price
-- history, validation, reading it back, and the estimated seat cost it gives
-- the early spend view (price book first, then the contract, then the last
-- invoiced rate).
BEGIN;
CREATE EXTENSION IF NOT EXISTS pgtap WITH SCHEMA extensions;

SELECT plan(27);

INSERT INTO auth.users (id, email, raw_user_meta_data) VALUES
  ('c7c7c7c7-0000-0000-0000-000000000001', 'owner@ct.test', '{}'),
  ('c7c7c7c7-0000-0000-0000-000000000002', 'analyst@ct.test', '{}');
INSERT INTO public.organizations (id, name) VALUES ('org_ct', 'Contract Org');
INSERT INTO public.org_members (org_id, user_id, role) VALUES
  ('org_ct', 'c7c7c7c7-0000-0000-0000-000000000001', 'owner'),
  ('org_ct', 'c7c7c7c7-0000-0000-0000-000000000002', 'analyst');

-- The estimated seat line of a month's spend view: "amount/basis/note".
CREATE FUNCTION pg_temp.seat_estimate(m date) RETURNS text LANGUAGE plpgsql AS $$
DECLARE v_snap uuid := public.build_spend_view('org_ct', m);
BEGIN
  RETURN (SELECT coalesce(l.amount::numeric(20,2)::text, '-') || '/' || coalesce(l.price_basis, '-') || '/' || coalesce(l.note, '-')
          FROM public.spend_view_line l WHERE l.org_id = 'org_ct' AND l.snapshot_id = v_snap AND l.category = 'seats');
END $$;

SELECT set_config('request.jwt.claims', json_build_object('sub', 'c7c7c7c7-0000-0000-0000-000000000001', 'role', 'authenticated')::text, true);
SET LOCAL ROLE authenticated;
SELECT public.pilot_ingest('org_ct', jsonb_build_object(
  'manifest', jsonb_build_object('source_kind', 'seat_inventory_csv', 'schema_version', 'seat_inventory.v1', 'file_name', 'seats.csv',
                                 'sha256', repeat('c', 64), 'byte_size', 100, 'row_count', 2),
  'seats', $j$[
    {"vendor":"Anthropic","tool":"claude_app","plan_name":"Enterprise","email":"alice@ct.test","effective_from":"2026-10-01"},
    {"vendor":"Anthropic","tool":"claude_app","plan_name":"Enterprise","email":"bob@ct.test","effective_from":"2026-10-01"}]$j$::jsonb))
  ->> 'seats' AS seats \gset

SELECT is(pg_temp.seat_estimate('2026-10-01'),
  '-/-/no seat price: add one to the price book or the contract terms, or it is taken from the first invoice',
  'before any terms, two seats have no price');

-- ---------------------------------------------------------------------------
-- 1. Saving an order form
-- ---------------------------------------------------------------------------
SELECT public.contract_terms_save('org_ct', $j${"vendor":"Anthropic","term_start":"2026-10-01","term_end":"2027-09-30",
  "auto_renew":true,"payment_terms":"annual_upfront","commitment":{"amount":"120000.00","currency":"usd"},
  "seats":[{"tool":"Claude_App","plan_name":"Enterprise","unit_price":"60.00","currency":"USD"}],
  "usage_discounts":[{"tool":"anthropic_api","pct":"5"}]}$j$::jsonb) AS k \gset
RESET ROLE;

SELECT is((SELECT (source, term_start, term_end, auto_renew, payment_terms, commit_amount, commit_currency)::text
           FROM public.contract WHERE id = :'k'),
  '(order_form,2026-10-01,2027-09-30,t,annual_upfront,120000.00,USD)', 'the order form keeps the term, renewal, payment terms and commitment');
SELECT is((SELECT b.external_id FROM public.contract k JOIN public.billing_account b ON b.org_id = k.org_id AND b.id = k.billing_account_id
           WHERE k.id = :'k'), 'default', 'on the vendor''s default account (the one the seat file created)');
SELECT is((SELECT array_agg((o.tool, o.kind, o.plan_name, pc.type, pc.unit, pc.rate, pc.currency, pc.effective_from, pc.effective_to)::text ORDER BY pc.type)
           FROM public.offering o JOIN public.price_component pc ON pc.org_id = o.org_id AND pc.offering_id = o.id
           WHERE o.contract_id = :'k')::text,
  '{"(claude_app,seat_plan,Enterprise,seat_fee,seat_month,60.00,USD,2026-10-01,)","(anthropic_api,api,\"\",usage_discount,percent,5,,2026-10-01,)"}',
  'a seat_fee per seat-month and a 5% usage discount, both from the term start');
SELECT is((SELECT count(*)::int FROM public.audit_events WHERE org_id = 'org_ct' AND action = 'contract.terms_saved'), 1,
  'saving is audited');

SET LOCAL ROLE authenticated;
SELECT is(pg_temp.seat_estimate('2026-10-01'),
  '120.00/contract/estimated from contract (order form from 2026-10-01, price from 2026-10-01)',
  'the estimate is 2 seats × $60, labelled estimated from contract');

-- The price book is the explicit override; retiring it falls back to the contract.
SELECT public.seat_price_add('org_ct', 'Anthropic', 'claude_app', 'Enterprise', '', 55, 'USD', 'contract', 'renewal quote',
  '2026-10-01') AS book \gset
SELECT is(pg_temp.seat_estimate('2026-10-01'), '110.00/contract/renewal quote', 'a price-book entry wins over the order form');
SELECT public.seat_price_retire('org_ct', :'book');
SELECT is(split_part(pg_temp.seat_estimate('2026-10-01'), '/', 1), '120.00', 'retired, the order form applies again');

-- ---------------------------------------------------------------------------
-- 2. Amending: a new price closes the old one the day before
-- ---------------------------------------------------------------------------
SELECT is(public.contract_terms_save('org_ct', jsonb_build_object('contract_id', :'k', 'term_start', '2026-10-01',
  'term_end', '2027-09-30', 'seats', jsonb_build_array(jsonb_build_object('tool', 'claude_app', 'plan_name', 'Enterprise',
  'unit_price', '65.00', 'currency', 'USD', 'effective_from', '2027-01-01')))), :'k'::uuid, 'an amendment keeps the contract');
SELECT is(split_part(pg_temp.seat_estimate('2026-12-01'), '/', 1), '120.00', 'December is still priced at $60');
SELECT is(pg_temp.seat_estimate('2027-01-01'),
  '130.00/contract/estimated from contract (order form from 2026-10-01, price from 2027-01-01)', 'January at $65');
SELECT is(split_part(pg_temp.seat_estimate('2027-10-01'), '/', 2), '-', 'after the term ends the contract prices nothing');
SELECT is(public.contract_terms_save('org_ct', jsonb_build_object('contract_id', :'k', 'term_start', '2026-10-01',
  'term_end', '2027-09-30', 'seats', jsonb_build_array(jsonb_build_object('tool', 'claude_app', 'plan_name', 'Enterprise',
  'unit_price', '65.00', 'currency', 'USD', 'effective_from', '2027-02-01')))), :'k'::uuid, 'saving the same price again');
RESET ROLE;
SELECT is((SELECT array_agg((pc.rate, pc.effective_from, pc.effective_to)::text ORDER BY pc.effective_from)
           FROM public.price_component pc JOIN public.offering o ON o.org_id = pc.org_id AND o.id = pc.offering_id
           WHERE o.contract_id = :'k' AND pc.type = 'seat_fee')::text,
  '{"(60.00,2026-10-01,2026-12-31)","(65.00,2027-01-01,)"}', 'the price history: $60 to 31 December, $65 from 1 January; an unchanged price adds nothing');
SELECT is((SELECT (commit_amount, payment_terms, auto_renew)::text FROM public.contract WHERE id = :'k'),
  '(120000.00,annual_upfront,t)', 'fields an amendment does not send are kept');

-- ---------------------------------------------------------------------------
-- 3. Validation and access
-- ---------------------------------------------------------------------------
SET LOCAL ROLE authenticated;
SELECT throws_ok($$SELECT public.contract_terms_save('org_ct', '{"vendor":"Anthropic","term_start":"2026-10-01"}')$$,
  '23505', NULL, 'a second order form for the same account and start is refused (amend it instead)');
SELECT throws_ok(format($$SELECT public.contract_terms_save('org_ct', '{"contract_id":"%s","term_start":"2026-11-01"}')$$, :'k'),
  '22023', NULL, 'an order form''s start date cannot change');
SELECT throws_ok(format($$SELECT public.contract_terms_save('org_ct', '{"contract_id":"%s","term_start":"2026-10-01","term_end":"2027-09-30",
  "seats":[{"tool":"claude_app","plan_name":"Enterprise","unit_price":"70","currency":"USD","effective_from":"2026-12-01"}]}')$$, :'k'),
  '22023', NULL, 'a price cannot start before the latest price for the same seat');
SELECT throws_ok(format($$SELECT public.contract_terms_save('org_ct', '{"contract_id":"%s","term_start":"2026-10-01","term_end":"2027-09-30",
  "seats":[{"tool":"claude_app","unit_price":"70","currency":"USD","effective_from":"2027-12-01"}]}')$$, :'k'),
  '22023', NULL, 'a price must start inside the term');
SELECT throws_ok($$SELECT public.contract_terms_save('org_ct', '{"vendor":"OpenAI","term_start":"2026-10-01",
  "usage_discounts":[{"tool":"openai_api","pct":"0"}]}')$$, '22023', NULL, 'a discount is more than 0%');
SELECT throws_ok($$SELECT public.contract_terms_save('org_ct', '{"vendor":"OpenAI","term_start":"next week"}')$$,
  '22023', NULL, 'dates must be dates');
SELECT throws_ok($$SELECT public.contract_terms_save('org_ct', '{"vendor":"OpenAI","term_start":"2026-10-01",
  "seats":[{"tool":"chatgpt","unit_price":"-1","currency":"USD"}]}')$$, '22023', NULL, 'a seat price is not negative');
SELECT throws_ok($$SELECT public.contract_terms_save('org_ct', '{"vendor":"OpenAI","term_start":"2026-10-01","commitment":{"amount":"5"}}')$$,
  '22023', NULL, 'a commitment needs a currency');

SELECT is(jsonb_array_length(public.contract_terms('org_ct') -> 0 -> 'prices'), 3, 'contract_terms returns every price, history included');
SELECT is(public.contract_terms('org_ct') -> 0 -> 'commitment', '{"amount": 120000.00, "currency": "USD"}'::jsonb, 'and the commitment');

SELECT set_config('request.jwt.claims', json_build_object('sub', 'c7c7c7c7-0000-0000-0000-000000000002', 'role', 'authenticated')::text, true);
SELECT throws_ok($$SELECT public.contract_terms_save('org_ct', '{"vendor":"OpenAI","term_start":"2026-10-01"}')$$,
  '42501', NULL, 'an analyst cannot save contract terms');
SELECT is(public.contract_terms('org_ct') -> 0 ->> 'vendor', 'Anthropic', 'but can read them');
RESET ROLE;

SELECT * FROM finish();
ROLLBACK;
