-- Migration: Anthropic API ingestion (Claude Console + Claude Enterprise)
--
-- See docs/architecture/anthropic-ingestion.md. Adds:
--   connector               one Anthropic organization connected to a Peek org
--   sync_run                one row per adapter per sync (append-only)
--   analytics_daily_summary Claude Enterprise seats and active users per day
--   connector_register / connector_ingest / connector_record_failure  RPCs
--
-- Rules:
--   * The provider credential is never stored: only a display fingerprint and
--     a SHA-256 of the key (to recognise the same connection again). Encrypted
--     credential storage comes with S6/S7.
--   * API rows land in consumption (no money). reported_cost is a measure; the
--     invoice stays the authority for spend.
--   * Source precedence: an API row supersedes a Claude Team spend-export row
--     for the same vendor, tool, day and person, so tokens are never counted twice.
--   * Writes go through SECURITY DEFINER RPCs that check owner/admin; members read.

-- ---------------------------------------------------------------------------
-- 1. raw_manifest accepts API pulls as evidence
-- ---------------------------------------------------------------------------
DO $$
DECLARE c text;
BEGIN
  FOR c IN
    SELECT conname FROM pg_constraint
    WHERE conrelid = 'public.raw_manifest'::regclass AND contype = 'c'
      AND pg_get_constraintdef(oid) LIKE '%source_kind%'
  LOOP
    EXECUTE format('ALTER TABLE public.raw_manifest DROP CONSTRAINT %I', c);
  END LOOP;
END $$;
ALTER TABLE public.raw_manifest ADD CONSTRAINT raw_manifest_source_kind_check CHECK (source_kind IN (
  'generic_invoice_csv', 'claude_team_spend_csv', 'chatgpt_workspace_users_csv', 'seat_inventory_csv',
  'anthropic_analytics_api'));

-- API evidence is stored as JSON in the same private bucket.
DO $$
BEGIN
  IF to_regclass('storage.buckets') IS NOT NULL THEN
    UPDATE storage.buckets
       SET allowed_mime_types = array_append(allowed_mime_types, 'application/json')
     WHERE id = 'pilot-files' AND NOT ('application/json' = ANY (coalesce(allowed_mime_types, '{}')));
  END IF;
END $$;

-- ---------------------------------------------------------------------------
-- 2. Tables
-- ---------------------------------------------------------------------------
CREATE TABLE public.connector (
  org_id           text        NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
  id               uuid        NOT NULL DEFAULT gen_random_uuid(),
  provider         text        NOT NULL CHECK (provider IN ('anthropic')),
  family           text        NOT NULL CHECK (family IN ('anthropic_console', 'claude_enterprise')),
  name             text        NOT NULL CHECK (btrim(name) <> ''),
  auth_type        text        NOT NULL CHECK (auth_type IN ('api_key', 'oauth_token')),
  key_fingerprint  text        NOT NULL CHECK (length(key_fingerprint) <= 40),
  key_sha256       text        NOT NULL CHECK (key_sha256 ~ '^[0-9a-f]{64}$'),
  external_org_id  text,
  capabilities     jsonb       NOT NULL DEFAULT '[]',
  status           text        NOT NULL DEFAULT 'connected' CHECK (status IN ('connected', 'limited', 'error')),
  last_probe_at    timestamptz,
  last_sync_at     timestamptz,
  complete_through timestamptz,
  created_by       uuid        DEFAULT auth.uid(),
  created_at       timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (org_id, id),
  UNIQUE (org_id, provider, key_sha256)
);

CREATE TABLE public.sync_run (
  org_id           text        NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
  id               uuid        NOT NULL DEFAULT gen_random_uuid(),
  sync_id          uuid        NOT NULL,
  connector_id     uuid        NOT NULL,
  adapter          text        NOT NULL,
  window_start     date        NOT NULL,
  window_end       date        NOT NULL,
  status           text        NOT NULL CHECK (status IN ('ok', 'failed', 'skipped', 'unchanged')),
  pages            integer     NOT NULL DEFAULT 0 CHECK (pages >= 0),
  rows_read        integer     NOT NULL DEFAULT 0 CHECK (rows_read >= 0),
  data_refreshed_at timestamptz,
  error            jsonb,
  raw_id           uuid,
  started_by       uuid        DEFAULT auth.uid(),
  created_at       timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (org_id, id),
  CHECK (window_end >= window_start),
  FOREIGN KEY (org_id, connector_id) REFERENCES public.connector (org_id, id) ON DELETE CASCADE,
  FOREIGN KEY (org_id, raw_id)       REFERENCES public.raw_manifest (org_id, id)
);
CREATE INDEX sync_run_connector_idx ON public.sync_run (org_id, connector_id, created_at DESC);

CREATE TABLE public.analytics_daily_summary (
  org_id       text        NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
  connector_id uuid        NOT NULL,
  summary_date date        NOT NULL,
  metrics      jsonb       NOT NULL,
  revision     integer     NOT NULL DEFAULT 1 CHECK (revision >= 1),
  raw_id       uuid,
  updated_at   timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (org_id, connector_id, summary_date),
  FOREIGN KEY (org_id, connector_id) REFERENCES public.connector (org_id, id) ON DELETE CASCADE,
  FOREIGN KEY (org_id, raw_id)       REFERENCES public.raw_manifest (org_id, id)
);

-- sync_run is a log: never updated (rows go only when their connector is deleted).
CREATE TRIGGER sync_run_no_update BEFORE UPDATE ON public.sync_run
  FOR EACH ROW EXECUTE FUNCTION public.reject_mutation();

ALTER TABLE public.connector ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.sync_run ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.analytics_daily_summary ENABLE ROW LEVEL SECURITY;

CREATE POLICY connector_select ON public.connector FOR SELECT TO authenticated USING (public.is_org_member(org_id));
CREATE POLICY sync_run_select ON public.sync_run FOR SELECT TO authenticated USING (public.is_org_member(org_id));
CREATE POLICY analytics_daily_summary_select ON public.analytics_daily_summary FOR SELECT TO authenticated
  USING (public.is_org_member(org_id));

REVOKE ALL ON public.connector, public.sync_run, public.analytics_daily_summary FROM anon, authenticated;
GRANT SELECT ON public.connector, public.sync_run, public.analytics_daily_summary TO authenticated;
GRANT ALL ON public.connector, public.sync_run, public.analytics_daily_summary TO service_role;

-- API keys and service accounts are not people: keep them off the unmatched-people list.
CREATE OR REPLACE VIEW public.unmatched_identity WITH (security_invoker = true) AS
SELECT i.org_id, i.id AS identity_id, p.name AS vendor, i.external_subject, i.created_at,
       (SELECT count(*) FROM public.consumption c
        WHERE c.org_id = i.org_id AND c.identity_id = i.id AND c.superseded_by IS NULL) AS consumption_rows
FROM public.identity i
JOIN public.party p ON p.org_id = i.org_id AND p.id = i.party_id
WHERE i.person_id IS NULL AND i.kind = 'user';

-- ---------------------------------------------------------------------------
-- 3. RPCs
-- ---------------------------------------------------------------------------

-- Records (or refreshes) a connection after a successful probe.
CREATE OR REPLACE FUNCTION public.connector_register(
  p_org_id text, p_provider text, p_family text, p_name text, p_auth_type text,
  p_key_fingerprint text, p_key_sha256 text, p_external_org_id text, p_capabilities jsonb)
RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_id     uuid;
  v_status text;
BEGIN
  IF NOT public.has_org_role(p_org_id, ARRAY['owner', 'admin']) THEN
    RAISE EXCEPTION 'only an owner or admin of this organization can connect providers' USING ERRCODE = '42501';
  END IF;
  v_status := CASE
    WHEN EXISTS (SELECT 1 FROM jsonb_array_elements(coalesce(p_capabilities, '[]')) c
                 WHERE c ->> 'adapter' IN ('analytics_usage', 'analytics_cost') AND c ->> 'status' = 'ok')
      THEN CASE WHEN EXISTS (SELECT 1 FROM jsonb_array_elements(coalesce(p_capabilities, '[]')) c
                             WHERE c ->> 'adapter' IN ('analytics_usage', 'analytics_cost') AND c ->> 'status' <> 'ok')
                THEN 'limited' ELSE 'connected' END
    ELSE 'error' END;

  INSERT INTO public.connector (org_id, provider, family, name, auth_type, key_fingerprint, key_sha256,
                                external_org_id, capabilities, status, last_probe_at)
  VALUES (p_org_id, p_provider, p_family, coalesce(nullif(btrim(p_name), ''), 'Anthropic'), p_auth_type,
          p_key_fingerprint, p_key_sha256, p_external_org_id, coalesce(p_capabilities, '[]'), v_status, now())
  ON CONFLICT (org_id, provider, key_sha256) DO UPDATE
    SET family = excluded.family, name = excluded.name, capabilities = excluded.capabilities,
        status = excluded.status, last_probe_at = now(),
        external_org_id = coalesce(excluded.external_org_id, public.connector.external_org_id)
  RETURNING id INTO v_id;

  PERFORM public.append_audit_event(p_org_id, 'connector.probed', 'connector', v_id::text,
    jsonb_build_object('provider', p_provider, 'family', p_family, 'status', v_status, 'fingerprint', p_key_fingerprint));
  RETURN v_id;
END;
$$;

-- Loads one sync. p_batch: { sync_id, manifest, family, consumption[], activity[],
-- summaries[], runs[], complete_through, warnings[] }. One transaction.
CREATE OR REPLACE FUNCTION public.connector_ingest(p_org_id text, p_connector_id uuid, p_batch jsonb)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  m          jsonb := p_batch -> 'manifest';
  v_sync     uuid  := coalesce((p_batch ->> 'sync_id')::uuid, gen_random_uuid());
  v_raw      uuid;
  v_dup      boolean := false;
  v_vendor   uuid;
  c          jsonb;
  r          jsonb;
  s          jsonb;
  v_kind     text;
  v_stream   text;
  v_subject  text;
  v_ident    uuid;
  v_person   uuid;
  v_hash     text;
  v_prev_id  uuid;
  v_prev_hash text;
  v_prev_rev integer;
  v_new_id   uuid;
  n_new      integer := 0;
  n_unchanged integer := 0;
  n_revised  integer := 0;
  n_unmatched integer := 0;
  n_superseded integer := 0;
  n_summaries integer := 0;
  v_summary  jsonb;
BEGIN
  IF NOT public.has_org_role(p_org_id, ARRAY['owner', 'admin']) THEN
    RAISE EXCEPTION 'only an owner or admin of this organization can sync providers' USING ERRCODE = '42501';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.connector WHERE org_id = p_org_id AND id = p_connector_id) THEN
    RAISE EXCEPTION 'connector not found in this organization' USING ERRCODE = '23503';
  END IF;
  IF m IS NULL OR coalesce(m ->> 'sha256', '') !~ '^[0-9a-f]{64}$' THEN
    RAISE EXCEPTION 'batch needs a manifest with sha256' USING ERRCODE = '22023';
  END IF;

  -- The same export loaded before: record the runs, change nothing else.
  SELECT id INTO v_raw FROM public.raw_manifest
  WHERE org_id = p_org_id AND sha256 = m ->> 'sha256' AND status = 'loaded';
  IF v_raw IS NOT NULL THEN
    v_dup := true;
  ELSE
    INSERT INTO public.raw_manifest (org_id, source_kind, schema_version, file_name, media_type, storage_path,
                                     sha256, byte_size, row_count, period_start, period_end, status, warnings)
    VALUES (p_org_id, 'anthropic_analytics_api', coalesce(m ->> 'schema_version', 'anthropic.analytics.v1'),
            coalesce(m ->> 'file_name', 'Anthropic API sync'), 'application/json', nullif(m ->> 'storage_path', ''),
            m ->> 'sha256', (m ->> 'byte_size')::bigint, (m ->> 'row_count')::integer,
            (m ->> 'period_start')::date, (m ->> 'period_end')::date, 'loaded',
            coalesce(p_batch -> 'warnings', '[]'))
    RETURNING id INTO v_raw;
  END IF;

  FOR r IN SELECT value FROM jsonb_array_elements(coalesce(p_batch -> 'runs', '[]')) LOOP
    INSERT INTO public.sync_run (org_id, sync_id, connector_id, adapter, window_start, window_end, status,
                                 pages, rows_read, data_refreshed_at, error, raw_id)
    VALUES (p_org_id, v_sync, p_connector_id, r ->> 'adapter', (r ->> 'window_start')::date, (r ->> 'window_end')::date,
            CASE WHEN v_dup AND r ->> 'status' = 'ok' THEN 'unchanged' ELSE r ->> 'status' END,
            coalesce((r ->> 'pages')::integer, 0), coalesce((r ->> 'rows_read')::integer, 0),
            (r ->> 'data_refreshed_at')::timestamptz, r -> 'error', v_raw);
  END LOOP;

  UPDATE public.connector
     SET last_sync_at = now(),
         family = coalesce(p_batch ->> 'family', family),
         complete_through = greatest(complete_through, (p_batch ->> 'complete_through')::timestamptz),
         status = CASE WHEN EXISTS (SELECT 1 FROM jsonb_array_elements(coalesce(p_batch -> 'runs', '[]')) x
                                    WHERE x ->> 'status' = 'failed') THEN 'limited' ELSE 'connected' END
   WHERE org_id = p_org_id AND id = p_connector_id;

  IF v_dup THEN
    PERFORM public.append_audit_event(p_org_id, 'connector.synced', 'connector', p_connector_id::text,
      jsonb_build_object('sync_id', v_sync, 'raw_id', v_raw, 'unchanged', true));
    RETURN jsonb_build_object('status', 'unchanged', 'sync_id', v_sync, 'raw_id', v_raw);
  END IF;

  v_vendor := public.pilot_party(p_org_id, 'Anthropic', 'provider');
  PERFORM public.pilot_party(p_org_id, 'Anthropic', 'publisher');

  -- ---- consumption: analytics rows, then Enterprise activity rows ----------
  FOR c, v_stream IN
    SELECT value, 'anthropic_analytics_api' FROM jsonb_array_elements(coalesce(p_batch -> 'consumption', '[]'))
    UNION ALL
    SELECT value, 'anthropic_enterprise_activity' FROM jsonb_array_elements(coalesce(p_batch -> 'activity', '[]'))
  LOOP
    v_ident := NULL;
    v_kind := coalesce(nullif(c ->> 'actor_kind', ''), 'user');
    -- Emails compare case-insensitively; API key and service account IDs are
    -- case-sensitive, so they keep their case (identity.subject_key is lowercased for lookup).
    v_subject := btrim(coalesce(nullif(c ->> 'actor_email', ''), c ->> 'actor_subject', ''));
    IF v_kind = 'user' THEN
      v_subject := lower(v_subject);
    END IF;
    IF v_subject <> '' THEN
      SELECT id INTO v_ident FROM public.identity
      WHERE org_id = p_org_id AND party_id = v_vendor AND subject_key = lower(v_subject);
      IF v_ident IS NULL THEN
        v_person := NULL;
        IF v_kind = 'user' THEN
          SELECT id INTO v_person FROM public.person WHERE org_id = p_org_id AND email = lower(v_subject);
        END IF;
        INSERT INTO public.identity (org_id, person_id, party_id, external_subject, kind, evidence, confidence)
        VALUES (p_org_id, v_person, v_vendor, v_subject, v_kind,
                CASE WHEN v_person IS NOT NULL THEN 'email' END,
                CASE WHEN v_person IS NOT NULL THEN 'medium' END)
        RETURNING id INTO v_ident;
        IF v_person IS NULL AND v_kind = 'user' THEN
          n_unmatched := n_unmatched + 1;
        END IF;
      END IF;
    END IF;

    v_hash := md5((c - 'dedupe_key')::text);
    v_prev_id := NULL; v_prev_hash := NULL; v_prev_rev := NULL;
    SELECT id, content_hash, revision INTO v_prev_id, v_prev_hash, v_prev_rev
    FROM public.consumption
    WHERE org_id = p_org_id AND source_kind = v_stream AND dedupe_key = c ->> 'dedupe_key' AND superseded_by IS NULL
    ORDER BY revision DESC LIMIT 1;

    IF v_prev_id IS NOT NULL AND v_prev_hash = v_hash THEN
      n_unchanged := n_unchanged + 1;
      CONTINUE;
    END IF;

    INSERT INTO public.consumption (
      org_id, usage_date, source_kind, raw_id, vendor_party_id, publisher_party_id, tool, product, model,
      identity_id, actor_subject, input_tokens, output_tokens, cache_read_tokens, cache_write_tokens,
      requests, messages, consumed_quantity, consumed_unit, reported_cost, reported_currency, attrs,
      dedupe_key, content_hash, revision)
    VALUES (
      p_org_id, (c ->> 'usage_date')::date, v_stream, v_raw, v_vendor, v_vendor, c ->> 'tool',
      nullif(c ->> 'product', ''), nullif(c ->> 'model', ''), v_ident, nullif(v_subject, ''),
      (c ->> 'input_tokens')::bigint, (c ->> 'output_tokens')::bigint, (c ->> 'cache_read_tokens')::bigint,
      (c ->> 'cache_write_tokens')::bigint, (c ->> 'requests')::bigint, (c ->> 'messages')::bigint,
      (c ->> 'consumed_quantity')::numeric, nullif(c ->> 'consumed_unit', ''),
      (c ->> 'reported_cost')::numeric, nullif(c ->> 'reported_currency', ''),
      coalesce(c -> 'attrs', '{}') || jsonb_build_object('connector_id', p_connector_id),
      c ->> 'dedupe_key', v_hash, coalesce(v_prev_rev, 0) + 1)
    RETURNING id INTO v_new_id;

    IF v_prev_id IS NOT NULL THEN
      UPDATE public.consumption SET superseded_by = v_new_id WHERE org_id = p_org_id AND id = v_prev_id;
      n_revised := n_revised + 1;
    ELSE
      n_new := n_new + 1;
    END IF;
  END LOOP;

  -- ---- source precedence: the API supersedes the spend export --------------
  WITH matched AS (
    SELECT DISTINCT ON (f.id) f.id AS file_id, a.id AS api_id
    FROM public.consumption f
    JOIN public.consumption a
      ON a.org_id = f.org_id AND a.source_kind = 'anthropic_analytics_api' AND a.superseded_by IS NULL
     AND a.vendor_party_id = f.vendor_party_id AND a.tool = f.tool AND a.usage_date = f.usage_date
     AND a.actor_subject = f.actor_subject
    WHERE f.org_id = p_org_id AND f.source_kind = 'claude_team_spend_csv' AND f.superseded_by IS NULL
    ORDER BY f.id, a.id
  )
  UPDATE public.consumption f SET superseded_by = matched.api_id
  FROM matched WHERE f.org_id = p_org_id AND f.id = matched.file_id;
  GET DIAGNOSTICS n_superseded = ROW_COUNT;

  -- ---- Enterprise daily summaries -----------------------------------------
  FOR s IN SELECT value FROM jsonb_array_elements(coalesce(p_batch -> 'summaries', '[]')) LOOP
    INSERT INTO public.analytics_daily_summary (org_id, connector_id, summary_date, metrics, raw_id)
    VALUES (p_org_id, p_connector_id, (s ->> 'summary_date')::date, s -> 'metrics', v_raw)
    ON CONFLICT (org_id, connector_id, summary_date) DO UPDATE
      SET metrics = excluded.metrics, raw_id = excluded.raw_id, updated_at = now(),
          revision = public.analytics_daily_summary.revision + 1
      WHERE public.analytics_daily_summary.metrics IS DISTINCT FROM excluded.metrics;
    n_summaries := n_summaries + 1;
  END LOOP;

  v_summary := jsonb_build_object(
    'consumption_new', n_new, 'consumption_unchanged', n_unchanged, 'consumption_revised', n_revised,
    'export_rows_superseded', n_superseded, 'new_unmatched_identities', n_unmatched, 'summary_days', n_summaries);
  UPDATE public.raw_manifest SET summary = v_summary WHERE org_id = p_org_id AND id = v_raw;
  PERFORM public.append_audit_event(p_org_id, 'connector.synced', 'connector', p_connector_id::text,
    jsonb_build_object('sync_id', v_sync, 'raw_id', v_raw, 'period_start', m ->> 'period_start',
                       'period_end', m ->> 'period_end') || v_summary);

  RETURN jsonb_build_object('status', 'loaded', 'sync_id', v_sync, 'raw_id', v_raw) || v_summary;
END;
$$;

-- A sync that failed before any data could be loaded (bad key, no access).
CREATE OR REPLACE FUNCTION public.connector_record_failure(p_org_id text, p_connector_id uuid, p_runs jsonb)
RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_sync uuid := gen_random_uuid();
  r      jsonb;
BEGIN
  IF NOT public.has_org_role(p_org_id, ARRAY['owner', 'admin']) THEN
    RAISE EXCEPTION 'only an owner or admin of this organization can sync providers' USING ERRCODE = '42501';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.connector WHERE org_id = p_org_id AND id = p_connector_id) THEN
    RAISE EXCEPTION 'connector not found in this organization' USING ERRCODE = '23503';
  END IF;
  FOR r IN SELECT value FROM jsonb_array_elements(coalesce(p_runs, '[]')) LOOP
    INSERT INTO public.sync_run (org_id, sync_id, connector_id, adapter, window_start, window_end, status, error)
    VALUES (p_org_id, v_sync, p_connector_id, r ->> 'adapter', (r ->> 'window_start')::date,
            (r ->> 'window_end')::date, 'failed', r -> 'error');
  END LOOP;
  UPDATE public.connector SET status = 'error' WHERE org_id = p_org_id AND id = p_connector_id;
  PERFORM public.append_audit_event(p_org_id, 'connector.sync_failed', 'connector', p_connector_id::text,
    jsonb_build_object('sync_id', v_sync, 'runs', jsonb_array_length(coalesce(p_runs, '[]'))));
  RETURN v_sync;
END;
$$;

REVOKE ALL ON FUNCTION public.connector_register(text, text, text, text, text, text, text, text, jsonb) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.connector_ingest(text, uuid, jsonb)        FROM PUBLIC;
REVOKE ALL ON FUNCTION public.connector_record_failure(text, uuid, jsonb) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.connector_register(text, text, text, text, text, text, text, text, jsonb) TO authenticated;
GRANT EXECUTE ON FUNCTION public.connector_ingest(text, uuid, jsonb)        TO authenticated;
GRANT EXECUTE ON FUNCTION public.connector_record_failure(text, uuid, jsonb) TO authenticated;
