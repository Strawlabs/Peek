-- One Claude Enterprise connection per workspace.
--
-- A Claude Enterprise analytics key has no documented way to say which
-- organization it belongs to, so a replacement key looked like a new
-- organization: Peek opened a second connection and provider account, pulled
-- the whole period, and then failed on the unique (org_id, source_kind,
-- dedupe_key, revision) of consumption with a raw database error. Usage rows
-- are keyed by day, model and product, so a second Enterprise organization in
-- the same workspace collides the same way.
--
-- connector_register now refuses before anything is created or pulled, with
-- ERRCODE PK409 and the existing connection in DETAIL, so the app can offer to
-- replace that connection's key. Keys already registered are not affected.
-- The lock covers the whole workspace, so two new keys cannot pass at once.

CREATE OR REPLACE FUNCTION public.connector_register(p_org_id text, p_provider text, p_family text, p_name text, p_auth_type text, p_key_fingerprint text, p_key_sha256 text, p_external_org_id text, p_capabilities jsonb)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_id       uuid;
  v_status   text;
  v_account  uuid;
  v_other    public.connector;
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

  PERFORM pg_advisory_xact_lock(hashtextextended('connector_register:' || p_org_id || ':' || p_provider, 0));
  SELECT id INTO v_id FROM public.connector
  WHERE org_id = p_org_id AND provider = p_provider AND key_sha256 = p_key_sha256;

  IF v_id IS NULL THEN
    -- One Claude Enterprise organization per workspace. The most recently used
    -- connection is the one to offer; two keys that both name the same
    -- organization may coexist (they share its provider account).
    IF p_family = 'claude_enterprise' THEN
      SELECT * INTO v_other FROM public.connector k
      WHERE k.org_id = p_org_id AND k.provider = p_provider AND k.family = p_family
        AND (k.external_org_id IS NULL OR p_external_org_id IS NULL OR k.external_org_id <> p_external_org_id)
      ORDER BY k.last_sync_at DESC NULLS LAST, k.created_at DESC, k.id LIMIT 1;
      IF FOUND THEN
        RAISE EXCEPTION 'this workspace already has a Claude Enterprise connection' USING ERRCODE = 'PK409',
          DETAIL = jsonb_build_object('id', v_other.id, 'name', v_other.name, 'fingerprint', v_other.key_fingerprint,
            'different_organization', coalesce(v_other.external_org_id <> p_external_org_id, false))::text;
      END IF;
    END IF;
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
$function$;
