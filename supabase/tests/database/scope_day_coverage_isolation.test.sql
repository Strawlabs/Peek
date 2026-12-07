-- Phase 1 W3.2: coverage is prepared only inside the allocation transaction
-- (REPEATABLE READ), so coverage and cells come from one snapshot (v3.2.1 §1.1).
BEGIN;   -- READ COMMITTED
CREATE EXTENSION IF NOT EXISTS pgtap WITH SCHEMA extensions;
SELECT plan(1);
SELECT throws_ok($$SELECT public.prepare_scope_day_coverage('org_none', gen_random_uuid(), '2026-11-01', '2026-11-30', 'application')$$,
  '25000', NULL, 'prepare refuses to run outside REPEATABLE READ');
SELECT * FROM finish();
ROLLBACK;
