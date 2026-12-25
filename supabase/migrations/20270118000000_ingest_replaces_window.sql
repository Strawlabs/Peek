-- A re-pull replaces what is stored for the days it covers.
--
-- Found on 2026-12-25. Anthropic's 2026-12-22 change lets a recent Enterprise
-- usage or cost row arrive with no product, model or context window, and get
-- one in a later refresh. Peek keys rows by those groups, and connector_ingest
-- superseded a row only when the same key came back with other figures. So
-- $100 reported with no product and later as "chat" was stored as $200, in
-- cost, usage and attribution. The reconciliation checks compare pulls with
-- each other, not with what is stored, so they still said ok.
--
--   connector_ingest       a stored row that a successful pull no longer returns
--                          gets a zero revision (attrs.not_in_latest_pull)
--   connector_ingest       an earlier export that comes back is applied again,
--                          not skipped as already seen
--   seat_usage_basis       a day whose attribution is all retired falls back to
--                          the primary usage, as if it never had any
--
-- Rows already double counted are corrected by the next sync of their days.

INSERT INTO public.dimension_def (key, scope, data_type, enum_values, id_ref_entity, cardinality, pii_class, roles, effective_from, description) VALUES
  ('not_in_latest_pull', 'standard', 'bool', NULL, NULL, 'low', 'none', '{filterable}', '2026-12-25',
   'A later pull of the same day no longer returned this row, so it was brought to zero');
INSERT INTO public.dimension_storage (dimension_key, dimension_version, grain, location) VALUES
  ('not_in_latest_pull', 1, 'usage_fact', 'attrs:not_in_latest_pull'),
  ('not_in_latest_pull', 1, 'cost_fact', 'attrs:not_in_latest_pull'),
  ('not_in_latest_pull', 1, 'actor_attribution', 'attrs:not_in_latest_pull');

-- Does a successful run of this adapter cover the day? Without a
-- data_refreshed_at there is no export for the window, so it covers nothing.
CREATE FUNCTION public.ingest_day_covered(p_runs jsonb, p_adapter text, p_day date) RETURNS boolean
LANGUAGE sql STABLE SET search_path = '' AS $$
  SELECT EXISTS (
    SELECT 1 FROM jsonb_array_elements(coalesce(p_runs, '[]')) r
    WHERE r ->> 'adapter' = p_adapter AND r ->> 'status' = 'ok'
      AND p_day BETWEEN (r ->> 'window_start')::date AND (r ->> 'window_end')::date
      AND (p_day::timestamp AT TIME ZONE 'UTC') < (r ->> 'data_refreshed_at')::timestamptz);
$$;

-- The columns that turn a stored fact into its zero revision. A measure that
-- was never reported stays NULL.
CREATE FUNCTION public.ingest_zero_revision(p_row jsonb, p_raw_id uuid) RETURNS jsonb
LANGUAGE sql VOLATILE SET search_path = '' AS $$
  SELECT coalesce(jsonb_object_agg(k.key, 0), '{}') || jsonb_build_object(
    'id', gen_random_uuid(), 'raw_id', p_raw_id, 'created_at', now(),
    'revision', (p_row ->> 'revision')::integer + 1, 'content_hash', md5('not_in_latest_pull'),
    'attrs', ((p_row -> 'attrs') - 'partial') || '{"not_in_latest_pull": true}')
  FROM jsonb_each(p_row) k
  WHERE k.value <> 'null' AND k.key IN (
    'input_tokens', 'output_tokens', 'cache_read_tokens', 'cache_write_tokens', 'cache_write_5m_tokens',
    'cache_write_1h_tokens', 'web_search_requests', 'requests', 'messages', 'consumed_quantity', 'amount', 'list_amount');
$$;
REVOKE ALL ON FUNCTION public.ingest_day_covered(jsonb, text, date), public.ingest_zero_revision(jsonb, uuid)
  FROM PUBLIC, anon, authenticated, service_role;

CREATE OR REPLACE FUNCTION public.connector_ingest(p_org_id text, p_connector_id uuid, p_batch jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  m          jsonb := p_batch -> 'manifest';
  v_sync     uuid  := coalesce((p_batch ->> 'sync_id')::uuid, gen_random_uuid());
  v_raw      uuid;
  v_dup      boolean := false;
  v_vendor   uuid;
  v_account  uuid;
  c          jsonb;
  r          jsonb;
  s          jsonb;
  v_stream   text;
  v_ident    uuid;
  v_unmatched boolean;
  v_scope    uuid;
  v_model    text;
  v_hash     text;
  v_prev_id  uuid;
  v_prev_hash text;
  v_prev_rev integer;
  v_new_id   uuid;
  v_amount   numeric;
  v_list     numeric;
  v_partial  boolean;
  n_new      integer := 0;
  n_unchanged integer := 0;
  n_revised  integer := 0;
  n_cost_new integer := 0;
  n_cost_unchanged integer := 0;
  n_cost_revised integer := 0;
  n_attr_new integer := 0;
  n_attr_unchanged integer := 0;
  n_attr_revised integer := 0;
  n_unmatched integer := 0;
  n_superseded integer := 0;
  n_old_usage integer := 0;
  n_old_cost integer := 0;
  n_checks   integer := 0;
  n_check_mismatch integer := 0;
  n_summaries integer := 0;
  v_summary  jsonb;
  n_summaries_changed integer := 0;
  n_gone     integer := 0;
  v_changed  boolean;
  g_usage    public.consumption%ROWTYPE;
  g_cost     public.cost_fact%ROWTYPE;
  g_attr     public.actor_attribution%ROWTYPE;
BEGIN
  IF NOT public.has_org_role(p_org_id, ARRAY['owner', 'admin']) THEN
    RAISE EXCEPTION 'only an owner or admin of this organization can sync providers' USING ERRCODE = '42501';
  END IF;
  SELECT provider_account_id INTO v_account FROM public.connector WHERE org_id = p_org_id AND id = p_connector_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'connector not found in this organization' USING ERRCODE = '23503';
  END IF;
  IF m IS NULL OR coalesce(m ->> 'sha256', '') !~ '^[0-9a-f]{64}$' THEN
    RAISE EXCEPTION 'batch needs a manifest with sha256' USING ERRCODE = '22023';
  END IF;
  IF jsonb_array_length(coalesce(p_batch -> 'consumption', '[]')) > 0 THEN
    RAISE EXCEPTION 'this batch uses the mapping-version-2 shape ("consumption" with cost); send usage, costs and attribution'
      USING ERRCODE = '22023';
  END IF;

  -- The same export loaded before: keep its evidence row and apply it again.
  -- When it is still what is stored, nothing changes. When a later pull said
  -- something else in between, the figures have gone back, and so do ours.
  SELECT id INTO v_raw FROM public.raw_manifest
  WHERE org_id = p_org_id AND sha256 = m ->> 'sha256' AND status = 'loaded';
  IF v_raw IS NOT NULL THEN
    v_dup := true;
  ELSE
    INSERT INTO public.raw_manifest (org_id, source_kind, schema_version, file_name, media_type, storage_path,
                                     sha256, byte_size, row_count, period_start, period_end, status, warnings)
    VALUES (p_org_id, 'anthropic_analytics_api', coalesce(m ->> 'schema_version', 'anthropic.analytics.v3'),
            coalesce(m ->> 'file_name', 'Anthropic API sync'), 'application/json', nullif(m ->> 'storage_path', ''),
            m ->> 'sha256', (m ->> 'byte_size')::bigint, (m ->> 'row_count')::integer,
            (m ->> 'period_start')::date, (m ->> 'period_end')::date, 'loaded',
            coalesce(p_batch -> 'warnings', '[]'))
    RETURNING id INTO v_raw;
  END IF;

  -- Checks are evidence about this pull, recorded even when the data is unchanged.
  FOR r IN SELECT value FROM jsonb_array_elements(coalesce(p_batch -> 'checks', '[]')) LOOP
    INSERT INTO public.reconciliation_check (org_id, connector_id, sync_id, raw_id, check_kind, window_start, window_end,
                                             status, groups_compared, mismatch_count, mismatches, note)
    VALUES (p_org_id, p_connector_id, v_sync, v_raw, r ->> 'check', (r ->> 'window_start')::date, (r ->> 'window_end')::date,
            r ->> 'status', coalesce((r ->> 'groups_compared')::integer, 0), coalesce((r ->> 'mismatch_count')::integer, 0),
            coalesce(r -> 'mismatches', '[]'), nullif(r ->> 'note', ''));
    n_checks := n_checks + 1;
    IF r ->> 'status' = 'mismatch' THEN
      n_check_mismatch := n_check_mismatch + 1;
    END IF;
  END LOOP;

  UPDATE public.connector
     SET last_sync_at = now(),
         family = coalesce(p_batch ->> 'family', family),
         complete_through = greatest(complete_through, (p_batch ->> 'complete_through')::timestamptz),
         status = CASE WHEN EXISTS (SELECT 1 FROM jsonb_array_elements(coalesce(p_batch -> 'runs', '[]')) x
                                    WHERE x ->> 'status' = 'failed') THEN 'limited' ELSE 'connected' END
   WHERE org_id = p_org_id AND id = p_connector_id;

  v_vendor := public.pilot_party(p_org_id, 'Anthropic', 'provider');
  PERFORM public.pilot_party(p_org_id, 'Anthropic', 'publisher');

  -- ---- usage: primary pull, then Enterprise activity ------------------------
  FOR c, v_stream IN
    SELECT value, 'anthropic_analytics_api' FROM jsonb_array_elements(coalesce(p_batch -> 'usage', '[]'))
    UNION ALL
    SELECT value, 'anthropic_enterprise_activity' FROM jsonb_array_elements(coalesce(p_batch -> 'activity', '[]'))
  LOOP
    IF c ? 'reported_cost' AND c ->> 'reported_cost' IS NOT NULL THEN
      RAISE EXCEPTION 'usage row % carries cost; cost belongs in costs[]', c ->> 'dedupe_key' USING ERRCODE = '22023';
    END IF;
    SELECT x.principal_id, x.unmatched_user INTO v_ident, v_unmatched
    FROM public.resolve_principal(p_org_id, v_vendor, c ->> 'actor_kind', c ->> 'actor_email', c ->> 'actor_subject') x;
    IF v_unmatched THEN
      n_unmatched := n_unmatched + 1;
    END IF;
    v_scope := public.resolve_workspace_scope(p_org_id, v_account,
                 CASE WHEN v_stream = 'anthropic_analytics_api' THEN c -> 'attrs' ->> 'workspace_id' END);
    v_model := nullif(btrim(coalesce(c ->> 'model', '')), '');
    IF v_model IS NOT NULL THEN
      INSERT INTO public.provider_model (provider, provider_model_id) VALUES ('anthropic', v_model) ON CONFLICT DO NOTHING;
    END IF;

    v_hash := md5((c - 'dedupe_key')::text);
    v_prev_id := NULL; v_prev_hash := NULL; v_prev_rev := NULL;
    SELECT id, content_hash, revision INTO v_prev_id, v_prev_hash, v_prev_rev
    FROM public.consumption
    WHERE org_id = p_org_id AND source_kind = v_stream AND dedupe_key = c ->> 'dedupe_key' AND superseded_by IS NULL
      AND provider_account_id = v_account
    ORDER BY revision DESC LIMIT 1;

    IF v_prev_id IS NOT NULL AND v_prev_hash = v_hash THEN
      n_unchanged := n_unchanged + 1;
      CONTINUE;
    END IF;
    INSERT INTO public.consumption (
      org_id, usage_date, source_kind, raw_id, vendor_party_id, publisher_party_id, tool, product, model,
      identity_id, actor_subject, input_tokens, output_tokens, cache_read_tokens, cache_write_tokens,
      cache_write_5m_tokens, cache_write_1h_tokens, web_search_requests, service_tier,
      requests, messages, consumed_quantity, consumed_unit, attrs,
      provider, provider_account_id, scope_id, mapping_version, dedupe_key, content_hash, revision)
    VALUES (
      p_org_id, (c ->> 'usage_date')::date, v_stream, v_raw, v_vendor, v_vendor, c ->> 'tool',
      nullif(c ->> 'product', ''), v_model, v_ident,
      nullif(btrim(coalesce(nullif(c ->> 'actor_email', ''), c ->> 'actor_subject', '')), ''),
      (c ->> 'input_tokens')::bigint, (c ->> 'output_tokens')::bigint, (c ->> 'cache_read_tokens')::bigint,
      (c ->> 'cache_write_tokens')::bigint, (c ->> 'cache_write_5m_tokens')::bigint,
      (c ->> 'cache_write_1h_tokens')::bigint, (c ->> 'web_search_requests')::bigint, nullif(c ->> 'service_tier', ''),
      (c ->> 'requests')::bigint, (c ->> 'messages')::bigint,
      (c ->> 'consumed_quantity')::numeric, nullif(c ->> 'consumed_unit', ''),
      coalesce(c -> 'attrs', '{}') || jsonb_build_object('connector_id', p_connector_id),
      'anthropic', v_account, v_scope, coalesce((c ->> 'mapping_version')::integer, 1),
      c ->> 'dedupe_key', v_hash, coalesce(v_prev_rev, 0) + 1)
    RETURNING id INTO v_new_id;
    IF v_prev_id IS NOT NULL THEN
      UPDATE public.consumption SET superseded_by = v_new_id WHERE org_id = p_org_id AND id = v_prev_id;
      n_revised := n_revised + 1;
    ELSE
      n_new := n_new + 1;
    END IF;
  END LOOP;

  -- ---- cost: primary pull, one row per cost component ---------------------
  FOR c IN SELECT value FROM jsonb_array_elements(coalesce(p_batch -> 'costs', '[]')) LOOP
    IF coalesce(c ->> 'cost_type', '') = '' THEN
      RAISE EXCEPTION 'cost row % has no cost_type', c ->> 'dedupe_key' USING ERRCODE = '22023';
    END IF;
    IF coalesce(c ->> 'currency', '') = '' THEN
      RAISE EXCEPTION 'cost row % has no currency', c ->> 'dedupe_key' USING ERRCODE = '22023';
    END IF;
    SELECT x.principal_id INTO v_ident
    FROM public.resolve_principal(p_org_id, v_vendor, CASE WHEN c ->> 'api_key_id' IS NOT NULL THEN 'api_key' END,
                                  NULL, c ->> 'api_key_id') x;
    v_scope := public.resolve_workspace_scope(p_org_id, v_account, c ->> 'workspace_id');
    v_model := nullif(btrim(coalesce(c ->> 'model', '')), '');
    IF v_model IS NOT NULL THEN
      INSERT INTO public.provider_model (provider, provider_model_id) VALUES ('anthropic', v_model) ON CONFLICT DO NOTHING;
    END IF;
    v_amount := (c ->> 'amount')::numeric;
    v_list := (c ->> 'list_amount')::numeric;
    v_partial := coalesce((c ->> 'partial')::boolean, false);
    v_hash := public.cost_fact_hash(v_amount, v_list, c ->> 'currency', nullif(c ->> 'service_tier', ''),
                                    c ->> 'cost_type', v_ident, v_partial);
    v_prev_id := NULL; v_prev_hash := NULL; v_prev_rev := NULL;
    SELECT id, content_hash, revision INTO v_prev_id, v_prev_hash, v_prev_rev
    FROM public.cost_fact
    WHERE org_id = p_org_id AND source_kind = 'anthropic_analytics_api' AND dedupe_key = c ->> 'dedupe_key'
      AND superseded_by IS NULL;
    IF v_prev_id IS NOT NULL AND v_prev_hash = v_hash THEN
      n_cost_unchanged := n_cost_unchanged + 1;
      CONTINUE;
    END IF;
    v_new_id := gen_random_uuid();
    IF v_prev_id IS NOT NULL THEN
      UPDATE public.cost_fact SET superseded_by = v_new_id WHERE org_id = p_org_id AND id = v_prev_id;
      n_cost_revised := n_cost_revised + 1;
    ELSE
      n_cost_new := n_cost_new + 1;
    END IF;
    INSERT INTO public.cost_fact (
      org_id, id, source_kind, raw_id, provider, provider_account_id, cost_date, scope_id, principal_id,
      workspace_external_id, api_key_external_id, provider_model_id, product, service_tier, cost_type, cell_grain,
      amount, list_amount, currency, reported_basis, is_usage, mapping_version, attrs, dedupe_key, content_hash, revision)
    VALUES (
      p_org_id, v_new_id, 'anthropic_analytics_api', v_raw, 'anthropic', v_account, (c ->> 'usage_date')::date, v_scope, v_ident,
      nullif(c ->> 'workspace_id', ''), nullif(c ->> 'api_key_id', ''), v_model, nullif(c ->> 'product', ''),
      nullif(c ->> 'service_tier', ''), c ->> 'cost_type', 'day,workspace_id,api_key_id,model,product,service_tier,cost_type',
      v_amount, v_list, c ->> 'currency', 'contracted', v_amount >= 0, coalesce((c ->> 'mapping_version')::integer, 1),
      jsonb_strip_nulls(jsonb_build_object('connector_id', p_connector_id, 'partial', CASE WHEN v_partial THEN true END)),
      c ->> 'dedupe_key', v_hash, coalesce(v_prev_rev, 0) + 1);
  END LOOP;

  -- ---- older mappings: retire rows a finer-grained re-pull replaces --------
  -- Version 2 rows were keyed by actor, version 3 by tier, so their dedupe keys
  -- never match. Once version 3 rows exist for an account and day, the older
  -- rows of that day are superseded (pointing at one of the new rows), so the
  -- two are never both current.
  WITH days AS (
    SELECT usage_date AS d, min(id::text)::uuid AS new_id FROM public.consumption
    WHERE org_id = p_org_id AND provider_account_id = v_account AND source_kind = 'anthropic_analytics_api'
      AND superseded_by IS NULL AND mapping_version >= 3
      AND usage_date IN (SELECT (x ->> 'usage_date')::date FROM jsonb_array_elements(coalesce(p_batch -> 'usage', '[]')) x)
    GROUP BY usage_date)
  UPDATE public.consumption o SET superseded_by = days.new_id
  FROM days
  WHERE o.org_id = p_org_id AND o.provider_account_id = v_account AND o.source_kind = 'anthropic_analytics_api'
    AND o.usage_date = days.d AND o.superseded_by IS NULL AND o.mapping_version < 3;
  GET DIAGNOSTICS n_old_usage = ROW_COUNT;

  WITH days AS (
    SELECT cost_date AS d, min(id::text)::uuid AS new_id FROM public.cost_fact
    WHERE org_id = p_org_id AND provider_account_id = v_account AND superseded_by IS NULL AND mapping_version >= 3
      AND cost_date IN (SELECT (x ->> 'usage_date')::date FROM jsonb_array_elements(coalesce(p_batch -> 'costs', '[]')) x)
    GROUP BY cost_date)
  UPDATE public.cost_fact o SET superseded_by = days.new_id
  FROM days
  WHERE o.org_id = p_org_id AND o.provider_account_id = v_account
    AND o.cost_date = days.d AND o.superseded_by IS NULL AND o.mapping_version < 3;
  GET DIAGNOSTICS n_old_cost = ROW_COUNT;

  -- ---- attribution: the actor pull (supplementary, never money) ------------
  FOR c IN SELECT value FROM jsonb_array_elements(coalesce(p_batch -> 'attribution', '[]')) LOOP
    SELECT x.principal_id, x.unmatched_user INTO v_ident, v_unmatched
    FROM public.resolve_principal(p_org_id, v_vendor, c ->> 'actor_kind', c ->> 'actor_email', c ->> 'actor_subject') x;
    IF v_unmatched THEN
      n_unmatched := n_unmatched + 1;
    END IF;
    v_hash := md5((c - 'dedupe_key')::text);
    v_prev_id := NULL; v_prev_hash := NULL; v_prev_rev := NULL;
    SELECT id, content_hash, revision INTO v_prev_id, v_prev_hash, v_prev_rev
    FROM public.actor_attribution
    WHERE org_id = p_org_id AND connector_id = p_connector_id AND dedupe_key = c ->> 'dedupe_key' AND superseded_by IS NULL;
    IF v_prev_id IS NOT NULL AND v_prev_hash = v_hash THEN
      n_attr_unchanged := n_attr_unchanged + 1;
      CONTINUE;
    END IF;
    v_new_id := gen_random_uuid();
    IF v_prev_id IS NOT NULL THEN
      UPDATE public.actor_attribution SET superseded_by = v_new_id WHERE org_id = p_org_id AND id = v_prev_id;
      n_attr_revised := n_attr_revised + 1;
    ELSE
      n_attr_new := n_attr_new + 1;
    END IF;
    INSERT INTO public.actor_attribution (
      org_id, id, connector_id, provider_account_id, raw_id, usage_date, principal_id, actor_kind, model, product, tool,
      workspace_external_id, api_key_external_id, input_tokens, output_tokens, cache_read_tokens,
      cache_write_5m_tokens, cache_write_1h_tokens, web_search_requests, requests, amount, list_amount, currency,
      attrs, mapping_version, dedupe_key, content_hash, revision)
    VALUES (
      p_org_id, v_new_id, p_connector_id, v_account, v_raw, (c ->> 'usage_date')::date, v_ident, nullif(c ->> 'actor_kind', ''),
      nullif(c ->> 'model', ''), nullif(c ->> 'product', ''), nullif(c ->> 'tool', ''), nullif(c -> 'attrs' ->> 'workspace_id', ''),
      nullif(c -> 'attrs' ->> 'api_key_id', ''), (c ->> 'input_tokens')::bigint, (c ->> 'output_tokens')::bigint,
      (c ->> 'cache_read_tokens')::bigint, (c ->> 'cache_write_5m_tokens')::bigint, (c ->> 'cache_write_1h_tokens')::bigint,
      (c ->> 'web_search_requests')::bigint, (c ->> 'requests')::bigint,
      (c ->> 'reported_cost')::numeric, (c ->> 'list_cost')::numeric, nullif(c ->> 'reported_currency', ''),
      coalesce(c -> 'attrs', '{}') - 'workspace_id' - 'api_key_id', coalesce((c ->> 'mapping_version')::integer, 1),
      c ->> 'dedupe_key', v_hash, coalesce(v_prev_rev, 0) + 1);
  END LOOP;

  -- ---- rows this pull no longer reports ------------------------------------
  -- A successful pull is the whole truth for the days it covers. Anthropic can
  -- move usage to another group after the fact (since 2026-12-22 a recent row
  -- may come with no product and get one later), so a stored row whose key did
  -- not come back would be counted next to its replacement. It is superseded
  -- by a zero revision of itself: the old figure stays as history, and the
  -- cell keeps a current row, so a re-run of allocation takes it to zero.
  -- Covered = the pull succeeded and the day started before its
  -- data_refreshed_at. A withheld cost pull is 'failed', so it retires nothing.
  -- Enterprise activity is left out: it is keyed by person, not by group.
  FOR g_usage IN
    SELECT o.* FROM public.consumption o
    WHERE o.org_id = p_org_id AND o.provider_account_id = v_account AND o.source_kind = 'anthropic_analytics_api'
      AND o.superseded_by IS NULL AND NOT o.attrs ? 'not_in_latest_pull'
      AND o.usage_date BETWEEN (m ->> 'period_start')::date AND (m ->> 'period_end')::date
      AND public.ingest_day_covered(p_batch -> 'runs', 'analytics_usage', o.usage_date)
      AND NOT EXISTS (SELECT 1 FROM jsonb_array_elements(coalesce(p_batch -> 'usage', '[]')) x WHERE x ->> 'dedupe_key' = o.dedupe_key)
  LOOP
    v_prev_id := g_usage.id;
    g_usage := jsonb_populate_record(g_usage, public.ingest_zero_revision(to_jsonb(g_usage), v_raw));
    INSERT INTO public.consumption VALUES (g_usage.*);
    UPDATE public.consumption SET superseded_by = g_usage.id WHERE org_id = p_org_id AND id = v_prev_id;
    n_gone := n_gone + 1;
  END LOOP;

  FOR g_cost IN
    SELECT o.* FROM public.cost_fact o
    WHERE o.org_id = p_org_id AND o.provider_account_id = v_account AND o.source_kind = 'anthropic_analytics_api'
      AND o.superseded_by IS NULL AND NOT o.attrs ? 'not_in_latest_pull'
      AND o.cost_date BETWEEN (m ->> 'period_start')::date AND (m ->> 'period_end')::date
      AND public.ingest_day_covered(p_batch -> 'runs', 'analytics_cost', o.cost_date)
      AND NOT EXISTS (SELECT 1 FROM jsonb_array_elements(coalesce(p_batch -> 'costs', '[]')) x WHERE x ->> 'dedupe_key' = o.dedupe_key)
  LOOP
    v_prev_id := g_cost.id;
    g_cost := jsonb_populate_record(g_cost, public.ingest_zero_revision(to_jsonb(g_cost), v_raw));
    UPDATE public.cost_fact SET superseded_by = g_cost.id WHERE org_id = p_org_id AND id = v_prev_id;
    -- cell_key is generated, so the columns are named.
    INSERT INTO public.cost_fact (
      org_id, id, source_kind, raw_id, provider, provider_account_id, cost_date, scope_id, principal_id,
      workspace_external_id, api_key_external_id, provider_model_id, product, service_tier, cost_type, cell_grain,
      amount, list_amount, currency, reported_basis, is_usage, evidence_class, mapping_version, attrs,
      dedupe_key, content_hash, revision)
    VALUES (
      g_cost.org_id, g_cost.id, g_cost.source_kind, g_cost.raw_id, g_cost.provider, g_cost.provider_account_id,
      g_cost.cost_date, g_cost.scope_id, g_cost.principal_id, g_cost.workspace_external_id, g_cost.api_key_external_id,
      g_cost.provider_model_id, g_cost.product, g_cost.service_tier, g_cost.cost_type, g_cost.cell_grain,
      g_cost.amount, g_cost.list_amount, g_cost.currency, g_cost.reported_basis, g_cost.is_usage, g_cost.evidence_class,
      g_cost.mapping_version, g_cost.attrs, g_cost.dedupe_key, g_cost.content_hash, g_cost.revision);
    n_gone := n_gone + 1;
  END LOOP;

  FOR g_attr IN
    SELECT o.* FROM public.actor_attribution o
    WHERE o.org_id = p_org_id AND o.connector_id = p_connector_id
      AND o.superseded_by IS NULL AND NOT o.attrs ? 'not_in_latest_pull'
      -- One row merges both actor pulls, so both must have succeeded.
      AND o.usage_date BETWEEN (m ->> 'period_start')::date AND (m ->> 'period_end')::date
      AND public.ingest_day_covered(p_batch -> 'runs', 'actor_usage', o.usage_date)
      AND public.ingest_day_covered(p_batch -> 'runs', 'actor_cost', o.usage_date)
      AND NOT EXISTS (SELECT 1 FROM jsonb_array_elements(coalesce(p_batch -> 'attribution', '[]')) x WHERE x ->> 'dedupe_key' = o.dedupe_key)
  LOOP
    v_prev_id := g_attr.id;
    g_attr := jsonb_populate_record(g_attr, public.ingest_zero_revision(to_jsonb(g_attr), v_raw));
    UPDATE public.actor_attribution SET superseded_by = g_attr.id WHERE org_id = p_org_id AND id = v_prev_id;
    INSERT INTO public.actor_attribution VALUES (g_attr.*);
    n_gone := n_gone + 1;
  END LOOP;

  -- ---- source precedence: Enterprise activity supersedes the spend export ---
  -- The primary pull has no actor, so a person's Claude Team spend-export row
  -- is superseded by that person's Enterprise activity row for the same day.
  WITH matched AS (
    SELECT DISTINCT ON (f.id) f.id AS file_id, a.id AS api_id
    FROM public.consumption f
    JOIN public.consumption a
      ON a.org_id = f.org_id AND a.source_kind = 'anthropic_enterprise_activity' AND a.superseded_by IS NULL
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
    IF FOUND THEN
      n_summaries_changed := n_summaries_changed + 1;
    END IF;
    n_summaries := n_summaries + 1;
  END LOOP;

  v_changed := NOT v_dup OR n_new + n_revised + n_cost_new + n_cost_revised + n_attr_new + n_attr_revised
                            + n_old_usage + n_old_cost + n_gone + n_superseded + n_summaries_changed > 0;
  FOR r IN SELECT value FROM jsonb_array_elements(coalesce(p_batch -> 'runs', '[]')) LOOP
    INSERT INTO public.sync_run (org_id, sync_id, connector_id, adapter, window_start, window_end, status,
                                 pages, rows_read, data_refreshed_at, error, raw_id)
    VALUES (p_org_id, v_sync, p_connector_id, r ->> 'adapter', (r ->> 'window_start')::date, (r ->> 'window_end')::date,
            CASE WHEN NOT v_changed AND r ->> 'status' = 'ok' THEN 'unchanged' ELSE r ->> 'status' END,
            coalesce((r ->> 'pages')::integer, 0), coalesce((r ->> 'rows_read')::integer, 0),
            (r ->> 'data_refreshed_at')::timestamptz, r -> 'error', v_raw);
  END LOOP;

  IF NOT v_changed THEN
    PERFORM public.append_audit_event(p_org_id, 'connector.synced', 'connector', p_connector_id::text,
      jsonb_build_object('sync_id', v_sync, 'raw_id', v_raw, 'unchanged', true,
                         'checks', n_checks, 'checks_mismatched', n_check_mismatch));
    RETURN jsonb_build_object('status', 'unchanged', 'sync_id', v_sync, 'raw_id', v_raw,
                              'checks', n_checks, 'checks_mismatched', n_check_mismatch);
  END IF;

  v_summary := jsonb_build_object(
    'consumption_new', n_new, 'consumption_unchanged', n_unchanged, 'consumption_revised', n_revised,
    'cost_new', n_cost_new, 'cost_unchanged', n_cost_unchanged, 'cost_revised', n_cost_revised,
    'attribution_new', n_attr_new, 'attribution_unchanged', n_attr_unchanged, 'attribution_revised', n_attr_revised,
    'older_mapping_superseded', n_old_usage + n_old_cost,
    'checks', n_checks, 'checks_mismatched', n_check_mismatch,
    'export_rows_superseded', n_superseded, 'new_unmatched_identities', n_unmatched, 'summary_days', n_summaries)
    || CASE WHEN n_gone > 0 THEN jsonb_build_object('no_longer_reported', n_gone) ELSE '{}' END;
  UPDATE public.raw_manifest SET summary = v_summary WHERE org_id = p_org_id AND id = v_raw;
  PERFORM public.append_audit_event(p_org_id, 'connector.synced', 'connector', p_connector_id::text,
    jsonb_build_object('sync_id', v_sync, 'raw_id', v_raw, 'period_start', m ->> 'period_start',
                       'period_end', m ->> 'period_end') || v_summary);

  RETURN jsonb_build_object('status', 'loaded', 'sync_id', v_sync, 'raw_id', v_raw) || v_summary;
END;
$function$;

CREATE OR REPLACE FUNCTION public.seat_usage_basis(p_org_id text, p_tool text, p_vendor uuid, p_from date, p_to date)
 RETURNS TABLE(principal_id uuid, unit text, qty numeric)
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  SELECT co.identity_id, co.consumed_unit, co.consumed_quantity
  FROM public.consumption co
  WHERE co.org_id = p_org_id AND co.superseded_by IS NULL
    AND co.tool = p_tool AND co.vendor_party_id = p_vendor
    AND co.usage_date BETWEEN p_from AND p_to
    AND co.consumed_quantity > 0
    AND NOT (co.source_kind = 'anthropic_analytics_api' AND co.mapping_version >= 3
             AND EXISTS (SELECT 1 FROM public.actor_attribution aa
                         WHERE aa.org_id = co.org_id AND aa.provider_account_id = co.provider_account_id
                           AND aa.usage_date = co.usage_date AND aa.superseded_by IS NULL
                           AND NOT aa.attrs ? 'not_in_latest_pull'))
  UNION ALL
  SELECT aa.principal_id, 'tokens', (aa.input_tokens + aa.output_tokens)::numeric
  FROM public.actor_attribution aa
  JOIN public.connector cn ON cn.org_id = aa.org_id AND cn.id = aa.connector_id
  JOIN public.party pv ON pv.org_id = aa.org_id AND pv.id = p_vendor AND lower(pv.name) = cn.provider
  WHERE aa.org_id = p_org_id AND aa.superseded_by IS NULL
    AND aa.tool = p_tool
    AND aa.usage_date BETWEEN p_from AND p_to
    AND aa.input_tokens + aa.output_tokens > 0;
$function$;
