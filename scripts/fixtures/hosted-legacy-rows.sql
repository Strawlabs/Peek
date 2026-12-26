-- Invented rows for scripts/rehearse-hosted-upgrade.sh: the cases the upgrade
-- must keep, on top of the June seed rows. No real person or key.
INSERT INTO auth.users (id, email, raw_user_meta_data) VALUES
  ('11111111-1111-4111-8111-111111111111', 'owner@legacy.test', '{}'),
  ('22222222-2222-4222-8222-222222222222', 'viewer@legacy.test', '{}'),
  ('33333333-3333-4333-8333-333333333333', 'unlisted@legacy.test', '{}');
-- By id, by email only, and invited but never signed in.
INSERT INTO public.users (id, name, email, role, status) VALUES
  ('11111111-1111-4111-8111-111111111111', 'Legacy Owner', 'owner@legacy.test', 'Super Admin', 'Active'),
  ('legacy-viewer', 'Legacy Viewer', 'Viewer@Legacy.test', 'Viewer', 'Active'),
  ('legacy-pending', 'Legacy Pending', 'pending@legacy.test', 'Viewer', 'Pending');
INSERT INTO public.organizations (id, name, owner_id) VALUES
  ('aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa', 'Legacy Org A', '11111111-1111-4111-8111-111111111111'),
  ('bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb', 'Legacy Org B', NULL);
INSERT INTO public.projects (id, org_id, title) VALUES
  ('cccccccc-cccc-4ccc-8ccc-cccccccccccc', 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa', 'With an organization'),
  ('dddddddd-dddd-4ddd-8ddd-dddddddddddd', NULL, 'Without one');
INSERT INTO public.tasks (project_id, title, status) VALUES ('cccccccc-cccc-4ccc-8ccc-cccccccccccc', 'A task', 'open');
INSERT INTO public.profiles (user_id, display_name) VALUES ('legacy-viewer', 'Viewer');
INSERT INTO public.connections (user_id, type) VALUES ('legacy-viewer', 'github');
INSERT INTO public.notifications (user_id, message) VALUES ('legacy-viewer', 'Hello');
INSERT INTO public.analytics (event, payload) VALUES ('opened', '{"n": 1}');
INSERT INTO public.settings (key, value) VALUES ('theme', 'dark');
INSERT INTO public.requests (id, provider, model, tokens_in, tokens_out, cost, latency, timestamp, team, project, department, workflow, customer, prompt, response, status)
SELECT 'req-' || n, 'openai', 'gpt-4o', n, n * 2, n * 0.000123, 1.25, 1780000000000 + n, 'Engineering', 'p', 'd', 'w', 'c', 'prompt ' || n, 'response ' || n, 'success'
FROM generate_series(1, 5000) n;
