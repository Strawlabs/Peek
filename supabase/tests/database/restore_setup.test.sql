-- The restore gate's check of permissions and rules, which row counts miss.
BEGIN;
CREATE EXTENSION IF NOT EXISTS pgtap WITH SCHEMA extensions;
SELECT plan(7);

SELECT is(public.restore_setup(), '{"ok": true, "problems": {}}'::jsonb, 'a database built from the migrations passes');
SELECT ok(NOT has_function_privilege('authenticated', 'public.restore_setup()', 'EXECUTE'), 'customers cannot call it');

GRANT TRUNCATE ON public.charge TO anon, authenticated;
SELECT is(public.restore_setup() -> 'problems', '{"visitor_access": ["charge"], "member_truncate": ["charge"]}'::jsonb,
  'finds what a new project''s default privileges add');
REVOKE TRUNCATE ON public.charge FROM anon, authenticated;

ALTER TABLE public.person DISABLE ROW LEVEL SECURITY;
SELECT is(public.restore_setup() #> '{problems,row_security}', '["person"]'::jsonb, 'finds a table without row security');
ALTER TABLE public.person ENABLE ROW LEVEL SECURITY;

GRANT EXECUTE ON FUNCTION public.restore_org_ids() TO authenticated;
SELECT is(public.restore_setup() #> '{problems,service_functions}', '["public.restore_org_ids()"]'::jsonb, 'finds an internal function opened to customers');
REVOKE EXECUTE ON FUNCTION public.restore_org_ids() FROM authenticated;

DROP POLICY pilot_files_select ON storage.objects;
SELECT is(public.restore_setup() #> '{problems,file_rules}', '["pilot_files_select"]'::jsonb, 'finds a missing rule on stored files');
SELECT ok(NOT (public.restore_setup() ->> 'ok')::boolean, 'and fails');

SELECT * FROM finish();
ROLLBACK;
