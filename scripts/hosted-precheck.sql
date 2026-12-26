-- Read-only look at the hosted database before the upgrade. Structure, counts
-- and account emails only: no prompts, keys or other row contents.
-- Compare the result with scripts/rehearse-hosted-upgrade.sh --keep.
-- Keep the output out of the repository: it is public, and part 6 lists people.
BEGIN TRANSACTION READ ONLY;
\echo 1. Migrations recorded
SELECT version FROM supabase_migrations.schema_migrations ORDER BY 1;
\echo 2. Columns
SELECT table_name, string_agg(column_name || ':' || data_type, ', ' ORDER BY ordinal_position) AS columns
FROM information_schema.columns WHERE table_schema = 'public' GROUP BY 1 ORDER BY 1;
\echo 3. Exact row counts
SELECT c.relname, (xpath('/row/n/text()', query_to_xml(format('SELECT count(*) AS n FROM public.%I', c.relname), false, true, '')))[1]::text AS rows
FROM pg_class c WHERE c.relnamespace = 'public'::regnamespace AND c.relkind IN ('r', 'p') ORDER BY 1;
\echo 4. Constraints, policies, triggers, views, functions
SELECT conrelid::regclass AS tbl, conname, pg_get_constraintdef(oid) FROM pg_constraint
WHERE connamespace = 'public'::regnamespace AND contype IN ('p', 'f', 'u') ORDER BY 1, 2;
SELECT tablename, policyname, cmd, roles, qual, with_check FROM pg_policies WHERE schemaname IN ('public', 'storage') ORDER BY 1, 2;
SELECT tgrelid::regclass AS tbl, tgname FROM pg_trigger t JOIN pg_class c ON c.oid = t.tgrelid
WHERE NOT tgisinternal AND c.relnamespace = 'public'::regnamespace;
SELECT relname FROM pg_class WHERE relnamespace = 'public'::regnamespace AND relkind IN ('v', 'm');
SELECT oid::regprocedure AS function FROM pg_proc WHERE pronamespace = 'public'::regnamespace ORDER BY 1;
\echo 5. Extensions available for the migrations
SELECT name, default_version, installed_version FROM pg_available_extensions WHERE name IN ('pgcrypto', 'pg_cron', 'btree_gist', 'pg_net') ORDER BY 1;
\echo 6. Who the upgrade would make a member, and with which role: every line needs a yes
SELECT au.email, u.role AS listed_role, u.status, au.created_at::date AS account_created, au.last_sign_in_at::date AS last_sign_in
FROM public.users u JOIN auth.users au
  ON au.id::text = u.id OR (u.status = 'Active' AND lower(au.email) = lower(u.email)) ORDER BY 1;
ROLLBACK;
