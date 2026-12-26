-- What a restore can lose without losing a row (W5.3 drill, 2026-12-26).
--
-- Restoring a logical backup into a new Supabase project brought back every
-- row, but the new project's default privileges gave visitors and signed-in
-- users TRUNCATE on every table, and the rules on stored files were gone.
-- The restore gate passed anyway. It now asks this function too.
CREATE FUNCTION public.restore_setup()
RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  WITH rel AS (
    SELECT c.oid, c.relname, c.relkind, c.relrowsecurity FROM pg_catalog.pg_class c
    WHERE c.relnamespace = 'public'::regnamespace AND c.relkind IN ('r', 'p', 'v', 'm')
  ), problem(name, item) AS (
    SELECT 'visitor_access', relname::text FROM rel
    WHERE has_table_privilege('anon', oid, 'SELECT, INSERT, UPDATE, DELETE, TRUNCATE')
    UNION ALL
    SELECT 'member_truncate', relname::text FROM rel WHERE has_table_privilege('authenticated', oid, 'TRUNCATE')
    UNION ALL
    SELECT 'row_security', relname::text FROM rel WHERE relkind IN ('r', 'p') AND NOT relrowsecurity
    UNION ALL
    SELECT 'service_functions', p.oid::regprocedure::text
    FROM pg_catalog.pg_proc p
    WHERE p.pronamespace = 'public'::regnamespace
      AND p.proname IN ('tenant_offboard', 'person_erase', 'erasure_identifiers', 'restore_parity', 'restore_org_ids',
                        'restore_setup', 'ops_health', 'worker_lease', 'worker_begin', 'worker_finish', 'worker_heartbeat')
      AND (has_function_privilege('anon', p.oid, 'EXECUTE') OR has_function_privilege('authenticated', p.oid, 'EXECUTE'))
    UNION ALL
    SELECT 'file_rules', n FROM unnest(ARRAY['pilot_files_insert', 'pilot_files_select']) n
    WHERE NOT EXISTS (SELECT 1 FROM pg_catalog.pg_policies
                      WHERE schemaname = 'storage' AND tablename = 'objects' AND policyname = n)
  )
  SELECT jsonb_build_object('ok', NOT EXISTS (SELECT 1 FROM problem),
    'problems', coalesce((SELECT jsonb_object_agg(name, items) FROM (
      SELECT name, jsonb_agg(item ORDER BY item) AS items FROM problem GROUP BY name) g), '{}'));
$$;
REVOKE ALL ON FUNCTION public.restore_setup() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.restore_setup() TO service_role;
