-- Migration: bring the hosted database's legacy tables to the shape the later
-- migrations expect, keeping every row.
--
-- Why. The hosted project was set up by hand in June 2026, and an early
-- version of 20240626180000 then created public.organizations with uuid ids.
-- The current migrations use text ids, so every deployment since 2026-08-15
-- stopped at 20260730000001 with "operator does not exist: uuid = text".
-- Past that, 20261201000000 would stop too: it replaces the primary key of
-- public.users, which the legacy tables still reference.
--
-- What it does, only when public.organizations.id is uuid:
--   1. drops the policies on public tables. They may name the columns being
--      converted, and 20260730000001 and 20261201000000 create the real ones.
--      Row security is switched on first, so until then access is refused.
--   2. drops foreign keys that point at organizations (put back in step 4) or
--      at a table whose primary key 20261201000000 replaces (not put back:
--      (org_id, id) is no longer something a single column can reference).
--   3. converts organizations.id, the columns that referenced it, and any
--      other uuid org_id column to text. A uuid keeps its usual spelling.
--   4. puts the foreign keys to organizations back.
-- No row is deleted and no value changes meaning. On a database built from
-- the current migrations the ids are already text and this does nothing.
--
-- Its date places it after 20240626180000, the last migration recorded on the
-- hosted project, and before 20260730000001.
-- Rehearsal: scripts/rehearse-hosted-upgrade.sh. Steps: docs/runbooks/hosted-upgrade.md.

DO $$
DECLARE
  r      record;
  fks    jsonb := '[]';
  -- Tables whose primary key 20261201000000 replaces.
  rekeyed text[] := ARRAY['budgets', 'providers', 'policies', 'recommendations', 'outcomes', 'users'];
BEGIN
  IF (SELECT format_type(a.atttypid, a.atttypmod) FROM pg_attribute a
       WHERE a.attrelid = to_regclass('public.organizations') AND a.attname = 'id' AND NOT a.attisdropped)
     IS DISTINCT FROM 'uuid' THEN
    RETURN;
  END IF;

  -- 1. Policies.
  FOR r IN SELECT tablename FROM pg_tables WHERE schemaname = 'public' LOOP
    EXECUTE format('ALTER TABLE public.%I ENABLE ROW LEVEL SECURITY', r.tablename);
  END LOOP;
  FOR r IN SELECT tablename, policyname FROM pg_policies WHERE schemaname = 'public' LOOP
    EXECUTE format('DROP POLICY %I ON public.%I', r.policyname, r.tablename);
  END LOOP;

  -- 2. Foreign keys.
  FOR r IN
    SELECT c.conrelid::regclass::text AS child, c.conname, pg_get_constraintdef(c.oid) AS def,
           c.confrelid = 'public.organizations'::regclass AS to_org,
           (SELECT array_agg(a.attname::text) FROM pg_attribute a
             WHERE a.attrelid = c.conrelid AND a.attnum = ANY (c.conkey)) AS cols
    FROM pg_constraint c
    JOIN pg_class p ON p.oid = c.confrelid
    WHERE c.contype = 'f' AND p.relnamespace = 'public'::regnamespace
      AND (p.relname = 'organizations' OR p.relname = ANY (rekeyed))
  LOOP
    EXECUTE format('ALTER TABLE %s DROP CONSTRAINT %I', r.child, r.conname);
    IF r.to_org THEN
      fks := fks || jsonb_build_object('child', r.child, 'name', r.conname, 'def', r.def, 'cols', r.cols);
    ELSE
      RAISE NOTICE 'dropped % on %: %', r.conname, r.child, r.def;
    END IF;
  END LOOP;

  -- 3. Types. A generated uuid default does not fit a text id; new
  --    organizations get their id from create_organization().
  ALTER TABLE public.organizations ALTER COLUMN id DROP DEFAULT;
  ALTER TABLE public.organizations ALTER COLUMN id TYPE text USING id::text;
  FOR r IN
    SELECT a.attrelid::regclass::text AS child, a.attname
    FROM pg_attribute a
    JOIN pg_class t ON t.oid = a.attrelid
    WHERE t.relkind IN ('r', 'p') AND a.attnum > 0 AND NOT a.attisdropped AND a.atttypid = 'uuid'::regtype
      AND ((t.relnamespace = 'public'::regnamespace AND a.attname = 'org_id')
           OR EXISTS (SELECT 1 FROM jsonb_array_elements(fks) f
                       WHERE f ->> 'child' = a.attrelid::regclass::text AND f -> 'cols' ? a.attname::text))
  LOOP
    EXECUTE format('ALTER TABLE %s ALTER COLUMN %I DROP DEFAULT', r.child, r.attname);
    EXECUTE format('ALTER TABLE %s ALTER COLUMN %I TYPE text USING %I::text', r.child, r.attname, r.attname);
  END LOOP;

  -- 4. Foreign keys to organizations, as they were.
  FOR r IN SELECT f ->> 'child' AS child, f ->> 'name' AS name, f ->> 'def' AS def FROM jsonb_array_elements(fks) f LOOP
    EXECUTE format('ALTER TABLE %s ADD CONSTRAINT %I %s', r.child, r.name, r.def);
  END LOOP;
END $$;
