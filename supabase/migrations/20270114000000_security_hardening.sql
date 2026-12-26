-- Migration: W5.5 security pass
--
-- Found by the security baseline test (security_baseline.test.sql):
-- 1. 28 public tables grant TRUNCATE, REFERENCES and TRIGGER to
--    authenticated, from early migrations. TRUNCATE ignores row-level
--    security. PostgREST cannot issue it, so it was not reachable through the
--    API, but no client role needs any of the three.
-- 2. Six SECURITY DEFINER trigger functions were executable by anon and
--    authenticated through the default PUBLIC grant. Calling a trigger
--    function directly fails, and firing a trigger needs no EXECUTE grant, so
--    nothing depends on it; revoked so the baseline can require that no
--    client role can execute any SECURITY DEFINER function it was not
--    explicitly granted.

DO $$
DECLARE
  t record;
  f record;
BEGIN
  FOR t IN SELECT c.relname FROM pg_class c
           WHERE c.relnamespace = 'public'::regnamespace AND c.relkind IN ('r', 'p', 'v', 'm') LOOP
    EXECUTE format('REVOKE TRUNCATE, REFERENCES, TRIGGER ON TABLE public.%I FROM PUBLIC, anon, authenticated', t.relname);
  END LOOP;

  FOR f IN SELECT p.oid::regprocedure AS sig FROM pg_proc p
           WHERE p.pronamespace = 'public'::regnamespace AND p.prosecdef AND p.prorettype = 'trigger'::regtype LOOP
    EXECUTE format('REVOKE EXECUTE ON FUNCTION %s FROM PUBLIC, anon, authenticated', f.sig);
  END LOOP;
END $$;
