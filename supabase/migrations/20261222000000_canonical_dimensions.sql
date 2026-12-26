-- Migration: Phase 1 W1, PRs 1.1 and 1.2. Canonical provider dimensions and principals.
--
-- See docs/architecture/phase-1-implementation-plan.md (W1) and
-- target-architecture-v3.md §4. Adds:
--   provider_account   one account at a provider (an Anthropic organization)
--   provider_scope     the account's organization and workspaces (a tree)
--   scope_ancestor     closure table of provider_scope (maintained by trigger)
--   model              canonical model catalogue (global)
--   provider_model     model IDs exactly as a provider reports them (global)
--   price_entry        list prices per model x measure x tier, versioned by date (global)
-- And renames identity -> principal, the architecture's name for anything that
-- consumes AI under its own credential. A view named identity keeps the S3
-- and connector RPCs and the UI working unchanged.
--
-- Deliberately NOT in this migration (each is a later W1 PR):
--   * principal.provider_account_id. Principals are still unique per vendor
--     party; scoping them per provider account changes pilot_ingest's conflict
--     key and lands with normaliser v2 (PR 1.5).
--   * consumption.scope_id / model_id and usage_fact / cost_fact (PR 1.3).
--   * Price data. price_entry starts empty: every row must cite its source URL
--     and retrieval date, and list prices are loaded only from Anthropic's
--     published pricing page after PoC P2 (list vs contracted cost).

CREATE EXTENSION IF NOT EXISTS btree_gist WITH SCHEMA extensions;

-- ---------------------------------------------------------------------------
-- 1. provider_account
-- ---------------------------------------------------------------------------
CREATE TABLE public.provider_account (
  org_id              text        NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
  id                  uuid        NOT NULL DEFAULT gen_random_uuid(),
  party_id            uuid        NOT NULL,
  provider            text        NOT NULL CHECK (provider IN ('anthropic')),
  -- The provider's own ID for the account (Anthropic: GET /v1/organizations/me -> id).
  -- NULL until a probe has returned it.
  external_account_id text        CHECK (external_account_id IS NULL OR btrim(external_account_id) <> ''),
  display_name        text,
  created_at          timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (org_id, id),
  UNIQUE (org_id, provider, external_account_id),
  FOREIGN KEY (org_id, party_id) REFERENCES public.party (org_id, id)
);

-- provider and party never change; the external ID may only be learned (NULL -> value).
CREATE OR REPLACE FUNCTION public.provider_account_guard()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = ''
AS $$
BEGIN
  IF NEW.provider IS DISTINCT FROM OLD.provider OR NEW.party_id IS DISTINCT FROM OLD.party_id THEN
    RAISE EXCEPTION 'a provider account''s provider and vendor cannot change' USING ERRCODE = '23514';
  END IF;
  IF OLD.external_account_id IS NOT NULL AND NEW.external_account_id IS DISTINCT FROM OLD.external_account_id THEN
    RAISE EXCEPTION 'provider account % already has external ID %', OLD.id, OLD.external_account_id
      USING ERRCODE = '23514';
  END IF;
  RETURN NEW;
END;
$$;
CREATE TRIGGER provider_account_guard BEFORE UPDATE ON public.provider_account
  FOR EACH ROW EXECUTE FUNCTION public.provider_account_guard();

ALTER TABLE public.connector ADD COLUMN provider_account_id uuid;
ALTER TABLE public.connector ADD CONSTRAINT connector_provider_account_fk
  FOREIGN KEY (org_id, provider_account_id) REFERENCES public.provider_account (org_id, id);
CREATE INDEX connector_provider_account_idx ON public.connector (org_id, provider_account_id);

-- ---------------------------------------------------------------------------
-- 2. provider_scope and its closure table
-- ---------------------------------------------------------------------------
-- Anthropic: one organization scope per account, workspaces beneath it.
-- Other kinds (for example OpenAI projects) are added with their provider.
CREATE TABLE public.provider_scope (
  org_id              text        NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
  id                  uuid        NOT NULL DEFAULT gen_random_uuid(),
  provider_account_id uuid        NOT NULL,
  kind                text        NOT NULL CHECK (kind IN ('organization', 'workspace')),
  external_id         text        CHECK (external_id IS NULL OR btrim(external_id) <> ''),
  name                text,
  parent_id           uuid,
  created_at          timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (org_id, id),
  FOREIGN KEY (org_id, provider_account_id) REFERENCES public.provider_account (org_id, id) ON DELETE CASCADE,
  FOREIGN KEY (org_id, parent_id) REFERENCES public.provider_scope (org_id, id),
  -- The organization is the root; everything else has a parent.
  CHECK ((kind = 'organization') = (parent_id IS NULL)),
  -- Below the root, a scope is only known by its provider ID.
  CHECK (kind = 'organization' OR external_id IS NOT NULL),
  UNIQUE (org_id, provider_account_id, kind, external_id)
);
CREATE UNIQUE INDEX provider_scope_one_root_uidx ON public.provider_scope (org_id, provider_account_id)
  WHERE kind = 'organization';
CREATE INDEX provider_scope_parent_idx ON public.provider_scope (org_id, parent_id);

CREATE TABLE public.scope_ancestor (
  org_id        text    NOT NULL,
  ancestor_id   uuid    NOT NULL,
  descendant_id uuid    NOT NULL,
  depth         integer NOT NULL CHECK (depth >= 0),
  PRIMARY KEY (org_id, ancestor_id, descendant_id),
  FOREIGN KEY (org_id, ancestor_id)   REFERENCES public.provider_scope (org_id, id) ON DELETE CASCADE,
  FOREIGN KEY (org_id, descendant_id) REFERENCES public.provider_scope (org_id, id) ON DELETE CASCADE,
  CHECK ((depth = 0) = (ancestor_id = descendant_id))
);
CREATE INDEX scope_ancestor_descendant_idx ON public.scope_ancestor (org_id, descendant_id);

-- A parent must belong to the same provider account.
CREATE OR REPLACE FUNCTION public.provider_scope_check_parent()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = ''
AS $$
BEGIN
  IF NEW.parent_id IS NOT NULL AND NOT EXISTS (
       SELECT 1 FROM public.provider_scope p
       WHERE p.org_id = NEW.org_id AND p.id = NEW.parent_id
         AND p.provider_account_id = NEW.provider_account_id) THEN
    RAISE EXCEPTION 'a scope''s parent must be in the same provider account' USING ERRCODE = '23514';
  END IF;
  RETURN NEW;
END;
$$;
CREATE TRIGGER provider_scope_check_parent BEFORE INSERT ON public.provider_scope
  FOR EACH ROW EXECUTE FUNCTION public.provider_scope_check_parent();

-- Scopes do not move: the closure table is written once, on insert. Only the
-- display name may change.
CREATE OR REPLACE FUNCTION public.provider_scope_guard()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = ''
AS $$
BEGIN
  IF NEW.provider_account_id IS DISTINCT FROM OLD.provider_account_id OR NEW.kind IS DISTINCT FROM OLD.kind
     OR NEW.parent_id IS DISTINCT FROM OLD.parent_id
     OR (OLD.external_id IS NOT NULL AND NEW.external_id IS DISTINCT FROM OLD.external_id) THEN
    RAISE EXCEPTION 'a scope cannot move or change identity; only its name can change' USING ERRCODE = '23514';
  END IF;
  RETURN NEW;
END;
$$;
CREATE TRIGGER provider_scope_guard BEFORE UPDATE ON public.provider_scope
  FOR EACH ROW EXECUTE FUNCTION public.provider_scope_guard();

CREATE OR REPLACE FUNCTION public.provider_scope_closure()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = ''
AS $$
BEGIN
  INSERT INTO public.scope_ancestor (org_id, ancestor_id, descendant_id, depth)
  VALUES (NEW.org_id, NEW.id, NEW.id, 0);
  IF NEW.parent_id IS NOT NULL THEN
    INSERT INTO public.scope_ancestor (org_id, ancestor_id, descendant_id, depth)
    SELECT a.org_id, a.ancestor_id, NEW.id, a.depth + 1
    FROM public.scope_ancestor a
    WHERE a.org_id = NEW.org_id AND a.descendant_id = NEW.parent_id;
  END IF;
  RETURN NULL;
END;
$$;
CREATE TRIGGER provider_scope_closure AFTER INSERT ON public.provider_scope
  FOR EACH ROW EXECUTE FUNCTION public.provider_scope_closure();

-- Every account has its organization scope from the start.
CREATE OR REPLACE FUNCTION public.provider_account_root_scope()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = ''
AS $$
BEGIN
  INSERT INTO public.provider_scope (org_id, provider_account_id, kind, external_id, name)
  VALUES (NEW.org_id, NEW.id, 'organization', NEW.external_account_id, NEW.display_name);
  RETURN NULL;
END;
$$;
CREATE TRIGGER provider_account_root_scope AFTER INSERT ON public.provider_account
  FOR EACH ROW EXECUTE FUNCTION public.provider_account_root_scope();

-- The root scope learns the account's external ID with the account.
CREATE OR REPLACE FUNCTION public.provider_account_sync_root()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = ''
AS $$
BEGIN
  UPDATE public.provider_scope
     SET external_id = NEW.external_account_id
   WHERE org_id = NEW.org_id AND provider_account_id = NEW.id AND kind = 'organization' AND external_id IS NULL;
  RETURN NULL;
END;
$$;
CREATE TRIGGER provider_account_sync_root AFTER UPDATE OF external_account_id ON public.provider_account
  FOR EACH ROW WHEN (OLD.external_account_id IS NULL AND NEW.external_account_id IS NOT NULL)
  EXECUTE FUNCTION public.provider_account_sync_root();

-- ---------------------------------------------------------------------------
-- 3. Model catalogue and list prices (global reference data)
-- ---------------------------------------------------------------------------
CREATE TABLE public.model (
  id           text        PRIMARY KEY CHECK (id ~ '^[a-z0-9][a-z0-9._-]*$'),
  vendor       text        NOT NULL CHECK (vendor IN ('anthropic')),
  display_name text        NOT NULL CHECK (btrim(display_name) <> ''),
  created_at   timestamptz NOT NULL DEFAULT now()
);

-- A model ID exactly as the provider's API reports it (a dated snapshot or an
-- alias). model_id is NULL until someone maps it; nothing guesses the mapping.
CREATE TABLE public.provider_model (
  provider          text        NOT NULL CHECK (provider IN ('anthropic')),
  provider_model_id text        NOT NULL CHECK (btrim(provider_model_id) <> ''),
  model_id          text        REFERENCES public.model (id),
  first_seen_at     timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (provider, provider_model_id)
);

-- One list price per model x measure x tier x currency for any date. Rows are
-- versioned, never edited: a price change closes the open row (sets the upper
-- bound once) and inserts a new one.
CREATE TABLE public.price_entry (
  id           uuid          PRIMARY KEY DEFAULT gen_random_uuid(),
  model_id     text          NOT NULL REFERENCES public.model (id),
  measure      text          NOT NULL CHECK (measure IN (
                 'input_tokens', 'output_tokens', 'cache_read_tokens',
                 'cache_write_5m_tokens', 'cache_write_1h_tokens', 'web_search_requests')),
  -- The provider's own name for the pricing variant, as on its pricing page
  -- (for example 'standard' or 'batch'). Not an enumeration on purpose.
  tier         text          NOT NULL DEFAULT 'standard' CHECK (tier ~ '^[a-z0-9_]+$'),
  unit_price   numeric(20,10) NOT NULL CHECK (unit_price >= 0),
  -- unit_price is per this many units of the measure (1000000 tokens, 1000 requests).
  per_quantity bigint        NOT NULL CHECK (per_quantity > 0),
  currency     char(3)       NOT NULL CHECK (currency ~ '^[A-Z]{3}$'),
  effective    daterange     NOT NULL CHECK (NOT isempty(effective) AND NOT lower_inf(effective)),
  source_url   text          NOT NULL CHECK (source_url ~ '^https://'),
  retrieved_on date          NOT NULL,
  created_at   timestamptz   NOT NULL DEFAULT now(),
  EXCLUDE USING gist (model_id WITH =, measure WITH =, tier WITH =, currency WITH =, effective WITH &&)
);

CREATE OR REPLACE FUNCTION public.price_entry_guard()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = ''
AS $$
BEGIN
  IF TG_OP = 'DELETE' THEN
    RAISE EXCEPTION 'price entries are versioned, not deleted; close the range instead' USING ERRCODE = '23514';
  END IF;
  -- The only change allowed: closing an open-ended range.
  IF (to_jsonb(NEW) - 'effective') IS DISTINCT FROM (to_jsonb(OLD) - 'effective')
     OR lower(NEW.effective) IS DISTINCT FROM lower(OLD.effective)
     OR lower_inc(NEW.effective) IS DISTINCT FROM lower_inc(OLD.effective)
     OR NOT upper_inf(OLD.effective)
     OR upper_inf(NEW.effective) THEN
    RAISE EXCEPTION 'a price entry can only have its open range closed' USING ERRCODE = '23514';
  END IF;
  RETURN NEW;
END;
$$;
CREATE TRIGGER price_entry_guard BEFORE UPDATE OR DELETE ON public.price_entry
  FOR EACH ROW EXECUTE FUNCTION public.price_entry_guard();

-- ---------------------------------------------------------------------------
-- 4. identity -> principal
-- ---------------------------------------------------------------------------
-- Kinds from target-architecture-v3 §4.3. 'shared_key' is retired: whether a
-- key is shared between people is a property of its binding (W3), not of the
-- principal. Anthropic API keys become 'api_key'.
ALTER TABLE public.identity RENAME TO principal;
ALTER TABLE public.principal DROP CONSTRAINT identity_kind_check;
UPDATE public.principal SET kind = 'api_key' WHERE kind = 'shared_key';
ALTER TABLE public.principal ADD CONSTRAINT principal_kind_check CHECK (kind IN (
  'user', 'api_key', 'service_account', 'workload_identity', 'gateway_key', 'ingest_token'));

ALTER POLICY identity_select ON public.principal RENAME TO principal_select;
ALTER POLICY identity_insert ON public.principal RENAME TO principal_insert;
ALTER POLICY identity_update ON public.principal RENAME TO principal_update;
ALTER POLICY identity_delete ON public.principal RENAME TO principal_delete;

-- Compatibility: the S3 and connector RPCs, tests and UI use "identity".
-- A simple view is auto-updatable (INSERT ... ON CONFLICT included), and
-- security_invoker keeps principal's row level security in force.
CREATE VIEW public.identity WITH (security_invoker = true) AS
SELECT org_id, id, person_id, party_id, external_subject, subject_key, kind,
       evidence, confidence, valid_from, valid_to, created_at
FROM public.principal;
REVOKE ALL ON public.identity FROM anon, authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE ON public.identity TO authenticated;
GRANT ALL ON public.identity TO service_role;
REVOKE ALL ON public.principal FROM anon;

-- ---------------------------------------------------------------------------
-- 5. Row level security: members read; writes only through RPCs or service_role
-- ---------------------------------------------------------------------------
ALTER TABLE public.provider_account ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.provider_scope   ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.scope_ancestor   ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.model            ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.provider_model   ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.price_entry      ENABLE ROW LEVEL SECURITY;

CREATE POLICY provider_account_select ON public.provider_account FOR SELECT TO authenticated
  USING (public.is_org_member(org_id));
CREATE POLICY provider_scope_select ON public.provider_scope FOR SELECT TO authenticated
  USING (public.is_org_member(org_id));
CREATE POLICY scope_ancestor_select ON public.scope_ancestor FOR SELECT TO authenticated
  USING (public.is_org_member(org_id));
-- Reference data is the same for every tenant.
CREATE POLICY model_select          ON public.model          FOR SELECT TO authenticated USING (true);
CREATE POLICY provider_model_select ON public.provider_model FOR SELECT TO authenticated USING (true);
CREATE POLICY price_entry_select    ON public.price_entry    FOR SELECT TO authenticated USING (true);

REVOKE ALL ON public.provider_account, public.provider_scope, public.scope_ancestor,
  public.model, public.provider_model, public.price_entry FROM anon, authenticated;
GRANT SELECT ON public.provider_account, public.provider_scope, public.scope_ancestor,
  public.model, public.provider_model, public.price_entry TO authenticated;
GRANT ALL ON public.provider_account, public.provider_scope, public.scope_ancestor,
  public.model, public.provider_model, public.price_entry TO service_role;

-- ---------------------------------------------------------------------------
-- 6. Linking connectors to provider accounts
-- ---------------------------------------------------------------------------
-- Finds or creates the provider account a connector reads from. Accounts are
-- matched by the provider's account ID; without one, each connector gets its
-- own account until a probe returns the ID. Internal: no EXECUTE grant.
CREATE OR REPLACE FUNCTION public.connector_link_account(p_org_id text, p_connector_id uuid)
RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  cn        public.connector%ROWTYPE;
  v_account uuid;
  v_current text;
  v_party   uuid;
BEGIN
  SELECT * INTO cn FROM public.connector WHERE org_id = p_org_id AND id = p_connector_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'connector not found in this organization' USING ERRCODE = '23503';
  END IF;

  IF cn.provider_account_id IS NOT NULL THEN
    SELECT external_account_id INTO v_current FROM public.provider_account
    WHERE org_id = p_org_id AND id = cn.provider_account_id;
    IF cn.external_org_id IS NULL OR v_current IS NOT DISTINCT FROM cn.external_org_id THEN
      RETURN cn.provider_account_id;
    END IF;
    IF v_current IS NOT NULL THEN
      -- The same credential now reports a different organization: refuse rather
      -- than silently mixing two accounts' data.
      RAISE EXCEPTION 'connector % belongs to provider account % but the provider reported %',
        p_connector_id, v_current, cn.external_org_id USING ERRCODE = '23514';
    END IF;
    -- The account ID is learned now. If another account already has it, the
    -- accounts must be merged by hand; until then this connector keeps its own.
    IF NOT EXISTS (SELECT 1 FROM public.provider_account
                   WHERE org_id = p_org_id AND provider = cn.provider AND external_account_id = cn.external_org_id) THEN
      UPDATE public.provider_account SET external_account_id = cn.external_org_id
      WHERE org_id = p_org_id AND id = cn.provider_account_id;
    END IF;
    RETURN cn.provider_account_id;
  END IF;

  IF cn.external_org_id IS NOT NULL THEN
    SELECT id INTO v_account FROM public.provider_account
    WHERE org_id = p_org_id AND provider = cn.provider AND external_account_id = cn.external_org_id;
  END IF;
  IF v_account IS NULL THEN
    v_party := public.pilot_party(p_org_id, 'Anthropic', 'provider');
    INSERT INTO public.provider_account (org_id, party_id, provider, external_account_id)
    VALUES (p_org_id, v_party, cn.provider, cn.external_org_id)
    RETURNING id INTO v_account;
  END IF;
  UPDATE public.connector SET provider_account_id = v_account WHERE org_id = p_org_id AND id = p_connector_id;
  RETURN v_account;
END;
$$;
REVOKE ALL ON FUNCTION public.connector_link_account(text, uuid) FROM PUBLIC;

-- Workspaces the analytics API has reported (consumption.attrs.workspace_id),
-- under the organization scope of the connector's account. Idempotent.
CREATE OR REPLACE FUNCTION public.backfill_reported_workspaces(p_org_id text)
RETURNS integer
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  n integer;
BEGIN
  INSERT INTO public.provider_scope (org_id, provider_account_id, kind, external_id, parent_id)
  SELECT DISTINCT cn.org_id, cn.provider_account_id, 'workspace', c.attrs ->> 'workspace_id', root.id
  FROM public.consumption c
  JOIN public.connector cn
    ON cn.org_id = c.org_id AND cn.id::text = c.attrs ->> 'connector_id'
  JOIN public.provider_scope root
    ON root.org_id = cn.org_id AND root.provider_account_id = cn.provider_account_id AND root.kind = 'organization'
  WHERE c.org_id = p_org_id AND c.source_kind = 'anthropic_analytics_api'
    AND coalesce(btrim(c.attrs ->> 'workspace_id'), '') <> ''
  ON CONFLICT (org_id, provider_account_id, kind, external_id) DO NOTHING;
  GET DIAGNOSTICS n = ROW_COUNT;
  RETURN n;
END;
$$;
REVOKE ALL ON FUNCTION public.backfill_reported_workspaces(text) FROM PUBLIC;

-- Backfill existing connectors, then require the link.
DO $$
DECLARE r record;
BEGIN
  FOR r IN SELECT org_id, id FROM public.connector ORDER BY org_id, created_at, id LOOP
    PERFORM public.connector_link_account(r.org_id, r.id);
  END LOOP;
  FOR r IN SELECT DISTINCT org_id FROM public.connector LOOP
    PERFORM public.backfill_reported_workspaces(r.org_id);
  END LOOP;
END $$;
ALTER TABLE public.connector ALTER COLUMN provider_account_id SET NOT NULL;

-- connector_register: same contract as before. A new connector is created with
-- its provider account; a known one may learn its account ID. The audit event
-- now names the account.
CREATE OR REPLACE FUNCTION public.connector_register(
  p_org_id text, p_provider text, p_family text, p_name text, p_auth_type text,
  p_key_fingerprint text, p_key_sha256 text, p_external_org_id text, p_capabilities jsonb)
RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_id      uuid;
  v_status  text;
  v_account uuid;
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

  -- One registration per credential at a time, so two concurrent probes of a
  -- new key cannot both create an account.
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

-- Workspaces reported by the analytics API become scopes as their usage lands
-- (same transaction as connector_ingest). SECURITY DEFINER because scopes have
-- no write grant; the join keeps it inside the row's own organization.
CREATE OR REPLACE FUNCTION public.consumption_reported_workspace()
RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  INSERT INTO public.provider_scope (org_id, provider_account_id, kind, external_id, parent_id)
  SELECT cn.org_id, cn.provider_account_id, 'workspace', btrim(NEW.attrs ->> 'workspace_id'), root.id
  FROM public.connector cn
  JOIN public.provider_scope root
    ON root.org_id = cn.org_id AND root.provider_account_id = cn.provider_account_id AND root.kind = 'organization'
  WHERE cn.org_id = NEW.org_id AND cn.id::text = NEW.attrs ->> 'connector_id'
  ON CONFLICT (org_id, provider_account_id, kind, external_id) DO NOTHING;
  RETURN NULL;
END;
$$;
REVOKE ALL ON FUNCTION public.consumption_reported_workspace() FROM PUBLIC;
CREATE TRIGGER consumption_reported_workspace AFTER INSERT ON public.consumption
  FOR EACH ROW WHEN (NEW.source_kind = 'anthropic_analytics_api'
                     AND coalesce(btrim(NEW.attrs ->> 'workspace_id'), '') <> '')
  EXECUTE FUNCTION public.consumption_reported_workspace();
