-- Connect-once credentials: envelopes are stored and revoked only by owners and
-- admins who signed in recently, no client role can read them, key material is
-- immutable and can only be shredded, and rotation keeps the provider org.
BEGIN;
CREATE EXTENSION IF NOT EXISTS pgtap WITH SCHEMA extensions;

SELECT plan(35);

INSERT INTO auth.users (id, email, raw_user_meta_data) VALUES
  ('c1c1c1c1-0000-0000-0000-000000000001', 'owner@cred.test',    '{}'),
  ('c1c1c1c1-0000-0000-0000-000000000002', 'analyst@cred.test',  '{}'),
  ('c1c1c1c1-0000-0000-0000-000000000003', 'outsider@cred.test', '{}');
INSERT INTO public.organizations (id, name) VALUES ('org_cred', 'Cred Org'), ('org_cred_out', 'Other');
INSERT INTO public.org_members (org_id, user_id, role) VALUES
  ('org_cred',     'c1c1c1c1-0000-0000-0000-000000000001', 'owner'),
  ('org_cred',     'c1c1c1c1-0000-0000-0000-000000000002', 'analyst'),
  ('org_cred_out', 'c1c1c1c1-0000-0000-0000-000000000003', 'owner');

CREATE SCHEMA test_helpers;
GRANT USAGE ON SCHEMA test_helpers TO authenticated;
-- Signs in as uid; the session was authenticated signed_in_secs_ago seconds ago.
CREATE FUNCTION test_helpers.login(uid text, signed_in_secs_ago integer DEFAULT 10) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  PERFORM set_config('request.jwt.claims', json_build_object('sub', uid, 'role', 'authenticated',
    'amr', json_build_array(json_build_object('method', 'password',
                            'timestamp', floor(extract(epoch FROM now()))::bigint - signed_in_secs_ago)))::text, true);
END $$;
CREATE FUNCTION test_helpers.env(tag text, kek text DEFAULT 'local:dev') RETURNS jsonb LANGUAGE sql AS $$
  SELECT jsonb_build_object('scheme', 'peek.envelope.v1', 'kek_ref', kek,
    'wrapped_dek', encode(extensions.digest(tag, 'sha512') || extensions.gen_random_bytes(320), 'base64'),
    'nonce', encode(extensions.gen_random_bytes(12), 'base64'),
    'ciphertext', encode(convert_to('sealed:' || tag, 'UTF8') || extensions.gen_random_bytes(16), 'base64'));
$$;
CREATE FUNCTION test_helpers.sha(t text) RETURNS text LANGUAGE sql AS $$ SELECT encode(extensions.digest(t, 'sha256'), 'hex') $$;
GRANT EXECUTE ON ALL FUNCTIONS IN SCHEMA test_helpers TO authenticated;

-- A connector, registered as the owner.
SELECT test_helpers.login('c1c1c1c1-0000-0000-0000-000000000001');
SET LOCAL ROLE authenticated;
SELECT public.connector_register('org_cred', 'anthropic', 'anthropic_console', 'Acme Console', 'api_key',
  'sk-ant-admin01-…aaaa', test_helpers.sha('key-a'), 'ant-org-1',
  '[{"adapter":"analytics_usage","status":"ok"},{"adapter":"analytics_cost","status":"ok"}]'::jsonb) AS cid \gset
RESET ROLE;

-- 1. Who can store ----------------------------------------------------------
SELECT test_helpers.login('c1c1c1c1-0000-0000-0000-000000000002');
SET LOCAL ROLE authenticated;
SELECT throws_ok(format($$SELECT public.credential_store('org_cred', %L, gen_random_uuid(), test_helpers.env('x'),
  'fp', test_helpers.sha('key-a'), 'ant-org-1')$$, :'cid'), '42501', NULL, 'an analyst cannot store a key');
RESET ROLE;
SELECT test_helpers.login('c1c1c1c1-0000-0000-0000-000000000003');
SET LOCAL ROLE authenticated;
SELECT throws_ok(format($$SELECT public.credential_store('org_cred', %L, gen_random_uuid(), test_helpers.env('x'),
  'fp', test_helpers.sha('key-a'), 'ant-org-1')$$, :'cid'), '42501', NULL, 'another org''s owner cannot store a key');
RESET ROLE;
SELECT test_helpers.login('c1c1c1c1-0000-0000-0000-000000000001', 900);
SET LOCAL ROLE authenticated;
SELECT throws_ok(format($$SELECT public.credential_store('org_cred', %L, gen_random_uuid(), test_helpers.env('x'),
  'fp', test_helpers.sha('key-a'), 'ant-org-1')$$, :'cid'), '28000', 'sign in again to store a provider key',
  'an owner who signed in 15 minutes ago must sign in again');
SELECT is(public.auth_recent(300), false, 'auth_recent is false 15 minutes after sign-in');
RESET ROLE;
SELECT set_config('request.jwt.claims', '{"sub":"c1c1c1c1-0000-0000-0000-000000000001","role":"authenticated"}', true);
SET LOCAL ROLE authenticated;
SELECT is(public.auth_recent(300), false, 'auth_recent is false without an amr claim');
RESET ROLE;

SELECT test_helpers.login('c1c1c1c1-0000-0000-0000-000000000001');
SET LOCAL ROLE authenticated;
SELECT is(public.auth_recent(300), true, 'auth_recent is true just after sign-in');
SELECT throws_ok(format($$SELECT public.credential_store('org_cred', %L, gen_random_uuid(), test_helpers.env('x'),
  'fp', test_helpers.sha('key-a'), 'ant-org-2')$$, :'cid'), '22023',
  'this key belongs to a different provider organization than the connection', 'a key for another provider org is refused');
SELECT throws_ok(format($$SELECT public.credential_store('org_cred', %L, gen_random_uuid(),
  test_helpers.env('x') || '{"scheme":"v0"}', 'fp', test_helpers.sha('key-a'), 'ant-org-1')$$, :'cid'), '22023', 'unknown envelope scheme',
  'an unknown scheme is refused');
SELECT throws_ok(format($$SELECT public.credential_store('org_cred', %L, gen_random_uuid(),
  test_helpers.env('x', 'aws:kms:arn'), 'fp', test_helpers.sha('key-a'), 'ant-org-1')$$, :'cid'), '23514', NULL,
  'an unknown KEK reference is refused');
SELECT throws_ok(format($$SELECT public.credential_store('org_cred', %L, gen_random_uuid(),
  test_helpers.env('x') || jsonb_build_object('nonce', encode('\x00'::bytea, 'base64')), 'fp', test_helpers.sha('key-a'), 'ant-org-1')$$, :'cid'),
  '23514', NULL, 'a nonce that is not 12 bytes is refused');
SELECT throws_ok(format($$SELECT public.credential_store('org_cred', %L, gen_random_uuid(), test_helpers.env('x'),
  'fp', test_helpers.sha('key-a'), 'ant-org-1', now() - interval '1 day')$$, :'cid'), '22023', NULL, 'an expiry in the past is refused');

-- 2. Store ------------------------------------------------------------------
SELECT is(public.credential_store('org_cred', :'cid', 'aaaaaaaa-0000-0000-0000-000000000001', test_helpers.env('v1'),
  'sk-ant-admin01-…aaaa', test_helpers.sha('key-a'), 'ant-org-1', now() + interval '90 days') ->> 'version', '1',
  'the owner stores version 1');
SELECT results_eq(format($$SELECT credential_status, credential_version, credential_expires_at > now() + interval '89 days'
                           FROM public.connector WHERE id = %L$$, :'cid'),
  $$VALUES ('stored'::text, 1, true)$$, 'members see the key as stored, with its version and expiry');
SELECT throws_ok($$SELECT * FROM public.connector_credential WHERE org_id = 'org_cred'$$, '42501', NULL, 'the owner cannot read envelopes');
RESET ROLE;
SET LOCAL ROLE anon;
SELECT throws_ok($$SELECT * FROM public.connector_credential WHERE org_id = 'org_cred'$$, '42501', NULL, 'anon cannot read envelopes');
RESET ROLE;
SET LOCAL ROLE service_role;
SELECT throws_ok($$SELECT * FROM public.connector_credential WHERE org_id = 'org_cred'$$, '42501', NULL, 'service_role cannot read envelopes');
RESET ROLE;

SELECT results_eq($$SELECT status, version, octet_length(wrapped_dek), octet_length(nonce), kek_ref FROM public.connector_credential WHERE org_id = 'org_cred'$$,
  $$VALUES ('active'::text, 1, 384, 12, 'local:dev'::text)$$, 'one active envelope, as sealed');
SELECT is((SELECT action FROM public.audit_events WHERE org_id = 'org_cred' ORDER BY seq DESC LIMIT 1), 'credential.stored',
  'storing is audited');
SELECT is((SELECT payload ? 'ciphertext' OR payload ? 'wrapped_dek' FROM public.audit_events WHERE org_id = 'org_cred' ORDER BY seq DESC LIMIT 1),
  false, 'the audit event carries no key material');

-- 3. Key material is immutable ------------------------------------------------
SELECT throws_ok($$UPDATE public.connector_credential SET ciphertext = '\x0102030405060708090a0b0c0d0e0f1011'::bytea$$,
  '42501', 'key material can only be shredded', 'ciphertext cannot be replaced');
SELECT throws_ok($$UPDATE public.connector_credential SET kek_ref = 'local:other'$$, '42501', 'credential metadata is immutable',
  'the KEK reference cannot be changed');
SELECT throws_ok($$DELETE FROM public.connector_credential WHERE org_id = 'org_cred'$$, '42501', 'credentials are revoked, not deleted', 'envelopes are not deleted');
-- 4. Replace with the same key, then rotate to a new key ----------------------
SELECT test_helpers.login('c1c1c1c1-0000-0000-0000-000000000001');
SET LOCAL ROLE authenticated;
SELECT is(public.credential_store('org_cred', :'cid', 'aaaaaaaa-0000-0000-0000-000000000002', test_helpers.env('v2'),
  'sk-ant-admin01-…bbbb', test_helpers.sha('key-b'), 'ant-org-1') ->> 'rotated', 'true', 'a new key for the same org is a rotation');
RESET ROLE;
SELECT results_eq($$SELECT version, status, shredded_at IS NULL FROM public.connector_credential WHERE org_id = 'org_cred' ORDER BY version$$,
  $$VALUES (1, 'superseded'::text, true), (2, 'active'::text, true)$$, 'version 1 is superseded but kept for the overlap');
SELECT results_eq(format($$SELECT key_sha256 = test_helpers.sha('key-b'), key_fingerprint, credential_version FROM public.connector WHERE id = %L$$, :'cid'),
  $$VALUES (true, 'sk-ant-admin01-…bbbb'::text, 2)$$, 'the connector now names the new key');
SELECT is((SELECT action FROM public.audit_events WHERE org_id = 'org_cred' ORDER BY seq DESC LIMIT 1), 'credential.rotated', 'rotation is audited');

-- Checked on this org's rows: the function shreds across all orgs, and a local database may hold others.
SELECT public.credential_shred_superseded(now() + interval '23 hours');
SELECT is((SELECT count(*)::int FROM public.connector_credential WHERE org_id = 'org_cred' AND status = 'superseded' AND ciphertext IS NOT NULL), 1,
  'nothing is shredded inside the 24-hour overlap');
SELECT public.credential_shred_superseded(now() + interval '25 hours');
SELECT is((SELECT count(*)::int FROM public.connector_credential WHERE org_id = 'org_cred' AND status = 'superseded' AND ciphertext IS NOT NULL), 0,
  'the superseded version is shredded after 24 hours');
SELECT results_eq($$SELECT version, status, wrapped_dek IS NULL AND nonce IS NULL AND ciphertext IS NULL FROM public.connector_credential WHERE org_id = 'org_cred' ORDER BY version$$,
  $$VALUES (1, 'superseded'::text, true), (2, 'active'::text, false)$$, 'version 1 has no key material left');
SELECT throws_ok($$UPDATE public.connector_credential SET shredded_at = now() + interval '1 day' WHERE org_id = 'org_cred' AND version = 1$$, '42501', NULL,
  'a shredding time cannot be rewritten');

-- 5. Revoke -----------------------------------------------------------------
SELECT test_helpers.login('c1c1c1c1-0000-0000-0000-000000000002');
SET LOCAL ROLE authenticated;
SELECT throws_ok(format($$SELECT public.credential_revoke('org_cred', %L)$$, :'cid'), '42501', NULL, 'an analyst cannot revoke');
RESET ROLE;
SELECT test_helpers.login('c1c1c1c1-0000-0000-0000-000000000001', 3600);
SET LOCAL ROLE authenticated;
SELECT is(public.credential_revoke('org_cred', :'cid'), 2, 'the owner revokes without signing in again: both versions are revoked');
RESET ROLE;
SELECT results_eq($$SELECT bool_and(status = 'revoked' AND shredded_at IS NOT NULL AND ciphertext IS NULL) FROM public.connector_credential WHERE org_id = 'org_cred'$$,
  $$VALUES (true)$$, 'every version is revoked and shredded');
SELECT results_eq(format($$SELECT credential_status, credential_expires_at FROM public.connector WHERE id = %L$$, :'cid'),
  $$VALUES ('revoked'::text, NULL::timestamptz)$$, 'the connector shows the key as revoked');
SELECT throws_ok($$UPDATE public.connector_credential SET status = 'active' WHERE org_id = 'org_cred' AND version = 2$$, '42501', NULL,
  'a revoked key cannot be reactivated');

SELECT * FROM finish();
ROLLBACK;
