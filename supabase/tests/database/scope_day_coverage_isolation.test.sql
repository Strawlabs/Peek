-- Phase 1 W3.2–3.3: coverage and allocation runs only run inside the
-- allocation transaction (REPEATABLE READ), so coverage and cells come from
-- one snapshot (v3.2.1 §1.1).
BEGIN;   -- READ COMMITTED
CREATE EXTENSION IF NOT EXISTS pgtap WITH SCHEMA extensions;
SELECT plan(2);
SELECT throws_ok($$SELECT public.prepare_scope_day_coverage('org_none', gen_random_uuid(), '2026-11-01', '2026-11-30', 'application')$$,
  '25000', NULL, 'prepare refuses to run outside REPEATABLE READ');
SELECT throws_ok($$SELECT public.alloc_run_begin('org_none', '2026-11-01', '2026-11-30', ARRAY['application'], 'x')$$,
  '25000', NULL, 'an allocation run refuses to start outside REPEATABLE READ');
SELECT * FROM finish();
ROLLBACK;
