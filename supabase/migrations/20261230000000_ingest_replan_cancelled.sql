-- Found in the local dry run: pausing, a rejected key and revoking cancel what
-- is queued, history windows included. Planning again (resume, a new key)
-- only planned history when the connector had no history task at all, and the
-- month close only when it had none for that month, so cancelled windows were
-- never loaded and the screen said "History loaded" with months missing.
--
-- Now a history window, or a month close, whose tasks were all cancelled is
-- queued again whenever the connector is planned. The planner still does
-- nothing for a paused connector or one without a stored key, so this happens
-- on resume, on a new key, and on the next scheduled pass after either.
--
-- Also: "History loaded" was raised when the last running window finished
-- even if other windows had been cancelled, and alerts are raised once per
-- connector, so the true one never came. It now waits for those windows.
--
-- And the key-expiry warning gives the time in UTC, not a bare UTC date;
-- alerts are marked resolved when their cause is dealt with (see the end).

CREATE OR REPLACE FUNCTION public.ingest_plan_connector(p_org_id text, p_connector_id uuid, p_now timestamptz DEFAULT now())
RETURNS integer
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  c       public.connector;
  cad     public.ingest_cadence;
  v_today date := (p_now AT TIME ZONE 'UTC')::date;
  v_from  date;
  v_to    date;
  v_ws    date;
  v_prev  date;
  w       record;
  n       integer := 0;
BEGIN
  SELECT * INTO c FROM public.connector WHERE org_id = p_org_id AND id = p_connector_id FOR UPDATE;
  IF NOT FOUND OR c.credential_status <> 'stored' OR c.schedule_state <> 'active' THEN
    RETURN 0;
  END IF;
  SELECT * INTO cad FROM public.ingest_cadence WHERE family = c.family;

  IF cad.backfill_window_days IS NOT NULL THEN
    IF NOT EXISTS (SELECT 1 FROM public.ingest_task WHERE org_id = p_org_id AND connector_id = p_connector_id AND kind = 'backfill') THEN
      -- First time: the whole history.
      v_from := greatest(date '2026-01-01', v_today - 364);
      v_to   := v_today - 1 - cad.end_lag_days;
      v_ws   := v_from;
      WHILE v_ws <= v_to LOOP
        IF public.ingest_enqueue(p_org_id, p_connector_id, 'backfill', v_ws, least(v_ws + cad.backfill_window_days - 1, v_to), p_now) IS NOT NULL THEN
          n := n + 1;
        END IF;
        v_ws := v_ws + cad.backfill_window_days;
      END LOOP;
    ELSE
      -- Afterwards: windows that were only ever cancelled. (The worker trims
      -- or skips a window that has aged past what Anthropic keeps.)
      FOR w IN
        SELECT window_start, window_end FROM public.ingest_task
        WHERE org_id = p_org_id AND connector_id = p_connector_id AND kind = 'backfill'
        GROUP BY window_start, window_end
        HAVING bool_and(status = 'cancelled')
        ORDER BY window_start
      LOOP
        IF public.ingest_enqueue(p_org_id, p_connector_id, 'backfill', w.window_start, w.window_end, p_now) IS NOT NULL THEN
          n := n + 1;
        END IF;
      END LOOP;
    END IF;
  END IF;

  -- Incremental at each slot.
  IF c.next_run_at IS NULL OR c.next_run_at <= p_now THEN
    IF cad.overlap_days IS NULL THEN
      IF public.ingest_enqueue(p_org_id, p_connector_id, 'incremental', NULL, NULL, p_now) IS NOT NULL THEN n := n + 1; END IF;
    ELSE
      v_to := v_today - cad.end_lag_days;
      v_from := greatest(date '2026-01-01', v_to - (cad.overlap_days - 1));
      IF v_to >= v_from AND public.ingest_enqueue(p_org_id, p_connector_id, 'incremental', v_from, v_to, p_now) IS NOT NULL THEN
        n := n + 1;
      END IF;
    END IF;
    UPDATE public.connector SET next_run_at = public.ingest_next_slot(p_now, cad.every, cad.anchor)
    WHERE org_id = p_org_id AND id = p_connector_id;
  END IF;

  -- Month close: from the revision day, the previous month once more (again
  -- if the earlier one was cancelled).
  IF cad.revision_day IS NOT NULL AND extract(day FROM v_today) >= cad.revision_day THEN
    v_prev := (date_trunc('month', v_today) - interval '1 month')::date;
    IF v_prev >= date '2026-01-01'
       AND NOT EXISTS (SELECT 1 FROM public.ingest_task
                       WHERE org_id = p_org_id AND connector_id = p_connector_id AND kind = 'revision'
                         AND window_start = v_prev AND status <> 'cancelled')
       AND public.ingest_enqueue(p_org_id, p_connector_id, 'revision', v_prev,
                                 (v_prev + interval '1 month' - interval '1 day')::date, p_now) IS NOT NULL THEN
      n := n + 1;
    END IF;
  END IF;
  RETURN n;
END;
$$;
REVOKE ALL ON FUNCTION public.ingest_plan_connector(text, uuid, timestamptz) FROM PUBLIC, anon, authenticated;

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

-- ---------------------------------------------------------------------------
-- ingest_plan: the expiry warning states the exact time in UTC. A bare UTC
-- date reads as a day off next to the key badge, which shows the date in the
-- viewer's time zone (an end-of-day expiry in India is the previous day in UTC).
-- Otherwise unchanged from 20261229000000.
CREATE OR REPLACE FUNCTION public.ingest_plan(p_now timestamptz DEFAULT now())
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  r        record;
  v_days   integer;
  planned  integer := 0;
  requeued integer := 0;
  dead     integer := 0;
  shredded integer;
BEGIN
  -- Leases that ran out: the worker died or lost its connection.
  FOR r IN
    UPDATE public.ingest_task t
    SET status = CASE WHEN t.attempts >= t.max_attempts THEN 'dead' ELSE 'queued' END,
        lease_until = NULL, leased_by = NULL,
        finished_at = CASE WHEN t.attempts >= t.max_attempts THEN p_now END,
        run_after = p_now,
        last_error = jsonb_build_object('kind', 'lease_expired', 'at', p_now)
    WHERE t.status = 'leased' AND t.lease_until <= p_now
    RETURNING t.org_id, t.connector_id, t.id, t.status
  LOOP
    IF r.status = 'dead' THEN
      dead := dead + 1;
      PERFORM public.ingest_alert_raise(r.org_id, r.connector_id, 'task_dead', 'warning',
        'A refresh task stopped after repeated attempts.', 'task_dead:' || r.id, jsonb_build_object('task_id', r.id));
    ELSE
      requeued := requeued + 1;
    END IF;
  END LOOP;

  shredded := public.credential_shred_superseded(p_now);

  -- Key expiry: warn 14, 7 and 1 days ahead; pause once expired.
  FOR r IN
    SELECT org_id, id, name, credential_version, credential_expires_at
    FROM public.connector
    WHERE credential_status = 'stored' AND credential_expires_at IS NOT NULL
      AND credential_expires_at <= p_now + interval '14 days'
  LOOP
    IF r.credential_expires_at <= p_now THEN
      UPDATE public.connector SET schedule_state = 'paused', schedule_paused_reason = 'key_expired'
      WHERE org_id = r.org_id AND id = r.id AND schedule_state = 'active';
      PERFORM public.ingest_alert_raise(r.org_id, r.id, 'key_expired', 'critical',
        format('The stored key for %s has expired. Scheduled refresh is paused until you replace it.', r.name),
        format('key_expired:%s:%s', r.id, r.credential_version));
      PERFORM public.ingest_alert_resolve(r.org_id, r.id, ARRAY['key_expiring']);
    ELSE
      v_days := CASE WHEN r.credential_expires_at <= p_now + interval '1 day' THEN 1
                     WHEN r.credential_expires_at <= p_now + interval '7 days' THEN 7 ELSE 14 END;
      PERFORM public.ingest_alert_raise(r.org_id, r.id, 'key_expiring', CASE WHEN v_days = 1 THEN 'critical' ELSE 'warning' END,
        format('The stored key for %s expires on %s. Replace it before then to keep refreshing.', r.name,
               to_char(r.credential_expires_at AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI "UTC"')),
        format('key_expiring:%s:%s:%s', r.id, r.credential_version, v_days));
    END IF;
  END LOOP;

  FOR r IN
    SELECT org_id, id FROM public.connector
    WHERE credential_status = 'stored' AND schedule_state = 'active'
  LOOP
    planned := planned + public.ingest_plan_connector(r.org_id, r.id, p_now);
  END LOOP;

  RETURN jsonb_build_object('planned', planned, 'requeued', requeued, 'dead', dead, 'shredded', shredded);
END;
$$;

-- ---------------------------------------------------------------------------
-- Alerts are resolved when their cause is dealt with. Found in the dry run:
-- after a rejected key was replaced and refresh resumed, "Anthropic rejected
-- the stored key ... paused" still read as action needed. Alerts stay as a
-- record; resolved_at marks those that no longer need anything.
--   new key stored   resolves connector_paused, key_expired, key_expiring
--   resumed          resolves connector_paused
--   disconnected     resolves everything open except backfill_done
-- Raising an alert whose dedupe key already exists reopens it if resolved
-- (e.g. resumed without replacing a rejected key, and rejected again).
ALTER TABLE public.ingest_alert ADD COLUMN IF NOT EXISTS resolved_at timestamptz;

CREATE OR REPLACE FUNCTION public.ingest_alert_raise(
  p_org_id text, p_connector_id uuid, p_kind text, p_severity text, p_message text, p_dedupe text, p_detail jsonb DEFAULT '{}')
RETURNS void
LANGUAGE sql SECURITY DEFINER
SET search_path = ''
AS $$
  INSERT INTO public.ingest_alert (org_id, connector_id, kind, severity, message, dedupe_key, detail)
  VALUES (p_org_id, p_connector_id, p_kind, p_severity, p_message, p_dedupe, coalesce(p_detail, '{}'))
  ON CONFLICT (org_id, dedupe_key) DO UPDATE
    SET resolved_at = NULL, created_at = now(), message = EXCLUDED.message, detail = EXCLUDED.detail
    WHERE public.ingest_alert.resolved_at IS NOT NULL;
$$;

CREATE OR REPLACE FUNCTION public.ingest_alert_resolve(p_org_id text, p_connector_id uuid, p_kinds text[])
RETURNS integer
LANGUAGE sql SECURITY DEFINER
SET search_path = ''
AS $$
  WITH r AS (
    UPDATE public.ingest_alert SET resolved_at = now()
    WHERE org_id = p_org_id AND connector_id = p_connector_id AND kind = ANY (p_kinds) AND resolved_at IS NULL
    RETURNING 1)
  SELECT count(*)::integer FROM r;
$$;
REVOKE ALL ON FUNCTION public.ingest_alert_raise(text, uuid, text, text, text, text, jsonb) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.ingest_alert_resolve(text, uuid, text[]) FROM PUBLIC, anon, authenticated;

CREATE OR REPLACE FUNCTION public.connector_credential_schedule()
RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF TG_OP = 'INSERT' AND NEW.status = 'active' THEN
    UPDATE public.connector
    SET schedule_state = 'active', schedule_paused_reason = NULL, consecutive_failures = 0, next_run_at = NULL
    WHERE org_id = NEW.org_id AND id = NEW.connector_id;
    PERFORM public.ingest_plan_connector(NEW.org_id, NEW.connector_id, now());
    -- A new key answers a rejected or expiring one.
    PERFORM public.ingest_alert_resolve(NEW.org_id, NEW.connector_id, ARRAY['connector_paused', 'key_expired', 'key_expiring']);
  ELSIF TG_OP = 'UPDATE' AND NEW.status = 'revoked' AND OLD.status = 'active' THEN
    UPDATE public.ingest_task SET status = 'cancelled', finished_at = now()
    WHERE org_id = NEW.org_id AND connector_id = NEW.connector_id AND status = 'queued';
    UPDATE public.connector SET next_run_at = NULL WHERE org_id = NEW.org_id AND id = NEW.connector_id;
    -- Disconnected: nothing is left to act on.
    PERFORM public.ingest_alert_resolve(NEW.org_id, NEW.connector_id, ARRAY['connector_paused', 'key_expired', 'key_expiring', 'task_dead']);
  END IF;
  RETURN NULL;
END;
$$;
REVOKE ALL ON FUNCTION public.connector_credential_schedule() FROM PUBLIC;

CREATE OR REPLACE FUNCTION public.ingest_set_schedule(p_org_id text, p_connector_id uuid, p_active boolean)
RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE c public.connector;
BEGIN
  IF NOT public.has_org_role(p_org_id, ARRAY['owner', 'admin']) THEN
    RAISE EXCEPTION 'only an owner or admin can change the schedule' USING ERRCODE = '42501';
  END IF;
  SELECT * INTO c FROM public.connector WHERE org_id = p_org_id AND id = p_connector_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'connector not found' USING ERRCODE = '22023'; END IF;
  IF p_active THEN
    IF c.credential_status <> 'stored' THEN
      RAISE EXCEPTION 'store a key before resuming' USING ERRCODE = '22023';
    END IF;
    IF c.schedule_paused_reason = 'key_expired' AND c.credential_expires_at <= now() THEN
      RAISE EXCEPTION 'the stored key has expired; replace it to resume' USING ERRCODE = '22023';
    END IF;
    UPDATE public.connector SET schedule_state = 'active', schedule_paused_reason = NULL, consecutive_failures = 0, next_run_at = NULL
    WHERE org_id = p_org_id AND id = p_connector_id;
    PERFORM public.ingest_plan_connector(p_org_id, p_connector_id, now());
    -- Resumed by an owner or admin: the pause is over. If the cause is still
    -- there, the next failure raises the same alert again (it reopens).
    PERFORM public.ingest_alert_resolve(p_org_id, p_connector_id, ARRAY['connector_paused']);
  ELSE
    UPDATE public.connector SET schedule_state = 'paused', schedule_paused_reason = 'by_user'
    WHERE org_id = p_org_id AND id = p_connector_id;
    UPDATE public.ingest_task SET status = 'cancelled', finished_at = now()
    WHERE org_id = p_org_id AND connector_id = p_connector_id AND status = 'queued';
  END IF;
  PERFORM public.append_audit_event(p_org_id, CASE WHEN p_active THEN 'ingest.resumed' ELSE 'ingest.paused' END,
                                    'connector', p_connector_id::text, '{}');
END;
$$;
REVOKE ALL ON FUNCTION public.ingest_set_schedule(text, uuid, boolean) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.ingest_set_schedule(text, uuid, boolean) TO authenticated;

-- ---------------------------------------------------------------------------
-- An expired key is never sent to Anthropic. The planner pauses a connector
-- whose key expired, but "Sync now" still queued a manual task, and manual
-- tasks are leased while paused: Anthropic would answer 401 and the pause
-- reason would read "rejected" instead of "expired". Both now refuse.
CREATE OR REPLACE FUNCTION public.ingest_request_sync(p_org_id text, p_connector_id uuid, p_start date DEFAULT NULL, p_end date DEFAULT NULL)
RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  c    public.connector;
  v_id uuid;
BEGIN
  IF NOT public.has_org_role(p_org_id, ARRAY['owner', 'admin']) THEN
    RAISE EXCEPTION 'only an owner or admin can start a sync' USING ERRCODE = '42501';
  END IF;
  SELECT * INTO c FROM public.connector WHERE org_id = p_org_id AND id = p_connector_id;
  IF NOT FOUND THEN RAISE EXCEPTION 'connector not found' USING ERRCODE = '22023'; END IF;
  IF c.credential_status <> 'stored' THEN
    RAISE EXCEPTION 'store the key (Keep connected) to sync in the background' USING ERRCODE = '22023';
  END IF;
  IF c.credential_expires_at IS NOT NULL AND c.credential_expires_at <= now() THEN
    RAISE EXCEPTION 'the stored key has expired; replace it to sync' USING ERRCODE = '22023';
  END IF;
  IF c.family = 'claude_compliance' THEN
    IF p_start IS NOT NULL OR p_end IS NOT NULL THEN
      RAISE EXCEPTION 'the Compliance feed is read from the newest stored record; no dates' USING ERRCODE = '22023';
    END IF;
  ELSIF p_start IS NULL OR p_end IS NULL OR p_end < p_start OR p_start < date '2026-01-01'
        OR p_end > (now() AT TIME ZONE 'UTC')::date OR p_end - p_start > 92 THEN
    RAISE EXCEPTION 'choose dates from 2026-01-01 to today, at most 93 days' USING ERRCODE = '22023';
  END IF;
  v_id := public.ingest_enqueue(p_org_id, p_connector_id, 'manual', p_start, p_end, now(), auth.uid());
  IF v_id IS NULL THEN
    RAISE EXCEPTION 'this sync is already queued' USING ERRCODE = '23505';
  END IF;
  PERFORM public.append_audit_event(p_org_id, 'ingest.sync_requested', 'connector', p_connector_id::text,
    jsonb_build_object('task_id', v_id, 'window_start', p_start, 'window_end', p_end));
  RETURN v_id;
END;
$$;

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
  JOIN public.connector cn ON cn.org_id = tk.org_id AND cn.id = tk.connector_id
  WHERE tk.status = 'queued' AND tk.run_after <= now()
    AND cn.credential_status = 'stored' AND (cn.schedule_state = 'active' OR tk.kind = 'manual')
    AND (cn.credential_expires_at IS NULL OR cn.credential_expires_at > now())
    AND NOT EXISTS (
      SELECT 1 FROM public.ingest_task o
      JOIN public.connector oc ON oc.org_id = o.org_id AND oc.id = o.connector_id
      WHERE o.status = 'leased' AND o.lease_until > now()
        AND (oc.id = cn.id OR (oc.provider = cn.provider AND oc.external_org_id = cn.external_org_id)))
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
GRANT EXECUTE ON FUNCTION public.worker_lease(text, integer)            TO peek_ingest_worker;
REVOKE ALL ON FUNCTION public.ingest_request_sync(text, uuid, date, date) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.ingest_request_sync(text, uuid, date, date) TO authenticated;
