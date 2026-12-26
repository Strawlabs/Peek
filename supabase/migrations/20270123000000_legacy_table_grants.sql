-- Migration: no client permissions on tables without a policy.
--
-- The hosted database still has seven tables from an early 2026 schema
-- (analytics, connections, notifications, profiles, projects, settings,
-- tasks) that no code uses. 20261201000000 granted signed-in users access to
-- every table in public and gave policies only to the ones Peek uses. Row
-- security refuses the rest, but the permission should not be there at all
-- (security_baseline test 4). On a database built from the current
-- migrations there is no such table and this does nothing. No row changes.
DO $$
DECLARE r record;
BEGIN
  FOR r IN
    SELECT c.oid::regclass::text AS tbl FROM pg_class c
    WHERE c.relnamespace = 'public'::regnamespace AND c.relkind IN ('r', 'p')
      AND NOT EXISTS (SELECT 1 FROM pg_policy p WHERE p.polrelid = c.oid)
      AND has_table_privilege('authenticated', c.oid, 'SELECT, INSERT, UPDATE, DELETE')
  LOOP
    EXECUTE format('ALTER TABLE %s ENABLE ROW LEVEL SECURITY', r.tbl);
    EXECUTE format('REVOKE ALL ON %s FROM PUBLIC, anon, authenticated', r.tbl);
    RAISE NOTICE 'removed client permissions on %', r.tbl;
  END LOOP;
END $$;
