-- Phase 1 W5.5: security baseline over the whole public schema.
-- Structural rules that every current and future table, view and function
-- must meet, so a new migration that forgets RLS or a grant fails CI:
--   tables  RLS on; nothing for anon; no TRUNCATE/REFERENCES/TRIGGER for
--           clients; a table with no policy grants nothing to authenticated;
--           every policy is for authenticated, and on an org table it checks
--           membership; a policy that allows everything only reads a global
--           reference table (no org_id);
--   views   security_invoker, nothing for anon;
--   functions  every SECURITY DEFINER function pins search_path; none is
--           executable by anon; the service-only W5 functions are not
--           executable by authenticated;
--   storage  every bucket is private.
-- Tenant-by-tenant behaviour is covered per feature (tenant_isolation and
-- each feature's test file).
BEGIN;
CREATE EXTENSION IF NOT EXISTS pgtap WITH SCHEMA extensions;

SELECT plan(13);

CREATE TEMP VIEW t_tables AS
  SELECT c.oid, c.relname,
         EXISTS (SELECT 1 FROM pg_attribute a WHERE a.attrelid = c.oid AND a.attname = 'org_id' AND NOT a.attisdropped) AS has_org
  FROM pg_class c WHERE c.relnamespace = 'public'::regnamespace AND c.relkind IN ('r', 'p');

SELECT is(ARRAY(SELECT t.relname::text FROM t_tables t JOIN pg_class c ON c.oid = t.oid WHERE NOT c.relrowsecurity ORDER BY 1),
  '{}'::text[], 'every public table has row-level security on');

SELECT is(ARRAY(SELECT DISTINCT table_name::text FROM information_schema.role_table_grants
                WHERE table_schema = 'public' AND grantee = 'anon' ORDER BY 1),
  '{}'::text[], 'anon has no privilege on any public table or view');

SELECT is(ARRAY(SELECT DISTINCT table_name || ':' || privilege_type FROM information_schema.role_table_grants
                WHERE table_schema = 'public' AND grantee IN ('authenticated', 'PUBLIC')
                  AND privilege_type IN ('TRUNCATE', 'REFERENCES', 'TRIGGER') ORDER BY 1),
  '{}'::text[], 'no client role holds TRUNCATE, REFERENCES or TRIGGER');

SELECT is(ARRAY(SELECT t.relname::text FROM t_tables t
                WHERE NOT EXISTS (SELECT 1 FROM pg_policy p WHERE p.polrelid = t.oid)
                  AND (has_table_privilege('authenticated', t.oid, 'SELECT') OR has_table_privilege('authenticated', t.oid, 'INSERT')
                       OR has_table_privilege('authenticated', t.oid, 'UPDATE') OR has_table_privilege('authenticated', t.oid, 'DELETE'))
                ORDER BY 1),
  '{}'::text[], 'a table with no policy grants nothing to authenticated');

SELECT is(ARRAY(SELECT DISTINCT r.rolname::text FROM pg_policy p JOIN t_tables t ON t.oid = p.polrelid,
                unnest(p.polroles) pr JOIN pg_roles r ON r.oid = pr ORDER BY 1),
  ARRAY['authenticated'], 'every policy is for authenticated only');

SELECT is(ARRAY(SELECT t.relname || '.' || p.polname FROM pg_policy p JOIN t_tables t ON t.oid = p.polrelid
                WHERE t.has_org
                  AND coalesce(pg_get_expr(p.polqual, p.polrelid), '') || ' ' || coalesce(pg_get_expr(p.polwithcheck, p.polrelid), '')
                      !~ '(is_org_member|has_org_role)\(org_id'
                ORDER BY 1),
  '{}'::text[], 'every policy on an org table checks membership of that row''s org');

SELECT is(ARRAY(SELECT t.relname || '.' || p.polname FROM pg_policy p JOIN t_tables t ON t.oid = p.polrelid
                WHERE (coalesce(pg_get_expr(p.polqual, p.polrelid), 'true') = 'true'
                       AND coalesce(pg_get_expr(p.polwithcheck, p.polrelid), 'true') = 'true')
                  AND (t.has_org OR p.polcmd <> 'r')
                ORDER BY 1),
  '{}'::text[], 'an allow-all policy only reads a global reference table');

SELECT is(ARRAY(SELECT c.relname::text FROM pg_class c WHERE c.relnamespace = 'public'::regnamespace AND c.relkind = 'v'
                  AND NOT coalesce(c.reloptions @> ARRAY['security_invoker=true'], false) ORDER BY 1),
  '{}'::text[], 'every view runs with the caller''s rights');

SELECT is(ARRAY(SELECT p.oid::regprocedure::text FROM pg_proc p WHERE p.pronamespace = 'public'::regnamespace AND p.prosecdef
                  AND NOT EXISTS (SELECT 1 FROM unnest(p.proconfig) c WHERE c LIKE 'search_path=%') ORDER BY 1),
  '{}'::text[], 'every SECURITY DEFINER function pins search_path');

SELECT is(ARRAY(SELECT p.oid::regprocedure::text FROM pg_proc p WHERE p.pronamespace = 'public'::regnamespace AND p.prosecdef
                  AND has_function_privilege('anon', p.oid, 'EXECUTE') ORDER BY 1),
  '{}'::text[], 'anon cannot execute any SECURITY DEFINER function');

SELECT is(ARRAY(SELECT p.oid::regprocedure::text FROM pg_proc p
                WHERE p.pronamespace = 'public'::regnamespace
                  AND p.proname IN ('person_erase', 'erasure_identifiers', 'erasure_residue', 'erasure_suppressed', 'erased_person_bucket',
                                    'tenant_offboard', 'tenant_row_counts', 'restore_parity', 'restore_org_ids',
                                    'report_delivery_mark', 'append_audit_event_system')
                  AND has_function_privilege('authenticated', p.oid, 'EXECUTE') ORDER BY 1),
  '{}'::text[], 'the service-only erasure, offboarding, restore and delivery functions are closed to signed-in users');

SELECT ok((SELECT count(*) FROM pg_proc p WHERE p.pronamespace = 'public'::regnamespace
           AND p.proname IN ('person_erase', 'tenant_offboard', 'restore_parity', 'report_delivery_mark', 'append_audit_event_system')) >= 5,
  'and those functions exist (the check above is not vacuous)');

SELECT is(ARRAY(SELECT id FROM storage.buckets WHERE public ORDER BY 1), '{}'::text[], 'every storage bucket is private');

SELECT * FROM finish();
ROLLBACK;
