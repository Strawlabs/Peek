-- Migration: restore parity check (W5.3)
--
-- The restore gate runs after a restore and ledger replay, before the restored
-- database serves traffic. Its last step is a parity check: the restored data
-- must still satisfy the invariants the live system enforces when it writes.
-- A restore that broke them (a partial restore, a torn backup, a replay bug)
-- fails the gate.
--
-- restore_parity(org) checks, for one organization:
--   1. audit_chain: every audit event's hash verifies and the chain is unbroken
--      (same rule as verify_audit_chain).
--   2. invoices_balance: each invoice's charges sum to its total, in its currency.
--   3. assignments_conserve: for each run and charge it covers, the assignments
--      sum to the charge's effective cost, in its currency.
--   4. snapshot_hashes: each report snapshot's stored hash matches its content,
--      and each person-detail hash matches its lines.
--   5. persons_totals: each FinOps snapshot's person lines sum to persons_total.
--
-- Service role only. verify_audit_chain and pilot_conservation_check need an
-- org member, and the gate runs with no user.
--
-- Also: tenant_offboard becomes replay-safe. The gate re-runs it with the
-- original tombstone on a restored organization; if the restored database
-- already holds that tombstone's tenant_deletion row, the replay is counted
-- on it instead of failing on the primary key. Only the final insert changes.

ALTER TABLE public.tenant_deletion
  ADD COLUMN replays          integer     NOT NULL DEFAULT 0,
  ADD COLUMN last_replayed_at timestamptz;

CREATE OR REPLACE FUNCTION public.tenant_offboard(p_org_id text, p_tombstone_id uuid, p_requested_at timestamptz, p_storage jsonb DEFAULT '{}')
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_counts jsonb;
  v_left   jsonb;
  v_files  bigint := 0;
  v_pass   integer;
  v_pending integer;
  v_orphans jsonb;
  t        record;
BEGIN
  IF NOT EXISTS (SELECT 1 FROM public.organizations WHERE id = p_org_id) THEN
    RAISE EXCEPTION 'organization not found' USING ERRCODE = 'P0002';
  END IF;
  -- Stored files go first (through the storage API, by the function).
  IF to_regclass('storage.objects') IS NOT NULL THEN
    EXECUTE $q$SELECT count(*) FROM storage.objects WHERE bucket_id <> 'erasure-ledger-dev' AND name LIKE $1$q$
      INTO v_files USING replace(replace(p_org_id, '%', '\%'), '_', '\_') || '/%';
    IF v_files > 0 THEN
      RAISE EXCEPTION '% stored files of this organization are still present; delete them first', v_files USING ERRCODE = 'P0001';
    END IF;
  END IF;

  v_counts := public.tenant_row_counts(p_org_id);
  -- Sign-in accounts that belong to no other organization: the function
  -- deletes them through the auth admin API once this commits.
  SELECT coalesce(jsonb_agg(m.user_id ORDER BY m.user_id), '[]'::jsonb) INTO v_orphans FROM public.org_members m
  WHERE m.org_id = p_org_id AND NOT EXISTS (SELECT 1 FROM public.org_members o WHERE o.user_id = m.user_id AND o.org_id <> p_org_id);
  PERFORM set_config('peek.offboarding', 'on', true);
  -- Delete table by table, leaves first: a table still referenced by
  -- another is retried on the next pass (each attempt in its own savepoint).
  FOR v_pass IN 1..30 LOOP
    v_pending := 0;
    FOR t IN SELECT c.relname FROM pg_class c JOIN pg_attribute a ON a.attrelid = c.oid AND a.attname = 'org_id' AND NOT a.attisdropped
             WHERE c.relnamespace = 'public'::regnamespace AND c.relkind IN ('r', 'p') AND c.relname NOT IN ('tenant_deletion', 'organizations')
             ORDER BY 1 LOOP
      BEGIN
        EXECUTE format('DELETE FROM public.%I WHERE org_id = $1', t.relname) USING p_org_id;
      EXCEPTION WHEN foreign_key_violation OR restrict_violation THEN
        v_pending := v_pending + 1;
      END;
    END LOOP;
    EXIT WHEN v_pending = 0;
  END LOOP;
  DELETE FROM public.organizations WHERE id = p_org_id;
  v_left := public.tenant_row_counts(p_org_id);
  IF v_left <> '{}'::jsonb THEN
    RAISE EXCEPTION 'offboarding incomplete: rows remain in %', v_left USING ERRCODE = 'P0001';
  END IF;

  -- A restore replays the original tombstone. If the restored database still
  -- holds this tombstone's record, count the replay; never let one tombstone
  -- stand for two organizations.
  INSERT INTO public.tenant_deletion (org_id, tombstone_id, requested_at, counts, storage)
  VALUES (p_org_id, p_tombstone_id, p_requested_at, v_counts, coalesce(p_storage, '{}'))
  ON CONFLICT (tombstone_id) DO UPDATE
    SET replays = public.tenant_deletion.replays + 1, last_replayed_at = now()
    WHERE public.tenant_deletion.org_id = EXCLUDED.org_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'tombstone % already records another organization', p_tombstone_id USING ERRCODE = '23505';
  END IF;
  RETURN jsonb_build_object('tombstone_id', p_tombstone_id, 'counts', v_counts, 'completed_at', now(), 'accounts_to_delete', v_orphans);
END $$;

CREATE OR REPLACE FUNCTION public.restore_parity(p_org_id text)
RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  r record;
  v_prev_hash text := NULL;
  v_expect bigint := 1;
  v_bad_seq bigint := NULL;
  v_events bigint := 0;
  v_invoices jsonb;
  v_assign jsonb;
  v_snap jsonb;
  v_totals jsonb;
  v_checks jsonb;
BEGIN
  -- 1. Audit chain.
  FOR r IN SELECT * FROM public.audit_events WHERE org_id = p_org_id ORDER BY seq LOOP
    v_events := v_events + 1;
    IF v_bad_seq IS NULL AND (r.seq <> v_expect
       OR r.prev_hash IS DISTINCT FROM v_prev_hash
       OR r.hash <> public.audit_event_hash(r.prev_hash, r.org_id, r.seq, r.occurred_at, r.actor,
                                            r.action, r.entity_type, r.entity_id, r.payload)) THEN
      v_bad_seq := r.seq;
    END IF;
    v_prev_hash := r.hash;
    v_expect := v_expect + 1;
  END LOOP;

  -- 2. Invoices balance.
  SELECT jsonb_build_object('check', 'invoices_balance', 'checked', count(*),
           'failures', coalesce(jsonb_agg(jsonb_build_object('invoice_id', x.id, 'total', x.total,
                         'charges_sum', x.charges_sum, 'other_currency', x.bad_ccy))
                       FILTER (WHERE x.charges_sum <> x.total OR x.bad_ccy > 0), '[]'::jsonb))
    INTO v_invoices
  FROM (
    SELECT i.id, i.total,
           (SELECT coalesce(sum(c.billed_cost), 0) FROM public.charge c WHERE c.org_id = i.org_id AND c.invoice_id = i.id) AS charges_sum,
           (SELECT count(*) FROM public.charge c WHERE c.org_id = i.org_id AND c.invoice_id = i.id
              AND c.billing_currency <> i.currency) AS bad_ccy
    FROM public.invoice i WHERE i.org_id = p_org_id
  ) x;

  -- 3. Assignments conserve each charge they cover.
  SELECT jsonb_build_object('check', 'assignments_conserve', 'checked', count(*),
           'failures', coalesce(jsonb_agg(jsonb_build_object('run_id', x.run_id, 'charge_id', x.charge_id,
                         'effective_cost', x.effective_cost, 'assigned', x.assigned, 'other_currency', x.bad_ccy))
                       FILTER (WHERE x.effective_cost IS NULL OR x.assigned <> x.effective_cost OR x.bad_ccy > 0), '[]'::jsonb))
    INTO v_assign
  FROM (
    SELECT a.run_id, a.charge_id, c.effective_cost, sum(a.assigned_cost) AS assigned,
           count(*) FILTER (WHERE a.currency IS DISTINCT FROM c.billing_currency) AS bad_ccy
    FROM public.cost_assignment a
    LEFT JOIN public.charge c ON c.org_id = a.org_id AND c.id = a.charge_id
    WHERE a.org_id = p_org_id
    GROUP BY a.run_id, a.charge_id, c.effective_cost
  ) x;

  -- 4. Snapshot hashes.
  SELECT jsonb_build_object('check', 'snapshot_hashes', 'checked', count(*),
           'failures', coalesce(jsonb_agg(jsonb_build_object('snapshot_id', x.id, 'core_ok', x.core_ok, 'person_ok', x.person_ok))
                       FILTER (WHERE NOT x.core_ok OR x.person_ok IS FALSE), '[]'::jsonb))
    INTO v_snap
  FROM (
    SELECT s.id,
           encode(extensions.digest(s.report::text, 'sha256'), 'hex') = s.content_hash AS core_ok,
           CASE WHEN d.snapshot_id IS NULL THEN NULL
                ELSE d.content_hash = public.report_person_detail_hash(p_org_id, s.id) END AS person_ok
    FROM public.report_snapshot s
    LEFT JOIN public.report_snapshot_person_detail d ON d.org_id = s.org_id AND d.snapshot_id = s.id
    WHERE s.org_id = p_org_id
  ) x;

  -- 5. FinOps person totals.
  SELECT jsonb_build_object('check', 'persons_totals', 'checked', count(*),
           'failures', coalesce(jsonb_agg(jsonb_build_object('snapshot_id', x.id, 'persons_total', x.persons_total, 'lines_sum', x.lines_sum))
                       FILTER (WHERE x.lines_sum <> x.persons_total), '[]'::jsonb))
    INTO v_totals
  FROM (
    SELECT s.id, s.persons_total,
           (SELECT coalesce(sum(l.amount), 0) FROM public.report_snapshot_person_line l
            WHERE l.org_id = s.org_id AND l.snapshot_id = s.id) AS lines_sum
    FROM public.report_snapshot s WHERE s.org_id = p_org_id AND s.kind = 'finops'
  ) x;

  v_checks := jsonb_build_array(
    jsonb_build_object('check', 'audit_chain', 'checked', v_events,
      'failures', CASE WHEN v_bad_seq IS NULL THEN '[]'::jsonb ELSE jsonb_build_array(jsonb_build_object('first_bad_seq', v_bad_seq)) END),
    v_invoices, v_assign, v_snap, v_totals);

  RETURN jsonb_build_object(
    'org_id', p_org_id,
    'ok', NOT EXISTS (SELECT 1 FROM jsonb_array_elements(v_checks) c WHERE jsonb_array_length(c -> 'failures') > 0),
    'checks', v_checks);
END;
$$;

-- Every organization in the restored database, for the gate's parity pass.
CREATE OR REPLACE FUNCTION public.restore_org_ids()
RETURNS SETOF text
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$ SELECT id::text FROM public.organizations ORDER BY id $$;

REVOKE ALL ON FUNCTION public.restore_parity(text), public.restore_org_ids() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.restore_parity(text), public.restore_org_ids() TO service_role;
