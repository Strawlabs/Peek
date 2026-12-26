-- One health summary for the people running Peek (not for customers).
--
-- The planner and the worker raise ingest_alert themselves, so if either one
-- stops, nothing says so and customers' costs quietly go out of date. This
-- function looks from outside; the ops-health edge function serves it to an
-- external monitor.
--
--   down       Peek itself is broken: the scheduler or the worker stopped.
--   attention  Peek runs, but some customer's data needs a person.
--
-- It returns counts only: no organization, connector or person.
-- docs/runbooks/monitoring.md has the queries that name them.
CREATE FUNCTION public.ops_health(p_now timestamptz DEFAULT now())
RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_planned  timestamptz;
  v_nightly  record;
  v_waiting  integer;
  v_active   boolean;
  v_paused   integer;
  v_stale    integer;
  v_failed   integer;
  v_down     boolean;
  v_attention boolean;
  checks     jsonb;
BEGIN
  -- Scheduler: plans every 5 minutes, so three missed runs in a row.
  SELECT max(d.end_time) INTO v_planned
  FROM cron.job j JOIN cron.job_run_details d ON d.jobid = j.jobid
  WHERE j.jobname = 'peek-ingest-plan' AND j.active AND d.status = 'succeeded' AND d.start_time <= p_now;

  -- Worker: a task it could run (the conditions of worker_lease) has waited
  -- 30 minutes and the worker did nothing at all meanwhile. A long history
  -- load also makes tasks wait, but then the worker is visibly busy.
  SELECT count(*) INTO v_waiting
  FROM public.ingest_task t
  LEFT JOIN public.connector c ON c.org_id = t.org_id AND c.id = t.connector_id
  WHERE t.status = 'queued' AND t.run_after <= p_now - interval '30 minutes'
    AND (t.kind = 'allocate'
         OR (c.credential_status = 'stored' AND (c.schedule_state = 'active' OR t.kind = 'manual')
             AND (c.credential_expires_at IS NULL OR c.credential_expires_at > p_now)));
  SELECT EXISTS (
    SELECT 1 FROM public.ingest_task t
    WHERE (t.status = 'leased' AND t.lease_until > p_now)
       OR t.started_at  BETWEEN p_now - interval '30 minutes' AND p_now
       OR t.finished_at BETWEEN p_now - interval '30 minutes' AND p_now AND t.status <> 'cancelled'
  ) INTO v_active;

  -- Nightly key-ownership checks.
  SELECT d.status, d.start_time INTO v_nightly
  FROM cron.job j JOIN cron.job_run_details d ON d.jobid = j.jobid
  WHERE j.jobname = 'peek-binding-checks' AND j.active AND d.start_time <= p_now
  ORDER BY d.runid DESC LIMIT 1;

  -- Paused by Peek, not by the customer.
  SELECT count(*) INTO v_paused FROM public.connector
  WHERE credential_status = 'stored' AND schedule_state = 'paused' AND schedule_paused_reason <> 'by_user';

  -- Should be refreshing, but two refreshes in a row brought nothing.
  SELECT count(*) INTO v_stale
  FROM public.connector c JOIN public.ingest_cadence cad ON cad.family = c.family
  WHERE c.credential_status = 'stored' AND c.schedule_state = 'active'
    AND greatest(c.credential_stored_at, (
          SELECT max(t.finished_at) FROM public.ingest_task t
          WHERE t.org_id = c.org_id AND t.connector_id = c.id
            AND t.kind IN ('incremental', 'manual') AND t.status = 'succeeded'
        )) < p_now - (2 * cad.every + interval '1 hour');

  SELECT count(*) INTO v_failed FROM public.ingest_task
  WHERE status IN ('failed', 'dead') AND finished_at > p_now - interval '24 hours' AND finished_at <= p_now;

  checks := jsonb_build_object(
    'scheduler', jsonb_build_object('level', 'down',
      'ok', coalesce(v_planned >= p_now - interval '15 minutes', false), 'last_run_at', v_planned),
    'worker', jsonb_build_object('level', 'down',
      'ok', v_waiting = 0 OR v_active, 'waiting_over_30_minutes', v_waiting),
    'nightly_checks', jsonb_build_object('level', 'attention',
      'ok', coalesce(v_nightly.status <> 'failed' AND v_nightly.start_time >= p_now - interval '26 hours', false),
      'last_run_at', v_nightly.start_time),
    'paused_connections', jsonb_build_object('level', 'attention', 'ok', v_paused = 0, 'count', v_paused),
    'stale_connections',  jsonb_build_object('level', 'attention', 'ok', v_stale = 0,  'count', v_stale),
    'failed_tasks_24h',   jsonb_build_object('level', 'attention', 'ok', v_failed = 0, 'count', v_failed));

  SELECT coalesce(bool_or(NOT (value ->> 'ok')::boolean AND value ->> 'level' = 'down'), false),
         coalesce(bool_or(NOT (value ->> 'ok')::boolean), false)
  INTO v_down, v_attention FROM jsonb_each(checks);

  RETURN jsonb_build_object('status', CASE WHEN v_down THEN 'down' WHEN v_attention THEN 'attention' ELSE 'ok' END,
                            'checked_at', p_now, 'checks', checks);
END;
$$;
REVOKE ALL ON FUNCTION public.ops_health(timestamptz) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.ops_health(timestamptz) TO service_role;
