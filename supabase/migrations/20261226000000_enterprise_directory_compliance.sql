-- Migration: Phase 1 W1, PR 1.6. Claude Enterprise directory and the
-- Compliance API Activity Feed, metadata only.
--
-- Decision (2026-12-07): Peek reads Compliance METADATA ONLY, plus Enterprise
-- members and RBAC groups. It never requests read:compliance_user_data (which
-- also opens chats, files and session transcripts), never stores message
-- content, and never calls a Compliance DELETE endpoint.
--
-- Two connectors per Enterprise organization, because Anthropic does not let one
-- key hold all the scopes (docs checked 2026-12-07):
--   claude_enterprise  read:analytics + read:members       usage, cost, activity, members
--   claude_compliance  read:compliance_activities, read:rbac_groups,
--                      read:compliance_org_data             groups, group members, activity feed
--
-- Adds:
--   provider_member            the organization's members, as last listed
--   provider_group             RBAC groups, as last listed
--   provider_group_membership  who was in which group, with observed validity
--   compliance_activity        Activity Feed records reduced to metadata (append-only)
--   connector family 'claude_compliance'; connector_register status per family
--   connector_ingest_directory RPC
--
-- Membership history is observed, not reported: valid_from is when Peek first
-- saw a membership (or the API's added date, if earlier), valid_to when a
-- complete listing no longer had it. Changes between two syncs are dated to
-- the sync that saw them.

-- ---------------------------------------------------------------------------
-- 1. Connector family and evidence source
-- ---------------------------------------------------------------------------
ALTER TABLE public.connector DROP CONSTRAINT connector_family_check;
ALTER TABLE public.connector ADD CONSTRAINT connector_family_check
  CHECK (family IN ('anthropic_console', 'claude_enterprise', 'claude_compliance'));

ALTER TABLE public.raw_manifest DROP CONSTRAINT raw_manifest_source_kind_check;
ALTER TABLE public.raw_manifest ADD CONSTRAINT raw_manifest_source_kind_check CHECK (source_kind IN (
  'generic_invoice_csv', 'claude_team_spend_csv', 'chatgpt_workspace_users_csv', 'seat_inventory_csv',
  'anthropic_analytics_api', 'anthropic_directory_api', 'anthropic_compliance_api'));

-- ---------------------------------------------------------------------------
-- 2. Directory
-- ---------------------------------------------------------------------------
CREATE TABLE public.provider_member (
  org_id            text        NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
  id                uuid        NOT NULL DEFAULT gen_random_uuid(),
  connector_id      uuid        NOT NULL,
  external_user_id  text        NOT NULL CHECK (btrim(external_user_id) <> ''),
  email             text        CHECK (email IS NULL OR email = lower(email)),
  name              text,
  role              text,
  added_at          timestamptz,
  principal_id      uuid,
  first_seen_at     timestamptz NOT NULL DEFAULT now(),
  last_seen_at      timestamptz NOT NULL DEFAULT now(),
  removed_at        timestamptz,
  raw_id            uuid        NOT NULL,
  PRIMARY KEY (org_id, id),
  UNIQUE (org_id, connector_id, external_user_id),
  FOREIGN KEY (org_id, connector_id) REFERENCES public.connector (org_id, id) ON DELETE CASCADE,
  FOREIGN KEY (org_id, principal_id) REFERENCES public.principal (org_id, id),
  FOREIGN KEY (org_id, raw_id)       REFERENCES public.raw_manifest (org_id, id)
);

CREATE TABLE public.provider_group (
  org_id             text        NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
  id                 uuid        NOT NULL DEFAULT gen_random_uuid(),
  connector_id       uuid        NOT NULL,
  external_group_id  text        NOT NULL CHECK (btrim(external_group_id) <> ''),
  name               text,
  source_type        text        CHECK (source_type IS NULL OR source_type IN ('direct', 'scim')),
  role_ids           text[]      NOT NULL DEFAULT '{}',
  provider_created_at timestamptz,
  provider_updated_at timestamptz,
  first_seen_at      timestamptz NOT NULL DEFAULT now(),
  last_seen_at       timestamptz NOT NULL DEFAULT now(),
  removed_at         timestamptz,
  raw_id             uuid        NOT NULL,
  PRIMARY KEY (org_id, id),
  UNIQUE (org_id, connector_id, external_group_id),
  FOREIGN KEY (org_id, connector_id) REFERENCES public.connector (org_id, id) ON DELETE CASCADE,
  FOREIGN KEY (org_id, raw_id)       REFERENCES public.raw_manifest (org_id, id)
);

CREATE TABLE public.provider_group_membership (
  org_id             text        NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
  id                 uuid        NOT NULL DEFAULT gen_random_uuid(),
  connector_id       uuid        NOT NULL,
  external_group_id  text        NOT NULL,
  external_user_id   text        NOT NULL,
  email              text        CHECK (email IS NULL OR email = lower(email)),
  principal_id       uuid,
  valid_from         timestamptz NOT NULL,
  valid_to           timestamptz,
  last_seen_at       timestamptz NOT NULL DEFAULT now(),
  raw_id             uuid        NOT NULL,
  PRIMARY KEY (org_id, id),
  CHECK (valid_to IS NULL OR valid_to >= valid_from),
  FOREIGN KEY (org_id, connector_id) REFERENCES public.connector (org_id, id) ON DELETE CASCADE,
  FOREIGN KEY (org_id, connector_id, external_group_id)
    REFERENCES public.provider_group (org_id, connector_id, external_group_id) ON DELETE CASCADE,
  FOREIGN KEY (org_id, principal_id) REFERENCES public.principal (org_id, id),
  FOREIGN KEY (org_id, raw_id)       REFERENCES public.raw_manifest (org_id, id)
);
CREATE UNIQUE INDEX provider_group_membership_current_uidx
  ON public.provider_group_membership (org_id, connector_id, external_group_id, external_user_id) WHERE valid_to IS NULL;
CREATE INDEX provider_group_membership_user_idx ON public.provider_group_membership (org_id, external_user_id);

-- ---------------------------------------------------------------------------
-- 3. Compliance Activity Feed, metadata only
-- ---------------------------------------------------------------------------
CREATE TABLE public.compliance_activity (
  org_id                    text        NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
  id                        uuid        NOT NULL DEFAULT gen_random_uuid(),
  connector_id              uuid        NOT NULL,
  raw_id                    uuid        NOT NULL,
  activity_id               text        NOT NULL CHECK (btrim(activity_id) <> ''),
  occurred_at               timestamptz NOT NULL,
  activity_type             text        NOT NULL CHECK (activity_type ~ '^[a-z0-9_.]+$'),
  organization_external_id  text,
  actor_type                text,
  actor_external_id         text,
  actor_email               text        CHECK (actor_email IS NULL OR actor_email = lower(actor_email)),
  principal_id              uuid,
  -- ID-valued references only ({"claude_chat_id": "claude_chat_…"}); never text content.
  refs                      jsonb       NOT NULL DEFAULT '{}' CHECK (jsonb_typeof(refs) = 'object'),
  -- Names of fields the allowlist dropped, for review. Never their values.
  dropped_fields            text[]      NOT NULL DEFAULT '{}',
  created_at                timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (org_id, id),
  UNIQUE (org_id, connector_id, activity_id),
  FOREIGN KEY (org_id, connector_id) REFERENCES public.connector (org_id, id) ON DELETE CASCADE,
  FOREIGN KEY (org_id, raw_id)       REFERENCES public.raw_manifest (org_id, id),
  FOREIGN KEY (org_id, principal_id) REFERENCES public.principal (org_id, id)
);
CREATE INDEX compliance_activity_time_idx ON public.compliance_activity (org_id, connector_id, occurred_at DESC);
CREATE INDEX compliance_activity_type_idx ON public.compliance_activity (org_id, activity_type, occurred_at DESC);
CREATE TRIGGER compliance_activity_no_update BEFORE UPDATE ON public.compliance_activity
  FOR EACH ROW EXECUTE FUNCTION public.reject_mutation();

-- Values of refs must be IDs (strings or arrays of strings without spaces).
CREATE OR REPLACE FUNCTION public.refs_are_ids(p jsonb)
RETURNS boolean
LANGUAGE sql IMMUTABLE
SET search_path = ''
AS $$
  SELECT coalesce(bool_and(
    CASE jsonb_typeof(v)
      WHEN 'string' THEN (v #>> '{}') ~ '^[A-Za-z0-9][A-Za-z0-9_\-:.]{0,199}$'
      WHEN 'array'  THEN NOT EXISTS (SELECT 1 FROM jsonb_array_elements(v) e
                                     WHERE jsonb_typeof(e) <> 'string' OR (e #>> '{}') !~ '^[A-Za-z0-9][A-Za-z0-9_\-:.]{0,199}$')
      ELSE false END
    AND k ~ '^[a-z][a-z0-9_]*_(id|ids|uuid|uuids)$'), true)
  FROM jsonb_each(p) AS x(k, v);
$$;
ALTER TABLE public.compliance_activity ADD CONSTRAINT compliance_activity_refs_ids_check CHECK (public.refs_are_ids(refs));

-- ---------------------------------------------------------------------------
-- 4. Access: members read, nobody writes directly
-- ---------------------------------------------------------------------------
ALTER TABLE public.provider_member           ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.provider_group            ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.provider_group_membership ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.compliance_activity       ENABLE ROW LEVEL SECURITY;
CREATE POLICY provider_member_select ON public.provider_member FOR SELECT TO authenticated USING (public.is_org_member(org_id));
CREATE POLICY provider_group_select ON public.provider_group FOR SELECT TO authenticated USING (public.is_org_member(org_id));
CREATE POLICY provider_group_membership_select ON public.provider_group_membership FOR SELECT TO authenticated USING (public.is_org_member(org_id));
-- Activity records show who did what: owners and admins only.
CREATE POLICY compliance_activity_select ON public.compliance_activity FOR SELECT TO authenticated
  USING (public.has_org_role(org_id, ARRAY['owner', 'admin']));
REVOKE ALL ON public.provider_member, public.provider_group, public.provider_group_membership, public.compliance_activity
  FROM anon, authenticated;
GRANT SELECT ON public.provider_member, public.provider_group, public.provider_group_membership, public.compliance_activity
  TO authenticated;
GRANT ALL ON public.provider_member, public.provider_group, public.provider_group_membership, public.compliance_activity
  TO service_role;

-- ---------------------------------------------------------------------------
-- 5. connector_register: the adapters a key must reach depend on its family
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.connector_register(
  p_org_id text, p_provider text, p_family text, p_name text, p_auth_type text,
  p_key_fingerprint text, p_key_sha256 text, p_external_org_id text, p_capabilities jsonb)
RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_id       uuid;
  v_status   text;
  v_account  uuid;
  v_required text[] := CASE WHEN p_family = 'claude_compliance' THEN ARRAY['compliance_activities']
                            ELSE ARRAY['analytics_usage', 'analytics_cost'] END;
BEGIN
  IF NOT public.has_org_role(p_org_id, ARRAY['owner', 'admin']) THEN
    RAISE EXCEPTION 'only an owner or admin of this organization can connect providers' USING ERRCODE = '42501';
  END IF;
  -- connected: every required adapter works; limited: some do; error: none.
  v_status := CASE
    WHEN EXISTS (SELECT 1 FROM jsonb_array_elements(coalesce(p_capabilities, '[]')) c
                 WHERE c ->> 'adapter' = ANY (v_required) AND c ->> 'status' = 'ok')
      THEN CASE WHEN EXISTS (SELECT 1 FROM jsonb_array_elements(coalesce(p_capabilities, '[]')) c
                             WHERE c ->> 'adapter' = ANY (v_required) AND c ->> 'status' <> 'ok')
                  OR (p_family = 'claude_compliance' AND EXISTS (
                        SELECT 1 FROM jsonb_array_elements(coalesce(p_capabilities, '[]')) c
                        WHERE c ->> 'adapter' = 'directory_groups' AND c ->> 'status' <> 'ok'))
                THEN 'limited' ELSE 'connected' END
    ELSE 'error' END;

  PERFORM pg_advisory_xact_lock(hashtextextended('connector_register:' || p_org_id || ':' || p_key_sha256, 0));
  SELECT id INTO v_id FROM public.connector
  WHERE org_id = p_org_id AND provider = p_provider AND key_sha256 = p_key_sha256;

  IF v_id IS NULL THEN
    IF p_external_org_id IS NOT NULL THEN
      SELECT id INTO v_account FROM public.provider_account
      WHERE org_id = p_org_id AND provider = p_provider AND external_account_id = p_external_org_id;
    END IF;
    IF v_account IS NULL THEN
      INSERT INTO public.provider_account (org_id, party_id, provider, external_account_id)
      VALUES (p_org_id, public.pilot_party(p_org_id, 'Anthropic', 'provider'), p_provider, p_external_org_id)
      RETURNING id INTO v_account;
    END IF;
    INSERT INTO public.connector (org_id, provider, family, name, auth_type, key_fingerprint, key_sha256,
                                  external_org_id, capabilities, status, last_probe_at, provider_account_id)
    VALUES (p_org_id, p_provider, p_family, coalesce(nullif(btrim(p_name), ''), 'Anthropic'), p_auth_type,
            p_key_fingerprint, p_key_sha256, p_external_org_id, coalesce(p_capabilities, '[]'), v_status, now(),
            v_account)
    RETURNING id INTO v_id;
  ELSE
    UPDATE public.connector
       SET family = p_family, name = coalesce(nullif(btrim(p_name), ''), 'Anthropic'),
           capabilities = coalesce(p_capabilities, '[]'), status = v_status, last_probe_at = now(),
           external_org_id = coalesce(p_external_org_id, external_org_id)
     WHERE org_id = p_org_id AND id = v_id;
    v_account := public.connector_link_account(p_org_id, v_id);
  END IF;

  PERFORM public.append_audit_event(p_org_id, 'connector.probed', 'connector', v_id::text,
    jsonb_build_object('provider', p_provider, 'family', p_family, 'status', v_status,
                       'fingerprint', p_key_fingerprint, 'provider_account_id', v_account));
  RETURN v_id;
END;
$$;

-- ---------------------------------------------------------------------------
-- 6. connector_ingest_directory
-- ---------------------------------------------------------------------------
-- p_batch: { sync_id, manifest {sha256, ...}, source: 'directory' | 'compliance',
--            members[]?, groups[]?, group_members[]?, activities[]?,
--            activity_window {since, until}?, runs[], warnings[] }
-- A section that is absent (null) was not pulled and changes nothing. A section
-- that is present is a COMPLETE listing only if its run says complete: then
-- rows missing from it are marked removed. Activities are only ever added.
CREATE OR REPLACE FUNCTION public.connector_ingest_directory(p_org_id text, p_connector_id uuid, p_batch jsonb)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  m        jsonb := p_batch -> 'manifest';
  v_sync   uuid  := coalesce((p_batch ->> 'sync_id')::uuid, gen_random_uuid());
  v_family text;
  v_source text;
  v_raw    uuid;
  v_vendor uuid;
  v_now    timestamptz := now();
  v_today  date := (now() AT TIME ZONE 'utc')::date;
  r        jsonb;
  v_ident  uuid;
  v_unmatched boolean;
  v_complete boolean;
  n_members_new integer := 0; n_members_updated integer := 0; n_members_removed integer := 0;
  n_groups_new integer := 0; n_groups_removed integer := 0;
  n_memberships_new integer := 0; n_memberships_ended integer := 0;
  n_activities_new integer := 0; n_activities_seen integer := 0;
  n_unmatched integer := 0;
  n_tmp integer;
  v_summary jsonb;
BEGIN
  IF NOT public.has_org_role(p_org_id, ARRAY['owner', 'admin']) THEN
    RAISE EXCEPTION 'only an owner or admin of this organization can sync providers' USING ERRCODE = '42501';
  END IF;
  SELECT family INTO v_family FROM public.connector WHERE org_id = p_org_id AND id = p_connector_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'connector not found in this organization' USING ERRCODE = '23503';
  END IF;
  IF m IS NULL OR coalesce(m ->> 'sha256', '') !~ '^[0-9a-f]{64}$' THEN
    RAISE EXCEPTION 'batch needs a manifest with sha256' USING ERRCODE = '22023';
  END IF;
  -- Members come from the analytics key; groups and activities from the compliance key.
  IF v_family = 'claude_compliance' AND p_batch ? 'members' AND p_batch -> 'members' <> 'null' THEN
    RAISE EXCEPTION 'members are read with the analytics key, not the compliance key' USING ERRCODE = '22023';
  END IF;
  IF v_family <> 'claude_compliance' AND (coalesce(p_batch -> 'groups', 'null') <> 'null'
      OR coalesce(p_batch -> 'group_members', 'null') <> 'null' OR coalesce(p_batch -> 'activities', 'null') <> 'null') THEN
    RAISE EXCEPTION 'groups and activities are read with the compliance key' USING ERRCODE = '22023';
  END IF;
  v_source := CASE WHEN v_family = 'claude_compliance' THEN 'anthropic_compliance_api' ELSE 'anthropic_directory_api' END;

  -- Evidence: the filtered payload. The same payload twice is one manifest.
  SELECT id INTO v_raw FROM public.raw_manifest WHERE org_id = p_org_id AND sha256 = m ->> 'sha256' AND status = 'loaded';
  IF v_raw IS NULL THEN
    INSERT INTO public.raw_manifest (org_id, source_kind, schema_version, file_name, media_type, storage_path,
                                     sha256, byte_size, row_count, period_start, period_end, status, warnings)
    VALUES (p_org_id, v_source, coalesce(m ->> 'schema_version', 'anthropic.directory.v1'),
            coalesce(m ->> 'file_name', 'Anthropic directory sync'), 'application/json', nullif(m ->> 'storage_path', ''),
            m ->> 'sha256', (m ->> 'byte_size')::bigint, (m ->> 'row_count')::integer,
            coalesce((m ->> 'period_start')::date, v_today), coalesce((m ->> 'period_end')::date, v_today), 'loaded',
            coalesce(p_batch -> 'warnings', '[]'))
    RETURNING id INTO v_raw;
  END IF;

  FOR r IN SELECT value FROM jsonb_array_elements(coalesce(p_batch -> 'runs', '[]')) LOOP
    INSERT INTO public.sync_run (org_id, sync_id, connector_id, adapter, window_start, window_end, status,
                                 pages, rows_read, error, raw_id)
    VALUES (p_org_id, v_sync, p_connector_id, r ->> 'adapter',
            coalesce((r ->> 'window_start')::date, v_today), coalesce((r ->> 'window_end')::date, v_today),
            r ->> 'status', coalesce((r ->> 'pages')::integer, 0), coalesce((r ->> 'rows_read')::integer, 0),
            r -> 'error', v_raw);
  END LOOP;

  v_vendor := public.pilot_party(p_org_id, 'Anthropic', 'provider');

  -- ---- members ------------------------------------------------------------
  IF coalesce(p_batch -> 'members', 'null') <> 'null' THEN
    FOR r IN SELECT value FROM jsonb_array_elements(p_batch -> 'members') LOOP
      SELECT x.principal_id, x.unmatched_user INTO v_ident, v_unmatched
      FROM public.resolve_principal(p_org_id, v_vendor, 'user', r ->> 'email', r ->> 'external_user_id') x;
      n_unmatched := n_unmatched + CASE WHEN v_unmatched THEN 1 ELSE 0 END;
      INSERT INTO public.provider_member AS pm (org_id, connector_id, external_user_id, email, name, role, added_at,
                                                principal_id, first_seen_at, last_seen_at, raw_id)
      VALUES (p_org_id, p_connector_id, r ->> 'external_user_id', nullif(lower(r ->> 'email'), ''), r ->> 'name', r ->> 'role',
              (r ->> 'added_at')::timestamptz, v_ident, v_now, v_now, v_raw)
      ON CONFLICT (org_id, connector_id, external_user_id) DO UPDATE
        SET email = excluded.email, name = excluded.name, role = excluded.role, added_at = excluded.added_at,
            principal_id = excluded.principal_id, last_seen_at = v_now, removed_at = NULL, raw_id = excluded.raw_id;
      IF (SELECT first_seen_at = v_now FROM public.provider_member
          WHERE org_id = p_org_id AND connector_id = p_connector_id AND external_user_id = r ->> 'external_user_id') THEN
        n_members_new := n_members_new + 1;
      ELSE
        n_members_updated := n_members_updated + 1;
      END IF;
    END LOOP;
    SELECT coalesce(bool_and((x ->> 'complete')::boolean), false) INTO v_complete
    FROM jsonb_array_elements(coalesce(p_batch -> 'runs', '[]')) x WHERE x ->> 'adapter' = 'directory_members';
    IF v_complete THEN
      UPDATE public.provider_member SET removed_at = v_now
      WHERE org_id = p_org_id AND connector_id = p_connector_id AND removed_at IS NULL AND last_seen_at < v_now;
      GET DIAGNOSTICS n_members_removed = ROW_COUNT;
    END IF;
  END IF;

  -- ---- groups -------------------------------------------------------------
  IF coalesce(p_batch -> 'groups', 'null') <> 'null' THEN
    FOR r IN SELECT value FROM jsonb_array_elements(p_batch -> 'groups') LOOP
      INSERT INTO public.provider_group (org_id, connector_id, external_group_id, name, source_type, role_ids,
                                         provider_created_at, provider_updated_at, first_seen_at, last_seen_at, raw_id)
      VALUES (p_org_id, p_connector_id, r ->> 'external_group_id', r ->> 'name', nullif(r ->> 'source_type', ''),
              coalesce(ARRAY(SELECT jsonb_array_elements_text(coalesce(r -> 'role_ids', '[]'))), '{}'),
              (r ->> 'created_at')::timestamptz, (r ->> 'updated_at')::timestamptz, v_now, v_now, v_raw)
      ON CONFLICT (org_id, connector_id, external_group_id) DO UPDATE
        SET name = excluded.name, source_type = excluded.source_type, role_ids = excluded.role_ids,
            provider_created_at = excluded.provider_created_at, provider_updated_at = excluded.provider_updated_at,
            last_seen_at = v_now, removed_at = NULL, raw_id = excluded.raw_id;
      IF (SELECT first_seen_at = v_now FROM public.provider_group
          WHERE org_id = p_org_id AND connector_id = p_connector_id AND external_group_id = r ->> 'external_group_id') THEN
        n_groups_new := n_groups_new + 1;
      END IF;
    END LOOP;
    SELECT coalesce(bool_and((x ->> 'complete')::boolean), false) INTO v_complete
    FROM jsonb_array_elements(coalesce(p_batch -> 'runs', '[]')) x WHERE x ->> 'adapter' = 'directory_groups';
    IF v_complete THEN
      UPDATE public.provider_group SET removed_at = v_now
      WHERE org_id = p_org_id AND connector_id = p_connector_id AND removed_at IS NULL AND last_seen_at < v_now;
      GET DIAGNOSTICS n_groups_removed = ROW_COUNT;
    END IF;
  END IF;

  -- ---- group members --------------------------------------------------------
  IF coalesce(p_batch -> 'group_members', 'null') <> 'null' THEN
    FOR r IN SELECT value FROM jsonb_array_elements(p_batch -> 'group_members') LOOP
      IF NOT EXISTS (SELECT 1 FROM public.provider_group WHERE org_id = p_org_id AND connector_id = p_connector_id
                     AND external_group_id = r ->> 'external_group_id') THEN
        RAISE EXCEPTION 'group member of unknown group %', r ->> 'external_group_id' USING ERRCODE = '22023';
      END IF;
      SELECT x.principal_id INTO v_ident
      FROM public.resolve_principal(p_org_id, v_vendor, 'user', r ->> 'email', r ->> 'external_user_id') x;
      UPDATE public.provider_group_membership
         SET last_seen_at = v_now, email = coalesce(nullif(lower(r ->> 'email'), ''), email),
             principal_id = coalesce(v_ident, principal_id)
       WHERE org_id = p_org_id AND connector_id = p_connector_id AND valid_to IS NULL
         AND external_group_id = r ->> 'external_group_id' AND external_user_id = r ->> 'external_user_id';
      GET DIAGNOSTICS n_tmp = ROW_COUNT;
      IF n_tmp = 0 THEN
        INSERT INTO public.provider_group_membership (org_id, connector_id, external_group_id, external_user_id, email,
                                                      principal_id, valid_from, last_seen_at, raw_id)
        VALUES (p_org_id, p_connector_id, r ->> 'external_group_id', r ->> 'external_user_id',
                nullif(lower(r ->> 'email'), ''), v_ident,
                -- A first observation may use the API's added date; a re-join starts now.
                CASE WHEN EXISTS (SELECT 1 FROM public.provider_group_membership
                                  WHERE org_id = p_org_id AND connector_id = p_connector_id
                                    AND external_group_id = r ->> 'external_group_id' AND external_user_id = r ->> 'external_user_id')
                     THEN v_now
                     ELSE least(v_now, coalesce((r ->> 'added_at')::timestamptz, v_now)) END,
                v_now, v_raw);
        n_memberships_new := n_memberships_new + 1;
      END IF;
    END LOOP;
    SELECT coalesce(bool_and((x ->> 'complete')::boolean), false) INTO v_complete
    FROM jsonb_array_elements(coalesce(p_batch -> 'runs', '[]')) x WHERE x ->> 'adapter' = 'directory_group_members';
    IF v_complete THEN
      UPDATE public.provider_group_membership SET valid_to = v_now
      WHERE org_id = p_org_id AND connector_id = p_connector_id AND valid_to IS NULL AND last_seen_at < v_now;
      GET DIAGNOSTICS n_memberships_ended = ROW_COUNT;
    END IF;
  END IF;

  -- ---- activities (append-only, deduplicated by activity ID) ----------------
  IF coalesce(p_batch -> 'activities', 'null') <> 'null' THEN
    FOR r IN SELECT value FROM jsonb_array_elements(p_batch -> 'activities') LOOP
      n_activities_seen := n_activities_seen + 1;
      v_ident := NULL;
      IF r ->> 'actor_type' = 'user_actor' AND coalesce(r ->> 'actor_email', '') <> '' THEN
        SELECT x.principal_id, x.unmatched_user INTO v_ident, v_unmatched
        FROM public.resolve_principal(p_org_id, v_vendor, 'user', r ->> 'actor_email', r ->> 'actor_external_id') x;
        n_unmatched := n_unmatched + CASE WHEN v_unmatched THEN 1 ELSE 0 END;
      END IF;
      INSERT INTO public.compliance_activity (org_id, connector_id, raw_id, activity_id, occurred_at, activity_type,
                                              organization_external_id, actor_type, actor_external_id, actor_email,
                                              principal_id, refs, dropped_fields)
      VALUES (p_org_id, p_connector_id, v_raw, r ->> 'activity_id', (r ->> 'occurred_at')::timestamptz, r ->> 'activity_type',
              nullif(r ->> 'organization_external_id', ''), nullif(r ->> 'actor_type', ''),
              nullif(r ->> 'actor_external_id', ''), nullif(lower(r ->> 'actor_email'), ''), v_ident,
              coalesce(r -> 'refs', '{}'),
              coalesce(ARRAY(SELECT jsonb_array_elements_text(coalesce(r -> 'dropped_fields', '[]'))), '{}'))
      ON CONFLICT (org_id, connector_id, activity_id) DO NOTHING;
      GET DIAGNOSTICS n_tmp = ROW_COUNT;
      n_activities_new := n_activities_new + n_tmp;
    END LOOP;
  END IF;

  UPDATE public.connector
     SET last_sync_at = v_now,
         status = CASE WHEN EXISTS (SELECT 1 FROM jsonb_array_elements(coalesce(p_batch -> 'runs', '[]')) x
                                    WHERE x ->> 'status' = 'failed') THEN 'limited' ELSE status END
   WHERE org_id = p_org_id AND id = p_connector_id;

  v_summary := jsonb_build_object(
    'members_new', n_members_new, 'members_updated', n_members_updated, 'members_removed', n_members_removed,
    'groups_new', n_groups_new, 'groups_removed', n_groups_removed,
    'memberships_new', n_memberships_new, 'memberships_ended', n_memberships_ended,
    'activities_new', n_activities_new, 'activities_already_loaded', n_activities_seen - n_activities_new,
    'new_unmatched_identities', n_unmatched);
  UPDATE public.raw_manifest SET summary = v_summary WHERE org_id = p_org_id AND id = v_raw;
  PERFORM public.append_audit_event(p_org_id, 'connector.directory_synced', 'connector', p_connector_id::text,
    jsonb_build_object('sync_id', v_sync, 'raw_id', v_raw, 'source', v_source,
                       'activity_window', p_batch -> 'activity_window') || v_summary);
  RETURN jsonb_build_object('status', 'loaded', 'sync_id', v_sync, 'raw_id', v_raw) || v_summary;
END;
$$;
REVOKE ALL ON FUNCTION public.connector_ingest_directory(text, uuid, jsonb) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.connector_ingest_directory(text, uuid, jsonb) TO authenticated;
