-- Migration: Phase 1 W1, PR 1.5a. Normaliser v3: pricing-complete financial
-- cells, a supplementary actor pull, and reconciliation checks.
--
-- Decision (2026-12-06): for Phase 1, financial accuracy and correct pricing
-- take priority over per-user visibility. The analytics API allows 5 group_by
-- dimensions, not counting cost_type and token_type (API reference, checked
-- 2026-12-06), so the PRIMARY pull groups by
--   model, product, workspace_id, api_key_id, service_tier  (+ cost_type for cost)
-- and batch and priority usage never share a cost cell. Actor-level data comes
-- from a SEPARATE pull grouped by actor, model, product, workspace_id,
-- api_key_id. It is supplementary attribution data, not a financial source,
-- until reconciliation and overlap are validated on a real organization.
--
-- Two assumptions are checked on every sync instead of trusted:
--   cost_type_vs_combined  the cost_type components add up, exactly, to the
--                          combined cost of each primary group (undocumented).
--                          If not, that window's cost is not loaded.
--   actor_vs_primary       the actor pull adds up to the primary pull on the
--                          dimensions they share. Recorded; never blocks.
-- Results land in reconciliation_check, with example mismatches as evidence.
--
-- Adds:
--   consumption.service_tier
--   actor_attribution    actor-level usage and cost (supplementary)
--   reconciliation_check one row per check per window per sync
--   registry rows for mapping version 3
--   connector_ingest v3  (batch: usage, costs, attribution, activity, summaries, checks)

-- ---------------------------------------------------------------------------
-- 1. Usage carries its pricing tier
-- ---------------------------------------------------------------------------
ALTER TABLE public.consumption ADD COLUMN service_tier text CHECK (service_tier IS NULL OR btrim(service_tier) <> '');

DROP VIEW public.usage_fact;
CREATE VIEW public.usage_fact WITH (security_invoker = true) AS
SELECT c.org_id, c.id, c.usage_date, c.source_kind, c.raw_id, c.mapping_version, c.evidence_class,
       c.provider, c.provider_account_id, c.scope_id, c.identity_id AS principal_id,
       c.model AS provider_model_id, pm.model_id, c.tool, c.product, c.service_tier,
       c.input_tokens, c.output_tokens, c.cache_read_tokens,
       c.cache_write_5m_tokens, c.cache_write_1h_tokens, c.cache_write_tokens,
       c.web_search_requests, c.requests, c.messages, c.consumed_quantity, c.consumed_unit,
       c.attrs, c.dedupe_key, c.revision, c.superseded_by, c.created_at
FROM public.consumption c
LEFT JOIN public.provider_model pm ON pm.provider = c.provider AND pm.provider_model_id = c.model;
REVOKE ALL ON public.usage_fact FROM anon, authenticated;
GRANT SELECT ON public.usage_fact TO authenticated, service_role;

-- ---------------------------------------------------------------------------
-- 2. actor_attribution: who used what, from the actor pull. NOT money.
-- ---------------------------------------------------------------------------
-- Never summed into spend and never a reconciliation cell. Its amount is what
-- the actor-grouped cost pull reported, kept to measure overlap with the
-- primary pull (reconciliation_check, actor_vs_primary).
CREATE TABLE public.actor_attribution (
  org_id                text          NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
  id                    uuid          NOT NULL DEFAULT gen_random_uuid(),
  connector_id          uuid          NOT NULL,
  provider_account_id   uuid          NOT NULL,
  raw_id                uuid          NOT NULL,
  usage_date            date          NOT NULL,
  principal_id          uuid,
  actor_kind            text          CHECK (actor_kind IN ('user', 'api_key', 'service_account', 'workload_identity')),
  model                 text,
  product               text,
  -- Peek offering (api, claude_app), derived from product as on usage_fact;
  -- seat-fee assignment reads it (section 7).
  tool                  text,
  workspace_external_id text,
  api_key_external_id   text,
  input_tokens          bigint        CHECK (input_tokens >= 0),
  output_tokens         bigint        CHECK (output_tokens >= 0),
  cache_read_tokens     bigint        CHECK (cache_read_tokens >= 0),
  cache_write_5m_tokens bigint        CHECK (cache_write_5m_tokens >= 0),
  cache_write_1h_tokens bigint        CHECK (cache_write_1h_tokens >= 0),
  web_search_requests   bigint        CHECK (web_search_requests >= 0),
  requests              bigint        CHECK (requests >= 0),
  amount                numeric(20,6),
  list_amount           numeric(20,6),
  currency              char(3)       CHECK (currency ~ '^[A-Z]{3}$'),
  attrs                 jsonb         NOT NULL DEFAULT '{}',
  mapping_version       integer       NOT NULL CHECK (mapping_version >= 1),
  dedupe_key            text          NOT NULL,
  content_hash          text          NOT NULL,
  revision              integer       NOT NULL DEFAULT 1 CHECK (revision >= 1),
  superseded_by         uuid,
  created_at            timestamptz   NOT NULL DEFAULT now(),
  PRIMARY KEY (org_id, id),
  UNIQUE (org_id, connector_id, dedupe_key, revision),
  CHECK (amount IS NULL OR currency IS NOT NULL),
  FOREIGN KEY (org_id, connector_id)        REFERENCES public.connector (org_id, id) ON DELETE CASCADE,
  FOREIGN KEY (org_id, provider_account_id) REFERENCES public.provider_account (org_id, id),
  FOREIGN KEY (org_id, raw_id)              REFERENCES public.raw_manifest (org_id, id),
  FOREIGN KEY (org_id, principal_id)        REFERENCES public.principal (org_id, id),
  FOREIGN KEY (org_id, superseded_by)       REFERENCES public.actor_attribution (org_id, id) DEFERRABLE INITIALLY DEFERRED
);
CREATE UNIQUE INDEX actor_attribution_current_uidx ON public.actor_attribution (org_id, connector_id, dedupe_key)
  WHERE superseded_by IS NULL;
CREATE INDEX actor_attribution_day_idx ON public.actor_attribution (org_id, provider_account_id, usage_date)
  WHERE superseded_by IS NULL;

CREATE OR REPLACE FUNCTION public.supersede_once_guard()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = ''
AS $$
BEGIN
  IF TG_OP = 'DELETE' THEN
    RAISE EXCEPTION '% rows are never deleted; a revision supersedes them', TG_TABLE_NAME USING ERRCODE = '23514';
  END IF;
  IF OLD.superseded_by IS NOT NULL
     OR (to_jsonb(NEW) - 'superseded_by') IS DISTINCT FROM (to_jsonb(OLD) - 'superseded_by') THEN
    RAISE EXCEPTION 'a % row can only be superseded, once', TG_TABLE_NAME USING ERRCODE = '23514';
  END IF;
  RETURN NEW;
END;
$$;
-- Deleting the connector removes its attribution (FK cascade): attribution is
-- derived data, unlike cost facts. Row-level deletes are refused.
CREATE TRIGGER actor_attribution_guard BEFORE UPDATE ON public.actor_attribution
  FOR EACH ROW EXECUTE FUNCTION public.supersede_once_guard();

-- ---------------------------------------------------------------------------
-- 3. reconciliation_check: evidence for the two assumptions, per sync window
-- ---------------------------------------------------------------------------
CREATE TABLE public.reconciliation_check (
  org_id          text        NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
  id              uuid        NOT NULL DEFAULT gen_random_uuid(),
  connector_id    uuid        NOT NULL,
  sync_id         uuid        NOT NULL,
  raw_id          uuid        NOT NULL,
  check_kind      text        NOT NULL CHECK (check_kind IN ('cost_type_vs_combined', 'actor_vs_primary')),
  window_start    date        NOT NULL,
  window_end      date        NOT NULL,
  status          text        NOT NULL CHECK (status IN ('ok', 'mismatch', 'not_run')),
  groups_compared integer     NOT NULL CHECK (groups_compared >= 0),
  mismatch_count  integer     NOT NULL CHECK (mismatch_count >= 0),
  -- Up to 50 examples: {key, measure, expected, actual}.
  mismatches      jsonb       NOT NULL DEFAULT '[]' CHECK (jsonb_typeof(mismatches) = 'array'),
  note            text,
  created_at      timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (org_id, id),
  CHECK (window_end >= window_start),
  CHECK ((status = 'mismatch') = (mismatch_count > 0)),
  FOREIGN KEY (org_id, connector_id) REFERENCES public.connector (org_id, id) ON DELETE CASCADE,
  FOREIGN KEY (org_id, raw_id)       REFERENCES public.raw_manifest (org_id, id)
);
CREATE INDEX reconciliation_check_idx ON public.reconciliation_check (org_id, connector_id, check_kind, window_start);
CREATE TRIGGER reconciliation_check_no_update BEFORE UPDATE ON public.reconciliation_check
  FOR EACH ROW EXECUTE FUNCTION public.reject_mutation();

ALTER TABLE public.actor_attribution    ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.reconciliation_check ENABLE ROW LEVEL SECURITY;
CREATE POLICY actor_attribution_select ON public.actor_attribution FOR SELECT TO authenticated
  USING (public.is_org_member(org_id));
CREATE POLICY reconciliation_check_select ON public.reconciliation_check FOR SELECT TO authenticated
  USING (public.is_org_member(org_id));
REVOKE ALL ON public.actor_attribution, public.reconciliation_check FROM anon, authenticated;
GRANT SELECT ON public.actor_attribution, public.reconciliation_check TO authenticated;
GRANT ALL ON public.actor_attribution, public.reconciliation_check TO service_role;

-- ---------------------------------------------------------------------------
-- 4. Registry: mapping version 3
-- ---------------------------------------------------------------------------
ALTER DOMAIN public.fact_grain DROP CONSTRAINT fact_grain_check;
ALTER DOMAIN public.fact_grain ADD CONSTRAINT fact_grain_check
  CHECK (VALUE IN ('usage_fact', 'cost_fact', 'actor_attribution'));

INSERT INTO public.dimension_storage (dimension_key, dimension_version, grain, location) VALUES
  ('service_tier', 1, 'usage_fact', 'column:service_tier'),
  ('provider_account', 1, 'actor_attribution', 'column:provider_account_id'),
  ('principal', 1, 'actor_attribution', 'column:principal_id'),
  ('provider_model', 1, 'actor_attribution', 'column:model'),
  ('product', 1, 'actor_attribution', 'column:product'),
  ('tool', 1, 'actor_attribution', 'column:tool'),
  ('connector_id', 1, 'actor_attribution', 'column:connector_id'),
  ('anthropic.workspace_id', 1, 'actor_attribution', 'column:workspace_external_id'),
  ('anthropic.api_key_id', 1, 'actor_attribution', 'column:api_key_external_id'),
  ('source', 1, 'actor_attribution', 'attrs:source'),
  ('partial', 1, 'actor_attribution', 'attrs:partial'),
  ('usage_missing', 1, 'actor_attribution', 'attrs:usage_missing'),
  ('anthropic.actor_type', 1, 'actor_attribution', 'attrs:actor_type'),
  ('anthropic.user_id', 1, 'actor_attribution', 'attrs:user_id'),
  ('anthropic.actor_deleted', 1, 'actor_attribution', 'attrs:actor_deleted');

INSERT INTO public.measure_storage (measure_key, grain, location) VALUES
  ('input_tokens', 'actor_attribution', 'column:input_tokens'),
  ('output_tokens', 'actor_attribution', 'column:output_tokens'),
  ('cache_read_tokens', 'actor_attribution', 'column:cache_read_tokens'),
  ('cache_write_5m_tokens', 'actor_attribution', 'column:cache_write_5m_tokens'),
  ('cache_write_1h_tokens', 'actor_attribution', 'column:cache_write_1h_tokens'),
  ('web_search_requests', 'actor_attribution', 'column:web_search_requests'),
  ('requests', 'actor_attribution', 'column:requests'),
  ('amount', 'actor_attribution', 'column:amount'),
  ('list_amount', 'actor_attribution', 'column:list_amount');

-- Version 3 of each source: the primary pull has no actor; it has the tier and
-- (for cost) the cost component. Unchanged paths are carried forward.
INSERT INTO public.dimension_mapping (source_kind, mapping_version, source_path, dimension_key, dimension_version, transform, effective_from)
SELECT source_kind, 3, source_path, dimension_key, dimension_version, transform, '2026-12-06'
FROM public.dimension_mapping
WHERE mapping_version = 2
  AND NOT (source_kind = 'anthropic_analytics_api' AND source_path LIKE 'group.actor%');
INSERT INTO public.dimension_mapping (source_kind, mapping_version, source_path, dimension_key, dimension_version, transform, effective_from) VALUES
  ('anthropic_analytics_api', 3, 'group.api_key_id',   'principal',    1, 'lookup(principal)', '2026-12-06'),
  ('anthropic_analytics_api', 3, 'group.service_tier', 'service_tier', 1, 'identity',          '2026-12-06'),
  ('anthropic_analytics_api', 3, 'group.cost_type',    'cost_type',    1, 'identity',          '2026-12-06'),
  -- The supplementary actor pull.
  ('anthropic_actor_attribution', 3, 'group.actor',         'principal',               1, 'lookup(principal)',      '2026-12-06'),
  ('anthropic_actor_attribution', 3, 'group.actor.type',    'anthropic.actor_type',    1, 'identity',               '2026-12-06'),
  ('anthropic_actor_attribution', 3, 'group.actor.user_id', 'anthropic.user_id',       1, 'identity',               '2026-12-06'),
  ('anthropic_actor_attribution', 3, 'group.actor.deleted', 'anthropic.actor_deleted', 1, 'identity',               '2026-12-06'),
  ('anthropic_actor_attribution', 3, 'group.model',         'provider_model',          1, 'identity',               '2026-12-06'),
  ('anthropic_actor_attribution', 3, 'group.product',       'product',                 1, 'identity',               '2026-12-06'),
  ('anthropic_actor_attribution', 3, 'group.product',       'tool',                    1, 'derive(tool_for_product)', '2026-12-06'),
  ('anthropic_actor_attribution', 3, 'group.workspace_id',  'anthropic.workspace_id',  1, 'identity',               '2026-12-06'),
  ('anthropic_actor_attribution', 3, 'group.api_key_id',    'anthropic.api_key_id',    1, 'identity',               '2026-12-06');
INSERT INTO public.measure_mapping (source_kind, mapping_version, source_path, measure_key, transform, effective_from)
SELECT source_kind, 3, source_path, measure_key, transform, '2026-12-06' FROM public.measure_mapping WHERE mapping_version = 2;
INSERT INTO public.measure_mapping (source_kind, mapping_version, source_path, measure_key, transform, effective_from)
SELECT 'anthropic_actor_attribution', 3, source_path, measure_key, transform, '2026-12-06'
FROM public.measure_mapping WHERE mapping_version = 2 AND source_kind = 'anthropic_analytics_api'
  AND measure_key <> 'cache_write_tokens';

-- Unregistered attrs keys, now across all three grains.
CREATE OR REPLACE VIEW public.attrs_unregistered WITH (security_invoker = true) AS
WITH registered AS (
  SELECT grain::text AS grain, split_part(substr(location, 7), '.', 1) AS attr_key
  FROM public.dimension_storage WHERE location LIKE 'attrs:%'
  UNION
  SELECT grain::text, split_part(substr(location, 7), '.', 1)
  FROM public.measure_storage WHERE location LIKE 'attrs:%'
),
seen AS (
  SELECT c.org_id, 'usage_fact'::text AS grain, c.source_kind, k.key AS attr_key, c.mapping_version
  FROM public.consumption c, jsonb_object_keys(c.attrs) AS k(key)
  WHERE c.superseded_by IS NULL
  UNION ALL
  SELECT f.org_id, 'cost_fact', f.source_kind, k.key, f.mapping_version
  FROM public.cost_fact f, jsonb_object_keys(f.attrs) AS k(key)
  WHERE f.superseded_by IS NULL
  UNION ALL
  SELECT a.org_id, 'actor_attribution', 'anthropic_actor_attribution', k.key, a.mapping_version
  FROM public.actor_attribution a, jsonb_object_keys(a.attrs) AS k(key)
  WHERE a.superseded_by IS NULL
)
SELECT s.org_id, s.grain, s.source_kind, s.attr_key, s.mapping_version, count(*) AS row_count
FROM seen s
WHERE NOT EXISTS (SELECT 1 FROM registered r WHERE r.grain = s.grain AND r.attr_key = s.attr_key)
GROUP BY s.org_id, s.grain, s.source_kind, s.attr_key, s.mapping_version;

-- ---------------------------------------------------------------------------
-- 5. Principal resolution, shared by every ingest path (internal; no grants)
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.resolve_principal(
  p_org_id text, p_vendor uuid, p_kind text, p_email text, p_subject text,
  OUT principal_id uuid, OUT unmatched_user boolean)
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_kind    text := coalesce(nullif(p_kind, ''), 'user');
  -- Emails compare case-insensitively; other principal IDs keep their case.
  v_subject text := btrim(coalesce(nullif(p_email, ''), p_subject, ''));
  v_person  uuid;
BEGIN
  unmatched_user := false;
  IF v_kind = 'user' THEN
    v_subject := lower(v_subject);
  END IF;
  IF v_subject = '' THEN
    RETURN;
  END IF;
  SELECT id INTO principal_id FROM public.principal
  WHERE org_id = p_org_id AND party_id = p_vendor AND subject_key = lower(v_subject);
  IF principal_id IS NOT NULL THEN
    RETURN;
  END IF;
  IF v_kind = 'user' THEN
    SELECT id INTO v_person FROM public.person WHERE org_id = p_org_id AND email = v_subject;
  END IF;
  INSERT INTO public.principal (org_id, person_id, party_id, external_subject, kind, evidence, confidence)
  VALUES (p_org_id, v_person, p_vendor, v_subject, v_kind,
          CASE WHEN v_person IS NOT NULL THEN 'email' END, CASE WHEN v_person IS NOT NULL THEN 'medium' END)
  RETURNING id INTO principal_id;
  unmatched_user := v_person IS NULL AND v_kind = 'user';
END;
$$;
REVOKE ALL ON FUNCTION public.resolve_principal(text, uuid, text, text, text) FROM PUBLIC;

-- ---------------------------------------------------------------------------
-- 6. connector_ingest v3
-- ---------------------------------------------------------------------------
-- p_batch: { sync_id, manifest, family, usage[], costs[], attribution[],
--            activity[], summaries[], checks[], runs[], complete_through, warnings[] }
-- A batch in the earlier shape (cost inside "consumption" rows) is refused.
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

  -- The same export loaded before: record the runs, change nothing else.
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

  FOR r IN SELECT value FROM jsonb_array_elements(coalesce(p_batch -> 'runs', '[]')) LOOP
    INSERT INTO public.sync_run (org_id, sync_id, connector_id, adapter, window_start, window_end, status,
                                 pages, rows_read, data_refreshed_at, error, raw_id)
    VALUES (p_org_id, v_sync, p_connector_id, r ->> 'adapter', (r ->> 'window_start')::date, (r ->> 'window_end')::date,
            CASE WHEN v_dup AND r ->> 'status' = 'ok' THEN 'unchanged' ELSE r ->> 'status' END,
            coalesce((r ->> 'pages')::integer, 0), coalesce((r ->> 'rows_read')::integer, 0),
            (r ->> 'data_refreshed_at')::timestamptz, r -> 'error', v_raw);
  END LOOP;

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

  IF v_dup THEN
    PERFORM public.append_audit_event(p_org_id, 'connector.synced', 'connector', p_connector_id::text,
      jsonb_build_object('sync_id', v_sync, 'raw_id', v_raw, 'unchanged', true,
                         'checks', n_checks, 'checks_mismatched', n_check_mismatch));
    RETURN jsonb_build_object('status', 'unchanged', 'sync_id', v_sync, 'raw_id', v_raw,
                              'checks', n_checks, 'checks_mismatched', n_check_mismatch);
  END IF;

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
    n_summaries := n_summaries + 1;
  END LOOP;

  v_summary := jsonb_build_object(
    'consumption_new', n_new, 'consumption_unchanged', n_unchanged, 'consumption_revised', n_revised,
    'cost_new', n_cost_new, 'cost_unchanged', n_cost_unchanged, 'cost_revised', n_cost_revised,
    'attribution_new', n_attr_new, 'attribution_unchanged', n_attr_unchanged, 'attribution_revised', n_attr_revised,
    'older_mapping_superseded', n_old_usage + n_old_cost,
    'checks', n_checks, 'checks_mismatched', n_check_mismatch,
    'export_rows_superseded', n_superseded, 'new_unmatched_identities', n_unmatched, 'summary_days', n_summaries);
  UPDATE public.raw_manifest SET summary = v_summary WHERE org_id = p_org_id AND id = v_raw;
  PERFORM public.append_audit_event(p_org_id, 'connector.synced', 'connector', p_connector_id::text,
    jsonb_build_object('sync_id', v_sync, 'raw_id', v_raw, 'period_start', m ->> 'period_start',
                       'period_end', m ->> 'period_end') || v_summary);

  RETURN jsonb_build_object('status', 'loaded', 'sync_id', v_sync, 'raw_id', v_raw) || v_summary;
END;
$$;

-- ---------------------------------------------------------------------------
-- 7. Seat-fee assignment reads per-person usage from the actor pull
--
--    Assignment v0.1 split a seat fee by each person's usage on consumption.
--    From mapping version 3 the Anthropic primary pull has no actor, so its
--    rows name no person and a whole seat fee fell to "unassigned". v0.2 reads
--    the usage basis from seat_usage_basis():
--      * consumption rows of the tool, as before (spend exports, ChatGPT, ...)
--      * except v3 primary Anthropic rows for a provider account and day that
--        the actor pull covered; those days come from actor_attribution
--        instead (input + output tokens, the same basis as consumed_quantity)
--    so the same tokens are never counted twice. Days the actor pull did not
--    cover keep the primary rows, which stay unassigned (no person).
--    actor_attribution is still not money: it only weights the split.
-- ---------------------------------------------------------------------------
CREATE FUNCTION public.seat_usage_basis(p_org_id text, p_tool text, p_vendor uuid, p_from date, p_to date)
RETURNS TABLE (principal_id uuid, unit text, qty numeric)
LANGUAGE sql STABLE
SET search_path = ''
AS $$
  SELECT co.identity_id, co.consumed_unit, co.consumed_quantity
  FROM public.consumption co
  WHERE co.org_id = p_org_id AND co.superseded_by IS NULL
    AND co.tool = p_tool AND co.vendor_party_id = p_vendor
    AND co.usage_date BETWEEN p_from AND p_to
    AND co.consumed_quantity > 0
    AND NOT (co.source_kind = 'anthropic_analytics_api' AND co.mapping_version >= 3
             AND EXISTS (SELECT 1 FROM public.actor_attribution aa
                         WHERE aa.org_id = co.org_id AND aa.provider_account_id = co.provider_account_id
                           AND aa.usage_date = co.usage_date AND aa.superseded_by IS NULL))
  UNION ALL
  SELECT aa.principal_id, 'tokens', (aa.input_tokens + aa.output_tokens)::numeric
  FROM public.actor_attribution aa
  JOIN public.connector cn ON cn.org_id = aa.org_id AND cn.id = aa.connector_id
  JOIN public.party pv ON pv.org_id = aa.org_id AND pv.id = p_vendor AND lower(pv.name) = cn.provider
  WHERE aa.org_id = p_org_id AND aa.superseded_by IS NULL
    AND aa.tool = p_tool
    AND aa.usage_date BETWEEN p_from AND p_to
    AND aa.input_tokens + aa.output_tokens > 0;
$$;
REVOKE ALL ON FUNCTION public.seat_usage_basis(text, text, uuid, date, date) FROM PUBLIC;

CREATE OR REPLACE FUNCTION public.run_assignment_v0(p_org_id text, p_period_start date, p_period_end date)
RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  c_version CONSTANT text := 'assign-v0.2';
  v_run    uuid := gen_random_uuid();
  ch       record;
  v_person uuid;
  v_team   text;
  v_units  integer;
  v_total_qty numeric;
  v_scale  integer;
  v_reason text;
  n_charges integer := 0;
BEGIN
  IF NOT public.has_org_role(p_org_id, ARRAY['owner', 'admin']) THEN
    RAISE EXCEPTION 'only an owner or admin can run assignment' USING ERRCODE = '42501';
  END IF;
  IF p_period_end < p_period_start THEN
    RAISE EXCEPTION 'period end is before period start' USING ERRCODE = '22023';
  END IF;

  FOR ch IN
    SELECT c.*, pc.type AS pc_type, o.tool AS offering_tool
    FROM public.charge c
    JOIN public.invoice i ON i.org_id = c.org_id AND i.id = c.invoice_id
    LEFT JOIN public.price_component pc ON pc.org_id = c.org_id AND pc.id = c.price_component_id
    LEFT JOIN public.offering o ON o.org_id = c.org_id AND o.id = c.offering_id
    WHERE c.org_id = p_org_id AND i.billing_period_start BETWEEN p_period_start AND p_period_end
    ORDER BY c.id
  LOOP
    n_charges := n_charges + 1;
    v_reason := NULL;

    -- 1. direct
    v_person := NULL; v_team := NULL;
    IF ch.owner_email IS NOT NULL THEN
      SELECT id, team INTO v_person, v_team FROM public.person WHERE org_id = p_org_id AND email = ch.owner_email;
    END IF;
    IF v_person IS NOT NULL THEN
      INSERT INTO public.cost_assignment (org_id, run_id, calc_version, charge_id, method, target_type, person_id, team,
                                          share, assigned_cost, currency, confidence, reason)
      VALUES (p_org_id, v_run, c_version, ch.id, 'direct', 'person', v_person, v_team,
              1, ch.effective_cost, ch.billing_currency, 'high', 'invoice line names the owner');
      CONTINUE;
    ELSIF ch.owner_team IS NOT NULL THEN
      INSERT INTO public.cost_assignment (org_id, run_id, calc_version, charge_id, method, target_type, team,
                                          share, assigned_cost, currency, confidence, reason)
      VALUES (p_org_id, v_run, c_version, ch.id, 'direct', 'team', ch.owner_team,
              1, ch.effective_cost, ch.billing_currency, 'high', 'invoice line names the team');
      CONTINUE;
    ELSIF ch.owner_email IS NOT NULL THEN
      v_reason := 'owner ' || ch.owner_email || ' is not a known person';
    END IF;

    -- 2. proportional seat fees
    IF v_reason IS NULL AND ch.pc_type = 'seat_fee' AND ch.offering_tool IS NOT NULL THEN
      SELECT count(DISTINCT b.unit), coalesce(sum(b.qty), 0)
        INTO v_units, v_total_qty
      FROM public.seat_usage_basis(p_org_id, ch.offering_tool, ch.invoice_issuer_party_id,
                                   ch.charge_period_start, ch.charge_period_end) b;

      IF v_units > 1 THEN
        v_reason := 'usage for ' || ch.offering_tool || ' is reported in more than one unit';
      ELSIF v_total_qty = 0 THEN
        v_reason := 'no usage of ' || ch.offering_tool || ' in the charge period';
      ELSE
        v_scale := greatest(2, scale(ch.effective_cost));
        INSERT INTO public.cost_assignment (org_id, run_id, calc_version, charge_id, method, target_type, person_id,
                                            team, basis_qty, basis_unit, share, assigned_cost, currency, confidence, reason)
        WITH basis AS (
          SELECT p.id AS person_id, p.team, u.unit, sum(u.qty) AS qty
          FROM public.seat_usage_basis(p_org_id, ch.offering_tool, ch.invoice_issuer_party_id,
                                       ch.charge_period_start, ch.charge_period_end) u
          LEFT JOIN public.principal pr ON pr.org_id = p_org_id AND pr.id = u.principal_id
          LEFT JOIN public.person p ON p.org_id = pr.org_id AND p.id = pr.person_id
          GROUP BY p.id, p.team, u.unit
        ), split AS (
          SELECT b.*,
                 abs(ch.effective_cost) * power(10::numeric, v_scale) * b.qty / v_total_qty AS exact
          FROM basis b
        ), floored AS (
          SELECT s.*, floor(s.exact) AS base, s.exact - floor(s.exact) AS frac FROM split s
        ), ranked AS (
          SELECT f.*,
                 row_number() OVER (ORDER BY f.frac DESC, f.person_id::text NULLS LAST) AS rk,
                 abs(ch.effective_cost) * power(10::numeric, v_scale) - sum(f.base) OVER () AS remainder
          FROM floored f
        )
        SELECT p_org_id, v_run, c_version, ch.id,
               CASE WHEN r.person_id IS NULL THEN 'unassigned' ELSE 'proportional' END,
               CASE WHEN r.person_id IS NULL THEN 'unattributed' ELSE 'person' END,
               r.person_id, r.team, r.qty, r.unit, round(r.qty / v_total_qty, 6),
               round(sign(ch.effective_cost) * (r.base + CASE WHEN r.rk <= r.remainder THEN 1 ELSE 0 END)
                       / power(10::numeric, v_scale), v_scale),
               ch.billing_currency,
               CASE WHEN r.person_id IS NULL THEN 'low' ELSE 'medium' END,
               CASE WHEN r.person_id IS NULL THEN 'share of usage by identities not matched to a person'
                    ELSE 'seat fee split by share of ' || r.unit END
        FROM ranked r;
        CONTINUE;
      END IF;
    END IF;

    -- 3. unassigned
    INSERT INTO public.cost_assignment (org_id, run_id, calc_version, charge_id, method, target_type,
                                        share, assigned_cost, currency, confidence, reason)
    VALUES (p_org_id, v_run, c_version, ch.id, 'unassigned', 'unattributed',
            1, ch.effective_cost, ch.billing_currency, 'low',
            coalesce(v_reason, 'no owner on the invoice line and no v0 rule for this charge'));
  END LOOP;

  -- Fail fast; the deferred trigger checks again at commit.
  FOR ch IN SELECT DISTINCT charge_id FROM public.cost_assignment WHERE org_id = p_org_id AND run_id = v_run LOOP
    PERFORM public.assert_charge_assigned(p_org_id, ch.charge_id, v_run);
  END LOOP;

  PERFORM public.append_audit_event(p_org_id, 'pilot.assignment_run', 'cost_assignment', v_run::text,
    jsonb_build_object('calc_version', c_version, 'period_start', p_period_start,
                       'period_end', p_period_end, 'charges', n_charges));
  RETURN v_run;
END;
$$;
