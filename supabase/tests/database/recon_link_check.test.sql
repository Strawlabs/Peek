-- Phase 1 W4.3: billing_account_link refuses a provider account of another
-- vendor. See 20270108000000_recon_link_check.sql.
BEGIN ISOLATION LEVEL REPEATABLE READ;
CREATE EXTENSION IF NOT EXISTS pgtap WITH SCHEMA extensions;

SELECT plan(7);

INSERT INTO auth.users (id, email, raw_user_meta_data) VALUES
  ('1c1c1c1c-0000-0000-0000-000000000001', 'owner@lk.test', '{}'),
  ('1c1c1c1c-0000-0000-0000-000000000002', 'analyst@lk.test', '{}');
INSERT INTO public.organizations (id, name) VALUES ('org_lk', 'Link Org');
INSERT INTO public.org_members (org_id, user_id, role) VALUES
  ('org_lk', '1c1c1c1c-0000-0000-0000-000000000001', 'owner'),
  ('org_lk', '1c1c1c1c-0000-0000-0000-000000000002', 'analyst');

CREATE FUNCTION pg_temp.invoice(label text, issuer text, num text, acct text, provider text) RETURNS text LANGUAGE sql AS $$
  SELECT public.pilot_ingest('org_lk', jsonb_build_object(
    'manifest', jsonb_build_object('source_kind', 'generic_invoice_csv', 'schema_version', 'generic_invoice.v1', 'file_name', label || '.csv',
      'sha256', encode(extensions.digest(label, 'sha256'), 'hex'), 'byte_size', 100, 'row_count', 1),
    'invoices', jsonb_build_array(jsonb_build_object('invoice_issuer', issuer, 'account_external_id', acct, 'invoice_number', num,
      'issued_on', '2026-11-30', 'billing_period_start', '2026-11-01', 'billing_period_end', '2026-11-30', 'currency', 'USD', 'total', '10.00',
      'lines', jsonb_build_array(jsonb_strip_nulls(jsonb_build_object('line_number', 1, 'description', 'API usage', 'charge_category', 'Usage',
        'charge_type', 'usage', 'charge_frequency', 'usage_based', 'billed_cost', '10.00', 'provider', provider)))))))->> 'status';
$$;

SELECT set_config('request.jwt.claims', json_build_object('sub', '1c1c1c1c-0000-0000-0000-000000000001', 'role', 'authenticated')::text, true);
SET LOCAL ROLE authenticated;
SELECT public.connector_register('org_lk', 'anthropic', 'anthropic_console', 'Console', 'api_key', 'sk-ant-admin01-…1c1c',
  repeat('c', 64), 'org_LK', '[{"adapter":"analytics_cost","status":"ok"}]') AS conn \gset
SELECT pg_temp.invoice('lk-ant', 'Anthropic', 'LK-A', 'acct-ant', NULL) AS s1 \gset
SELECT pg_temp.invoice('lk-oai', 'OpenAI', 'LK-O', 'acct-oai', NULL) AS s2 \gset
SELECT pg_temp.invoice('lk-mkt', 'Cloud Marketplace', 'LK-M', 'acct-mkt', 'Anthropic') AS s3 \gset
RESET ROLE;

SELECT id AS pa FROM public.provider_account WHERE org_id = 'org_lk' \gset
SELECT billing_account_id AS ba_ant FROM public.invoice WHERE org_id = 'org_lk' AND invoice_number = 'LK-A' \gset
SELECT billing_account_id AS ba_oai FROM public.invoice WHERE org_id = 'org_lk' AND invoice_number = 'LK-O' \gset
SELECT billing_account_id AS ba_mkt FROM public.invoice WHERE org_id = 'org_lk' AND invoice_number = 'LK-M' \gset

SELECT is(ARRAY[:'s1', :'s2', :'s3'], ARRAY['loaded', 'loaded', 'loaded'], 'fixture: three invoices loaded');

SET LOCAL ROLE authenticated;
SELECT throws_ok(format($q$SELECT public.billing_account_link('org_lk', %L, %L)$q$, :'ba_oai', :'pa'), '23514',
  'this provider account belongs to another vendor than the invoice''s', 'an OpenAI invoice cannot link to the Anthropic account');
SELECT lives_ok(format($q$SELECT public.billing_account_link('org_lk', %L, %L)$q$, :'ba_ant', :'pa'),
  'an Anthropic invoice links to the Anthropic account');
SELECT lives_ok(format($q$SELECT public.billing_account_link('org_lk', %L, %L)$q$, :'ba_mkt', :'pa'),
  'a reseller invoice whose lines are provided by Anthropic links to it');
SELECT is((SELECT count(*)::int FROM public.audit_events WHERE org_id = 'org_lk' AND action = 'recon.account_linked'), 2,
  'only the two accepted links are audited');

SELECT set_config('request.jwt.claims', json_build_object('sub', '1c1c1c1c-0000-0000-0000-000000000002', 'role', 'authenticated')::text, true);
SELECT throws_ok(format($q$SELECT public.billing_account_link('org_lk', %L, %L)$q$, :'ba_ant', :'pa'), '42501',
  NULL, 'an analyst cannot link');
RESET ROLE;

SELECT ok((SELECT provider_account_id IS NULL FROM public.billing_account WHERE org_id = 'org_lk' AND id = :'ba_oai'),
  'the refused link left the OpenAI billing account unlinked');

SELECT * FROM finish();
ROLLBACK;
