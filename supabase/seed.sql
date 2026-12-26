-- Local demo seed (runs on `supabase db reset` only; never on a hosted project).
--
-- Creates a demo owner who can sign in with the app's own login form, one
-- organization, the owner membership and the pilot people list. No invoices,
-- usage or seats: the pilot period (October 2026) starts empty, and uploading
-- src/test/fixtures/pilot/* through Pilot Import fills it.
--
-- The sign-in email and password are in docs/demo/local-demo.md; only the
-- bcrypt hash is stored here.

-- On a fresh local stack the storage schema can appear after migrations.
SELECT public.ensure_pilot_files_bucket();

INSERT INTO auth.users (
  instance_id, id, aud, role, email, encrypted_password, email_confirmed_at,
  raw_app_meta_data, raw_user_meta_data, created_at, updated_at,
  confirmation_token, recovery_token, email_change_token_new, email_change)
VALUES (
  '00000000-0000-0000-0000-000000000000', 'd0000000-0000-4000-8000-000000000001',
  'authenticated', 'authenticated', 'demo.owner@acme.test',
  '$2a$10$jY9aa4MPkLoD./vh2dKHkeRcVcZF9u0VYIH1lWsehN/GPW5MlXIHm', now(),
  '{"provider":"email","providers":["email"]}', '{"name":"Demo Owner"}', now(), now(),
  '', '', '', '')
ON CONFLICT (id) DO NOTHING;

INSERT INTO auth.identities (id, user_id, provider_id, provider, identity_data, last_sign_in_at, created_at, updated_at)
VALUES (
  'd0000000-0000-4000-8000-000000000001', 'd0000000-0000-4000-8000-000000000001',
  'd0000000-0000-4000-8000-000000000001', 'email',
  '{"sub":"d0000000-0000-4000-8000-000000000001","email":"demo.owner@acme.test","email_verified":true}',
  now(), now(), now())
ON CONFLICT DO NOTHING;

INSERT INTO public.organizations (id, name) VALUES ('org-acme-demo', 'Acme (pilot demo)')
ON CONFLICT (id) DO NOTHING;

INSERT INTO public.org_members (org_id, user_id, role)
VALUES ('org-acme-demo', 'd0000000-0000-4000-8000-000000000001', 'owner')
ON CONFLICT (org_id, user_id) DO NOTHING;

INSERT INTO public.users (id, org_id, name, email, role, status)
VALUES ('d0000000-0000-4000-8000-000000000001', 'org-acme-demo', 'Demo Owner', 'demo.owner@acme.test', 'Super Admin', 'Active')
ON CONFLICT (org_id, id) DO NOTHING;

-- The people list (email, team, cost centre). The seat inventory upload
-- confirms these and adds who holds which seat.
INSERT INTO public.person (org_id, email, display_name, team, cost_centre) VALUES
  ('org-acme-demo', 'alice@acme.test', 'Alice Example', 'Engineering', 'CC-100'),
  ('org-acme-demo', 'bob@acme.test',   'Bob Example',   'Engineering', 'CC-100'),
  ('org-acme-demo', 'carol@acme.test', 'Carol Example', 'Data',        'CC-200'),
  ('org-acme-demo', 'dave@acme.test',  'Dave Example',  'Data',        'CC-200'),
  ('org-acme-demo', 'erin@acme.test',  'Erin Example',  'Sales',       'CC-300'),
  ('org-acme-demo', 'frank@acme.test', 'Frank Example', 'Sales',       'CC-300'),
  ('org-acme-demo', 'gina@acme.test',  'Gina Example',  'Sales',       'CC-300')
ON CONFLICT (org_id, email) DO NOTHING;

-- Local ingestion worker (services/ingestion-worker). The role is created by
-- migration 20261229000000 without a login; locally it may sign in with this
-- password. Hosted projects set their own password outside the repository.
ALTER ROLE peek_ingest_worker LOGIN PASSWORD 'peek-local-worker';
