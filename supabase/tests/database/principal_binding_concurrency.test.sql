-- Phase 1 W3.1: two connections attest overlapping bindings at the same time;
-- exactly one may commit (v3.2 C2: exclusion constraints, not a trigger).
-- Both sessions must see the org, so the fixture is committed and deleted
-- again at the end (and at the start, in case a run stopped midway).
-- Connects to the local database as postgres over TCP (local password).
CREATE EXTENSION IF NOT EXISTS pgtap WITH SCHEMA extensions;
CREATE EXTENSION IF NOT EXISTS dblink WITH SCHEMA extensions;

DELETE FROM public.organizations WHERE id = 'org_bc';
INSERT INTO public.organizations (id, name) VALUES ('org_bc', 'Concurrency Org');

BEGIN;
SELECT plan(6);

SELECT extensions.dblink_connect('c1', format('host=%s port=%s dbname=%s user=postgres password=postgres',
  host(inet_server_addr()), inet_server_port(), current_database())) IS NOT NULL AS c1 \gset
SELECT extensions.dblink_connect('c2', format('host=%s port=%s dbname=%s user=postgres password=postgres',
  host(inet_server_addr()), inet_server_port(), current_database())) IS NOT NULL AS c2 \gset

-- One insert of an attested binding for subject s, as the RPC would write it.
CREATE FUNCTION pg_temp.ins(s uuid, mode text, d1 int, d2 int) RETURNS text LANGUAGE sql AS $$
  SELECT format($q$INSERT INTO public.principal_binding (org_id, subject_type, subject_id, target_type, target_id, mode, state,
                     valid_days, attested_by, attested_on)
                   VALUES ('org_bc', 'principal', %L, 'application', gen_random_uuid(), %L, 'active',
                     daterange(current_date + %s, current_date + %s), gen_random_uuid(), current_date)$q$, s, mode, d1, d2);
$$;
-- c1 inserts and holds its transaction open; c2 sends an overlapping insert,
-- which waits on c1; c1 commits; c2's result is collected.
CREATE FUNCTION pg_temp.race(first text, second text) RETURNS text LANGUAGE plpgsql AS $$
DECLARE r text; err text;
BEGIN
  PERFORM extensions.dblink_exec('c1', 'BEGIN');
  PERFORM extensions.dblink_exec('c1', first);
  PERFORM extensions.dblink_send_query('c2', second);
  PERFORM pg_sleep(0.3);
  r := CASE WHEN extensions.dblink_is_busy('c2') = 1 THEN 'waited' ELSE 'did not wait' END;
  PERFORM extensions.dblink_exec('c1', 'COMMIT');
  PERFORM * FROM extensions.dblink_get_result('c2', false) AS t(x text);
  err := extensions.dblink_error_message('c2');
  PERFORM * FROM extensions.dblink_get_result('c2', false) AS t(x text);
  RETURN r || ' / ' || CASE WHEN err LIKE '%conflicting key value violates exclusion constraint%' THEN 'refused' ELSE coalesce(nullif(err, 'OK'), 'committed') END;
END $$;

SELECT gen_random_uuid() AS s1, gen_random_uuid() AS s2, gen_random_uuid() AS s3 \gset

SELECT is(pg_temp.race(pg_temp.ins(:'s1', 'exclusive', 0, 30), pg_temp.ins(:'s1', 'exclusive', 10, 40)), 'waited / refused',
  'two concurrent overlapping exclusive bindings: the second waits, then is refused');
SELECT is((SELECT count(*)::int FROM public.principal_binding WHERE org_id = 'org_bc' AND subject_id = :'s1'), 1, 'only one committed');

SELECT is(pg_temp.race(pg_temp.ins(:'s2', 'exclusive', 0, 30), pg_temp.ins(:'s2', 'shared', 5, 10)), 'waited / refused',
  'an exclusive and a concurrent overlapping shared binding: the second is refused');
SELECT is((SELECT count(*)::int FROM public.principal_binding WHERE org_id = 'org_bc' AND subject_id = :'s2'), 1, 'only one committed');

SELECT is(pg_temp.race(pg_temp.ins(:'s3', 'shared', 0, 30), pg_temp.ins(:'s3', 'shared', 5, 10)), 'did not wait / committed',
  'two shared bindings do not conflict');
SELECT is((SELECT count(*)::int FROM public.principal_binding WHERE org_id = 'org_bc' AND subject_id = :'s3'), 2, 'both committed');

SELECT * FROM finish();
ROLLBACK;

SELECT extensions.dblink_disconnect('c1');
SELECT extensions.dblink_disconnect('c2');
DELETE FROM public.organizations WHERE id = 'org_bc';
