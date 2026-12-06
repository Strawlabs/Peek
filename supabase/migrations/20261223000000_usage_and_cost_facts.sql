-- Migration: Phase 1 W1, PR 1.3. Usage and cost facts.
--
-- See docs/architecture/phase-1-implementation-plan.md (W1) and
-- target-architecture-v3.md §4.3, §6.3, §8. Changes:
--   consumption   is the usage fact table. It gains the canonical keys
--                 (provider_account_id, scope_id, provider -> provider_model),
--                 the 5-minute / 1-hour cache-write split, web_search_requests,
--                 evidence_class and mapping_version. Kept, not replaced.
--   usage_fact    a view over consumption with the canonical names. No money.
--   cost_fact     NEW. Reported cost from the Anthropic analytics cost API, one
--                 signed row per reported group and revision, carrying its
--                 reconciliation cell key.
--   connector_ingest writes usage to consumption and cost to cost_fact.
--
-- What the Anthropic cost API documents (API reference, checked 2026-12-06):
--   * cost.amount: "post-discount, pre-credit", in cents as a decimal string
--     -> stored here in currency units with reported_basis = 'contracted'.
--   * cost.list_amount: "list-price amount (pre-discount)" -> list_amount.
--   * group_by allows at most 5 dimensions, not counting cost_type and
--     token_type. Peek's current request groups by actor, model, product,
--     workspace_id and api_key_id; cost_type and service_tier are not
--     requested yet (normaliser v2, PR 1.5), so they are NULL here, meaning
--     "not grouped" (the API's combined total).
--   * Negative amounts (credits, refunds) are not documented for this API.
--     cost_fact is signed anyway; rows with is_usage = false never enter a
--     reconciliation cell (v3.1 §5).
--   * Priority Tier commitments: such requests contribute zero to amount and
--     list_amount, and the commitment fee is not in the data. It must come
--     from the contract or invoice.
--
-- Not changed here: file-pilot sources (Claude Team spend export) keep
-- consumption.reported_cost. They have no provider account to key a cell on
-- until pilot_ingest is reworked with normaliser v2 (PR 1.5).

-- ---------------------------------------------------------------------------
-- 1. consumption gains the canonical keys and measures
-- ---------------------------------------------------------------------------
ALTER TABLE public.consumption
  ADD COLUMN provider_account_id   uuid,
  ADD COLUMN scope_id              uuid,
  -- Set for rows from a provider API; with model it references provider_model.
  ADD COLUMN provider              text CHECK (provider IN ('anthropic')),
  ADD COLUMN cache_write_5m_tokens bigint CHECK (cache_write_5m_tokens >= 0),
  ADD COLUMN cache_write_1h_tokens bigint CHECK (cache_write_1h_tokens >= 0),
  ADD COLUMN web_search_requests   bigint CHECK (web_search_requests >= 0),
  -- Quantities are what the source reported (v3 §6.3). 'measured' is for
  -- Peek's own telemetry later; 'estimated' for derived quantities.
  ADD COLUMN evidence_class        text NOT NULL DEFAULT 'reported'
                                   CHECK (evidence_class IN ('reported', 'measured', 'estimated')),
  -- Version of the source-to-ledger mapping that produced the row.
  -- 1: S3 file adapters and the first Anthropic normaliser. 2: this one.
  ADD COLUMN mapping_version       integer NOT NULL DEFAULT 1 CHECK (mapping_version >= 1);

ALTER TABLE public.consumption
  ADD CONSTRAINT consumption_provider_account_fk
    FOREIGN KEY (org_id, provider_account_id) REFERENCES public.provider_account (org_id, id),
  ADD CONSTRAINT consumption_scope_fk
    FOREIGN KEY (org_id, scope_id) REFERENCES public.provider_scope (org_id, id),
  ADD CONSTRAINT consumption_provider_model_fk
    FOREIGN KEY (provider, model) REFERENCES public.provider_model (provider, provider_model_id),
  -- When both parts are reported they add up to the total.
  ADD CONSTRAINT consumption_cache_write_split_check CHECK (
    cache_write_5m_tokens IS NULL OR cache_write_1h_tokens IS NULL OR cache_write_tokens IS NULL
    OR cache_write_tokens = cache_write_5m_tokens + cache_write_1h_tokens);

CREATE INDEX consumption_scope_idx ON public.consumption (org_id, scope_id, usage_date) WHERE superseded_by IS NULL;

-- ---------------------------------------------------------------------------
-- 2. cost_fact
-- ---------------------------------------------------------------------------
-- YYYY-MM-DD whatever the session's DateStyle (date::text depends on it, so it
-- cannot be used in a generated column).
CREATE OR REPLACE FUNCTION public.iso_date(d date)
RETURNS text
LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE
SET search_path = ''
AS $$ SELECT pg_catalog.to_char(d, 'YYYY-MM-DD') $$;

CREATE TABLE public.cost_fact (
  org_id                text         NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
  id                    uuid         NOT NULL DEFAULT gen_random_uuid(),
  source_kind           text         NOT NULL CHECK (source_kind IN ('anthropic_analytics_api')),
  raw_id                uuid         NOT NULL,
  provider              text         NOT NULL CHECK (provider IN ('anthropic')),
  provider_account_id   uuid         NOT NULL,
  cost_date             date         NOT NULL,
  -- Canonical keys.
  scope_id              uuid         NOT NULL,
  principal_id          uuid,
  -- The provider's own values for the reported group. NULL: not reported for
  -- this row, or (service_tier, cost_type) not grouped by; cell_grain says which.
  workspace_external_id text,
  api_key_external_id   text,
  provider_model_id     text,
  product               text,
  service_tier          text,
  cost_type             text,
  -- Dimensions of the reconciliation cell this row was reported at, in a fixed
  -- order. The cell is the finest grain at which the provider reports money;
  -- allocation never crosses it (v3 §8).
  cell_grain            text         NOT NULL CHECK (cell_grain ~ '^[a-z_]+(,[a-z_]+)*$'),
  cell_key              text         GENERATED ALWAYS AS (
                          provider || '|' || provider_account_id::text || '|' || public.iso_date(cost_date) || '|' || cell_grain || '|'
                          || coalesce(workspace_external_id, '') || '|' || coalesce(api_key_external_id, '') || '|'
                          || coalesce(provider_model_id, '') || '|' || coalesce(product, '') || '|'
                          || coalesce(service_tier, '') || '|' || coalesce(cost_type, '')) STORED,
  -- Money, in currency units (dollars, not cents). Signed.
  amount                numeric(20,6) NOT NULL,
  list_amount           numeric(20,6),
  currency              char(3)      NOT NULL CHECK (currency ~ '^[A-Z]{3}$'),
  -- list: at list price. contracted: after negotiated discounts, before
  -- credits (Anthropic's amount). unknown: the source does not say.
  reported_basis        text         NOT NULL CHECK (reported_basis IN ('list', 'contracted', 'unknown')),
  -- Usage cost may enter a reconciliation cell; anything else (credits,
  -- refunds, fees) is routed to financial adjustments, never into cells.
  is_usage              boolean      NOT NULL,
  evidence_class        text         NOT NULL DEFAULT 'reported' CHECK (evidence_class IN ('reported')),
  mapping_version       integer      NOT NULL CHECK (mapping_version >= 1),
  attrs                 jsonb        NOT NULL DEFAULT '{}',
  dedupe_key            text         NOT NULL,
  content_hash          text         NOT NULL,
  revision              integer      NOT NULL DEFAULT 1 CHECK (revision >= 1),
  superseded_by         uuid,
  created_at            timestamptz  NOT NULL DEFAULT now(),
  PRIMARY KEY (org_id, id),
  UNIQUE (org_id, source_kind, dedupe_key, revision),
  CHECK (NOT is_usage OR amount >= 0),
  CHECK (list_amount IS NULL OR list_amount >= 0),
  FOREIGN KEY (org_id, raw_id)              REFERENCES public.raw_manifest (org_id, id),
  FOREIGN KEY (org_id, provider_account_id) REFERENCES public.provider_account (org_id, id),
  FOREIGN KEY (org_id, scope_id)            REFERENCES public.provider_scope (org_id, id),
  FOREIGN KEY (org_id, principal_id)        REFERENCES public.principal (org_id, id),
  FOREIGN KEY (provider, provider_model_id) REFERENCES public.provider_model (provider, provider_model_id),
  -- Deferred: a revision marks its predecessor first, then inserts itself, so
  -- there is never more than one current row per group.
  FOREIGN KEY (org_id, superseded_by)       REFERENCES public.cost_fact (org_id, id) DEFERRABLE INITIALLY DEFERRED
);
CREATE INDEX cost_fact_cell_idx ON public.cost_fact (org_id, cell_key) WHERE superseded_by IS NULL;
CREATE INDEX cost_fact_day_idx  ON public.cost_fact (org_id, provider_account_id, cost_date) WHERE superseded_by IS NULL;
-- At most one current revision per reported group.
CREATE UNIQUE INDEX cost_fact_current_uidx ON public.cost_fact (org_id, source_kind, dedupe_key) WHERE superseded_by IS NULL;

-- Reported facts are evidence: the only change allowed is being superseded once.
CREATE OR REPLACE FUNCTION public.cost_fact_guard()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = ''
AS $$
BEGIN
  IF TG_OP = 'DELETE' THEN
    RAISE EXCEPTION 'cost facts are never deleted; a revision supersedes them' USING ERRCODE = '23514';
  END IF;
  -- cell_key is generated from the compared columns (and is not yet computed in
  -- NEW in a BEFORE trigger), so it is left out of the comparison.
  IF OLD.superseded_by IS NOT NULL
     OR (to_jsonb(NEW) - 'superseded_by' - 'cell_key') IS DISTINCT FROM (to_jsonb(OLD) - 'superseded_by' - 'cell_key') THEN
    RAISE EXCEPTION 'a cost fact can only be superseded, once' USING ERRCODE = '23514';
  END IF;
  RETURN NEW;
END;
$$;
CREATE TRIGGER cost_fact_guard BEFORE UPDATE OR DELETE ON public.cost_fact
  FOR EACH ROW EXECUTE FUNCTION public.cost_fact_guard();

-- The cost part of a fact, hashed the same way by the ingest and the backfill,
-- so an unchanged cost is recognised as unchanged.
CREATE OR REPLACE FUNCTION public.cost_fact_hash(
  p_amount numeric, p_list_amount numeric, p_currency text, p_service_tier text, p_cost_type text,
  p_principal uuid, p_partial boolean)
RETURNS text
LANGUAGE sql IMMUTABLE
SET search_path = ''
AS $$
  SELECT md5(jsonb_build_object(
    'amount', p_amount::numeric(20,6)::text, 'list_amount', p_list_amount::numeric(20,6)::text,
    'currency', p_currency, 'service_tier', p_service_tier, 'cost_type', p_cost_type,
    'principal', p_principal, 'partial', coalesce(p_partial, false))::text);
$$;

ALTER TABLE public.cost_fact ENABLE ROW LEVEL SECURITY;
CREATE POLICY cost_fact_select ON public.cost_fact FOR SELECT TO authenticated USING (public.is_org_member(org_id));
REVOKE ALL ON public.cost_fact FROM anon, authenticated;
GRANT SELECT ON public.cost_fact TO authenticated;
GRANT ALL ON public.cost_fact TO service_role;

-- ---------------------------------------------------------------------------
-- 3. usage_fact: consumption under its canonical names, without money
-- ---------------------------------------------------------------------------
CREATE VIEW public.usage_fact WITH (security_invoker = true) AS
SELECT c.org_id, c.id, c.usage_date, c.source_kind, c.raw_id, c.mapping_version, c.evidence_class,
       c.provider, c.provider_account_id, c.scope_id, c.identity_id AS principal_id,
       c.model AS provider_model_id, pm.model_id, c.tool, c.product,
       c.input_tokens, c.output_tokens, c.cache_read_tokens,
       c.cache_write_5m_tokens, c.cache_write_1h_tokens, c.cache_write_tokens,
       c.web_search_requests, c.requests, c.messages, c.consumed_quantity, c.consumed_unit,
       c.attrs, c.dedupe_key, c.revision, c.superseded_by, c.created_at
FROM public.consumption c
LEFT JOIN public.provider_model pm ON pm.provider = c.provider AND pm.provider_model_id = c.model;
REVOKE ALL ON public.usage_fact FROM anon, authenticated;
GRANT SELECT ON public.usage_fact TO authenticated, service_role;

-- ---------------------------------------------------------------------------
-- 4. Helpers used by the ingest and the backfill (internal; no grants)
-- ---------------------------------------------------------------------------
-- The scope a row belongs to: its workspace, created under the account's
-- organization if new, or the organization itself when no workspace is reported.
CREATE OR REPLACE FUNCTION public.resolve_workspace_scope(p_org_id text, p_account uuid, p_workspace text)
RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_root  uuid;
  v_scope uuid;
  v_ws    text := nullif(btrim(coalesce(p_workspace, '')), '');
BEGIN
  SELECT id INTO v_root FROM public.provider_scope
  WHERE org_id = p_org_id AND provider_account_id = p_account AND kind = 'organization';
  IF v_root IS NULL THEN
    RAISE EXCEPTION 'provider account % has no organization scope', p_account USING ERRCODE = '23503';
  END IF;
  IF v_ws IS NULL THEN
    RETURN v_root;
  END IF;
  INSERT INTO public.provider_scope (org_id, provider_account_id, kind, external_id, parent_id)
  VALUES (p_org_id, p_account, 'workspace', v_ws, v_root)
  ON CONFLICT (org_id, provider_account_id, kind, external_id) DO NOTHING;
  SELECT id INTO v_scope FROM public.provider_scope
  WHERE org_id = p_org_id AND provider_account_id = p_account AND kind = 'workspace' AND external_id = v_ws;
  RETURN v_scope;
END;
$$;
REVOKE ALL ON FUNCTION public.resolve_workspace_scope(text, uuid, text) FROM PUBLIC;

-- Scopes are now resolved inline by connector_ingest (PR 1.2's trigger did it after insert).
DROP TRIGGER consumption_reported_workspace ON public.consumption;
DROP FUNCTION public.consumption_reported_workspace();

-- ---------------------------------------------------------------------------
-- 5. Backfill rows written before this migration
-- ---------------------------------------------------------------------------
-- Model IDs the API has reported. model_id stays NULL: nothing guesses the mapping.
INSERT INTO public.provider_model (provider, provider_model_id)
SELECT DISTINCT 'anthropic', c.model FROM public.consumption c
WHERE c.source_kind = 'anthropic_analytics_api' AND coalesce(btrim(c.model), '') <> ''
ON CONFLICT DO NOTHING;

-- Canonical keys on API rows (analytics and Enterprise activity).
UPDATE public.consumption c
   SET provider_account_id = cn.provider_account_id,
       provider = 'anthropic',
       scope_id = public.resolve_workspace_scope(c.org_id, cn.provider_account_id,
                    CASE WHEN c.source_kind = 'anthropic_analytics_api' THEN c.attrs ->> 'workspace_id' END),
       -- Already reported by the first normaliser, but kept in attrs.
       web_search_requests = CASE WHEN c.source_kind = 'anthropic_analytics_api'
                                  THEN (c.attrs ->> 'web_search_requests')::bigint END
  FROM public.connector cn
 WHERE cn.org_id = c.org_id AND cn.id::text = c.attrs ->> 'connector_id'
   AND c.source_kind IN ('anthropic_analytics_api', 'anthropic_enterprise_activity');
UPDATE public.consumption SET model = NULL
 WHERE source_kind = 'anthropic_analytics_api' AND model IS NOT NULL AND btrim(model) = '';

-- Reported cost of every API row (all revisions, so history is kept) becomes
-- a cost fact. Each one is superseded by the next revision that has a cost (a
-- revision without cost does not retire the last known cost). cost_fact.id
-- reuses the consumption row's id, for traceability.
INSERT INTO public.cost_fact (
  org_id, id, source_kind, raw_id, provider, provider_account_id, cost_date, scope_id, principal_id,
  workspace_external_id, api_key_external_id, provider_model_id, product, service_tier, cost_type, cell_grain,
  amount, list_amount, currency, reported_basis, is_usage, mapping_version, attrs, dedupe_key, content_hash,
  revision, superseded_by, created_at)
SELECT c.org_id, c.id, c.source_kind, c.raw_id, 'anthropic', c.provider_account_id, c.usage_date, c.scope_id, c.identity_id,
       nullif(c.attrs ->> 'workspace_id', ''), nullif(c.attrs ->> 'api_key_id', ''), c.model, c.product, NULL, NULL,
       'day,workspace_id,api_key_id,model,product',
       c.reported_cost, (c.attrs ->> 'list_cost')::numeric, c.reported_currency, 'contracted', c.reported_cost >= 0, 1,
       jsonb_strip_nulls(jsonb_build_object('connector_id', c.attrs ->> 'connector_id',
                                            'partial', CASE WHEN (c.attrs ->> 'partial')::boolean THEN true END,
                                            'backfilled_from', 'consumption')),
       c.dedupe_key,
       public.cost_fact_hash(c.reported_cost, (c.attrs ->> 'list_cost')::numeric, c.reported_currency, NULL, NULL,
                             c.identity_id, (c.attrs ->> 'partial')::boolean),
       c.revision,
       lead(c.id) OVER (PARTITION BY c.org_id, c.dedupe_key ORDER BY c.revision),
       c.created_at
FROM public.consumption c
WHERE c.source_kind = 'anthropic_analytics_api' AND c.reported_cost IS NOT NULL;

-- Money leaves the usage table for API rows.
UPDATE public.consumption SET reported_cost = NULL, reported_currency = NULL
 WHERE source_kind = 'anthropic_analytics_api' AND reported_cost IS NOT NULL;

ALTER TABLE public.consumption
  ADD CONSTRAINT consumption_api_keys_check CHECK (
    source_kind NOT IN ('anthropic_analytics_api', 'anthropic_enterprise_activity')
    OR (provider_account_id IS NOT NULL AND scope_id IS NOT NULL AND provider IS NOT NULL)),
  ADD CONSTRAINT consumption_api_no_money_check CHECK (
    source_kind <> 'anthropic_analytics_api' OR reported_cost IS NULL);

-- ---------------------------------------------------------------------------
-- 6. connector_ingest: usage to consumption, cost to cost_fact
-- ---------------------------------------------------------------------------
-- Same contract and batch shape as before. Per analytics row, the batch may
-- now also carry cache_write_5m_tokens, cache_write_1h_tokens,
-- web_search_requests, list_cost and mapping_version.
--   * Usage and cost are revised independently: a change in cost alone makes
--     a new cost_fact revision and leaves the usage row unchanged.
--   * A row reported by the cost API but not the usage API (attrs.usage_missing)
--     creates a cost fact only.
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
  v_kind     text;
  v_stream   text;
  v_subject  text;
  v_ident    uuid;
  v_person   uuid;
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
  n_unmatched integer := 0;
  n_superseded integer := 0;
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

  FOR c, v_stream IN
    SELECT value, 'anthropic_analytics_api' FROM jsonb_array_elements(coalesce(p_batch -> 'consumption', '[]'))
    UNION ALL
    SELECT value, 'anthropic_enterprise_activity' FROM jsonb_array_elements(coalesce(p_batch -> 'activity', '[]'))
  LOOP
    -- ---- principal ---------------------------------------------------------
    v_ident := NULL;
    v_kind := coalesce(nullif(c ->> 'actor_kind', ''), 'user');
    -- Emails compare case-insensitively; other principal IDs keep their case.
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

    -- ---- canonical keys ----------------------------------------------------
    v_scope := public.resolve_workspace_scope(p_org_id, v_account,
                 CASE WHEN v_stream = 'anthropic_analytics_api' THEN c -> 'attrs' ->> 'workspace_id' END);
    v_model := nullif(btrim(coalesce(c ->> 'model', '')), '');
    IF v_model IS NOT NULL THEN
      INSERT INTO public.provider_model (provider, provider_model_id) VALUES ('anthropic', v_model)
      ON CONFLICT DO NOTHING;
    END IF;
    v_partial := coalesce((c -> 'attrs' ->> 'partial')::boolean, false);

    -- ---- usage -------------------------------------------------------------
    IF NOT coalesce((c -> 'attrs' ->> 'usage_missing')::boolean, false) THEN
      v_hash := md5((c - 'dedupe_key' - 'reported_cost' - 'reported_currency' - 'list_cost')::text);
      v_prev_id := NULL; v_prev_hash := NULL; v_prev_rev := NULL;
      SELECT id, content_hash, revision INTO v_prev_id, v_prev_hash, v_prev_rev
      FROM public.consumption
      WHERE org_id = p_org_id AND source_kind = v_stream AND dedupe_key = c ->> 'dedupe_key' AND superseded_by IS NULL
      ORDER BY revision DESC LIMIT 1;

      IF v_prev_id IS NOT NULL AND v_prev_hash = v_hash THEN
        n_unchanged := n_unchanged + 1;
      ELSE
        INSERT INTO public.consumption (
          org_id, usage_date, source_kind, raw_id, vendor_party_id, publisher_party_id, tool, product, model,
          identity_id, actor_subject, input_tokens, output_tokens, cache_read_tokens, cache_write_tokens,
          cache_write_5m_tokens, cache_write_1h_tokens, web_search_requests,
          requests, messages, consumed_quantity, consumed_unit, attrs,
          provider, provider_account_id, scope_id, mapping_version,
          dedupe_key, content_hash, revision)
        VALUES (
          p_org_id, (c ->> 'usage_date')::date, v_stream, v_raw, v_vendor, v_vendor, c ->> 'tool',
          nullif(c ->> 'product', ''), v_model, v_ident, nullif(v_subject, ''),
          (c ->> 'input_tokens')::bigint, (c ->> 'output_tokens')::bigint, (c ->> 'cache_read_tokens')::bigint,
          (c ->> 'cache_write_tokens')::bigint, (c ->> 'cache_write_5m_tokens')::bigint,
          (c ->> 'cache_write_1h_tokens')::bigint, (c ->> 'web_search_requests')::bigint,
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
      END IF;
    END IF;

    -- ---- cost --------------------------------------------------------------
    IF v_stream = 'anthropic_analytics_api' AND c ->> 'reported_cost' IS NOT NULL THEN
      v_amount := (c ->> 'reported_cost')::numeric;
      v_list := (c ->> 'list_cost')::numeric;
      IF coalesce(c ->> 'reported_currency', '') = '' THEN
        RAISE EXCEPTION 'cost row % has no currency', c ->> 'dedupe_key' USING ERRCODE = '22023';
      END IF;
      v_hash := public.cost_fact_hash(v_amount, v_list, c ->> 'reported_currency', NULL, NULL, v_ident, v_partial);
      v_prev_id := NULL; v_prev_hash := NULL; v_prev_rev := NULL;
      SELECT id, content_hash, revision INTO v_prev_id, v_prev_hash, v_prev_rev
      FROM public.cost_fact
      WHERE org_id = p_org_id AND source_kind = v_stream AND dedupe_key = c ->> 'dedupe_key' AND superseded_by IS NULL;

      IF v_prev_id IS NOT NULL AND v_prev_hash = v_hash THEN
        n_cost_unchanged := n_cost_unchanged + 1;
      ELSE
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
          amount, list_amount, currency, reported_basis, is_usage, mapping_version, attrs, dedupe_key,
          content_hash, revision)
        VALUES (p_org_id, v_new_id, v_stream, v_raw, 'anthropic', v_account, (c ->> 'usage_date')::date, v_scope, v_ident,
                nullif(c -> 'attrs' ->> 'workspace_id', ''), nullif(c -> 'attrs' ->> 'api_key_id', ''), v_model,
                nullif(c ->> 'product', ''), NULL, NULL, 'day,workspace_id,api_key_id,model,product',
                v_amount, v_list, c ->> 'reported_currency', 'contracted', v_amount >= 0,
                coalesce((c ->> 'mapping_version')::integer, 1),
                jsonb_strip_nulls(jsonb_build_object('connector_id', p_connector_id, 'partial', CASE WHEN v_partial THEN true END)),
                c ->> 'dedupe_key', v_hash, coalesce(v_prev_rev, 0) + 1);
      END IF;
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
    'cost_new', n_cost_new, 'cost_unchanged', n_cost_unchanged, 'cost_revised', n_cost_revised,
    'export_rows_superseded', n_superseded, 'new_unmatched_identities', n_unmatched, 'summary_days', n_summaries);
  UPDATE public.raw_manifest SET summary = v_summary WHERE org_id = p_org_id AND id = v_raw;
  PERFORM public.append_audit_event(p_org_id, 'connector.synced', 'connector', p_connector_id::text,
    jsonb_build_object('sync_id', v_sync, 'raw_id', v_raw, 'period_start', m ->> 'period_start',
                       'period_end', m ->> 'period_end') || v_summary);

  RETURN jsonb_build_object('status', 'loaded', 'sync_id', v_sync, 'raw_id', v_raw) || v_summary;
END;
$$;
