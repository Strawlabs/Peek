-- Phase 1 W3.3: two allocation runs for one org at the same time. Each is one
-- REPEATABLE READ transaction and reserves the next epoch: the second waits
-- for the first, then fails and must retry; a retry gets the next epoch.
-- The org has no cost facts, so a run commits with no cells. The fixture is
-- committed and deleted again (also at the start, in case a run stopped midway).
-- Connects to the local database as postgres over TCP (local password).
CREATE EXTENSION IF NOT EXISTS pgtap WITH SCHEMA extensions;
CREATE EXTENSION IF NOT EXISTS dblink WITH SCHEMA extensions;

DELETE FROM public.organizations WHERE id = 'org_arc';
INSERT INTO public.organizations (id, name) VALUES ('org_arc', 'Allocation Concurrency Org');

BEGIN;
SELECT plan(4);

SELECT extensions.dblink_connect('a1', format('host=%s port=%s dbname=%s user=postgres password=postgres',
  host(inet_server_addr()), inet_server_port(), current_database())) IS NOT NULL AS a1 \gset
SELECT extensions.dblink_connect('a2', format('host=%s port=%s dbname=%s user=postgres password=postgres',
  host(inet_server_addr()), inet_server_port(), current_database())) IS NOT NULL AS a2 \gset

CREATE FUNCTION pg_temp.race() RETURNS text LANGUAGE plpgsql AS $$
DECLARE r text; err text; run1 uuid;
BEGIN
  PERFORM extensions.dblink_exec('a1', 'BEGIN ISOLATION LEVEL REPEATABLE READ');
  SELECT x INTO run1 FROM extensions.dblink('a1',
    $q$SELECT public.alloc_run_begin('org_arc', '2026-11-01', '2026-11-30', ARRAY['application'], 'race')$q$) AS t(x uuid);
  PERFORM extensions.dblink_exec('a2', 'BEGIN ISOLATION LEVEL REPEATABLE READ');
  PERFORM extensions.dblink_send_query('a2',
    $q$SELECT public.alloc_run_begin('org_arc', '2026-11-01', '2026-11-30', ARRAY['application'], 'race')$q$);
  PERFORM pg_sleep(0.3);
  r := CASE WHEN extensions.dblink_is_busy('a2') = 1 THEN 'waited' ELSE 'did not wait' END;
  PERFORM * FROM extensions.dblink('a1', format('SELECT public.alloc_run_commit(%L, %L)', 'org_arc', run1)) AS t(x bigint);
  PERFORM extensions.dblink_exec('a1', 'COMMIT');
  PERFORM * FROM extensions.dblink_get_result('a2', false) AS t(x text);
  err := extensions.dblink_error_message('a2');
  PERFORM * FROM extensions.dblink_get_result('a2', false) AS t(x text);
  PERFORM extensions.dblink_exec('a2', 'ROLLBACK');
  RETURN r || ' / ' || CASE WHEN err LIKE '%duplicate key value violates unique constraint "alloc_run_org_id_epoch_key"%' THEN 'refused' ELSE coalesce(nullif(err, 'OK'), 'committed') END;
END $$;

SELECT is(pg_temp.race(), 'waited / refused', 'a second concurrent run for the org waits, then fails on the epoch');
SELECT is((SELECT count(*)::int FROM public.alloc_run WHERE org_id = 'org_arc'), 1, 'only the first run exists');

-- The retry, in a fresh REPEATABLE READ transaction, gets the next epoch.
SELECT extensions.dblink_exec('a2', 'BEGIN ISOLATION LEVEL REPEATABLE READ') IS NOT NULL AS b \gset
SELECT x AS retry FROM extensions.dblink('a2',
  $q$SELECT public.alloc_run_begin('org_arc', '2026-11-01', '2026-11-30', ARRAY['application'], 'race')$q$) AS t(x uuid) \gset
SELECT is((SELECT x FROM extensions.dblink('a2', format('SELECT public.alloc_run_commit(%L, %L)', 'org_arc', :'retry')) AS t(x bigint)),
  2::bigint, 'the retry commits as epoch 2');
SELECT extensions.dblink_exec('a2', 'COMMIT') IS NOT NULL AS c \gset
SELECT is((SELECT array_agg(epoch ORDER BY epoch)::text FROM public.alloc_epoch WHERE org_id = 'org_arc'), '{1,2}', 'epochs are 1 and 2');

SELECT extensions.dblink_disconnect('a1') IS NOT NULL AS d1 \gset
SELECT extensions.dblink_disconnect('a2') IS NOT NULL AS d2 \gset
SELECT * FROM finish();
ROLLBACK;
DELETE FROM public.organizations WHERE id = 'org_arc';
