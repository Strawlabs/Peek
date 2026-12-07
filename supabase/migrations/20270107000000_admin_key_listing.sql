-- Phase 1 W4.2: Anthropic's own list of API keys and workspaces (Admin API),
-- so the bindings screen can suggest what to bind before or without usage,
-- show names instead of IDs, and remind owners before a bound key expires.
--
-- Source (checked 2026-12-07):
--   GET /v1/organizations/api_keys     id, name, partial_key_hint, status
--       (active | inactive | archived | expired), scope {workspace | organization},
--       expires_at (null = never), created_at, created_by
--   GET /v1/organizations/workspaces   id, name, archived_at (include_archived=true)
--
-- The listing is a snapshot per connector: each successful listing replaces
-- what was "listed" before. A key that disappears keeps its row with
-- listed = false. Nothing here attributes cost: listings only inform bindings.

-- ---------------------------------------------------------------------------
-- 1. Workspace names and archive state on provider_scope
-- ---------------------------------------------------------------------------
-- provider_scope_guard allows the name to change; archived_at is new and not
-- part of a scope's identity either.
ALTER TABLE public.provider_scope ADD COLUMN archived_at timestamptz;

-- ---------------------------------------------------------------------------
-- 2. provider_key_listing
-- ---------------------------------------------------------------------------
CREATE TABLE public.provider_key_listing (
  org_id              text        NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
  connector_id        uuid        NOT NULL,
  external_key_id     text        NOT NULL CHECK (btrim(external_key_id) <> ''),
  principal_id        uuid        NOT NULL,
  scope_id            uuid,
  name                text,
  partial_key_hint    text,
  status              text        NOT NULL CHECK (status IN ('active', 'inactive', 'archived', 'expired')),
  expires_at          timestamptz,
  provider_created_at timestamptz,
  created_by_type     text        CHECK (created_by_type IN ('user', 'service_account')),
  listed              boolean     NOT NULL DEFAULT true,
  first_listed_at     timestamptz NOT NULL DEFAULT now(),
  last_listed_at      timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (org_id, connector_id, external_key_id),
  FOREIGN KEY (org_id, connector_id) REFERENCES public.connector (org_id, id) ON DELETE CASCADE,
  FOREIGN KEY (org_id, principal_id) REFERENCES public.principal (org_id, id),
  FOREIGN KEY (org_id, scope_id)     REFERENCES public.provider_scope (org_id, id)
);
CREATE INDEX provider_key_listing_principal_idx ON public.provider_key_listing (org_id, principal_id);

ALTER TABLE public.provider_key_listing ENABLE ROW LEVEL SECURITY;
CREATE POLICY provider_key_listing_select ON public.provider_key_listing FOR SELECT TO authenticated
  USING (public.is_org_member(org_id));
REVOKE ALL ON public.provider_key_listing FROM anon, authenticated;
GRANT SELECT ON public.provider_key_listing TO authenticated;
GRANT ALL ON public.provider_key_listing TO service_role;

-- ---------------------------------------------------------------------------
-- 3. connector_ingest_admin_listing(org, connector, batch)
--    batch: { keys: [{ id, name, partial_key_hint, status, workspace_id,
--                      expires_at, created_at, created_by_type }],
--             workspaces: [{ id, name, archived_at }],
--             runs: [{ adapter, status ok | failed, pages, rows_read, error }] }
--    Either list may be null (that listing was not readable): it is left as it was.
--    Runs are recorded in sync_run for today, so the health page shows them.
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.connector_ingest_admin_listing(p_org_id text, p_connector_id uuid, p_batch jsonb)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_family  text;
  v_account uuid;
  v_vendor  uuid;
  v_now     timestamptz := now();
  r         jsonb;
  v_scope   uuid;
  v_prin    uuid;
  v_status  text;
  n_ws integer := 0; n_keys integer := 0; n_new integer := 0; n_gone integer := 0;
  v_ids     text[] := '{}';
  v_ins     boolean;
BEGIN
  IF NOT public.has_org_role(p_org_id, ARRAY['owner', 'admin']) THEN
    RAISE EXCEPTION 'only an owner or admin of this organization can sync providers' USING ERRCODE = '42501';
  END IF;
  SELECT family, provider_account_id INTO v_family, v_account
  FROM public.connector WHERE org_id = p_org_id AND id = p_connector_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'connector not found in this organization' USING ERRCODE = '23503';
  END IF;
  IF v_family = 'claude_compliance' THEN
    RAISE EXCEPTION 'keys and workspaces are listed with the analytics key' USING ERRCODE = '22023';
  END IF;
  IF v_account IS NULL THEN
    RAISE EXCEPTION 'the connector is not linked to a provider account yet' USING ERRCODE = '22023';
  END IF;
  IF jsonb_typeof(coalesce(p_batch -> 'keys', 'null')) NOT IN ('array', 'null')
     OR jsonb_typeof(coalesce(p_batch -> 'workspaces', 'null')) NOT IN ('array', 'null') THEN
    RAISE EXCEPTION 'keys and workspaces must be arrays or null' USING ERRCODE = '22023';
  END IF;
  v_vendor := public.pilot_party(p_org_id, 'Anthropic', 'provider');

  -- Workspaces: names and archive state.
  FOR r IN SELECT value FROM jsonb_array_elements(CASE WHEN jsonb_typeof(p_batch -> 'workspaces') = 'array' THEN p_batch -> 'workspaces' ELSE '[]' END) LOOP
    IF coalesce(btrim(r ->> 'id'), '') = '' THEN
      RAISE EXCEPTION 'a workspace has no id' USING ERRCODE = '22023';
    END IF;
    v_scope := public.resolve_workspace_scope(p_org_id, v_account, r ->> 'id');
    UPDATE public.provider_scope
       SET name = coalesce(nullif(btrim(r ->> 'name'), ''), name),
           archived_at = (r ->> 'archived_at')::timestamptz
     WHERE org_id = p_org_id AND id = v_scope;
    n_ws := n_ws + 1;
  END LOOP;

  -- Keys.
  IF jsonb_typeof(coalesce(p_batch -> 'keys', 'null')) = 'array' THEN
    FOR r IN SELECT value FROM jsonb_array_elements(p_batch -> 'keys') LOOP
      IF coalesce(btrim(r ->> 'id'), '') = '' THEN
        RAISE EXCEPTION 'a key has no id' USING ERRCODE = '22023';
      END IF;
      v_status := r ->> 'status';
      IF v_status IS NULL OR v_status NOT IN ('active', 'inactive', 'archived', 'expired') THEN
        RAISE EXCEPTION 'key % has an unknown status %', r ->> 'id', coalesce(v_status, 'null') USING ERRCODE = '22023';
      END IF;
      SELECT x.principal_id INTO v_prin FROM public.resolve_principal(p_org_id, v_vendor, 'api_key', NULL, btrim(r ->> 'id')) x;
      v_scope := CASE WHEN coalesce(btrim(r ->> 'workspace_id'), '') = '' THEN NULL
                      ELSE public.resolve_workspace_scope(p_org_id, v_account, r ->> 'workspace_id') END;
      INSERT INTO public.provider_key_listing AS l (org_id, connector_id, external_key_id, principal_id, scope_id, name,
        partial_key_hint, status, expires_at, provider_created_at, created_by_type, listed, first_listed_at, last_listed_at)
      VALUES (p_org_id, p_connector_id, btrim(r ->> 'id'), v_prin, v_scope, nullif(btrim(r ->> 'name'), ''),
        nullif(btrim(r ->> 'partial_key_hint'), ''), v_status, (r ->> 'expires_at')::timestamptz,
        (r ->> 'created_at')::timestamptz, nullif(r ->> 'created_by_type', ''), true, v_now, v_now)
      ON CONFLICT (org_id, connector_id, external_key_id) DO UPDATE
        SET principal_id = EXCLUDED.principal_id, scope_id = EXCLUDED.scope_id, name = EXCLUDED.name,
            partial_key_hint = EXCLUDED.partial_key_hint, status = EXCLUDED.status, expires_at = EXCLUDED.expires_at,
            provider_created_at = EXCLUDED.provider_created_at, created_by_type = EXCLUDED.created_by_type,
            listed = true, last_listed_at = v_now
      RETURNING (xmax = 0) INTO STRICT v_ins;
      n_keys := n_keys + 1;
      IF v_ins THEN n_new := n_new + 1; END IF;
      v_ids := v_ids || btrim(r ->> 'id');
    END LOOP;
    UPDATE public.provider_key_listing SET listed = false
     WHERE org_id = p_org_id AND connector_id = p_connector_id AND listed AND NOT (external_key_id = ANY (v_ids));
    GET DIAGNOSTICS n_gone = ROW_COUNT;
  END IF;

  FOR r IN SELECT value FROM jsonb_array_elements(CASE WHEN jsonb_typeof(p_batch -> 'runs') = 'array' THEN p_batch -> 'runs' ELSE '[]' END) LOOP
    IF r ->> 'adapter' NOT IN ('admin_api_keys', 'admin_workspaces') OR r ->> 'status' NOT IN ('ok', 'failed') THEN
      RAISE EXCEPTION 'unknown listing run % / %', r ->> 'adapter', r ->> 'status' USING ERRCODE = '22023';
    END IF;
    INSERT INTO public.sync_run (org_id, sync_id, connector_id, adapter, window_start, window_end, status, pages, rows_read, error)
    VALUES (p_org_id, gen_random_uuid(), p_connector_id, r ->> 'adapter', (v_now AT TIME ZONE 'UTC')::date,
            (v_now AT TIME ZONE 'UTC')::date, r ->> 'status', coalesce((r ->> 'pages')::integer, 0),
            coalesce((r ->> 'rows_read')::integer, 0), r -> 'error');
  END LOOP;

  PERFORM public.append_audit_event(p_org_id, 'connector.listing_loaded', 'connector', p_connector_id::text,
    jsonb_build_object('workspaces', n_ws, 'keys', n_keys, 'keys_new', n_new, 'keys_no_longer_listed', n_gone,
                       'keys_listed', jsonb_typeof(p_batch -> 'keys') = 'array'));
  RETURN jsonb_build_object('workspaces', n_ws, 'keys', n_keys, 'keys_new', n_new, 'keys_no_longer_listed', n_gone);
END;
$$;
REVOKE ALL ON FUNCTION public.connector_ingest_admin_listing(text, uuid, jsonb) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.connector_ingest_admin_listing(text, uuid, jsonb) TO authenticated, peek_ingest_worker;

-- ---------------------------------------------------------------------------
-- 4. binding_suggestions(org): what the bindings screen lists
-- ---------------------------------------------------------------------------
-- One row per key and per workspace Peek knows (from usage, cost or the
-- Admin API listing), with spend in the last 90 days, the last day seen, the
-- provider's status and expiry for keys, and the live bindings on it per
-- target type. Members may read it (same data the tables already show them).
CREATE OR REPLACE FUNCTION public.binding_suggestions(p_org_id text)
RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_today date := (now() AT TIME ZONE 'UTC')::date;
  v_keys jsonb; v_scopes jsonb;
BEGIN
  IF NOT public.is_org_member(p_org_id) THEN
    RAISE EXCEPTION 'not a member of this organization' USING ERRCODE = '42501';
  END IF;

  WITH seen AS (
    SELECT principal_id, usage_date AS day, 0::numeric AS amount, scope_id
    FROM public.usage_fact WHERE org_id = p_org_id AND principal_id IS NOT NULL
    UNION ALL
    SELECT principal_id, cost_date, CASE WHEN cost_date > v_today - 90 THEN amount ELSE 0 END, scope_id
    FROM public.cost_fact WHERE org_id = p_org_id AND principal_id IS NOT NULL AND superseded_by IS NULL
  ), agg AS (
    SELECT principal_id, max(day) AS last_seen, sum(amount) AS cost_90d,
           (array_agg(scope_id ORDER BY day DESC))[1] AS scope_id
    FROM seen GROUP BY principal_id
  ), keys AS (
    SELECT p.id, p.external_subject,
           a.last_seen, coalesce(a.cost_90d, 0) AS cost_90d,
           coalesce(l.scope_id, a.scope_id) AS scope_id,
           l.name, l.partial_key_hint, l.status, l.expires_at, l.listed
    FROM public.principal p
    LEFT JOIN agg a ON a.principal_id = p.id
    LEFT JOIN LATERAL (
      SELECT * FROM public.provider_key_listing x WHERE x.org_id = p_org_id AND x.principal_id = p.id
      ORDER BY x.listed DESC, x.last_listed_at DESC LIMIT 1) l ON true
    WHERE p.org_id = p_org_id AND p.kind = 'api_key' AND (a.principal_id IS NOT NULL OR l.principal_id IS NOT NULL)
  )
  SELECT coalesce(jsonb_agg(jsonb_build_object(
           'principal_id', k.id, 'external_id', k.external_subject, 'name', k.name, 'partial_key_hint', k.partial_key_hint,
           'provider_status', k.status, 'expires_at', k.expires_at, 'listed', k.listed,
           'scope_id', k.scope_id, 'last_seen', k.last_seen, 'cost_90d', k.cost_90d,
           'bindings', public.binding_live_summary(p_org_id, 'principal', k.id),
           'covered_by', public.binding_live_covering(p_org_id, k.id))
         ORDER BY k.cost_90d DESC, k.last_seen DESC NULLS LAST, k.external_subject), '[]')
  INTO v_keys FROM keys k;

  WITH spend AS (
    SELECT a.ancestor_id AS scope_id, max(c.cost_date) AS last_seen,
           sum(CASE WHEN c.cost_date > v_today - 90 THEN c.amount ELSE 0 END) AS cost_90d
    FROM public.cost_fact c
    JOIN public.scope_ancestor a ON a.org_id = c.org_id AND a.descendant_id = c.scope_id
    WHERE c.org_id = p_org_id AND c.superseded_by IS NULL
    GROUP BY a.ancestor_id
  )
  SELECT coalesce(jsonb_agg(jsonb_build_object(
           'scope_id', s.id, 'external_id', s.external_id, 'name', s.name, 'archived_at', s.archived_at,
           'last_seen', sp.last_seen, 'cost_90d', coalesce(sp.cost_90d, 0),
           'bindings', public.binding_live_summary(p_org_id, 'scope', s.id))
         ORDER BY coalesce(sp.cost_90d, 0) DESC, s.name NULLS LAST, s.external_id), '[]')
  INTO v_scopes
  FROM public.provider_scope s LEFT JOIN spend sp ON sp.scope_id = s.id
  WHERE s.org_id = p_org_id AND s.kind = 'workspace';

  RETURN jsonb_build_object('keys', v_keys, 'workspaces', v_scopes);
END;
$$;

-- Live (active or suspect, not yet ended) bindings on one subject, newest first.
CREATE OR REPLACE FUNCTION public.binding_live_summary(p_org_id text, p_subject_type text, p_subject_id uuid)
RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT coalesce(jsonb_agg(jsonb_build_object('id', b.id, 'target_type', b.target_type, 'target_id', b.target_id,
           'mode', b.mode, 'state', b.state, 'valid_from', lower(b.valid_days), 'valid_to', upper(b.valid_days))
         ORDER BY b.created_at DESC), '[]')
  FROM public.principal_binding b
  WHERE b.org_id = p_org_id AND b.subject_type = p_subject_type AND b.subject_id = p_subject_id
    AND b.state IN ('active', 'suspect')
    AND (upper_inf(b.valid_days) OR upper(b.valid_days) > (now() AT TIME ZONE 'UTC')::date);
$$;
REVOKE ALL ON FUNCTION public.binding_live_summary(text, text, uuid) FROM PUBLIC, anon, authenticated;

-- Live exclusive workspace bindings whose confirmed coverage includes this key.
CREATE OR REPLACE FUNCTION public.binding_live_covering(p_org_id text, p_principal_id uuid)
RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT coalesce(jsonb_agg(jsonb_build_object('id', b.id, 'target_type', b.target_type, 'target_id', b.target_id,
           'mode', b.mode, 'state', b.state, 'valid_from', lower(b.valid_days), 'valid_to', upper(b.valid_days), 'scope_id', b.subject_id)
         ORDER BY b.created_at DESC), '[]')
  FROM public.principal_binding_coverage c
  JOIN public.principal_binding b ON b.org_id = c.org_id AND b.id = c.binding_id
  WHERE c.org_id = p_org_id AND c.principal_id = p_principal_id
    AND b.state IN ('active', 'suspect')
    AND (upper_inf(b.valid_days) OR upper(b.valid_days) > (now() AT TIME ZONE 'UTC')::date);
$$;
REVOKE ALL ON FUNCTION public.binding_live_covering(text, uuid) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.binding_suggestions(text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.binding_suggestions(text) TO authenticated;

-- ---------------------------------------------------------------------------
-- 5. The workspace confirmation step also lists keys Anthropic lists in the
--    workspace (or a workspace under it) that have no usage yet, so the admin
--    can cover them up front. Before this, such a key was only discovered on
--    first use, and from that day the workspace binding failed closed until
--    re-attested (bindings.md). Archived and expired keys can't be used again,
--    so they are only listed if they have usage. The list token still covers
--    exactly the IDs shown.
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.binding_candidates_internal(p_org_id text, p_scope_id uuid)
RETURNS TABLE (principal_id uuid, external_subject text, kind text, last_seen date, cost_90d numeric)
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  WITH scopes AS (
    SELECT descendant_id FROM public.scope_ancestor WHERE org_id = p_org_id AND ancestor_id = p_scope_id
  ), seen AS (
    SELECT u.principal_id, u.usage_date AS day, 0::numeric AS amount
    FROM public.usage_fact u
    WHERE u.org_id = p_org_id AND u.principal_id IS NOT NULL AND u.scope_id IN (SELECT descendant_id FROM scopes)
    UNION ALL
    SELECT c.principal_id, c.cost_date, CASE WHEN c.cost_date > (now() AT TIME ZONE 'UTC')::date - 90 THEN c.amount ELSE 0 END
    FROM public.cost_fact c
    WHERE c.org_id = p_org_id AND c.principal_id IS NOT NULL AND c.superseded_by IS NULL
      AND c.scope_id IN (SELECT descendant_id FROM scopes)
    UNION ALL
    SELECT l.principal_id, NULL::date, 0
    FROM public.provider_key_listing l
    WHERE l.org_id = p_org_id AND l.listed AND l.status IN ('active', 'inactive')
      AND l.scope_id IN (SELECT descendant_id FROM scopes)
  )
  SELECT p.id, p.external_subject, p.kind, max(s.day), sum(s.amount)
  FROM seen s JOIN public.principal p ON p.org_id = p_org_id AND p.id = s.principal_id
  GROUP BY p.id, p.external_subject, p.kind;
$$;

CREATE OR REPLACE FUNCTION public.binding_coverage_candidates(p_org_id text, p_scope_id uuid)
RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE v_rows jsonb; v_ids uuid[];
BEGIN
  IF NOT public.has_org_role(p_org_id, ARRAY['owner', 'admin']) THEN
    RAISE EXCEPTION 'only an owner or admin can bind keys' USING ERRCODE = '42501';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.provider_scope WHERE org_id = p_org_id AND id = p_scope_id) THEN
    RAISE EXCEPTION 'scope not found' USING ERRCODE = '22023';
  END IF;
  SELECT coalesce(jsonb_agg(jsonb_build_object('principal_id', c.principal_id, 'external_subject', c.external_subject,
                                               'kind', c.kind, 'last_seen', c.last_seen, 'cost_90d', c.cost_90d,
                                               'name', l.name, 'partial_key_hint', l.partial_key_hint, 'provider_status', l.status)
                            ORDER BY c.cost_90d DESC, c.last_seen DESC NULLS LAST, c.external_subject), '[]'),
         coalesce(array_agg(c.principal_id), '{}')
  INTO v_rows, v_ids
  FROM public.binding_candidates_internal(p_org_id, p_scope_id) c
  LEFT JOIN LATERAL (
    SELECT x.name, x.partial_key_hint, x.status FROM public.provider_key_listing x
    WHERE x.org_id = p_org_id AND x.principal_id = c.principal_id
    ORDER BY x.listed DESC, x.last_listed_at DESC LIMIT 1) l ON true;
  RETURN jsonb_build_object('scope_id', p_scope_id, 'principals', v_rows, 'list_token', public.binding_list_token(v_ids));
END;
$$;
