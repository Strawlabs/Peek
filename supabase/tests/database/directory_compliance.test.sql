-- Phase 1 W1, PR 1.6: Enterprise directory and Compliance Activity Feed (metadata only).
-- See supabase/migrations/20261226000000_enterprise_directory_compliance.sql.
BEGIN;
CREATE EXTENSION IF NOT EXISTS pgtap WITH SCHEMA extensions;

SELECT plan(34);

-- ---------------------------------------------------------------------------
-- Fixtures
-- ---------------------------------------------------------------------------
INSERT INTO auth.users (id, email, raw_user_meta_data) VALUES
  ('d1d1d1d1-0000-0000-0000-000000000001', 'owner@dir.test',    '{}'),
  ('d1d1d1d1-0000-0000-0000-000000000002', 'viewer@dir.test',   '{}'),
  ('e2e2e2e2-0000-0000-0000-000000000001', 'outsider@dir.test', '{}');
INSERT INTO public.organizations (id, name) VALUES ('org_dir', 'Dir Org'), ('org_dir_other', 'Other');
INSERT INTO public.org_members (org_id, user_id, role) VALUES
  ('org_dir', 'd1d1d1d1-0000-0000-0000-000000000001', 'owner'),
  ('org_dir', 'd1d1d1d1-0000-0000-0000-000000000002', 'viewer'),
  ('org_dir_other', 'e2e2e2e2-0000-0000-0000-000000000001', 'owner');
INSERT INTO public.person (org_id, email, team) VALUES ('org_dir', 'bob@acme.test', 'Engineering');

CREATE SCHEMA dir_helpers;
GRANT USAGE ON SCHEMA dir_helpers TO authenticated;
CREATE FUNCTION dir_helpers.login(uid text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  PERFORM set_config('request.jwt.claims', json_build_object('sub', uid, 'role', 'authenticated')::text, true);
END $$;
CREATE FUNCTION dir_helpers.reg(sha_char text, family text, caps jsonb) RETURNS uuid LANGUAGE sql AS $$
  SELECT public.connector_register('org_dir', 'anthropic', family, 'K', 'api_key', 'sk-ant-api01-…' || sha_char,
                                   repeat(sha_char, 64), NULL, caps);
$$;
CREATE FUNCTION dir_helpers.run(adapter text, complete boolean, status text DEFAULT 'ok') RETURNS jsonb LANGUAGE sql AS $$
  SELECT jsonb_build_object('adapter', adapter, 'status', status, 'pages', 1, 'rows_read', 1, 'complete', complete, 'error', null);
$$;
CREATE FUNCTION dir_helpers.ingest(conn text, sha_char text, sections jsonb) RETURNS jsonb LANGUAGE sql AS $$
  SELECT public.connector_ingest_directory('org_dir', current_setting(conn)::uuid,
    jsonb_build_object('manifest', jsonb_build_object('sha256', repeat(sha_char, 64))) || sections);
$$;
CREATE FUNCTION dir_helpers.member(id text, email text) RETURNS jsonb LANGUAGE sql AS $$
  SELECT jsonb_build_object('external_user_id', id, 'email', email, 'name', initcap(split_part(email, '@', 1)), 'role', 'user',
                            'added_at', '2026-02-01T10:00:00Z');
$$;
CREATE FUNCTION dir_helpers.activity(id text, kind text, refs jsonb) RETURNS jsonb LANGUAGE sql AS $$
  SELECT jsonb_build_object('activity_id', id, 'occurred_at', '2026-10-03T09:15:00Z', 'activity_type', kind,
    'organization_external_id', 'uuid-1', 'actor_type', 'user_actor', 'actor_external_id', 'user_01BOB',
    'actor_email', 'bob@acme.test', 'refs', refs, 'dropped_fields', '["chat_name"]'::jsonb);
$$;
GRANT EXECUTE ON ALL FUNCTIONS IN SCHEMA dir_helpers TO authenticated;

-- ---------------------------------------------------------------------------
-- 1. Shape and privileges
-- ---------------------------------------------------------------------------
SELECT is((SELECT count(*) FROM pg_class WHERE relnamespace = 'public'::regnamespace AND relrowsecurity
           AND relname IN ('provider_member', 'provider_group', 'provider_group_membership', 'compliance_activity')),
          4::bigint, 'row level security is on for all four tables');
SELECT is((SELECT count(*) FROM unnest(ARRAY['provider_member', 'provider_group', 'provider_group_membership', 'compliance_activity']) t,
                                unnest(ARRAY['SELECT', 'INSERT', 'UPDATE', 'DELETE']) p
           WHERE has_table_privilege('anon', 'public.' || t, p)
              OR (p <> 'SELECT' AND has_table_privilege('authenticated', 'public.' || t, p))),
          0::bigint, 'anon has nothing; signed-in users can only read');
SELECT hasnt_column('public', 'compliance_activity', 'payload', 'no column for the raw activity record');
SELECT is(public.refs_are_ids('{"claude_chat_id": "claude_chat_1", "claude_file_ids": ["claude_file_1"]}'), true, 'ID references pass');
SELECT is(public.refs_are_ids('{"claude_chat_id": "Q3 board pack"}'), false, 'text with spaces is not an ID');
SELECT is(public.refs_are_ids('{"chat_name": "x"}'), false, 'only *_id / *_ids / *_uuid keys are references');

-- ---------------------------------------------------------------------------
-- 2. Registering the Compliance key
-- ---------------------------------------------------------------------------
SET LOCAL ROLE authenticated;
SELECT dir_helpers.login('d1d1d1d1-0000-0000-0000-000000000001');
SELECT set_config('t.comp', dir_helpers.reg('c', 'claude_compliance',
  '[{"adapter":"compliance_activities","status":"ok"},{"adapter":"directory_groups","status":"ok"}]')::text, true);
SELECT is((SELECT family || ':' || status FROM public.connector WHERE id = current_setting('t.comp')::uuid),
          'claude_compliance:connected', 'a key that reads the feed and groups is connected');
SELECT set_config('t.d', dir_helpers.reg('d', 'claude_compliance',
  '[{"adapter":"compliance_activities","status":"ok"},{"adapter":"directory_groups","status":"forbidden"}]')::text, true);
SELECT set_config('t.e', dir_helpers.reg('e', 'claude_compliance', '[{"adapter":"compliance_activities","status":"forbidden"}]')::text, true);
SELECT set_config('t.f', dir_helpers.reg('f', 'claude_enterprise',
  '[{"adapter":"analytics_usage","status":"ok"},{"adapter":"analytics_cost","status":"ok"},{"adapter":"directory_members","status":"forbidden"}]')::text, true);
SELECT is((SELECT status FROM public.connector WHERE id = current_setting('t.d')::uuid), 'limited', 'without groups it is limited');
SELECT is((SELECT status FROM public.connector WHERE id = current_setting('t.e')::uuid), 'error', 'without the feed it is an error');
SELECT is((SELECT status FROM public.connector WHERE id = current_setting('t.f')::uuid), 'connected',
          'an analytics key without read:members stays connected (members are optional)');
SELECT set_config('t.ent', (SELECT id::text FROM public.connector WHERE key_sha256 = repeat('f', 64)), true);

-- ---------------------------------------------------------------------------
-- 3. Members (analytics key): a complete listing marks absent members removed
-- ---------------------------------------------------------------------------
SELECT is((dir_helpers.ingest('t.ent', '1', jsonb_build_object(
            'members', jsonb_build_array(dir_helpers.member('user_01ALICE', 'Alice@Acme.test'), dir_helpers.member('user_01BOB', 'bob@acme.test')),
            'runs', jsonb_build_array(dir_helpers.run('directory_members', true)))) ->> 'members_new')::int,
          2, 'two members loaded');
SELECT is((SELECT p.email FROM public.provider_member m JOIN public.principal i ON i.org_id = m.org_id AND i.id = m.principal_id
           JOIN public.person p ON p.org_id = i.org_id AND p.id = i.person_id WHERE m.external_user_id = 'user_01BOB'),
          'bob@acme.test', 'members are matched to people by email');
SELECT is((SELECT email FROM public.provider_member WHERE external_user_id = 'user_01ALICE'), 'alice@acme.test', 'emails are stored in lower case');
RESET ROLE;
-- Pretend the first sync ran yesterday (now() is fixed inside a transaction).
UPDATE public.provider_member SET first_seen_at = first_seen_at - interval '1 day', last_seen_at = last_seen_at - interval '1 day';
SET LOCAL ROLE authenticated;
SELECT is((dir_helpers.ingest('t.ent', '2', jsonb_build_object(
            'members', jsonb_build_array(dir_helpers.member('user_01BOB', 'bob@acme.test')),
            'runs', jsonb_build_array(dir_helpers.run('directory_members', false)))) ->> 'members_removed')::int,
          0, 'an incomplete listing removes no one');
RESET ROLE;
UPDATE public.provider_member SET last_seen_at = last_seen_at - interval '1 day';
SET LOCAL ROLE authenticated;
SELECT is((dir_helpers.ingest('t.ent', '3', jsonb_build_object(
            'members', jsonb_build_array(dir_helpers.member('user_01BOB', 'bob@acme.test')),
            'runs', jsonb_build_array(dir_helpers.run('directory_members', true)))) ->> 'members_removed')::int,
          1, 'a complete listing without Alice marks her removed');
SELECT isnt((SELECT removed_at FROM public.provider_member WHERE external_user_id = 'user_01ALICE'), NULL, '... and keeps her row');
SELECT throws_ok($$SELECT dir_helpers.ingest('t.ent', '4', jsonb_build_object('activities', '[]'::jsonb, 'runs', '[]'::jsonb))$$,
                 '22023', NULL, 'activities are refused from the analytics key');

-- ---------------------------------------------------------------------------
-- 4. Groups and membership history (compliance key)
-- ---------------------------------------------------------------------------
SELECT throws_ok($$SELECT dir_helpers.ingest('t.comp', '5', jsonb_build_object('members', '[]'::jsonb, 'runs', '[]'::jsonb))$$,
                 '22023', NULL, 'members are refused from the compliance key');
SELECT is((dir_helpers.ingest('t.comp', '6', jsonb_build_object(
            'groups', '[{"external_group_id":"rbac_grp_01ENG","name":"Engineering","source_type":"scim","role_ids":["rbac_role_01USER"]}]'::jsonb,
            'group_members', '[{"external_group_id":"rbac_grp_01ENG","external_user_id":"user_01BOB","email":"Bob@Acme.test","added_at":"2026-02-02T00:00:00Z"}]'::jsonb,
            'runs', jsonb_build_array(dir_helpers.run('directory_groups', true), dir_helpers.run('directory_group_members', true))))
           - 'sync_id' - 'raw_id' - 'status' - 'new_unmatched_identities' - 'members_new' - 'members_updated' - 'members_removed'
           - 'activities_new' - 'activities_already_loaded'),
          '{"groups_new": 1, "groups_removed": 0, "memberships_new": 1, "memberships_ended": 0}'::jsonb, 'a group and its member load');
SELECT is((SELECT valid_from FROM public.provider_group_membership WHERE external_user_id = 'user_01BOB'),
          '2026-02-02T00:00:00Z'::timestamptz, 'a first observation starts at the API''s added date');
SELECT is((SELECT p.team FROM public.provider_group_membership g JOIN public.principal i ON i.org_id = g.org_id AND i.id = g.principal_id
           JOIN public.person p ON p.org_id = i.org_id AND p.id = i.person_id WHERE g.external_user_id = 'user_01BOB'),
          'Engineering', 'group members resolve to the same person');
RESET ROLE;
UPDATE public.provider_group_membership SET last_seen_at = last_seen_at - interval '2 days';
UPDATE public.provider_group SET last_seen_at = last_seen_at - interval '2 days';
SET LOCAL ROLE authenticated;
SELECT is((dir_helpers.ingest('t.comp', '7', jsonb_build_object(
            'groups', '[{"external_group_id":"rbac_grp_01ENG","name":"Engineering"}]'::jsonb, 'group_members', '[]'::jsonb,
            'runs', jsonb_build_array(dir_helpers.run('directory_groups', true), dir_helpers.run('directory_group_members', true))))
           ->> 'memberships_ended')::int, 1, 'Bob leaving the group ends his membership');
RESET ROLE;
UPDATE public.provider_group SET last_seen_at = last_seen_at - interval '1 day';
UPDATE public.provider_group_membership SET valid_to = valid_to - interval '1 day', last_seen_at = last_seen_at - interval '1 day';
SET LOCAL ROLE authenticated;
SELECT dir_helpers.ingest('t.comp', '8', jsonb_build_object(
  'groups', '[{"external_group_id":"rbac_grp_01ENG","name":"Engineering"}]'::jsonb,
  'group_members', '[{"external_group_id":"rbac_grp_01ENG","external_user_id":"user_01BOB","email":"bob@acme.test","added_at":"2026-02-02T00:00:00Z"}]'::jsonb,
  'runs', jsonb_build_array(dir_helpers.run('directory_groups', true), dir_helpers.run('directory_group_members', true))));
SELECT is((SELECT string_agg((valid_to IS NULL)::text || ':' || (valid_from = now())::text, ',' ORDER BY valid_from)
           FROM public.provider_group_membership WHERE external_user_id = 'user_01BOB'),
          'false:false,true:true', 'rejoining opens a new membership from now; the old one stays closed');
SELECT throws_ok($$SELECT dir_helpers.ingest('t.comp', '9', jsonb_build_object(
                     'group_members', '[{"external_group_id":"rbac_grp_01NOPE","external_user_id":"user_01X"}]'::jsonb, 'runs', '[]'::jsonb))$$,
                 '22023', NULL, 'a member of an unknown group is refused');

-- ---------------------------------------------------------------------------
-- 5. Activity Feed: append-only, deduplicated, IDs only
-- ---------------------------------------------------------------------------
SELECT is((dir_helpers.ingest('t.comp', 'a', jsonb_build_object(
            'activities', jsonb_build_array(dir_helpers.activity('activity_1', 'claude_chat_created', '{"claude_chat_id":"claude_chat_1"}'),
                                            dir_helpers.activity('activity_2', 'claude_file_uploaded', '{"claude_file_id":"claude_file_2"}')),
            'activity_window', '{"since":"2026-10-01T00:00:00Z","until":"2026-11-01T00:00:00Z"}'::jsonb,
            'runs', jsonb_build_array(dir_helpers.run('compliance_activities', true)))) ->> 'activities_new')::int,
          2, 'two activities loaded');
SELECT is((SELECT concat_ws('/', r ->> 'activities_new', r ->> 'activities_already_loaded') FROM dir_helpers.ingest('t.comp', 'b', jsonb_build_object(
            'activities', jsonb_build_array(dir_helpers.activity('activity_2', 'claude_file_uploaded', '{"claude_file_id":"claude_file_2"}'),
                                            dir_helpers.activity('activity_3', 'claude_chat_viewed', '{}')),
            'runs', '[]'::jsonb)) AS t(r)),
          '1/1', 'an overlapping window loads only the new record');
SELECT is((SELECT p.email FROM public.compliance_activity a JOIN public.principal i ON i.org_id = a.org_id AND i.id = a.principal_id
           JOIN public.person p ON p.org_id = i.org_id AND p.id = i.person_id WHERE a.activity_id = 'activity_1'),
          'bob@acme.test', 'user actors resolve to people');
SELECT is((SELECT dropped_fields FROM public.compliance_activity WHERE activity_id = 'activity_1'), ARRAY['chat_name'],
          'the names of dropped fields are kept for review');
SELECT throws_ok($$SELECT dir_helpers.ingest('t.comp', 'c', jsonb_build_object('activities',
                     jsonb_build_array(dir_helpers.activity('activity_9', 'claude_chat_created', '{"claude_chat_id":"Q3 board pack draft"}')), 'runs', '[]'::jsonb))$$,
                 '23514', NULL, 'a reference that is not an ID is refused by the table');
RESET ROLE;
SELECT throws_ok($$UPDATE public.compliance_activity SET activity_type = 'x' WHERE activity_id = 'activity_1'$$,
                 '42501', NULL, 'activity records cannot be edited');

-- ---------------------------------------------------------------------------
-- 6. Who can see what
-- ---------------------------------------------------------------------------
SET LOCAL ROLE authenticated;
SELECT dir_helpers.login('d1d1d1d1-0000-0000-0000-000000000002');
SELECT is((SELECT count(*) FROM public.provider_member WHERE org_id = 'org_dir'), 2::bigint, 'members of the org can read the directory');
SELECT is((SELECT count(*) FROM public.compliance_activity WHERE org_id = 'org_dir'), 0::bigint, 'a viewer cannot read activity records');
SELECT throws_ok($$SELECT dir_helpers.ingest('t.comp', 'd', '{"runs":[]}'::jsonb)$$, '42501', NULL, 'a viewer cannot sync');
SELECT dir_helpers.login('e2e2e2e2-0000-0000-0000-000000000001');
SELECT is((SELECT count(*) FROM public.provider_member WHERE org_id = 'org_dir')
        + (SELECT count(*) FROM public.provider_group_membership WHERE org_id = 'org_dir')
        + (SELECT count(*) FROM public.compliance_activity WHERE org_id = 'org_dir'), 0::bigint, 'outsiders see nothing');
RESET ROLE;

SELECT * FROM finish();
ROLLBACK;
