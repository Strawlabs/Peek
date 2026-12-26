-- Phase 1 W2.3: scheduled refresh. A planner (pg_cron, every 5 minutes)
-- turns the agreed cadence into queued tasks; the ingestion worker leases
-- them, decrypts the stored key, runs the same sync as the edge function and
-- reports back. Alerts record what an owner should know (W2.6).
--
-- Cadence (ingest_cadence, data, not code):
--   Claude Console       every 6 hours (00/06/12/18 UTC), last 3 days
--   Claude Enterprise    daily at 14:00 UTC, last 3 days up to yesterday
--   Compliance metadata  daily at 14:30 UTC (the feed overlaps 7 days itself)
--   Month close          on day 8, the whole previous month again
--   On connect           backfill in 31-day windows, from 2026-01-01 or
--                        364 days back, whichever is later
--
-- The worker is a separate Postgres role. It has no table privileges: it
-- leases a task, and inside that task (and only for that task's org) it may
-- call the same ingest RPCs an owner or admin would.

CREATE EXTENSION IF NOT EXISTS pg_cron;

-- ---------------------------------------------------------------------------
-- 1. The worker role
-- ---------------------------------------------------------------------------
DO $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'peek_ingest_worker') THEN
    -- NOLOGIN here; the password is set outside migrations (see
    -- docs/architecture/ingestion-runtime.md and supabase/seed.sql for local).
    CREATE ROLE peek_ingest_worker NOLOGIN NOINHERIT;
  END IF;
END $$;
GRANT USAGE ON SCHEMA public TO peek_ingest_worker;

-- ---------------------------------------------------------------------------
-- 2. Cadence, schedule state, tasks, alerts
-- ---------------------------------------------------------------------------
CREATE TABLE public.ingest_cadence (
  family               text     PRIMARY KEY CHECK (family IN ('anthropic_console', 'claude_enterprise', 'claude_compliance')),
  every                interval NOT NULL CHECK (every >= interval '1 hour'),
  anchor               time     NOT NULL DEFAULT '00:00',   -- slots are anchor + n * every, UTC
  overlap_days         integer  CHECK (overlap_days BETWEEN 0 AND 31),   -- NULL: the adapter overlaps itself
  end_lag_days         integer  NOT NULL DEFAULT 0 CHECK (end_lag_days BETWEEN 0 AND 7),
  revision_day         integer  CHECK (revision_day BETWEEN 1 AND 28),
  backfill_window_days integer  CHECK (backfill_window_days BETWEEN 1 AND 93)
);
INSERT INTO public.ingest_cadence (family, every, anchor, overlap_days, end_lag_days, revision_day, backfill_window_days) VALUES
  ('anthropic_console', interval '6 hours', '00:00', 3, 0, 8, 31),
  ('claude_enterprise', interval '1 day',   '14:00', 3, 1, 8, 31),
  ('claude_compliance', interval '1 day',   '14:30', NULL, 0, NULL, NULL);
ALTER TABLE public.ingest_cadence ENABLE ROW LEVEL SECURITY;
CREATE POLICY ingest_cadence_read ON public.ingest_cadence FOR SELECT TO authenticated USING (true);
REVOKE ALL ON TABLE public.ingest_cadence FROM PUBLIC, anon, authenticated, service_role;
GRANT SELECT ON TABLE public.ingest_cadence TO authenticated;

ALTER TABLE public.connector
  ADD COLUMN schedule_state         text    NOT NULL DEFAULT 'active' CHECK (schedule_state IN ('active', 'paused')),
  ADD COLUMN schedule_paused_reason text    CHECK (schedule_paused_reason IN ('by_user', 'key_rejected', 'key_expired', 'failing')),
  ADD COLUMN next_run_at            timestamptz,
  ADD COLUMN consecutive_failures   integer NOT NULL DEFAULT 0 CHECK (consecutive_failures >= 0),
  ADD CONSTRAINT connector_paused_reason CHECK ((schedule_state = 'paused') = (schedule_paused_reason IS NOT NULL));

CREATE TABLE public.ingest_task (
  org_id        text        NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
  id            uuid        NOT NULL DEFAULT gen_random_uuid(),
  connector_id  uuid        NOT NULL,
  kind          text        NOT NULL CHECK (kind IN ('backfill', 'incremental', 'revision', 'manual')),
  window_start  date,
  window_end    date,
  priority      smallint    NOT NULL,            -- lower runs first
  status        text        NOT NULL DEFAULT 'queued'
                            CHECK (status IN ('queued', 'leased', 'succeeded', 'failed', 'dead', 'cancelled')),
  run_after     timestamptz NOT NULL DEFAULT now(),
  attempts      integer     NOT NULL DEFAULT 0 CHECK (attempts >= 0),
  max_attempts  integer     NOT NULL DEFAULT 5 CHECK (max_attempts BETWEEN 1 AND 20),
  leased_by     text,
  lease_until   timestamptz,
  started_at    timestamptz,
  finished_at   timestamptz,
  result        jsonb,
  last_error    jsonb,
  requested_by  uuid,
  created_at    timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (org_id, id),
  UNIQUE (id),
  FOREIGN KEY (org_id, connector_id) REFERENCES public.connector (org_id, id) ON DELETE CASCADE,
  CHECK ((window_start IS NULL) = (window_end IS NULL)),
  CHECK (window_end >= window_start),
  CHECK ((status = 'leased') = (lease_until IS NOT NULL))
);
-- One open task per connector and window.
CREATE UNIQUE INDEX ingest_task_open_window ON public.ingest_task
  (org_id, connector_id, kind, coalesce(window_start, '-infinity'::date), coalesce(window_end, '-infinity'::date))
  WHERE status IN ('queued', 'leased');
CREATE INDEX ingest_task_ready ON public.ingest_task (priority, run_after) WHERE status = 'queued';
CREATE INDEX ingest_task_connector ON public.ingest_task (org_id, connector_id, created_at DESC);

CREATE TABLE public.ingest_alert (
  org_id       text        NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
  id           uuid        NOT NULL DEFAULT gen_random_uuid(),
  connector_id uuid,
  kind         text        NOT NULL CHECK (kind IN ('backfill_done', 'task_dead', 'connector_paused', 'key_expiring', 'key_expired')),
  severity     text        NOT NULL CHECK (severity IN ('info', 'warning', 'critical')),
  message      text        NOT NULL,
  detail       jsonb       NOT NULL DEFAULT '{}',
  dedupe_key   text        NOT NULL,
  created_at   timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (org_id, id),
  UNIQUE (org_id, dedupe_key),
  FOREIGN KEY (org_id, connector_id) REFERENCES public.connector (org_id, id) ON DELETE CASCADE
);
CREATE INDEX ingest_alert_recent ON public.ingest_alert (org_id, created_at DESC);

ALTER TABLE public.ingest_task  ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.ingest_alert ENABLE ROW LEVEL SECURITY;
CREATE POLICY ingest_task_member_read  ON public.ingest_task  FOR SELECT TO authenticated USING (public.is_org_member(org_id));
CREATE POLICY ingest_alert_member_read ON public.ingest_alert FOR SELECT TO authenticated USING (public.is_org_member(org_id));
REVOKE ALL ON TABLE public.ingest_task, public.ingest_alert FROM PUBLIC, anon, authenticated, service_role;
GRANT SELECT ON TABLE public.ingest_task, public.ingest_alert TO authenticated;

-- Where a manifest's evidence lives. Edge functions write to Supabase
-- Storage; the worker writes to Cloud Storage (or a local folder in
-- development) and says so for the task it is running.
ALTER TABLE public.raw_manifest
  ADD COLUMN storage_backend text NOT NULL DEFAULT 'supabase' CHECK (storage_backend IN ('supabase', 'gcs', 'local'));

-- ---------------------------------------------------------------------------
-- 3. The worker's task context
-- ---------------------------------------------------------------------------

-- The task the current transaction runs for, if the caller is the worker
-- role and the task is leased and its lease has not run out.
CREATE OR REPLACE FUNCTION public.worker_task_org()
RETURNS text
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  -- After a transaction that set it, the setting is '' rather than NULL; the
  -- CASE keeps the cast from running on anything but a uuid.
  SELECT t.org_id
  FROM public.ingest_task t
  WHERE session_user = 'peek_ingest_worker'
    AND t.id = (SELECT CASE WHEN s ~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' THEN s::uuid END
                FROM (SELECT current_setting('peek.worker_task', true) AS s) g)
    AND t.status = 'leased' AND t.lease_until > now();
$$;
REVOKE ALL ON FUNCTION public.worker_task_org() FROM PUBLIC, anon, authenticated;

-- Owner/admin checks also pass for the worker, but only for the org of the
-- task it holds a live lease on. Everyone else: unchanged. session_user is
-- the login role, which SECURITY DEFINER and SET ROLE do not change, and the
-- API's login role is "authenticator", so no API caller can take this path.
CREATE OR REPLACE FUNCTION public.has_org_role(p_org_id text, p_roles text[])
RETURNS boolean
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT CASE
    WHEN session_user = 'peek_ingest_worker' THEN
      p_roles && ARRAY['owner', 'admin'] AND public.worker_task_org() = p_org_id
    ELSE EXISTS (
      SELECT 1 FROM public.org_members m
      WHERE m.org_id = p_org_id AND m.user_id = auth.uid() AND m.role = ANY (p_roles))
  END;
$$;

CREATE OR REPLACE FUNCTION public.raw_manifest_worker_backend()
RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF session_user = 'peek_ingest_worker' THEN
    IF public.worker_task_org() IS DISTINCT FROM NEW.org_id THEN
      RAISE EXCEPTION 'the worker can only load data for the task it holds' USING ERRCODE = '42501';
    END IF;
    NEW.storage_backend := coalesce(nullif(current_setting('peek.evidence_backend', true), ''), 'gcs');
  END IF;
  RETURN NEW;
END;
$$;
REVOKE ALL ON FUNCTION public.raw_manifest_worker_backend() FROM PUBLIC;
CREATE TRIGGER raw_manifest_worker_backend BEFORE INSERT ON public.raw_manifest
  FOR EACH ROW EXECUTE FUNCTION public.raw_manifest_worker_backend();

-- ---------------------------------------------------------------------------
-- 4. Planning
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.ingest_alert_raise(
  p_org_id text, p_connector_id uuid, p_kind text, p_severity text, p_message text, p_dedupe text, p_detail jsonb DEFAULT '{}')
RETURNS void
LANGUAGE sql SECURITY DEFINER
SET search_path = ''
AS $$
  INSERT INTO public.ingest_alert (org_id, connector_id, kind, severity, message, dedupe_key, detail)
  VALUES (p_org_id, p_connector_id, p_kind, p_severity, p_message, p_dedupe, coalesce(p_detail, '{}'))
  ON CONFLICT (org_id, dedupe_key) DO NOTHING;
$$;

-- Queues a task unless the same one is already open. Returns its id or NULL.
CREATE OR REPLACE FUNCTION public.ingest_enqueue(
  p_org_id text, p_connector_id uuid, p_kind text, p_start date, p_end date,
  p_run_after timestamptz DEFAULT now(), p_requested_by uuid DEFAULT NULL)
RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE v_id uuid;
BEGIN
  INSERT INTO public.ingest_task (org_id, connector_id, kind, window_start, window_end, priority, run_after, requested_by)
  SELECT p_org_id, p_connector_id, p_kind, p_start, p_end,
         CASE p_kind WHEN 'manual' THEN 0 WHEN 'incremental' THEN 1 WHEN 'revision' THEN 2 ELSE 3 END,
         p_run_after, p_requested_by
  WHERE NOT EXISTS (
    SELECT 1 FROM public.ingest_task t
    WHERE t.org_id = p_org_id AND t.connector_id = p_connector_id AND t.kind = p_kind
      AND t.window_start IS NOT DISTINCT FROM p_start AND t.window_end IS NOT DISTINCT FROM p_end
      AND t.status IN ('queued', 'leased'))
  RETURNING id INTO v_id;
  RETURN v_id;
END;
$$;

-- The first slot strictly after p_now: anchor + n * every (UTC).
CREATE OR REPLACE FUNCTION public.ingest_next_slot(p_now timestamptz, p_every interval, p_anchor time)
RETURNS timestamptz
LANGUAGE sql IMMUTABLE
SET search_path = ''
AS $$
  WITH a AS (SELECT (date_trunc('day', p_now AT TIME ZONE 'UTC') + p_anchor) AT TIME ZONE 'UTC' AS anchor_at)
  SELECT CASE WHEN s > p_now THEN s ELSE s + p_every END
  FROM (SELECT anchor_at + p_every * ceil(extract(epoch FROM p_now - anchor_at) / extract(epoch FROM p_every)) AS s FROM a) x;
$$;

-- Plans one connector: backfill once, the next incremental slot, the
-- month-close revision. Only connectors with a stored key and an active
-- schedule are planned.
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
  n       integer := 0;
BEGIN
  SELECT * INTO c FROM public.connector WHERE org_id = p_org_id AND id = p_connector_id FOR UPDATE;
  IF NOT FOUND OR c.credential_status <> 'stored' OR c.schedule_state <> 'active' THEN
    RETURN 0;
  END IF;
  SELECT * INTO cad FROM public.ingest_cadence WHERE family = c.family;

  -- Backfill once, oldest first is not required: windows are independent.
  IF cad.backfill_window_days IS NOT NULL
     AND NOT EXISTS (SELECT 1 FROM public.ingest_task WHERE org_id = p_org_id AND connector_id = p_connector_id AND kind = 'backfill') THEN
    v_from := greatest(date '2026-01-01', v_today - 364);
    v_to   := v_today - 1 - cad.end_lag_days;
    v_ws   := v_from;
    WHILE v_ws <= v_to LOOP
      IF public.ingest_enqueue(p_org_id, p_connector_id, 'backfill', v_ws, least(v_ws + cad.backfill_window_days - 1, v_to), p_now) IS NOT NULL THEN
        n := n + 1;
      END IF;
      v_ws := v_ws + cad.backfill_window_days;
    END LOOP;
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

  -- Month close: from the revision day, the previous month once more.
  IF cad.revision_day IS NOT NULL AND extract(day FROM v_today) >= cad.revision_day THEN
    v_prev := (date_trunc('month', v_today) - interval '1 month')::date;
    IF v_prev >= date '2026-01-01'
       AND NOT EXISTS (SELECT 1 FROM public.ingest_task
                       WHERE org_id = p_org_id AND connector_id = p_connector_id AND kind = 'revision' AND window_start = v_prev)
       AND public.ingest_enqueue(p_org_id, p_connector_id, 'revision', v_prev,
                                 (v_prev + interval '1 month' - interval '1 day')::date, p_now) IS NOT NULL THEN
      n := n + 1;
    END IF;
  END IF;
  RETURN n;
END;
$$;

-- Runs every 5 minutes (pg_cron). Also: expired leases go back to the queue,
-- superseded keys are shredded, and key expiry is warned about and enforced.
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
    ELSE
      v_days := CASE WHEN r.credential_expires_at <= p_now + interval '1 day' THEN 1
                     WHEN r.credential_expires_at <= p_now + interval '7 days' THEN 7 ELSE 14 END;
      PERFORM public.ingest_alert_raise(r.org_id, r.id, 'key_expiring', CASE WHEN v_days = 1 THEN 'critical' ELSE 'warning' END,
        format('The stored key for %s expires on %s. Replace it before then to keep refreshing.', r.name,
               to_char(r.credential_expires_at AT TIME ZONE 'UTC', 'YYYY-MM-DD')),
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

-- A key was stored: start (or restart) its schedule now. A key was revoked:
-- stop, and cancel what is queued.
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
  ELSIF TG_OP = 'UPDATE' AND NEW.status = 'revoked' AND OLD.status = 'active' THEN
    UPDATE public.ingest_task SET status = 'cancelled', finished_at = now()
    WHERE org_id = NEW.org_id AND connector_id = NEW.connector_id AND status = 'queued';
    UPDATE public.connector SET next_run_at = NULL WHERE org_id = NEW.org_id AND id = NEW.connector_id;
  END IF;
  RETURN NULL;
END;
$$;
REVOKE ALL ON FUNCTION public.connector_credential_schedule() FROM PUBLIC;
-- Deferred to commit: credential_store marks the connector as stored after
-- inserting the envelope, and planning needs that.
CREATE CONSTRAINT TRIGGER connector_credential_schedule AFTER INSERT OR UPDATE OF status ON public.connector_credential
  DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION public.connector_credential_schedule();

-- ---------------------------------------------------------------------------
-- 5. Owner and admin controls
-- ---------------------------------------------------------------------------

-- "Sync now" for a stored key: a manual task, ahead of the schedule.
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

-- Pause or resume scheduled refresh. Resuming clears the failure count and
-- plans the next run at once.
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

-- ---------------------------------------------------------------------------
-- 6. Worker API (EXECUTE for peek_ingest_worker only)
-- ---------------------------------------------------------------------------

-- Leases the next ready task. At most one task runs per connector, and per
-- provider organization (provider rate limits are per organization).
-- Returns the task, the connector and the credential envelope, or NULL.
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

-- Binds the current transaction to a leased task: the ingest RPCs then
-- accept the worker for that task's org, and evidence is recorded as
-- stored in p_evidence_backend.
CREATE OR REPLACE FUNCTION public.worker_begin(p_task_id uuid, p_evidence_backend text)
RETURNS text
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE v_org text;
BEGIN
  IF session_user <> 'peek_ingest_worker' THEN
    RAISE EXCEPTION 'only the ingestion worker runs tasks' USING ERRCODE = '42501';
  END IF;
  IF p_evidence_backend NOT IN ('gcs', 'local') THEN
    RAISE EXCEPTION 'unknown evidence backend' USING ERRCODE = '22023';
  END IF;
  PERFORM set_config('peek.worker_task', p_task_id::text, true);
  PERFORM set_config('peek.evidence_backend', p_evidence_backend, true);
  v_org := public.worker_task_org();
  IF v_org IS NULL THEN
    RAISE EXCEPTION 'the task is not leased, or its lease ran out' USING ERRCODE = '55000';
  END IF;
  RETURN v_org;
END;
$$;

CREATE OR REPLACE FUNCTION public.worker_heartbeat(p_task_id uuid, p_lease_seconds integer DEFAULT 900)
RETURNS boolean
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF session_user <> 'peek_ingest_worker' THEN
    RAISE EXCEPTION 'only the ingestion worker runs tasks' USING ERRCODE = '42501';
  END IF;
  UPDATE public.ingest_task SET lease_until = now() + make_interval(secs => least(greatest(p_lease_seconds, 60), 3600))
  WHERE id = p_task_id AND status = 'leased' AND lease_until > now();
  RETURN FOUND;
END;
$$;

-- Reports a task's outcome:
--   succeeded     done
--   retry         transient (rate limit, network, 5xx): back to the queue with
--                 exponential backoff, until max_attempts, then dead
--   failed        will not succeed by retrying (bad input, provider 4xx)
--   auth_failed   the provider rejected the key (401/403): the schedule pauses
-- Five failures in a row (not counting retries that later succeed) pause the
-- connector as failing. Each outcome that needs a person raises an alert.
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
    IF t.kind = 'backfill' AND NOT EXISTS (
         SELECT 1 FROM public.ingest_task WHERE org_id = t.org_id AND connector_id = t.connector_id
           AND kind = 'backfill' AND status IN ('queued', 'leased') AND id <> t.id) THEN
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

-- ---------------------------------------------------------------------------
-- 7. Grants and the schedule
-- ---------------------------------------------------------------------------
REVOKE ALL ON FUNCTION public.ingest_alert_raise(text, uuid, text, text, text, text, jsonb) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.ingest_enqueue(text, uuid, text, date, date, timestamptz, uuid) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.ingest_plan_connector(text, uuid, timestamptz) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.ingest_plan(timestamptz) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.worker_lease(text, integer) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.worker_begin(uuid, text) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.worker_heartbeat(uuid, integer) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.worker_finish(uuid, text, jsonb, jsonb) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.ingest_request_sync(text, uuid, date, date) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.ingest_set_schedule(text, uuid, boolean) FROM PUBLIC, anon;

GRANT EXECUTE ON FUNCTION public.ingest_request_sync(text, uuid, date, date) TO authenticated;
GRANT EXECUTE ON FUNCTION public.ingest_set_schedule(text, uuid, boolean) TO authenticated;
GRANT EXECUTE ON FUNCTION public.ingest_next_slot(timestamptz, interval, time) TO authenticated;

GRANT EXECUTE ON FUNCTION public.worker_lease(text, integer)            TO peek_ingest_worker;
GRANT EXECUTE ON FUNCTION public.worker_begin(uuid, text)               TO peek_ingest_worker;
GRANT EXECUTE ON FUNCTION public.worker_heartbeat(uuid, integer)        TO peek_ingest_worker;
GRANT EXECUTE ON FUNCTION public.worker_finish(uuid, text, jsonb, jsonb) TO peek_ingest_worker;
-- The same ingest RPCs an owner uses; each checks has_org_role, which passes
-- for the worker only inside its leased task's org.
GRANT EXECUTE ON FUNCTION public.connector_ingest(text, uuid, jsonb)           TO peek_ingest_worker;
GRANT EXECUTE ON FUNCTION public.connector_ingest_directory(text, uuid, jsonb) TO peek_ingest_worker;
GRANT EXECUTE ON FUNCTION public.connector_record_failure(text, uuid, jsonb)   TO peek_ingest_worker;

SELECT cron.schedule('peek-ingest-plan', '*/5 * * * *', $$SELECT public.ingest_plan()$$);
