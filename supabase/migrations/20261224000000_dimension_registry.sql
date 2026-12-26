-- Migration: Phase 1 W1, PR 1.4. Dimension registry, measure definitions, FX rates.
--
-- See docs/architecture/phase-1-implementation-plan.md (W1), target-architecture-v3.md
-- §6.4 and ADR-4, and target-architecture-v3.1.md §5 (mixed currencies). Adds:
--   dimension_def      what a dimension is: type, cardinality, PII class, roles
--   dimension_storage  where it is stored in each fact (a column, or an attrs key)
--   dimension_mapping  which source field feeds it, per source and mapping version
--   measure_def        what a measure is: unit, additivity, allowed aggregations
--   measure_storage    where it is stored in each fact
--   measure_mapping    which source field feeds it
--   fx_rate            daily exchange rates, for reports only (never in allocation)
--   attrs_unregistered per-organization count of attrs keys nothing has registered
--
-- Scope, as the plan says: the standard set that exists today plus the
-- Anthropic keys the normaliser (mapping version 2) actually writes. Standard
-- dimensions without a column yet (application, agent, run, environment,
-- region) are registered when their columns land, not before.
--
-- Unregistered attrs keys are counted, not rejected: the file pilot's attrs
-- are not registered, and a hard reject would break it. Quarantine at ingest
-- comes with the worker (W2). No FX rates are seeded: each needs a source.

-- ---------------------------------------------------------------------------
-- 1. Dimensions
-- ---------------------------------------------------------------------------
CREATE TABLE public.dimension_def (
  key            text        NOT NULL CHECK (key ~ '^[a-z][a-z0-9_]*(\.[a-z][a-z0-9_]*)*$'),
  version        integer     NOT NULL DEFAULT 1 CHECK (version >= 1),
  -- 'standard' or 'provider:<name>'. Customer tags ('org:<id>') come with the tag API.
  scope          text        NOT NULL CHECK (scope = 'standard' OR scope ~ '^provider:[a-z]+$'),
  data_type      text        NOT NULL CHECK (data_type IN ('string', 'int', 'decimal', 'bool', 'date', 'enum', 'id_ref')),
  enum_values    text[],
  id_ref_entity  text        CHECK (id_ref_entity IN ('provider_account', 'provider_scope', 'principal', 'provider_model', 'connector')),
  cardinality    text        NOT NULL CHECK (cardinality IN ('low', 'medium', 'high')),
  -- none: not about a person. pseudonymous: an ID that points to a person.
  -- personal: identifies a person directly (an email address).
  pii_class      text        NOT NULL CHECK (pii_class IN ('none', 'pseudonymous', 'personal')),
  roles          text[]      NOT NULL DEFAULT '{}' CHECK (roles <@ ARRAY['filterable', 'groupable', 'partition_hint']),
  status         text        NOT NULL DEFAULT 'active' CHECK (status IN ('proposed', 'active', 'deprecated')),
  effective_from date        NOT NULL,
  description    text        NOT NULL CHECK (btrim(description) <> ''),
  created_at     timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (key, version),
  CHECK ((data_type = 'enum') = (enum_values IS NOT NULL AND cardinality(enum_values) > 0)),
  CHECK ((data_type = 'id_ref') = (id_ref_entity IS NOT NULL)),
  -- Provider dimensions are namespaced by their provider.
  CHECK (scope = 'standard' OR key LIKE split_part(scope, ':', 2) || '.%'),
  -- High-cardinality keys are filterable, never groupable.
  CHECK (cardinality <> 'high' OR NOT ('groupable' = ANY (roles)))
);

-- A fact table the registry describes.
CREATE DOMAIN public.fact_grain AS text CHECK (VALUE IN ('usage_fact', 'cost_fact'));
-- 'column:<name>' or 'attrs:<key>[.<subkey>]'.
CREATE DOMAIN public.fact_location AS text CHECK (VALUE ~ '^(column:[a-z0-9_]+|attrs:[a-z0-9_]+(\.[a-z0-9_]+)*)$');

CREATE TABLE public.dimension_storage (
  dimension_key     text               NOT NULL,
  dimension_version integer            NOT NULL,
  grain             public.fact_grain  NOT NULL,
  location          public.fact_location NOT NULL,
  PRIMARY KEY (dimension_key, dimension_version, grain),
  FOREIGN KEY (dimension_key, dimension_version) REFERENCES public.dimension_def (key, version)
);

-- transform: identity | lower | cents_to_units | lookup(<table>) | derive(<rule>) | regex(<pattern>)
CREATE TABLE public.dimension_mapping (
  source_kind       text    NOT NULL CHECK (source_kind ~ '^[a-z0-9_]+$'),
  mapping_version   integer NOT NULL CHECK (mapping_version >= 1),
  -- The field as the source names it (API JSON path).
  source_path       text    NOT NULL CHECK (btrim(source_path) <> ''),
  dimension_key     text    NOT NULL,
  dimension_version integer NOT NULL,
  transform         text    NOT NULL DEFAULT 'identity'
                    CHECK (transform ~ '^(identity|lower|cents_to_units|lookup\([a-z_]+\)|derive\([a-z_]+\)|regex\(.+\))$'),
  effective_from    date    NOT NULL,
  PRIMARY KEY (source_kind, mapping_version, source_path, dimension_key),
  FOREIGN KEY (dimension_key, dimension_version) REFERENCES public.dimension_def (key, version)
);

-- ---------------------------------------------------------------------------
-- 2. Measures
-- ---------------------------------------------------------------------------
CREATE TABLE public.measure_def (
  key          text        PRIMARY KEY CHECK (key ~ '^[a-z][a-z0-9_]*$'),
  -- currency: in the row's own currency column; never summed across currencies.
  unit         text        NOT NULL CHECK (unit IN ('tokens', 'requests', 'messages', 'count', 'lines', 'currency', 'seconds')),
  -- additive: sums over every dimension, time included. semi_additive: sums
  -- across people and groups, not across time. non_additive: never summed.
  additivity   text        NOT NULL CHECK (additivity IN ('additive', 'semi_additive', 'non_additive')),
  aggregations text[]      NOT NULL CHECK (cardinality(aggregations) > 0
                                           AND aggregations <@ ARRAY['sum', 'min', 'max', 'avg', 'p50', 'p95']),
  description  text        NOT NULL CHECK (btrim(description) <> ''),
  created_at   timestamptz NOT NULL DEFAULT now(),
  -- Summing is allowed only for measures that can be summed.
  CHECK (additivity <> 'non_additive' OR NOT ('sum' = ANY (aggregations)))
);

CREATE TABLE public.measure_storage (
  measure_key text                 NOT NULL REFERENCES public.measure_def (key),
  grain       public.fact_grain    NOT NULL,
  location    public.fact_location NOT NULL,
  PRIMARY KEY (measure_key, grain)
);

CREATE TABLE public.measure_mapping (
  source_kind     text    NOT NULL CHECK (source_kind ~ '^[a-z0-9_]+$'),
  mapping_version integer NOT NULL CHECK (mapping_version >= 1),
  source_path     text    NOT NULL CHECK (btrim(source_path) <> ''),
  measure_key     text    NOT NULL REFERENCES public.measure_def (key),
  transform       text    NOT NULL DEFAULT 'identity'
                  CHECK (transform ~ '^(identity|cents_to_units|derive\([a-z_]+\))$'),
  effective_from  date    NOT NULL,
  PRIMARY KEY (source_kind, mapping_version, source_path, measure_key)
);

-- ---------------------------------------------------------------------------
-- 3. FX rates (v3.1 §5: cells stay in native currency; conversion only in reports)
-- ---------------------------------------------------------------------------
CREATE TABLE public.fx_rate (
  rate_date     date           NOT NULL,
  from_currency char(3)        NOT NULL CHECK (from_currency ~ '^[A-Z]{3}$'),
  to_currency   char(3)        NOT NULL CHECK (to_currency ~ '^[A-Z]{3}$'),
  -- 1 unit of from_currency = rate units of to_currency.
  rate          numeric(24,12) NOT NULL CHECK (rate > 0),
  -- Who published the rate, as a stable identifier (for example 'ecb' or a
  -- contract reference). Reports name the source they used.
  source        text           NOT NULL CHECK (source ~ '^[a-z0-9_.:-]+$'),
  source_url    text           CHECK (source_url IS NULL OR source_url ~ '^https://'),
  retrieved_at  timestamptz    NOT NULL,
  created_at    timestamptz    NOT NULL DEFAULT now(),
  PRIMARY KEY (rate_date, from_currency, to_currency, source),
  CHECK (from_currency <> to_currency)
);
-- Published rates are evidence: never edited or deleted.
CREATE TRIGGER fx_rate_immutable BEFORE UPDATE OR DELETE ON public.fx_rate
  FOR EACH ROW EXECUTE FUNCTION public.reject_mutation();

-- ---------------------------------------------------------------------------
-- 4. Privileges: reference data, readable by signed-in users, written by service_role
-- ---------------------------------------------------------------------------
DO $$
DECLARE t text;
BEGIN
  FOREACH t IN ARRAY ARRAY['dimension_def', 'dimension_storage', 'dimension_mapping',
                           'measure_def', 'measure_storage', 'measure_mapping', 'fx_rate'] LOOP
    EXECUTE format('ALTER TABLE public.%I ENABLE ROW LEVEL SECURITY', t);
    EXECUTE format('CREATE POLICY %I ON public.%I FOR SELECT TO authenticated USING (true)', t || '_select', t);
    EXECUTE format('REVOKE ALL ON public.%I FROM anon, authenticated', t);
    EXECUTE format('GRANT SELECT ON public.%I TO authenticated', t);
    EXECUTE format('GRANT ALL ON public.%I TO service_role', t);
  END LOOP;
END $$;

-- ---------------------------------------------------------------------------
-- 5. The standard set that exists today, and the Anthropic keys (mapping v2)
-- ---------------------------------------------------------------------------
INSERT INTO public.dimension_def (key, scope, data_type, enum_values, id_ref_entity, cardinality, pii_class, roles, effective_from, description) VALUES
  ('provider',            'standard', 'string', NULL, NULL,               'low',    'none',         '{filterable,groupable}', '2026-12-06', 'AI provider (anthropic)'),
  ('provider_account',    'standard', 'id_ref', NULL, 'provider_account', 'low',    'none',         '{filterable,groupable}', '2026-12-06', 'Account at the provider (an Anthropic organization)'),
  ('scope',               'standard', 'id_ref', NULL, 'provider_scope',   'medium', 'none',         '{filterable,groupable}', '2026-12-06', 'Provider scope: the workspace, or the organization when none is reported'),
  ('principal',           'standard', 'id_ref', NULL, 'principal',        'medium', 'pseudonymous', '{filterable,groupable}', '2026-12-06', 'Who authenticated: user, API key, service account or workload'),
  ('provider_model',      'standard', 'id_ref', NULL, 'provider_model',   'low',    'none',         '{filterable,groupable}', '2026-12-06', 'Model ID exactly as the provider reports it'),
  ('product',             'standard', 'string', NULL, NULL,               'low',    'none',         '{filterable,groupable}', '2026-12-06', 'Provider product (messages_api, claude_code, chat, ...)'),
  ('tool',                'standard', 'string', NULL, NULL,               'low',    'none',         '{filterable,groupable}', '2026-12-06', 'Peek offering the usage belongs to (api, claude_app, ...)'),
  ('service_tier',        'standard', 'string', NULL, NULL,               'low',    'none',         '{filterable,groupable}', '2026-12-06', 'Provider pricing tier; NULL when not grouped by'),
  ('cost_type',           'standard', 'string', NULL, NULL,               'low',    'none',         '{filterable,groupable}', '2026-12-06', 'Provider cost component; NULL means the combined total'),
  ('connector_id',        'standard', 'id_ref', NULL, 'connector',        'low',    'none',         '{filterable}',           '2026-12-06', 'Connector that loaded the row (provenance)'),
  ('source',              'standard', 'string', NULL, NULL,               'low',    'none',         '{filterable}',           '2026-12-06', 'Adapter that produced the row (provenance)'),
  ('partial',             'standard', 'bool',   NULL, NULL,               'low',    'none',         '{filterable}',           '2026-12-06', 'The bucket ends after the provider''s data_refreshed_at, so it may still change'),
  ('usage_missing',       'standard', 'bool',   NULL, NULL,               'low',    'none',         '{filterable}',           '2026-12-06', 'The cost API reported the group but the usage API did not'),
  ('backfilled_from',     'standard', 'string', NULL, NULL,               'low',    'none',         '{filterable}',           '2026-12-06', 'Table a fact was migrated from (provenance)'),
  ('anthropic.workspace_id', 'provider:anthropic', 'string', NULL, NULL,  'medium', 'none',         '{filterable,groupable}', '2026-12-06', 'Anthropic workspace ID (wrkspc_...)'),
  ('anthropic.api_key_id',   'provider:anthropic', 'string', NULL, NULL,  'medium', 'none',         '{filterable,groupable}', '2026-12-06', 'Anthropic API key ID (apikey_...)'),
  ('anthropic.actor_type',   'provider:anthropic', 'enum',
     ARRAY['user_actor', 'api_actor', 'service_account_actor', 'federated_actor'], NULL,
                                                                         'low',    'none',         '{filterable,groupable}', '2026-12-06', 'Kind of actor the analytics API reports'),
  ('anthropic.user_id',      'provider:anthropic', 'string', NULL, NULL,  'high',   'pseudonymous', '{filterable}',           '2026-12-06', 'Anthropic user ID (user_...)'),
  ('anthropic.actor_deleted','provider:anthropic', 'bool',   NULL, NULL,  'low',    'none',         '{filterable}',           '2026-12-06', 'The user has since been deleted at Anthropic'),
  ('anthropic.rbac_group_name','provider:anthropic','string', NULL, NULL, 'low',    'none',         '{filterable,groupable}', '2026-12-06', 'Claude Enterprise RBAC group of the user');

INSERT INTO public.dimension_storage (dimension_key, dimension_version, grain, location) VALUES
  ('provider', 1, 'usage_fact', 'column:provider'),                  ('provider', 1, 'cost_fact', 'column:provider'),
  ('provider_account', 1, 'usage_fact', 'column:provider_account_id'), ('provider_account', 1, 'cost_fact', 'column:provider_account_id'),
  ('scope', 1, 'usage_fact', 'column:scope_id'),                     ('scope', 1, 'cost_fact', 'column:scope_id'),
  ('principal', 1, 'usage_fact', 'column:principal_id'),             ('principal', 1, 'cost_fact', 'column:principal_id'),
  ('provider_model', 1, 'usage_fact', 'column:provider_model_id'),   ('provider_model', 1, 'cost_fact', 'column:provider_model_id'),
  ('product', 1, 'usage_fact', 'column:product'),                    ('product', 1, 'cost_fact', 'column:product'),
  ('tool', 1, 'usage_fact', 'column:tool'),
  ('service_tier', 1, 'cost_fact', 'column:service_tier'),
  ('cost_type', 1, 'cost_fact', 'column:cost_type'),
  ('connector_id', 1, 'usage_fact', 'attrs:connector_id'),           ('connector_id', 1, 'cost_fact', 'attrs:connector_id'),
  ('source', 1, 'usage_fact', 'attrs:source'),
  ('partial', 1, 'usage_fact', 'attrs:partial'),                     ('partial', 1, 'cost_fact', 'attrs:partial'),
  ('usage_missing', 1, 'usage_fact', 'attrs:usage_missing'),
  ('backfilled_from', 1, 'cost_fact', 'attrs:backfilled_from'),
  ('anthropic.workspace_id', 1, 'usage_fact', 'attrs:workspace_id'), ('anthropic.workspace_id', 1, 'cost_fact', 'column:workspace_external_id'),
  ('anthropic.api_key_id', 1, 'usage_fact', 'attrs:api_key_id'),     ('anthropic.api_key_id', 1, 'cost_fact', 'column:api_key_external_id'),
  ('anthropic.actor_type', 1, 'usage_fact', 'attrs:actor_type'),
  ('anthropic.user_id', 1, 'usage_fact', 'attrs:user_id'),
  ('anthropic.actor_deleted', 1, 'usage_fact', 'attrs:actor_deleted'),
  ('anthropic.rbac_group_name', 1, 'usage_fact', 'attrs:rbac_group_name');

-- Source paths are the API's own field names (analytics usage/cost and
-- List User Activity), as read by _shared/anthropic/normalize.ts.
INSERT INTO public.dimension_mapping (source_kind, mapping_version, source_path, dimension_key, dimension_version, transform, effective_from) VALUES
  ('anthropic_analytics_api', 2, 'group.actor',            'principal',               1, 'lookup(principal)',        '2026-12-06'),
  ('anthropic_analytics_api', 2, 'group.actor.type',       'anthropic.actor_type',    1, 'identity',                 '2026-12-06'),
  ('anthropic_analytics_api', 2, 'group.actor.user_id',    'anthropic.user_id',       1, 'identity',                 '2026-12-06'),
  ('anthropic_analytics_api', 2, 'group.actor.deleted',    'anthropic.actor_deleted', 1, 'identity',                 '2026-12-06'),
  ('anthropic_analytics_api', 2, 'group.model',            'provider_model',          1, 'lookup(provider_model)',   '2026-12-06'),
  ('anthropic_analytics_api', 2, 'group.product',          'product',                 1, 'identity',                 '2026-12-06'),
  ('anthropic_analytics_api', 2, 'group.product',          'tool',                    1, 'derive(tool_for_product)', '2026-12-06'),
  ('anthropic_analytics_api', 2, 'group.workspace_id',     'scope',                   1, 'lookup(provider_scope)',   '2026-12-06'),
  ('anthropic_analytics_api', 2, 'group.workspace_id',     'anthropic.workspace_id',  1, 'identity',                 '2026-12-06'),
  ('anthropic_analytics_api', 2, 'group.api_key_id',       'anthropic.api_key_id',    1, 'identity',                 '2026-12-06'),
  ('anthropic_analytics_api', 2, 'ending_at',              'partial',                 1, 'derive(after_data_refreshed_at)', '2026-12-06'),
  ('anthropic_enterprise_activity', 2, 'user.email_address', 'principal',             1, 'lookup(principal)',        '2026-12-06'),
  ('anthropic_enterprise_activity', 2, 'user.id',          'anthropic.user_id',       1, 'identity',                 '2026-12-06'),
  ('anthropic_enterprise_activity', 2, 'rbac_group_name',  'anthropic.rbac_group_name', 1, 'identity',               '2026-12-06');

INSERT INTO public.measure_def (key, unit, additivity, aggregations, description) VALUES
  ('input_tokens',          'tokens',   'additive',      '{sum,min,max,avg}', 'Input tokens not read from or written to the cache'),
  ('output_tokens',         'tokens',   'additive',      '{sum,min,max,avg}', 'Output tokens'),
  ('cache_read_tokens',     'tokens',   'additive',      '{sum,min,max,avg}', 'Input tokens read from the prompt cache'),
  ('cache_write_5m_tokens', 'tokens',   'additive',      '{sum,min,max,avg}', 'Input tokens written to the 5-minute prompt cache'),
  ('cache_write_1h_tokens', 'tokens',   'additive',      '{sum,min,max,avg}', 'Input tokens written to the 1-hour prompt cache'),
  ('cache_write_tokens',    'tokens',   'additive',      '{sum,min,max,avg}', 'Both cache writes; reported only when both parts are'),
  ('web_search_requests',   'requests', 'additive',      '{sum,min,max,avg}', 'Server-side web search requests'),
  ('requests',              'requests', 'additive',      '{sum,min,max,avg}', 'Model requests'),
  ('messages',              'messages', 'additive',      '{sum,min,max,avg}', 'Messages sent in Claude apps (chat, cowork)'),
  ('amount',                'currency', 'additive',      '{sum,min,max,avg}', 'Reported cost in the row''s currency (Anthropic: post-discount, pre-credit)'),
  ('list_amount',           'currency', 'additive',      '{sum,min,max,avg}', 'Reported cost at list price, in the row''s currency'),
  ('claude_code_commits',       'count', 'additive',     '{sum,min,max,avg}', 'Commits made with Claude Code'),
  ('claude_code_pull_requests', 'count', 'additive',     '{sum,min,max,avg}', 'Pull requests made with Claude Code'),
  -- Distinct per user and day: a session spanning midnight counts on both days.
  ('claude_code_sessions',      'count', 'semi_additive','{sum,min,max,avg}', 'Distinct Claude Code sessions per user per day'),
  ('claude_code_lines_added',   'lines', 'additive',     '{sum,min,max,avg}', 'Lines added with Claude Code'),
  ('claude_code_lines_removed', 'lines', 'additive',     '{sum,min,max,avg}', 'Lines removed with Claude Code'),
  ('claude_code_tool_accepts',  'count', 'additive',     '{sum,min,max,avg}', 'Claude Code tool actions accepted'),
  ('claude_code_tool_rejects',  'count', 'additive',     '{sum,min,max,avg}', 'Claude Code tool actions rejected'),
  ('web_search_count',          'count', 'additive',     '{sum,min,max,avg}', 'Web searches in Claude apps (Enterprise activity)');

INSERT INTO public.measure_storage (measure_key, grain, location) VALUES
  ('input_tokens', 'usage_fact', 'column:input_tokens'),
  ('output_tokens', 'usage_fact', 'column:output_tokens'),
  ('cache_read_tokens', 'usage_fact', 'column:cache_read_tokens'),
  ('cache_write_5m_tokens', 'usage_fact', 'column:cache_write_5m_tokens'),
  ('cache_write_1h_tokens', 'usage_fact', 'column:cache_write_1h_tokens'),
  ('cache_write_tokens', 'usage_fact', 'column:cache_write_tokens'),
  ('web_search_requests', 'usage_fact', 'column:web_search_requests'),
  ('requests', 'usage_fact', 'column:requests'),
  ('messages', 'usage_fact', 'column:messages'),
  ('amount', 'cost_fact', 'column:amount'),
  ('list_amount', 'cost_fact', 'column:list_amount'),
  ('claude_code_commits', 'usage_fact', 'attrs:claude_code.commits'),
  ('claude_code_pull_requests', 'usage_fact', 'attrs:claude_code.pull_requests'),
  ('claude_code_sessions', 'usage_fact', 'attrs:claude_code.sessions'),
  ('claude_code_lines_added', 'usage_fact', 'attrs:claude_code.lines_added'),
  ('claude_code_lines_removed', 'usage_fact', 'attrs:claude_code.lines_removed'),
  ('claude_code_tool_accepts', 'usage_fact', 'attrs:claude_code.tool_accepts'),
  ('claude_code_tool_rejects', 'usage_fact', 'attrs:claude_code.tool_rejects'),
  ('web_search_count', 'usage_fact', 'attrs:web_search_count');

INSERT INTO public.measure_mapping (source_kind, mapping_version, source_path, measure_key, transform, effective_from) VALUES
  ('anthropic_analytics_api', 2, 'usage.uncached_input_tokens',                    'input_tokens',          'identity',       '2026-12-06'),
  ('anthropic_analytics_api', 2, 'usage.output_tokens',                            'output_tokens',         'identity',       '2026-12-06'),
  ('anthropic_analytics_api', 2, 'usage.cache_read_input_tokens',                  'cache_read_tokens',     'identity',       '2026-12-06'),
  ('anthropic_analytics_api', 2, 'usage.cache_creation.ephemeral_5m_input_tokens', 'cache_write_5m_tokens', 'identity',       '2026-12-06'),
  ('anthropic_analytics_api', 2, 'usage.cache_creation.ephemeral_1h_input_tokens', 'cache_write_1h_tokens', 'identity',       '2026-12-06'),
  ('anthropic_analytics_api', 2, 'usage.cache_creation',                           'cache_write_tokens',    'derive(sum_when_both_reported)', '2026-12-06'),
  ('anthropic_analytics_api', 2, 'usage.server_tool_use.web_search_requests',      'web_search_requests',   'identity',       '2026-12-06'),
  ('anthropic_analytics_api', 2, 'usage.requests',                                 'requests',              'identity',       '2026-12-06'),
  ('anthropic_analytics_api', 2, 'cost.amount',                                    'amount',                'cents_to_units', '2026-12-06'),
  ('anthropic_analytics_api', 2, 'cost.list_amount',                               'list_amount',           'cents_to_units', '2026-12-06'),
  ('anthropic_enterprise_activity', 2, 'chat_metrics.message_count',                         'messages', 'derive(sum_app_messages)', '2026-12-06'),
  ('anthropic_enterprise_activity', 2, 'cowork_metrics.message_count',                       'messages', 'derive(sum_app_messages)', '2026-12-06'),
  ('anthropic_enterprise_activity', 2, 'chat_cowork_unified_metrics.message_count',          'messages', 'derive(sum_app_messages)', '2026-12-06'),
  ('anthropic_enterprise_activity', 2, 'claude_code_metrics.core_metrics.commit_count',      'claude_code_commits',       'identity', '2026-12-06'),
  ('anthropic_enterprise_activity', 2, 'claude_code_metrics.core_metrics.pull_request_count','claude_code_pull_requests', 'identity', '2026-12-06'),
  ('anthropic_enterprise_activity', 2, 'claude_code_metrics.core_metrics.distinct_session_count', 'claude_code_sessions', 'identity', '2026-12-06'),
  ('anthropic_enterprise_activity', 2, 'claude_code_metrics.core_metrics.lines_of_code.added_count',   'claude_code_lines_added',   'identity', '2026-12-06'),
  ('anthropic_enterprise_activity', 2, 'claude_code_metrics.core_metrics.lines_of_code.removed_count', 'claude_code_lines_removed', 'identity', '2026-12-06'),
  ('anthropic_enterprise_activity', 2, 'claude_code_metrics.tool_actions.accepted_count',    'claude_code_tool_accepts',  'derive(sum_tool_actions)', '2026-12-06'),
  ('anthropic_enterprise_activity', 2, 'claude_code_metrics.tool_actions.rejected_count',    'claude_code_tool_rejects',  'derive(sum_tool_actions)', '2026-12-06'),
  ('anthropic_enterprise_activity', 2, 'web_search_count',                                   'web_search_count',          'identity', '2026-12-06');

-- ---------------------------------------------------------------------------
-- 6. Unregistered attrs keys, per organization (row level security applies)
-- ---------------------------------------------------------------------------
CREATE VIEW public.attrs_unregistered WITH (security_invoker = true) AS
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
)
SELECT s.org_id, s.grain, s.source_kind, s.attr_key, s.mapping_version, count(*) AS row_count
FROM seen s
WHERE NOT EXISTS (SELECT 1 FROM registered r WHERE r.grain = s.grain AND r.attr_key = s.attr_key)
GROUP BY s.org_id, s.grain, s.source_kind, s.attr_key, s.mapping_version;
REVOKE ALL ON public.attrs_unregistered FROM anon, authenticated;
GRANT SELECT ON public.attrs_unregistered TO authenticated, service_role;
