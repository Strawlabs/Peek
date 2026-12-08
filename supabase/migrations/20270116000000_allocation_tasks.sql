-- Allocation-only tasks: re-allocate the affected days when a binding changes.
--
-- Found in the latest flow recording: a key bound from Nov 8 still showed as
-- "no owner" in the November FinOps report. The worker allocates only after
-- a successful sync, and only the days that sync loaded (W3.4), so attesting,
-- ending or revoking a binding, or binding checks marking one suspect,
-- changed nothing until a later sync happened to cover those days.
--
-- Now any change to a live binding queues an org-level `allocate` task for
-- the days it touches, up to today. The worker runs the allocation alone: no
-- connector, no provider call, no key decrypted.
--
--   ingest_task                kind 'allocate'; connector_id is NULL exactly for that kind
--   ingest_allocate_request    queue (or widen) the org's one waiting allocate task
--   principal_binding_realloc  AFTER INSERT/UPDATE trigger on principal_binding
--   worker_lease               leases allocate tasks without a connector or credential
--   worker_finish              connector bookkeeping only for connector tasks
--   ingest_task_binding_checks binding checks still follow syncs only
--
-- Decisions (flagged in the PR):
--   * One waiting allocate task per org. A new request widens its window to
--     the union of both, so a burst of edits (binding checks marking many
--     bindings suspect in one statement) costs one run. A new task waits
--     20 s before it can be leased, so edits made together land in one run.
--   * The window ends today (UTC) and starts at most 399 days back, the
--     400-day limit of alloc_run_begin; older days keep their last run.
--   * A binding change queues work only when the org has usage cost in the
--     window. Seat charges are allocated by person ownership, not bindings,
--     so they are not a reason to re-run here.
--   * Invoice uploads still wait for the next sync (allocation.md, "Not yet");
--     ingest_allocate_request is the hook for that change.

-- ---------------------------------------------------------------------------
-- 1. The task kind
ALTER TABLE public.ingest_task DROP CONSTRAINT ingest_task_kind_check;
ALTER TABLE public.ingest_task
  ADD CONSTRAINT ingest_task_kind_check CHECK (kind IN ('backfill', 'incremental', 'revision', 'manual', 'allocate'));
ALTER TABLE public.ingest_task ALTER COLUMN connector_id DROP NOT NULL;
ALTER TABLE public.ingest_task
  ADD CONSTRAINT ingest_task_allocate_shape CHECK (
    (kind = 'allocate') = (connector_id IS NULL)
    AND (kind <> 'allocate' OR window_start IS NOT NULL));
-- One waiting allocate task per org: requests widen it (ON CONFLICT below).
CREATE UNIQUE INDEX ingest_task_allocate_queued ON public.ingest_task (org_id)
  WHERE kind = 'allocate' AND status = 'queued';

-- ---------------------------------------------------------------------------
-- 2. Queue (or widen) the org's allocate task. Internal: callers are triggers.
CREATE OR REPLACE FUNCTION public.ingest_allocate_request(p_org_id text, p_from date, p_to date, p_reason text)
RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_today date := (now() AT TIME ZONE 'UTC')::date;
  v_from  date := greatest(p_from, v_today - 399);
  v_to    date := least(p_to, v_today);
  v_id    uuid;
BEGIN
  IF p_org_id IS NULL OR v_from IS NULL OR v_to IS NULL OR v_to < v_from THEN
    RETURN NULL;
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.cost_fact
                 WHERE org_id = p_org_id AND superseded_by IS NULL AND is_usage
                   AND cost_date BETWEEN v_from AND v_to) THEN
    RETURN NULL;
  END IF;
  INSERT INTO public.ingest_task AS t (org_id, connector_id, kind, window_start, window_end, priority, run_after, requested_by, result)
  VALUES (p_org_id, NULL, 'allocate', v_from, v_to, 1, now() + interval '20 seconds', auth.uid(),
          jsonb_build_object('reasons', jsonb_build_array(p_reason)))
  ON CONFLICT (org_id) WHERE kind = 'allocate' AND status = 'queued'
  DO UPDATE SET window_start = least(t.window_start, EXCLUDED.window_start),
                window_end   = greatest(t.window_end, EXCLUDED.window_end),
                result = jsonb_build_object('reasons',
                  (SELECT coalesce(jsonb_agg(DISTINCT r), '[]'::jsonb)
                   FROM jsonb_array_elements_text(coalesce(t.result -> 'reasons', '[]'::jsonb) || (EXCLUDED.result -> 'reasons')) r))
  RETURNING t.id INTO v_id;
  RETURN v_id;
END $$;
REVOKE ALL ON FUNCTION public.ingest_allocate_request(text, date, date, text) FROM PUBLIC, anon, authenticated, service_role;

-- ---------------------------------------------------------------------------
-- 3. Binding changes. A change matters when the binding is live (active or
-- suspect) before or after it; the days are the union of both ranges.
CREATE OR REPLACE FUNCTION public.principal_binding_realloc() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_old boolean := TG_OP = 'UPDATE' AND OLD.state IN ('active', 'suspect');
  v_new boolean := NEW.state IN ('active', 'suspect');
  v_days daterange;
BEGIN
  IF NOT (v_old OR v_new) THEN
    RETURN NULL;
  END IF;
  v_days := CASE WHEN v_old AND v_new THEN range_merge(OLD.valid_days, NEW.valid_days)
                 WHEN v_old THEN OLD.valid_days ELSE NEW.valid_days END;
  -- Allocation is derived data: a failure to queue must never undo the binding.
  -- An unbounded (shared) range runs to today.
  BEGIN
    PERFORM public.ingest_allocate_request(NEW.org_id, lower(v_days),
      CASE WHEN upper_inf(v_days) THEN (now() AT TIME ZONE 'UTC')::date ELSE upper(v_days) - 1 END,
      'binding:' || lower(TG_OP));
  EXCEPTION WHEN OTHERS THEN
    RAISE WARNING 'could not queue re-allocation for org %: % (%)', NEW.org_id, SQLERRM, SQLSTATE;
  END;
  RETURN NULL;
END $$;
REVOKE ALL ON FUNCTION public.principal_binding_realloc() FROM PUBLIC, anon, authenticated, service_role;

CREATE TRIGGER principal_binding_realloc
  AFTER INSERT OR UPDATE OF state, valid_days, mode, target_type, target_id ON public.principal_binding
  FOR EACH ROW EXECUTE FUNCTION public.principal_binding_realloc();

-- ---------------------------------------------------------------------------
-- 4. Binding checks follow syncs, which bring new usage evidence; an
-- allocate task brings none (and runs because a binding changed).
DROP TRIGGER ingest_task_binding_checks ON public.ingest_task;
CREATE TRIGGER ingest_task_binding_checks
  AFTER UPDATE OF status ON public.ingest_task
  FOR EACH ROW
  WHEN (NEW.status = 'succeeded' AND OLD.status IS DISTINCT FROM 'succeeded' AND NEW.window_start IS NOT NULL
        AND NEW.kind <> 'allocate')
  EXECUTE FUNCTION public.binding_checks_after_sync();

-- ---------------------------------------------------------------------------
-- 5. Leasing. Connector tasks: unchanged from 20261230000000. Allocate tasks
-- need no connector or key and are not audited as a key use; at most one
-- runs per org (two would only race for the epoch).
CREATE OR REPLACE FUNCTION public.worker_lease(p_worker text, p_lease_seconds integer DEFAULT 900)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  t   public.ingest_task;
  c   public.connector;
  k   public.connector_credential;
  v_newest timestamptz;
BEGIN
  IF session_user <> 'peek_ingest_worker' THEN
    RAISE EXCEPTION 'only the ingestion worker leases tasks' USING ERRCODE = '42501';
  END IF;
  IF p_lease_seconds NOT BETWEEN 60 AND 3600 THEN
    RAISE EXCEPTION 'lease between 60 and 3600 seconds' USING ERRCODE = '22023';
  END IF;
  -- Serialise leasing, so two workers never both see a connector (or a
  -- provider organization) as free. Leasing is quick; the work is not held.
  PERFORM pg_advisory_xact_lock(hashtext('peek.worker_lease'));

  SELECT tk.* INTO t
  FROM public.ingest_task tk
  LEFT JOIN public.connector cn ON cn.org_id = tk.org_id AND cn.id = tk.connector_id
  WHERE tk.status = 'queued' AND tk.run_after <= now()
    AND CASE WHEN tk.kind = 'allocate' THEN
          NOT EXISTS (SELECT 1 FROM public.ingest_task o
                      WHERE o.org_id = tk.org_id AND o.kind = 'allocate' AND o.status = 'leased' AND o.lease_until > now())
        ELSE
          cn.credential_status = 'stored' AND (cn.schedule_state = 'active' OR tk.kind = 'manual')
          AND (cn.credential_expires_at IS NULL OR cn.credential_expires_at > now())
          AND NOT EXISTS (
            SELECT 1 FROM public.ingest_task o
            JOIN public.connector oc ON oc.org_id = o.org_id AND oc.id = o.connector_id
            WHERE o.status = 'leased' AND o.lease_until > now()
              AND (oc.id = cn.id OR (oc.provider = cn.provider AND oc.external_org_id = cn.external_org_id)))
        END
  ORDER BY tk.priority, tk.run_after, tk.created_at
  LIMIT 1
  FOR UPDATE OF tk SKIP LOCKED;
  IF NOT FOUND THEN
    RETURN NULL;
  END IF;

  UPDATE public.ingest_task
  SET status = 'leased', attempts = attempts + 1, leased_by = left(p_worker, 120),
      lease_until = now() + make_interval(secs => p_lease_seconds), started_at = now()
  WHERE id = t.id
  RETURNING * INTO t;

  IF t.kind = 'allocate' THEN
    RETURN jsonb_build_object(
      'task', jsonb_build_object('id', t.id, 'org_id', t.org_id, 'connector_id', NULL, 'kind', t.kind,
                                 'window_start', t.window_start, 'window_end', t.window_end, 'attempts', t.attempts,
                                 'max_attempts', t.max_attempts, 'lease_until', t.lease_until),
      'connector', NULL, 'credential', NULL, 'context', '{}'::jsonb);
  END IF;

  SELECT * INTO c FROM public.connector WHERE org_id = t.org_id AND id = t.connector_id;
  SELECT * INTO k FROM public.connector_credential
  WHERE org_id = t.org_id AND connector_id = t.connector_id AND status = 'active';
  IF c.family = 'claude_compliance' THEN
    SELECT max(occurred_at) INTO v_newest FROM public.compliance_activity WHERE org_id = t.org_id AND connector_id = t.connector_id;
  END IF;

  PERFORM public.append_audit_event_system(t.org_id, 'credential.used', 'connector', t.connector_id::text,
    jsonb_build_object('task_id', t.id, 'kind', t.kind, 'credential_id', k.id, 'version', k.version, 'worker', left(p_worker, 120)));

  RETURN jsonb_build_object(
    'task', jsonb_build_object('id', t.id, 'org_id', t.org_id, 'connector_id', t.connector_id, 'kind', t.kind,
                               'window_start', t.window_start, 'window_end', t.window_end, 'attempts', t.attempts,
                               'max_attempts', t.max_attempts, 'lease_until', t.lease_until),
    'connector', jsonb_build_object('family', c.family, 'name', c.name, 'external_org_id', c.external_org_id,
                                    'auth_type', c.auth_type, 'capabilities', c.capabilities),
    'credential', jsonb_build_object('id', k.id, 'version', k.version, 'envelope', jsonb_build_object(
        'scheme', k.scheme, 'kek_ref', k.kek_ref, 'wrapped_dek', encode(k.wrapped_dek, 'base64'),
        'nonce', encode(k.nonce, 'base64'), 'ciphertext', encode(k.ciphertext, 'base64'))),
    'context', jsonb_build_object('compliance_newest_at', v_newest));
END;
$$;
REVOKE ALL ON FUNCTION public.worker_lease(text, integer) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.worker_lease(text, integer) TO peek_ingest_worker;

-- ---------------------------------------------------------------------------
-- 6. Finishing. Connector tasks: unchanged from 20261230000000. An allocate
-- task has no connector: no failure count, no pause, and a key cannot be
-- rejected; a run that gives up raises an org-level alert.
CREATE OR REPLACE FUNCTION public.worker_finish(p_task_id uuid, p_outcome text, p_result jsonb DEFAULT NULL, p_error jsonb DEFAULT NULL)
RETURNS text
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  t        public.ingest_task;
  c        public.connector;
  v_status text;
  v_fails  integer;
BEGIN
  IF session_user <> 'peek_ingest_worker' THEN
    RAISE EXCEPTION 'only the ingestion worker runs tasks' USING ERRCODE = '42501';
  END IF;
  IF p_outcome NOT IN ('succeeded', 'retry', 'failed', 'auth_failed') THEN
    RAISE EXCEPTION 'unknown outcome' USING ERRCODE = '22023';
  END IF;
  SELECT * INTO t FROM public.ingest_task WHERE id = p_task_id FOR UPDATE;
  IF NOT FOUND OR t.status <> 'leased' THEN
    -- Lease already expired and the task moved on: nothing to record.
    RETURN coalesce(t.status, 'unknown');
  END IF;

  IF t.kind = 'allocate' THEN
    IF p_outcome = 'auth_failed' THEN
      RAISE EXCEPTION 'an allocate task uses no key' USING ERRCODE = '22023';
    END IF;
    IF p_outcome = 'succeeded' THEN
      -- Keep why it was queued next to what the run did.
      UPDATE public.ingest_task SET status = 'succeeded', finished_at = now(), lease_until = NULL,
             result = coalesce(p_result, '{}'::jsonb) || jsonb_build_object('reasons', coalesce(t.result -> 'reasons', '[]'::jsonb))
      WHERE id = t.id;
      RETURN 'succeeded';
    END IF;
    IF p_outcome = 'retry' AND t.attempts < t.max_attempts THEN
      UPDATE public.ingest_task
      SET status = 'queued', lease_until = NULL, leased_by = NULL, last_error = p_error,
          run_after = now() + least(interval '6 hours', make_interval(mins => power(2, t.attempts)::integer))
                            + make_interval(secs => floor(random() * 30)::integer)
      WHERE id = t.id;
      RETURN 'queued';
    END IF;
    v_status := CASE WHEN p_outcome = 'retry' THEN 'dead' ELSE 'failed' END;
    UPDATE public.ingest_task SET status = v_status, finished_at = now(), lease_until = NULL, last_error = p_error
    WHERE id = t.id;
    PERFORM public.ingest_alert_raise(t.org_id, NULL, 'task_dead', 'warning',
      format('Re-allocating spend for %s to %s after a binding change could not complete. The next sync over those days allocates them again.',
             t.window_start, t.window_end),
      'task_dead:' || t.id, coalesce(p_error, '{}'));
    RETURN v_status;
  END IF;

  SELECT * INTO c FROM public.connector WHERE org_id = t.org_id AND id = t.connector_id FOR UPDATE;

  IF p_outcome = 'succeeded' THEN
    UPDATE public.ingest_task SET status = 'succeeded', finished_at = now(), lease_until = NULL, result = p_result
    WHERE id = t.id;
    UPDATE public.connector SET consecutive_failures = 0 WHERE org_id = c.org_id AND id = c.id;
    -- History is loaded when no window is waiting: none queued or running,
    -- and none that was only cancelled (paused, key rejected) and will be
    -- queued again on resume.
    IF t.kind = 'backfill' AND NOT EXISTS (
         SELECT 1 FROM public.ingest_task WHERE org_id = t.org_id AND connector_id = t.connector_id
           AND kind = 'backfill' AND status IN ('queued', 'leased') AND id <> t.id)
       AND NOT EXISTS (
         SELECT 1 FROM public.ingest_task w WHERE w.org_id = t.org_id AND w.connector_id = t.connector_id AND w.kind = 'backfill'
         GROUP BY w.window_start, w.window_end
         HAVING bool_and(w.status = 'cancelled')) THEN
      PERFORM public.ingest_alert_raise(t.org_id, t.connector_id, 'backfill_done', 'info',
        format('History for %s is loaded.', c.name), 'backfill_done:' || t.connector_id,
        jsonb_build_object('failed_windows', (SELECT count(*) FROM public.ingest_task WHERE org_id = t.org_id
          AND connector_id = t.connector_id AND kind = 'backfill' AND status IN ('failed', 'dead'))));
    END IF;
    RETURN 'succeeded';
  END IF;

  IF p_outcome = 'retry' AND t.attempts < t.max_attempts THEN
    v_status := 'queued';
    UPDATE public.ingest_task
    SET status = 'queued', lease_until = NULL, leased_by = NULL, last_error = p_error,
        -- 2, 4, 8, 16 ... minutes, at most 6 hours, plus up to 30 s of jitter.
        run_after = now() + least(interval '6 hours', make_interval(mins => power(2, t.attempts)::integer))
                          + make_interval(secs => floor(random() * 30)::integer)
    WHERE id = t.id;
    RETURN v_status;
  END IF;

  v_status := CASE WHEN p_outcome = 'retry' THEN 'dead' ELSE 'failed' END;
  UPDATE public.ingest_task SET status = v_status, finished_at = now(), lease_until = NULL, last_error = p_error
  WHERE id = t.id;
  UPDATE public.connector SET consecutive_failures = consecutive_failures + 1
  WHERE org_id = c.org_id AND id = c.id RETURNING consecutive_failures INTO v_fails;

  IF p_outcome = 'auth_failed' THEN
    UPDATE public.connector SET schedule_state = 'paused', schedule_paused_reason = 'key_rejected'
    WHERE org_id = c.org_id AND id = c.id;
    UPDATE public.ingest_task SET status = 'cancelled', finished_at = now()
    WHERE org_id = c.org_id AND connector_id = c.id AND status = 'queued';
    PERFORM public.ingest_alert_raise(c.org_id, c.id, 'connector_paused', 'critical',
      format('Anthropic rejected the stored key for %s. Scheduled refresh is paused until you replace the key.', c.name),
      format('paused:key_rejected:%s:%s', c.id, c.credential_version), coalesce(p_error, '{}'));
  ELSIF v_fails >= 5 AND c.schedule_state = 'active' THEN
    UPDATE public.connector SET schedule_state = 'paused', schedule_paused_reason = 'failing'
    WHERE org_id = c.org_id AND id = c.id;
    PERFORM public.ingest_alert_raise(c.org_id, c.id, 'connector_paused', 'critical',
      format('Refresh for %s failed 5 times in a row and is paused. Resume it once the cause is fixed.', c.name),
      format('paused:failing:%s:%s', c.id, t.id), coalesce(p_error, '{}'));
  ELSIF v_status = 'dead' OR p_outcome = 'failed' THEN
    PERFORM public.ingest_alert_raise(t.org_id, t.connector_id, 'task_dead', 'warning',
      format('A refresh of %s could not complete%s.', c.name,
             CASE WHEN t.window_start IS NULL THEN '' ELSE format(' (%s to %s)', t.window_start, t.window_end) END),
      'task_dead:' || t.id, coalesce(p_error, '{}'));
  END IF;
  RETURN v_status;
END;
$$;
REVOKE ALL ON FUNCTION public.worker_finish(uuid, text, jsonb, jsonb) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.worker_finish(uuid, text, jsonb, jsonb) TO peek_ingest_worker;
