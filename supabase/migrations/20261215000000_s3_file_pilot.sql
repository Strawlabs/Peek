-- Migration: S3 file-first pilot ledger
--
-- The minimum subset of the six-layer, FOCUS-aligned billing model needed to
-- run one pilot from files (see docs/architecture/s3-file-pilot.md):
--
--   L0 evidence     raw_manifest (+ private storage bucket 'pilot-files')
--   L1 commercial   party, billing_account, contract, offering, price_component, entitlement
--   L2 charges      invoice, charge            (the invoice is the authority for money)
--   L3 consumption  consumption                (daily grain, no money)
--   identity        person, identity           (matched by email)
--   L4 assignment   cost_assignment            (direct | proportional | unassigned)
--   L5 semantics    report_snapshot, audit_events (append-only, hash-chained)
--
-- Rules enforced here:
--   * every table has org_id -> organizations, composite (org_id, id) keys and
--     composite foreign keys, so a row can never point into another tenant;
--   * RLS follows S1: members read via is_org_member(), owners/admins write via
--     has_org_role(); audit_events and report_snapshot are never updated;
--   * money is numeric with an explicit ISO currency on every amount;
--   * conservation: each invoice's charges sum to its total, and each charge's
--     assignments (per run) sum to the charge's effective cost. Both are
--     DEFERRABLE constraint triggers, checked at commit.

-- ---------------------------------------------------------------------------
-- 0. S1 kept an owner-only DELETE on requests for the demo reset. Telemetry is
--    evidence: remove it now that the demo seeding is gone.
-- ---------------------------------------------------------------------------
DROP POLICY IF EXISTS requests_delete ON public.requests;

-- ---------------------------------------------------------------------------
-- 1. L0 evidence
-- ---------------------------------------------------------------------------
CREATE TABLE public.raw_manifest (
  org_id          text        NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
  id              uuid        NOT NULL DEFAULT gen_random_uuid(),
  source_kind     text        NOT NULL CHECK (source_kind IN (
                    'generic_invoice_csv', 'claude_team_spend_csv',
                    'chatgpt_workspace_users_csv', 'seat_inventory_csv')),
  schema_version  text        NOT NULL,
  file_name       text        NOT NULL,
  media_type      text,
  storage_bucket  text        NOT NULL DEFAULT 'pilot-files',
  storage_path    text,
  sha256          text        NOT NULL CHECK (sha256 ~ '^[0-9a-f]{64}$'),
  byte_size       bigint      CHECK (byte_size >= 0),
  row_count       integer     CHECK (row_count >= 0),
  period_start    date,
  period_end      date,
  status          text        NOT NULL CHECK (status IN ('loaded', 'rejected')),
  errors          jsonb       NOT NULL DEFAULT '[]',
  warnings        jsonb       NOT NULL DEFAULT '[]',
  summary         jsonb       NOT NULL DEFAULT '{}',
  uploaded_by     uuid        DEFAULT auth.uid(),
  received_at     timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (org_id, id),
  -- Files live under '<org_id>/...' so storage policies can scope them.
  CHECK (storage_path IS NULL OR split_part(storage_path, '/', 1) = org_id),
  CHECK (period_end IS NULL OR period_start IS NULL OR period_end >= period_start)
);
-- The same file is loaded at most once per org.
CREATE UNIQUE INDEX raw_manifest_loaded_uidx ON public.raw_manifest (org_id, sha256) WHERE status = 'loaded';

-- ---------------------------------------------------------------------------
-- 2. L1 commercial
-- ---------------------------------------------------------------------------
CREATE TABLE public.party (
  org_id     text        NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
  id         uuid        NOT NULL DEFAULT gen_random_uuid(),
  name       text        NOT NULL CHECK (btrim(name) <> ''),
  roles      text[]      NOT NULL DEFAULT '{}'
             CHECK (roles <@ ARRAY['publisher', 'provider', 'invoice_issuer', 'reseller', 'customer_entity']::text[]),
  created_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (org_id, id)
);
CREATE UNIQUE INDEX party_name_uidx ON public.party (org_id, lower(name));

CREATE TABLE public.billing_account (
  org_id                  text        NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
  id                      uuid        NOT NULL DEFAULT gen_random_uuid(),
  parent_id               uuid,
  invoice_issuer_party_id uuid        NOT NULL,
  external_id             text        NOT NULL DEFAULT 'default',
  account_type            text        NOT NULL DEFAULT 'workspace'
                          CHECK (account_type IN ('payer', 'sub_account', 'cost_centre', 'workspace', 'project')),
  name                    text,
  billing_currency        char(3)     NOT NULL CHECK (billing_currency ~ '^[A-Z]{3}$'),
  cycle_anchor_day        integer     CHECK (cycle_anchor_day BETWEEN 1 AND 31),
  timezone                text        NOT NULL DEFAULT 'UTC',
  created_at              timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (org_id, id),
  UNIQUE (org_id, invoice_issuer_party_id, external_id),
  FOREIGN KEY (org_id, parent_id)               REFERENCES public.billing_account (org_id, id),
  FOREIGN KEY (org_id, invoice_issuer_party_id) REFERENCES public.party (org_id, id)
);

CREATE TABLE public.contract (
  org_id             text        NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
  id                 uuid        NOT NULL DEFAULT gen_random_uuid(),
  billing_account_id uuid        NOT NULL,
  source             text        NOT NULL DEFAULT 'order_form' CHECK (source IN ('order_form', 'derived_from_invoice')),
  term_start         date        NOT NULL,
  term_end           date,
  auto_renew         boolean,
  commit_amount      numeric,
  commit_currency    char(3)     CHECK (commit_currency ~ '^[A-Z]{3}$'),
  payment_terms      text        CHECK (payment_terms IN ('prepaid', 'arrears', 'annual_upfront')),
  evidence_raw_id    uuid,
  created_at         timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (org_id, id),
  CHECK (term_end IS NULL OR term_end >= term_start),
  CHECK (commit_amount IS NULL OR commit_currency IS NOT NULL),
  FOREIGN KEY (org_id, billing_account_id) REFERENCES public.billing_account (org_id, id) ON DELETE CASCADE,
  FOREIGN KEY (org_id, evidence_raw_id)    REFERENCES public.raw_manifest (org_id, id)
);
-- One contract per account is derived from invoices until the order form arrives.
CREATE UNIQUE INDEX contract_derived_uidx ON public.contract (org_id, billing_account_id)
  WHERE source = 'derived_from_invoice';

CREATE TABLE public.offering (
  org_id      text        NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
  id          uuid        NOT NULL DEFAULT gen_random_uuid(),
  contract_id uuid        NOT NULL,
  tool        text        NOT NULL CHECK (tool ~ '^[a-z0-9_]+$'),
  kind        text        NOT NULL CHECK (kind IN ('seat_plan', 'api', 'provisioned', 'credit_pack', 'other')),
  plan_name   text        NOT NULL DEFAULT '',
  created_at  timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (org_id, id),
  UNIQUE (org_id, contract_id, tool, plan_name),
  FOREIGN KEY (org_id, contract_id) REFERENCES public.contract (org_id, id) ON DELETE CASCADE
);

-- Only the four component types the pilot needs. The rating engine (S4) adds the rest.
CREATE TABLE public.price_component (
  org_id            text        NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
  id                uuid        NOT NULL DEFAULT gen_random_uuid(),
  offering_id       uuid        NOT NULL,
  type              text        NOT NULL CHECK (type IN ('seat_fee', 'included_pool', 'prepaid_credit', 'usage_rate')),
  unit              text        NOT NULL,
  rate              numeric     CHECK (rate >= 0),
  currency          char(3)     CHECK (currency ~ '^[A-Z]{3}$'),
  included_quantity numeric     CHECK (included_quantity >= 0),
  pool_scope        text        CHECK (pool_scope IN ('per_seat', 'shared')),
  reset             text        CHECK (reset IN ('cycle', 'none')),
  priority          integer     NOT NULL DEFAULT 0,
  applies_to        jsonb       NOT NULL DEFAULT '{}',
  effective_from    date        NOT NULL,
  effective_to      date,
  evidence_raw_id   uuid,
  created_at        timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (org_id, id),
  CHECK (rate IS NULL OR currency IS NOT NULL),
  CHECK (type NOT IN ('included_pool', 'prepaid_credit') OR included_quantity IS NOT NULL),
  CHECK (effective_to IS NULL OR effective_to >= effective_from),
  FOREIGN KEY (org_id, offering_id)     REFERENCES public.offering (org_id, id) ON DELETE CASCADE,
  FOREIGN KEY (org_id, evidence_raw_id) REFERENCES public.raw_manifest (org_id, id)
);

-- ---------------------------------------------------------------------------
-- 3. Identity
-- ---------------------------------------------------------------------------
CREATE TABLE public.person (
  org_id       text        NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
  id           uuid        NOT NULL DEFAULT gen_random_uuid(),
  email        text        NOT NULL CHECK (email = lower(btrim(email)) AND email ~ '^[^@[:space:]]+@[^@[:space:]]+$'),
  display_name text,
  team         text,
  cost_centre  text,
  created_at   timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (org_id, id),
  UNIQUE (org_id, email)
);

CREATE TABLE public.identity (
  org_id           text        NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
  id               uuid        NOT NULL DEFAULT gen_random_uuid(),
  person_id        uuid,
  party_id         uuid        NOT NULL,
  external_subject text        NOT NULL CHECK (btrim(external_subject) <> ''),
  subject_key      text        GENERATED ALWAYS AS (lower(btrim(external_subject))) STORED,
  kind             text        NOT NULL DEFAULT 'user' CHECK (kind IN ('user', 'service_account', 'shared_key')),
  evidence         text        CHECK (evidence IN ('email', 'seat_inventory', 'admin_map', 'sso', 'key_owner')),
  confidence       text        CHECK (confidence IN ('high', 'medium', 'low')),
  valid_from       date,
  valid_to         date,
  created_at       timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (org_id, id),
  UNIQUE (org_id, party_id, subject_key),
  FOREIGN KEY (org_id, person_id) REFERENCES public.person (org_id, id) ON DELETE SET NULL (person_id),
  FOREIGN KEY (org_id, party_id)  REFERENCES public.party (org_id, id)
);

CREATE TABLE public.entitlement (
  org_id          text        NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
  id              uuid        NOT NULL DEFAULT gen_random_uuid(),
  offering_id     uuid        NOT NULL,
  person_id       uuid        NOT NULL,
  seat_type       text        NOT NULL DEFAULT 'standard',
  effective_from  date        NOT NULL,
  effective_to    date,
  evidence_raw_id uuid,
  created_at      timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (org_id, id),
  UNIQUE (org_id, offering_id, person_id, effective_from),
  CHECK (effective_to IS NULL OR effective_to >= effective_from),
  FOREIGN KEY (org_id, offering_id)     REFERENCES public.offering (org_id, id) ON DELETE CASCADE,
  FOREIGN KEY (org_id, person_id)       REFERENCES public.person (org_id, id) ON DELETE CASCADE,
  FOREIGN KEY (org_id, evidence_raw_id) REFERENCES public.raw_manifest (org_id, id)
);

-- ---------------------------------------------------------------------------
-- 4. L2 charges (FOCUS-aligned). The invoice is the authority for money.
-- ---------------------------------------------------------------------------
CREATE TABLE public.invoice (
  org_id                  text        NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
  id                      uuid        NOT NULL DEFAULT gen_random_uuid(),
  billing_account_id      uuid        NOT NULL,
  invoice_issuer_party_id uuid        NOT NULL,
  invoice_number          text        NOT NULL CHECK (btrim(invoice_number) <> ''),
  issued_on               date        NOT NULL,
  billing_period_start    date        NOT NULL,
  billing_period_end      date        NOT NULL,
  total                   numeric     NOT NULL,
  currency                char(3)     NOT NULL CHECK (currency ~ '^[A-Z]{3}$'),
  evidence_raw_id         uuid        NOT NULL,
  created_at              timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (org_id, id),
  UNIQUE (org_id, invoice_issuer_party_id, invoice_number),
  CHECK (billing_period_end >= billing_period_start),
  FOREIGN KEY (org_id, billing_account_id)      REFERENCES public.billing_account (org_id, id),
  FOREIGN KEY (org_id, invoice_issuer_party_id) REFERENCES public.party (org_id, id),
  FOREIGN KEY (org_id, evidence_raw_id)         REFERENCES public.raw_manifest (org_id, id)
);

CREATE TABLE public.charge (
  org_id                  text        NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
  id                      uuid        NOT NULL DEFAULT gen_random_uuid(),
  invoice_id              uuid,
  line_number             integer,
  billing_account_id      uuid        NOT NULL,
  invoice_issuer_party_id uuid        NOT NULL,
  provider_party_id       uuid        NOT NULL,
  publisher_party_id      uuid,
  description             text,
  charge_category         text        NOT NULL CHECK (charge_category IN ('Usage', 'Purchase', 'Tax', 'Credit', 'Adjustment')),
  charge_class            text        CHECK (charge_class = 'Correction'),
  corrects_charge_id      uuid,
  charge_frequency        text        NOT NULL CHECK (charge_frequency IN ('one_time', 'recurring', 'usage_based')),
  tool                    text        CHECK (tool ~ '^[a-z0-9_]+$'),
  model                   text,
  offering_id             uuid,
  price_component_id      uuid,
  billing_period_start    date        NOT NULL,
  charge_period_start     date        NOT NULL,
  charge_period_end       date        NOT NULL,
  pricing_quantity        numeric,
  pricing_unit            text,
  consumed_quantity       numeric,
  consumed_unit           text,
  list_cost               numeric,
  contracted_cost         numeric,
  billed_cost             numeric     NOT NULL,
  -- S3 has no amortisation: effective_cost equals billed_cost. S4 adds
  -- amortised_by_peek lines; the two views are never added together.
  effective_cost          numeric     NOT NULL,
  billing_currency        char(3)     NOT NULL CHECK (billing_currency ~ '^[A-Z]{3}$'),
  owner_email             text,
  owner_team              text,
  origin                  text        NOT NULL CHECK (origin IN ('invoice', 'cost_api', 'expense', 'focus_export', 'rated_by_peek', 'amortised_by_peek')),
  spend_identity          text        NOT NULL,
  revision                integer     NOT NULL DEFAULT 1 CHECK (revision >= 1),
  calc_version            text,
  evidence_raw_id         uuid,
  created_at              timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (org_id, id),
  UNIQUE (org_id, spend_identity, revision),
  CHECK ((charge_class IS NOT DISTINCT FROM 'Correction') = (corrects_charge_id IS NOT NULL)),
  CHECK (origin <> 'invoice' OR invoice_id IS NOT NULL),
  CHECK (charge_period_end >= charge_period_start),
  CHECK (pricing_quantity  IS NULL OR pricing_unit  IS NOT NULL),
  CHECK (consumed_quantity IS NULL OR consumed_unit IS NOT NULL),
  FOREIGN KEY (org_id, invoice_id)              REFERENCES public.invoice (org_id, id) ON DELETE CASCADE,
  FOREIGN KEY (org_id, billing_account_id)      REFERENCES public.billing_account (org_id, id),
  FOREIGN KEY (org_id, invoice_issuer_party_id) REFERENCES public.party (org_id, id),
  FOREIGN KEY (org_id, provider_party_id)       REFERENCES public.party (org_id, id),
  FOREIGN KEY (org_id, publisher_party_id)      REFERENCES public.party (org_id, id),
  FOREIGN KEY (org_id, corrects_charge_id)      REFERENCES public.charge (org_id, id),
  FOREIGN KEY (org_id, offering_id)             REFERENCES public.offering (org_id, id),
  FOREIGN KEY (org_id, price_component_id)      REFERENCES public.price_component (org_id, id),
  FOREIGN KEY (org_id, evidence_raw_id)         REFERENCES public.raw_manifest (org_id, id)
);
CREATE INDEX charge_invoice_idx ON public.charge (org_id, invoice_id);

-- ---------------------------------------------------------------------------
-- 5. L3 consumption, daily grain. Other grains get their own tables.
--    A NULL measure means "not reported"; 0 means "reported as zero".
--    reported_cost is what the vendor's export claims; it is a measure, never
--    money, and is never added to spend.
-- ---------------------------------------------------------------------------
CREATE TABLE public.consumption (
  org_id             text        NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
  id                 uuid        NOT NULL DEFAULT gen_random_uuid(),
  usage_date         date        NOT NULL,
  source_kind        text        NOT NULL,
  raw_id             uuid        NOT NULL,
  vendor_party_id    uuid        NOT NULL,
  publisher_party_id uuid,
  tool               text        NOT NULL CHECK (tool ~ '^[a-z0-9_]+$'),
  product            text,
  model              text,
  identity_id        uuid,
  actor_subject      text,
  input_tokens       bigint      CHECK (input_tokens >= 0),
  output_tokens      bigint      CHECK (output_tokens >= 0),
  cache_read_tokens  bigint      CHECK (cache_read_tokens >= 0),
  cache_write_tokens bigint      CHECK (cache_write_tokens >= 0),
  requests           bigint      CHECK (requests >= 0),
  messages           bigint      CHECK (messages >= 0),
  consumed_quantity  numeric     CHECK (consumed_quantity >= 0),
  consumed_unit      text,
  reported_cost      numeric,
  reported_currency  char(3)     CHECK (reported_currency ~ '^[A-Z]{3}$'),
  attrs              jsonb       NOT NULL DEFAULT '{}',
  dedupe_key         text        NOT NULL,
  content_hash       text        NOT NULL,
  revision           integer     NOT NULL DEFAULT 1 CHECK (revision >= 1),
  superseded_by      uuid,
  created_at         timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (org_id, id),
  UNIQUE (org_id, source_kind, dedupe_key, revision),
  CHECK (consumed_quantity IS NULL OR consumed_unit IS NOT NULL),
  CHECK (reported_cost IS NULL OR reported_currency IS NOT NULL),
  FOREIGN KEY (org_id, raw_id)             REFERENCES public.raw_manifest (org_id, id),
  FOREIGN KEY (org_id, vendor_party_id)    REFERENCES public.party (org_id, id),
  FOREIGN KEY (org_id, publisher_party_id) REFERENCES public.party (org_id, id),
  FOREIGN KEY (org_id, identity_id)        REFERENCES public.identity (org_id, id),
  FOREIGN KEY (org_id, superseded_by)      REFERENCES public.consumption (org_id, id)
);
CREATE INDEX consumption_day_idx ON public.consumption (org_id, tool, usage_date) WHERE superseded_by IS NULL;

-- ---------------------------------------------------------------------------
-- 6. L4 assignment
-- ---------------------------------------------------------------------------
CREATE TABLE public.cost_assignment (
  org_id        text        NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
  id            uuid        NOT NULL DEFAULT gen_random_uuid(),
  run_id        uuid        NOT NULL,
  calc_version  text        NOT NULL,
  charge_id     uuid        NOT NULL,
  method        text        NOT NULL CHECK (method IN ('direct', 'proportional', 'unassigned')),
  target_type   text        NOT NULL CHECK (target_type IN ('person', 'team', 'unattributed')),
  person_id     uuid,
  team          text,
  basis_qty     numeric,
  basis_unit    text,
  share         numeric     CHECK (share >= 0 AND share <= 1),
  assigned_cost numeric     NOT NULL,
  currency      char(3)     NOT NULL CHECK (currency ~ '^[A-Z]{3}$'),
  confidence    text        NOT NULL CHECK (confidence IN ('high', 'medium', 'low')),
  reason        text,
  created_at    timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (org_id, id),
  CHECK ((method = 'unassigned') = (target_type = 'unattributed')),
  CHECK (target_type <> 'person' OR person_id IS NOT NULL),
  CHECK (target_type <> 'team'   OR team IS NOT NULL),
  FOREIGN KEY (org_id, charge_id) REFERENCES public.charge (org_id, id) ON DELETE CASCADE,
  FOREIGN KEY (org_id, person_id) REFERENCES public.person (org_id, id)
);
CREATE INDEX cost_assignment_run_idx ON public.cost_assignment (org_id, run_id, charge_id);

-- ---------------------------------------------------------------------------
-- 7. L5 semantics: immutable report snapshots and a hash-chained audit log
-- ---------------------------------------------------------------------------
CREATE TABLE public.report_snapshot (
  org_id        text        NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
  id            uuid        NOT NULL DEFAULT gen_random_uuid(),
  period_start  date        NOT NULL,
  period_end    date        NOT NULL,
  run_id        uuid        NOT NULL,
  calc_version  text        NOT NULL,
  report        jsonb       NOT NULL,
  content_hash  text        NOT NULL,
  supersedes_id uuid,
  created_by    uuid        DEFAULT auth.uid(),
  created_at    timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (org_id, id),
  FOREIGN KEY (org_id, supersedes_id) REFERENCES public.report_snapshot (org_id, id)
);

CREATE TABLE public.audit_events (
  org_id      text        NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
  seq         bigint      NOT NULL,
  occurred_at timestamptz NOT NULL DEFAULT now(),
  actor       uuid,
  action      text        NOT NULL,
  entity_type text        NOT NULL,
  entity_id   text,
  payload     jsonb       NOT NULL DEFAULT '{}',
  prev_hash   text,
  hash        text        NOT NULL,
  PRIMARY KEY (org_id, seq)
);

-- ---------------------------------------------------------------------------
-- 8. Audit log: append-only, each row hashes the previous one
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.audit_event_hash(
  p_prev text, p_org text, p_seq bigint, p_at timestamptz, p_actor uuid,
  p_action text, p_entity_type text, p_entity_id text, p_payload jsonb)
RETURNS text
LANGUAGE sql IMMUTABLE
SET search_path = ''
AS $$
  SELECT encode(extensions.digest(concat_ws('|',
    coalesce(p_prev, ''), p_org, p_seq::text,
    to_char(p_at AT TIME ZONE 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.US"Z"'),
    coalesce(p_actor::text, ''), p_action, p_entity_type, coalesce(p_entity_id, ''),
    p_payload::text), 'sha256'), 'hex');
$$;

CREATE OR REPLACE FUNCTION public.audit_events_chain()
RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_prev_seq  bigint;
  v_prev_hash text;
BEGIN
  -- Serialise appends per org so the chain has no forks.
  PERFORM pg_advisory_xact_lock(hashtextextended('audit_events:' || NEW.org_id, 0));
  SELECT seq, hash INTO v_prev_seq, v_prev_hash
  FROM public.audit_events WHERE org_id = NEW.org_id
  ORDER BY seq DESC LIMIT 1;

  NEW.seq         := coalesce(v_prev_seq, 0) + 1;
  NEW.prev_hash   := v_prev_hash;
  NEW.occurred_at := now();
  NEW.actor       := auth.uid();
  NEW.payload     := coalesce(NEW.payload, '{}'::jsonb);
  NEW.hash        := public.audit_event_hash(NEW.prev_hash, NEW.org_id, NEW.seq, NEW.occurred_at,
                       NEW.actor, NEW.action, NEW.entity_type, NEW.entity_id, NEW.payload);
  RETURN NEW;
END;
$$;

CREATE OR REPLACE FUNCTION public.reject_mutation()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = ''
AS $$
BEGIN
  RAISE EXCEPTION '% is append-only', TG_TABLE_NAME USING ERRCODE = '42501';
END;
$$;

-- Rows are never changed. They are deleted only when their organization is
-- (the cascade runs after the organizations row is gone).
CREATE OR REPLACE FUNCTION public.audit_events_guard()
RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF TG_OP = 'DELETE' AND NOT EXISTS (SELECT 1 FROM public.organizations WHERE id = OLD.org_id) THEN
    RETURN OLD;
  END IF;
  RAISE EXCEPTION 'audit_events is append-only' USING ERRCODE = '42501';
END;
$$;

CREATE TRIGGER audit_events_chain BEFORE INSERT ON public.audit_events
  FOR EACH ROW EXECUTE FUNCTION public.audit_events_chain();
CREATE TRIGGER audit_events_append_only BEFORE UPDATE OR DELETE ON public.audit_events
  FOR EACH ROW EXECUTE FUNCTION public.audit_events_guard();
CREATE TRIGGER audit_events_no_truncate BEFORE TRUNCATE ON public.audit_events
  FOR EACH STATEMENT EXECUTE FUNCTION public.reject_mutation();
-- Snapshots are superseded by new rows, never edited (deleting the org still cascades).
CREATE TRIGGER report_snapshot_immutable BEFORE UPDATE ON public.report_snapshot
  FOR EACH ROW EXECUTE FUNCTION public.reject_mutation();

-- Owners and admins append; the RPCs below append for them.
CREATE OR REPLACE FUNCTION public.append_audit_event(
  p_org_id text, p_action text, p_entity_type text, p_entity_id text, p_payload jsonb DEFAULT '{}')
RETURNS bigint
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE v_seq bigint;
BEGIN
  IF NOT public.has_org_role(p_org_id, ARRAY['owner', 'admin']) THEN
    RAISE EXCEPTION 'only an owner or admin can write audit events' USING ERRCODE = '42501';
  END IF;
  INSERT INTO public.audit_events (org_id, seq, action, entity_type, entity_id, payload, hash)
  VALUES (p_org_id, 0, p_action, p_entity_type, p_entity_id, coalesce(p_payload, '{}'), '')
  RETURNING seq INTO v_seq;
  RETURN v_seq;
END;
$$;

-- Returns the first sequence number whose hash does not verify, or NULL if the chain is intact.
CREATE OR REPLACE FUNCTION public.verify_audit_chain(p_org_id text)
RETURNS bigint
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  r record;
  v_prev_hash text := NULL;
  v_expect_seq bigint := 1;
BEGIN
  IF NOT public.is_org_member(p_org_id) THEN
    RAISE EXCEPTION 'not a member of this organization' USING ERRCODE = '42501';
  END IF;
  FOR r IN SELECT * FROM public.audit_events WHERE org_id = p_org_id ORDER BY seq LOOP
    IF r.seq <> v_expect_seq
       OR r.prev_hash IS DISTINCT FROM v_prev_hash
       OR r.hash <> public.audit_event_hash(r.prev_hash, r.org_id, r.seq, r.occurred_at, r.actor,
                                            r.action, r.entity_type, r.entity_id, r.payload) THEN
      RETURN r.seq;
    END IF;
    v_prev_hash := r.hash;
    v_expect_seq := v_expect_seq + 1;
  END LOOP;
  RETURN NULL;
END;
$$;

-- ---------------------------------------------------------------------------
-- 9. Conservation invariants (deferred to commit, so a whole load or run is
--    checked at once; tests use SET CONSTRAINTS ALL IMMEDIATE)
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.assert_invoice_balanced(p_org_id text, p_invoice_id uuid)
RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_total    numeric;
  v_currency text;
  v_number   text;
  v_sum      numeric;
  v_bad_ccy  integer;
BEGIN
  SELECT total, currency, invoice_number INTO v_total, v_currency, v_number
  FROM public.invoice WHERE org_id = p_org_id AND id = p_invoice_id;
  IF NOT FOUND THEN
    RETURN;  -- invoice deleted (its charges cascade)
  END IF;
  SELECT coalesce(sum(billed_cost), 0), count(*) FILTER (WHERE billing_currency <> v_currency)
    INTO v_sum, v_bad_ccy
  FROM public.charge WHERE org_id = p_org_id AND invoice_id = p_invoice_id;
  IF v_bad_ccy > 0 THEN
    RAISE EXCEPTION 'invoice % has charges in a currency other than %', v_number, v_currency
      USING ERRCODE = '23514';
  END IF;
  IF v_sum <> v_total THEN
    RAISE EXCEPTION 'invoice % does not balance: charges sum to %, invoice total is %', v_number, v_sum, v_total
      USING ERRCODE = '23514';
  END IF;
END;
$$;

CREATE OR REPLACE FUNCTION public.assert_charge_assigned(p_org_id text, p_charge_id uuid, p_run_id uuid)
RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_cost     numeric;
  v_currency text;
  v_sum      numeric;
  v_n        integer;
  v_bad_ccy  integer;
BEGIN
  SELECT effective_cost, billing_currency INTO v_cost, v_currency
  FROM public.charge WHERE org_id = p_org_id AND id = p_charge_id;
  IF NOT FOUND THEN
    RETURN;
  END IF;
  SELECT coalesce(sum(assigned_cost), 0), count(*), count(*) FILTER (WHERE currency <> v_currency)
    INTO v_sum, v_n, v_bad_ccy
  FROM public.cost_assignment
  WHERE org_id = p_org_id AND charge_id = p_charge_id AND run_id = p_run_id;
  IF v_n = 0 THEN
    RETURN;  -- this run does not cover the charge
  END IF;
  IF v_bad_ccy > 0 OR v_sum <> v_cost THEN
    RAISE EXCEPTION 'assignments for charge % in run % sum to % %, charge effective cost is % %',
      p_charge_id, p_run_id, v_sum, v_currency, v_cost, v_currency
      USING ERRCODE = '23514';
  END IF;
END;
$$;

CREATE OR REPLACE FUNCTION public.charge_conservation_trg()
RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE r record;
BEGIN
  IF TG_OP IN ('UPDATE', 'DELETE') AND OLD.invoice_id IS NOT NULL THEN
    PERFORM public.assert_invoice_balanced(OLD.org_id, OLD.invoice_id);
  END IF;
  IF TG_OP IN ('INSERT', 'UPDATE') THEN
    IF NEW.invoice_id IS NOT NULL THEN
      PERFORM public.assert_invoice_balanced(NEW.org_id, NEW.invoice_id);
    END IF;
    IF TG_OP = 'UPDATE' THEN
      FOR r IN SELECT DISTINCT run_id FROM public.cost_assignment
               WHERE org_id = NEW.org_id AND charge_id = NEW.id LOOP
        PERFORM public.assert_charge_assigned(NEW.org_id, NEW.id, r.run_id);
      END LOOP;
    END IF;
  END IF;
  RETURN NULL;
END;
$$;

CREATE OR REPLACE FUNCTION public.invoice_conservation_trg()
RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  PERFORM public.assert_invoice_balanced(NEW.org_id, NEW.id);
  RETURN NULL;
END;
$$;

CREATE OR REPLACE FUNCTION public.assignment_conservation_trg()
RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF TG_OP IN ('UPDATE', 'DELETE') THEN
    PERFORM public.assert_charge_assigned(OLD.org_id, OLD.charge_id, OLD.run_id);
  END IF;
  IF TG_OP IN ('INSERT', 'UPDATE') THEN
    PERFORM public.assert_charge_assigned(NEW.org_id, NEW.charge_id, NEW.run_id);
  END IF;
  RETURN NULL;
END;
$$;

CREATE CONSTRAINT TRIGGER charge_conservation
  AFTER INSERT OR UPDATE OR DELETE ON public.charge
  DEFERRABLE INITIALLY DEFERRED
  FOR EACH ROW EXECUTE FUNCTION public.charge_conservation_trg();
CREATE CONSTRAINT TRIGGER invoice_conservation
  AFTER INSERT OR UPDATE ON public.invoice
  DEFERRABLE INITIALLY DEFERRED
  FOR EACH ROW EXECUTE FUNCTION public.invoice_conservation_trg();
CREATE CONSTRAINT TRIGGER assignment_conservation
  AFTER INSERT OR UPDATE OR DELETE ON public.cost_assignment
  DEFERRABLE INITIALLY DEFERRED
  FOR EACH ROW EXECUTE FUNCTION public.assignment_conservation_trg();

-- ---------------------------------------------------------------------------
-- 10. Row level security (S1 pattern)
-- ---------------------------------------------------------------------------
DO $$
DECLARE t text;
BEGIN
  FOREACH t IN ARRAY ARRAY['raw_manifest', 'party', 'billing_account', 'contract', 'offering',
                           'price_component', 'person', 'identity', 'entitlement', 'invoice',
                           'charge', 'consumption', 'cost_assignment'] LOOP
    EXECUTE format('ALTER TABLE public.%I ENABLE ROW LEVEL SECURITY', t);
    EXECUTE format('CREATE POLICY %I ON public.%I FOR SELECT TO authenticated USING (public.is_org_member(org_id))',
                   t || '_select', t);
    EXECUTE format('CREATE POLICY %I ON public.%I FOR INSERT TO authenticated WITH CHECK (public.has_org_role(org_id, ARRAY[''owner'',''admin'']))',
                   t || '_insert', t);
    EXECUTE format('CREATE POLICY %I ON public.%I FOR UPDATE TO authenticated USING (public.has_org_role(org_id, ARRAY[''owner'',''admin''])) WITH CHECK (public.has_org_role(org_id, ARRAY[''owner'',''admin'']))',
                   t || '_update', t);
    EXECUTE format('CREATE POLICY %I ON public.%I FOR DELETE TO authenticated USING (public.has_org_role(org_id, ARRAY[''owner'',''admin'']))',
                   t || '_delete', t);
    EXECUTE format('GRANT SELECT, INSERT, UPDATE, DELETE ON public.%I TO authenticated', t);
    EXECUTE format('GRANT ALL ON public.%I TO service_role', t);
  END LOOP;
END $$;

ALTER TABLE public.report_snapshot ENABLE ROW LEVEL SECURITY;
CREATE POLICY report_snapshot_select ON public.report_snapshot FOR SELECT TO authenticated
  USING (public.is_org_member(org_id));
CREATE POLICY report_snapshot_insert ON public.report_snapshot FOR INSERT TO authenticated
  WITH CHECK (public.has_org_role(org_id, ARRAY['owner', 'admin']));
GRANT SELECT, INSERT ON public.report_snapshot TO authenticated;
GRANT SELECT, INSERT ON public.report_snapshot TO service_role;

ALTER TABLE public.audit_events ENABLE ROW LEVEL SECURITY;
CREATE POLICY audit_events_select ON public.audit_events FOR SELECT TO authenticated
  USING (public.is_org_member(org_id));
GRANT SELECT ON public.audit_events TO authenticated;
GRANT SELECT, INSERT ON public.audit_events TO service_role;

REVOKE ALL ON public.raw_manifest, public.party, public.billing_account, public.contract,
  public.offering, public.price_component, public.person, public.identity, public.entitlement,
  public.invoice, public.charge, public.consumption, public.cost_assignment,
  public.report_snapshot, public.audit_events FROM anon;

-- Identities seen in provider exports that no person matched by email.
CREATE VIEW public.unmatched_identity WITH (security_invoker = true) AS
SELECT i.org_id, i.id AS identity_id, p.name AS vendor, i.external_subject, i.created_at,
       (SELECT count(*) FROM public.consumption c
        WHERE c.org_id = i.org_id AND c.identity_id = i.id AND c.superseded_by IS NULL) AS consumption_rows
FROM public.identity i
JOIN public.party p ON p.org_id = i.org_id AND p.id = i.party_id
WHERE i.person_id IS NULL;
REVOKE ALL ON public.unmatched_identity FROM anon;
GRANT SELECT ON public.unmatched_identity TO authenticated, service_role;

-- ---------------------------------------------------------------------------
-- 11. Private storage bucket for uploaded files: '<org_id>/<...>'
-- ---------------------------------------------------------------------------
DO $$
BEGIN
  IF to_regclass('storage.buckets') IS NULL OR to_regclass('storage.objects') IS NULL THEN
    RAISE NOTICE 'storage schema not present; skipping pilot-files bucket';
    RETURN;
  END IF;

  INSERT INTO storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
  VALUES ('pilot-files', 'pilot-files', false, 52428800,
          ARRAY['text/csv', 'text/plain', 'application/vnd.ms-excel',
                'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet',
                'application/octet-stream'])
  ON CONFLICT (id) DO UPDATE SET public = false;

  DROP POLICY IF EXISTS pilot_files_select ON storage.objects;
  DROP POLICY IF EXISTS pilot_files_insert ON storage.objects;
  -- Files are evidence: members read, owners/admins upload, nobody overwrites or deletes.
  CREATE POLICY pilot_files_select ON storage.objects FOR SELECT TO authenticated
    USING (bucket_id = 'pilot-files' AND public.is_org_member((storage.foldername(name))[1]));
  CREATE POLICY pilot_files_insert ON storage.objects FOR INSERT TO authenticated
    WITH CHECK (bucket_id = 'pilot-files'
                AND public.has_org_role((storage.foldername(name))[1], ARRAY['owner', 'admin']));
END $$;

-- ---------------------------------------------------------------------------
-- 12. Ingest RPC. The edge function parses and validates the file, then sends
--     one normalised batch. Everything below runs in one transaction, so the
--     conservation triggers see the whole load.
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.pilot_party(p_org_id text, p_name text, p_role text)
RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_id   uuid;
  v_name text := btrim(coalesce(p_name, ''));
BEGIN
  IF v_name = '' THEN
    RETURN NULL;
  END IF;
  SELECT id INTO v_id FROM public.party WHERE org_id = p_org_id AND lower(name) = lower(v_name);
  IF v_id IS NULL THEN
    INSERT INTO public.party (org_id, name, roles) VALUES (p_org_id, v_name, ARRAY[p_role])
    RETURNING id INTO v_id;
  ELSE
    UPDATE public.party SET roles = roles || p_role
    WHERE org_id = p_org_id AND id = v_id AND NOT (p_role = ANY (roles));
  END IF;
  RETURN v_id;
END;
$$;

-- Usage and seat files only load for vendors whose invoices are already in:
-- the invoice is the authority for money.
CREATE OR REPLACE FUNCTION public.pilot_invoiced_vendor(p_org_id text, p_vendor text)
RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE v_id uuid;
BEGIN
  SELECT p.id INTO v_id FROM public.party p
  WHERE p.org_id = p_org_id AND lower(p.name) = lower(btrim(coalesce(p_vendor, '')))
    AND EXISTS (SELECT 1 FROM public.invoice i WHERE i.org_id = p_org_id AND i.invoice_issuer_party_id = p.id);
  IF v_id IS NULL THEN
    RAISE EXCEPTION 'load % invoices first: the invoice is the authority for money', coalesce(p_vendor, '(no vendor)')
      USING ERRCODE = 'P0001';
  END IF;
  RETURN v_id;
END;
$$;

CREATE OR REPLACE FUNCTION public.pilot_derived_contract(p_org_id text, p_account_id uuid, p_start date, p_raw_id uuid)
RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE v_id uuid;
BEGIN
  SELECT id INTO v_id FROM public.contract
  WHERE org_id = p_org_id AND billing_account_id = p_account_id AND source = 'derived_from_invoice';
  IF v_id IS NULL THEN
    INSERT INTO public.contract (org_id, billing_account_id, source, term_start, evidence_raw_id)
    VALUES (p_org_id, p_account_id, 'derived_from_invoice', p_start, p_raw_id)
    RETURNING id INTO v_id;
  ELSE
    UPDATE public.contract SET term_start = p_start
    WHERE org_id = p_org_id AND id = v_id AND term_start > p_start;
  END IF;
  RETURN v_id;
END;
$$;

CREATE OR REPLACE FUNCTION public.pilot_offering(p_org_id text, p_contract_id uuid, p_tool text, p_plan text, p_kind text)
RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE v_id uuid;
BEGIN
  SELECT id INTO v_id FROM public.offering
  WHERE org_id = p_org_id AND contract_id = p_contract_id AND tool = p_tool AND plan_name = coalesce(p_plan, '');
  IF v_id IS NULL THEN
    INSERT INTO public.offering (org_id, contract_id, tool, kind, plan_name)
    VALUES (p_org_id, p_contract_id, p_tool, coalesce(p_kind, 'other'), coalesce(p_plan, ''))
    RETURNING id INTO v_id;
  END IF;
  RETURN v_id;
END;
$$;

CREATE OR REPLACE FUNCTION public.pilot_ingest(p_org_id text, p_batch jsonb)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  m         jsonb := p_batch -> 'manifest';
  v_errors  jsonb := coalesce(p_batch -> 'errors', '[]'::jsonb);
  v_raw     uuid;
  v_status  text;
  inv       jsonb;
  ln        jsonb;
  c         jsonb;
  s         jsonb;
  v_issuer  uuid;
  v_prov    uuid;
  v_pub     uuid;
  v_acct    uuid;
  v_contract uuid;
  v_offering uuid;
  v_pc      uuid;
  v_inv     uuid;
  v_corr    uuid;
  v_vendor  uuid;
  v_person  uuid;
  v_ident   uuid;
  v_ident_person uuid;
  v_hash    text;
  v_prev_id uuid;
  v_prev_hash text;
  v_prev_rev integer;
  v_new_id  uuid;
  v_type    text;
  v_kind    text;
  v_billed  numeric;
  v_sum     numeric;
  n_invoices integer := 0;
  n_charges  integer := 0;
  n_cons     integer := 0;
  n_cons_unchanged integer := 0;
  n_cons_revised   integer := 0;
  n_seats    integer := 0;
  n_unmatched integer := 0;
  v_summary  jsonb;
BEGIN
  IF NOT public.has_org_role(p_org_id, ARRAY['owner', 'admin']) THEN
    RAISE EXCEPTION 'only an owner or admin of this organization can load files' USING ERRCODE = '42501';
  END IF;
  IF m IS NULL OR coalesce(m ->> 'sha256', '') = '' OR coalesce(m ->> 'source_kind', '') = '' THEN
    RAISE EXCEPTION 'batch needs a manifest with source_kind and sha256' USING ERRCODE = '22023';
  END IF;

  SELECT id INTO v_raw FROM public.raw_manifest
  WHERE org_id = p_org_id AND sha256 = m ->> 'sha256' AND status = 'loaded';
  IF v_raw IS NOT NULL THEN
    RETURN jsonb_build_object('status', 'duplicate', 'raw_id', v_raw);
  END IF;

  v_status := CASE WHEN jsonb_array_length(v_errors) > 0 THEN 'rejected' ELSE 'loaded' END;
  INSERT INTO public.raw_manifest (org_id, source_kind, schema_version, file_name, media_type, storage_path,
                                   sha256, byte_size, row_count, period_start, period_end, status, errors, warnings)
  VALUES (p_org_id, m ->> 'source_kind', m ->> 'schema_version', m ->> 'file_name', m ->> 'media_type',
          nullif(m ->> 'storage_path', ''), m ->> 'sha256', (m ->> 'byte_size')::bigint, (m ->> 'row_count')::integer,
          (m ->> 'period_start')::date, (m ->> 'period_end')::date, v_status, v_errors,
          coalesce(p_batch -> 'warnings', '[]'::jsonb))
  RETURNING id INTO v_raw;

  IF v_status = 'rejected' THEN
    PERFORM public.append_audit_event(p_org_id, 'pilot.file_rejected', 'raw_manifest', v_raw::text,
      jsonb_build_object('file_name', m ->> 'file_name', 'sha256', m ->> 'sha256', 'errors', jsonb_array_length(v_errors)));
    RETURN jsonb_build_object('status', 'rejected', 'raw_id', v_raw, 'errors', v_errors);
  END IF;

  -- ---- invoices first ------------------------------------------------------
  FOR inv IN SELECT value FROM jsonb_array_elements(coalesce(p_batch -> 'invoices', '[]'::jsonb)) LOOP
    v_issuer := public.pilot_party(p_org_id, inv ->> 'invoice_issuer', 'invoice_issuer');
    IF v_issuer IS NULL THEN
      RAISE EXCEPTION 'invoice % has no issuer', inv ->> 'invoice_number' USING ERRCODE = '22023';
    END IF;

    INSERT INTO public.billing_account (org_id, invoice_issuer_party_id, external_id, billing_currency, name)
    VALUES (p_org_id, v_issuer, coalesce(nullif(inv ->> 'account_external_id', ''), 'default'),
            inv ->> 'currency', inv ->> 'invoice_issuer')
    ON CONFLICT (org_id, invoice_issuer_party_id, external_id) DO NOTHING;
    SELECT id INTO v_acct FROM public.billing_account
    WHERE org_id = p_org_id AND invoice_issuer_party_id = v_issuer
      AND external_id = coalesce(nullif(inv ->> 'account_external_id', ''), 'default');

    IF EXISTS (SELECT 1 FROM public.invoice WHERE org_id = p_org_id AND invoice_issuer_party_id = v_issuer
               AND invoice_number = inv ->> 'invoice_number') THEN
      RAISE EXCEPTION 'invoice % from % is already loaded; send changes as Correction lines on a later invoice',
        inv ->> 'invoice_number', inv ->> 'invoice_issuer' USING ERRCODE = '23505';
    END IF;

    INSERT INTO public.invoice (org_id, billing_account_id, invoice_issuer_party_id, invoice_number, issued_on,
                                billing_period_start, billing_period_end, total, currency, evidence_raw_id)
    VALUES (p_org_id, v_acct, v_issuer, inv ->> 'invoice_number', (inv ->> 'issued_on')::date,
            (inv ->> 'billing_period_start')::date, (inv ->> 'billing_period_end')::date,
            (inv ->> 'total')::numeric, inv ->> 'currency', v_raw)
    RETURNING id INTO v_inv;
    n_invoices := n_invoices + 1;

    FOR ln IN SELECT value FROM jsonb_array_elements(coalesce(inv -> 'lines', '[]'::jsonb)) LOOP
      v_prov := coalesce(public.pilot_party(p_org_id, ln ->> 'provider', 'provider'), v_issuer);
      IF v_prov = v_issuer THEN
        PERFORM public.pilot_party(p_org_id, inv ->> 'invoice_issuer', 'provider');
      END IF;
      v_pub := public.pilot_party(p_org_id, ln ->> 'publisher', 'publisher');
      v_type := nullif(ln ->> 'price_type', '');
      v_offering := NULL;
      v_pc := NULL;

      IF nullif(ln ->> 'tool', '') IS NOT NULL THEN
        v_kind := CASE v_type
                    WHEN 'seat_fee' THEN 'seat_plan' WHEN 'included_pool' THEN 'seat_plan'
                    WHEN 'prepaid_credit' THEN 'credit_pack' WHEN 'usage_rate' THEN 'api'
                    ELSE 'other' END;
        v_contract := public.pilot_derived_contract(p_org_id, v_acct, (inv ->> 'billing_period_start')::date, v_raw);
        v_offering := public.pilot_offering(p_org_id, v_contract, ln ->> 'tool', ln ->> 'plan_name', v_kind);
        UPDATE public.offering SET kind = v_kind
        WHERE org_id = p_org_id AND id = v_offering AND kind = 'other' AND v_kind <> 'other';

        IF v_type IS NOT NULL THEN
          SELECT id INTO v_pc FROM public.price_component
          WHERE org_id = p_org_id AND offering_id = v_offering AND type = v_type
            AND unit = coalesce(ln ->> 'pricing_unit', 'unit')
            AND rate IS NOT DISTINCT FROM (ln ->> 'unit_price')::numeric
            AND effective_from = (inv ->> 'billing_period_start')::date;
          IF v_pc IS NULL THEN
            INSERT INTO public.price_component (org_id, offering_id, type, unit, rate, currency, included_quantity,
                                                effective_from, evidence_raw_id)
            VALUES (p_org_id, v_offering, v_type, coalesce(ln ->> 'pricing_unit', 'unit'),
                    (ln ->> 'unit_price')::numeric,
                    CASE WHEN ln ->> 'unit_price' IS NOT NULL THEN inv ->> 'currency' END,
                    CASE WHEN v_type IN ('included_pool', 'prepaid_credit') THEN (ln ->> 'pricing_quantity')::numeric END,
                    (inv ->> 'billing_period_start')::date, v_raw)
            RETURNING id INTO v_pc;
          END IF;
        END IF;
      END IF;

      v_corr := NULL;
      IF nullif(ln ->> 'corrects_invoice_number', '') IS NOT NULL THEN
        SELECT ch.id INTO v_corr
        FROM public.charge ch
        JOIN public.invoice i ON i.org_id = ch.org_id AND i.id = ch.invoice_id
        WHERE ch.org_id = p_org_id AND i.invoice_issuer_party_id = v_issuer
          AND i.invoice_number = ln ->> 'corrects_invoice_number'
          AND ch.line_number = (ln ->> 'corrects_line_number')::integer;
        IF v_corr IS NULL THEN
          RAISE EXCEPTION 'line % of invoice % corrects %:% which is not loaded',
            ln ->> 'line_number', inv ->> 'invoice_number',
            ln ->> 'corrects_invoice_number', ln ->> 'corrects_line_number' USING ERRCODE = '23503';
        END IF;
      END IF;

      v_billed := (ln ->> 'billed_cost')::numeric;
      INSERT INTO public.charge (
        org_id, invoice_id, line_number, billing_account_id, invoice_issuer_party_id, provider_party_id,
        publisher_party_id, description, charge_category, charge_class, corrects_charge_id, charge_frequency,
        tool, model, offering_id, price_component_id, billing_period_start, charge_period_start, charge_period_end,
        pricing_quantity, pricing_unit, list_cost, billed_cost, effective_cost, billing_currency,
        owner_email, owner_team, origin, spend_identity, evidence_raw_id)
      VALUES (
        p_org_id, v_inv, (ln ->> 'line_number')::integer, v_acct, v_issuer, v_prov,
        v_pub, ln ->> 'description', ln ->> 'charge_category',
        CASE WHEN v_corr IS NOT NULL THEN 'Correction' END, v_corr,
        coalesce(ln ->> 'charge_frequency', 'one_time'),
        nullif(ln ->> 'tool', ''), nullif(ln ->> 'model', ''), v_offering, v_pc,
        (inv ->> 'billing_period_start')::date,
        coalesce((ln ->> 'charge_period_start')::date, (inv ->> 'billing_period_start')::date),
        coalesce((ln ->> 'charge_period_end')::date,   (inv ->> 'billing_period_end')::date),
        (ln ->> 'pricing_quantity')::numeric, nullif(ln ->> 'pricing_unit', ''),
        (ln ->> 'list_cost')::numeric, v_billed, v_billed, inv ->> 'currency',
        nullif(lower(btrim(ln ->> 'owner_email')), ''), nullif(btrim(ln ->> 'owner_team'), ''),
        'invoice',
        concat_ws('|', lower(inv ->> 'invoice_issuer'), inv ->> 'invoice_number', ln ->> 'line_number'),
        v_raw);
      n_charges := n_charges + 1;
    END LOOP;

    -- Fail fast with a readable message; the deferred trigger re-checks at commit.
    PERFORM public.assert_invoice_balanced(p_org_id, v_inv);
  END LOOP;

  -- ---- seat inventory: people, identities, entitlements -------------------
  FOR s IN SELECT value FROM jsonb_array_elements(coalesce(p_batch -> 'seats', '[]'::jsonb)) LOOP
    v_vendor := public.pilot_invoiced_vendor(p_org_id, s ->> 'vendor');
    SELECT id INTO v_acct FROM public.billing_account
    WHERE org_id = p_org_id AND invoice_issuer_party_id = v_vendor ORDER BY created_at, id LIMIT 1;
    v_contract := public.pilot_derived_contract(p_org_id, v_acct, (s ->> 'effective_from')::date, v_raw);
    v_offering := public.pilot_offering(p_org_id, v_contract, s ->> 'tool', s ->> 'plan_name', 'seat_plan');

    INSERT INTO public.person (org_id, email, display_name, team, cost_centre)
    VALUES (p_org_id, lower(btrim(s ->> 'email')), nullif(s ->> 'name', ''), nullif(s ->> 'team', ''),
            nullif(s ->> 'cost_centre', ''))
    ON CONFLICT (org_id, email) DO UPDATE
      SET display_name = coalesce(excluded.display_name, public.person.display_name),
          team         = coalesce(excluded.team, public.person.team),
          cost_centre  = coalesce(excluded.cost_centre, public.person.cost_centre)
    RETURNING id INTO v_person;

    INSERT INTO public.identity (org_id, person_id, party_id, external_subject, evidence, confidence)
    VALUES (p_org_id, v_person, v_vendor, lower(btrim(s ->> 'email')), 'seat_inventory', 'high')
    ON CONFLICT (org_id, party_id, subject_key) DO UPDATE
      SET person_id = excluded.person_id, evidence = 'seat_inventory', confidence = 'high';

    INSERT INTO public.entitlement (org_id, offering_id, person_id, seat_type, effective_from, effective_to, evidence_raw_id)
    VALUES (p_org_id, v_offering, v_person, coalesce(nullif(s ->> 'seat_type', ''), 'standard'),
            (s ->> 'effective_from')::date, (s ->> 'effective_to')::date, v_raw)
    ON CONFLICT (org_id, offering_id, person_id, effective_from) DO UPDATE
      SET effective_to = excluded.effective_to, seat_type = excluded.seat_type, evidence_raw_id = excluded.evidence_raw_id;
    n_seats := n_seats + 1;
  END LOOP;

  -- Identities seen before their person existed: match them by email now.
  UPDATE public.identity i SET person_id = p.id, evidence = 'email', confidence = 'medium'
  FROM public.person p
  WHERE i.org_id = p_org_id AND p.org_id = p_org_id AND i.person_id IS NULL AND i.subject_key = p.email;

  -- ---- consumption (no money) ---------------------------------------------
  FOR c IN SELECT value FROM jsonb_array_elements(coalesce(p_batch -> 'consumption', '[]'::jsonb)) LOOP
    v_vendor := public.pilot_invoiced_vendor(p_org_id, c ->> 'vendor');
    v_pub := public.pilot_party(p_org_id, c ->> 'publisher', 'publisher');

    v_ident := NULL;
    IF nullif(btrim(c ->> 'actor_email'), '') IS NOT NULL THEN
      SELECT id, person_id INTO v_ident, v_ident_person FROM public.identity
      WHERE org_id = p_org_id AND party_id = v_vendor AND subject_key = lower(btrim(c ->> 'actor_email'));
      IF v_ident IS NULL THEN
        SELECT id INTO v_person FROM public.person WHERE org_id = p_org_id AND email = lower(btrim(c ->> 'actor_email'));
        INSERT INTO public.identity (org_id, person_id, party_id, external_subject, evidence, confidence)
        VALUES (p_org_id, v_person, v_vendor, lower(btrim(c ->> 'actor_email')),
                CASE WHEN v_person IS NOT NULL THEN 'email' END,
                CASE WHEN v_person IS NOT NULL THEN 'medium' END)
        RETURNING id, person_id INTO v_ident, v_ident_person;
        IF v_ident_person IS NULL THEN
          n_unmatched := n_unmatched + 1;
        END IF;
      END IF;
    END IF;

    v_hash := md5((c - 'dedupe_key')::text);
    v_prev_id := NULL; v_prev_hash := NULL; v_prev_rev := NULL;
    SELECT id, content_hash, revision INTO v_prev_id, v_prev_hash, v_prev_rev
    FROM public.consumption
    WHERE org_id = p_org_id AND source_kind = m ->> 'source_kind' AND dedupe_key = c ->> 'dedupe_key'
      AND superseded_by IS NULL
    ORDER BY revision DESC LIMIT 1;

    IF v_prev_id IS NOT NULL AND v_prev_hash = v_hash THEN
      n_cons_unchanged := n_cons_unchanged + 1;
      CONTINUE;
    END IF;

    INSERT INTO public.consumption (
      org_id, usage_date, source_kind, raw_id, vendor_party_id, publisher_party_id, tool, product, model,
      identity_id, actor_subject, input_tokens, output_tokens, cache_read_tokens, cache_write_tokens,
      requests, messages, consumed_quantity, consumed_unit, reported_cost, reported_currency, attrs,
      dedupe_key, content_hash, revision)
    VALUES (
      p_org_id, (c ->> 'usage_date')::date, m ->> 'source_kind', v_raw, v_vendor, v_pub, c ->> 'tool',
      nullif(c ->> 'product', ''), nullif(c ->> 'model', ''), v_ident, nullif(lower(btrim(c ->> 'actor_email')), ''),
      (c ->> 'input_tokens')::bigint, (c ->> 'output_tokens')::bigint, (c ->> 'cache_read_tokens')::bigint,
      (c ->> 'cache_write_tokens')::bigint, (c ->> 'requests')::bigint, (c ->> 'messages')::bigint,
      (c ->> 'consumed_quantity')::numeric, nullif(c ->> 'consumed_unit', ''),
      (c ->> 'reported_cost')::numeric, nullif(c ->> 'reported_currency', ''), coalesce(c -> 'attrs', '{}'::jsonb),
      c ->> 'dedupe_key', v_hash, coalesce(v_prev_rev, 0) + 1)
    RETURNING id INTO v_new_id;

    IF v_prev_id IS NOT NULL THEN
      UPDATE public.consumption SET superseded_by = v_new_id WHERE org_id = p_org_id AND id = v_prev_id;
      n_cons_revised := n_cons_revised + 1;
    END IF;
    n_cons := n_cons + 1;
  END LOOP;

  v_summary := jsonb_build_object(
    'invoices', n_invoices, 'charges', n_charges, 'seats', n_seats,
    'consumption_rows', n_cons, 'consumption_unchanged', n_cons_unchanged,
    'consumption_revised', n_cons_revised, 'new_unmatched_identities', n_unmatched);
  UPDATE public.raw_manifest SET summary = v_summary WHERE org_id = p_org_id AND id = v_raw;
  PERFORM public.append_audit_event(p_org_id, 'pilot.file_loaded', 'raw_manifest', v_raw::text,
    jsonb_build_object('file_name', m ->> 'file_name', 'sha256', m ->> 'sha256',
                       'source_kind', m ->> 'source_kind', 'schema_version', m ->> 'schema_version') || v_summary);

  RETURN jsonb_build_object('status', 'loaded', 'raw_id', v_raw) || v_summary;
END;
$$;

-- ---------------------------------------------------------------------------
-- 13. Assignment v0: deterministic and versioned.
--     1. direct        the invoice line names an owner (email of a known person, or a team)
--     2. proportional  seat fees, split by each person's usage of that tool in the
--                      charge period; usage by unmatched identities stays unassigned
--     3. unassigned    everything else
--     Amounts are split by largest remainder at the charge's own decimal scale
--     (at least cents), ties broken by person id, so every run is reproducible
--     and every charge's assignments sum exactly to the charge.
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.run_assignment_v0(p_org_id text, p_period_start date, p_period_end date)
RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  c_version CONSTANT text := 'assign-v0.1';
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
      SELECT count(DISTINCT co.consumed_unit), coalesce(sum(co.consumed_quantity), 0)
        INTO v_units, v_total_qty
      FROM public.consumption co
      WHERE co.org_id = p_org_id AND co.superseded_by IS NULL
        AND co.tool = ch.offering_tool AND co.vendor_party_id = ch.invoice_issuer_party_id
        AND co.usage_date BETWEEN ch.charge_period_start AND ch.charge_period_end
        AND co.consumed_quantity > 0;

      IF v_units > 1 THEN
        v_reason := 'usage for ' || ch.offering_tool || ' is reported in more than one unit';
      ELSIF v_total_qty = 0 THEN
        v_reason := 'no usage of ' || ch.offering_tool || ' in the charge period';
      ELSE
        v_scale := greatest(2, scale(ch.effective_cost));
        INSERT INTO public.cost_assignment (org_id, run_id, calc_version, charge_id, method, target_type, person_id,
                                            team, basis_qty, basis_unit, share, assigned_cost, currency, confidence, reason)
        WITH basis AS (
          SELECT p.id AS person_id, p.team, co.consumed_unit AS unit, sum(co.consumed_quantity) AS qty
          FROM public.consumption co
          LEFT JOIN public.identity idn ON idn.org_id = co.org_id AND idn.id = co.identity_id
          LEFT JOIN public.person p ON p.org_id = idn.org_id AND p.id = idn.person_id
          WHERE co.org_id = p_org_id AND co.superseded_by IS NULL
            AND co.tool = ch.offering_tool AND co.vendor_party_id = ch.invoice_issuer_party_id
            AND co.usage_date BETWEEN ch.charge_period_start AND ch.charge_period_end
            AND co.consumed_quantity > 0
          GROUP BY p.id, p.team, co.consumed_unit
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

-- ---------------------------------------------------------------------------
-- 14. Pilot report. Writes an immutable report_snapshot and returns its id.
--     All money is effective cost (= billed in S3) in the single billing
--     currency of the period; there is no FX in S3.
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.build_pilot_report(
  p_org_id       text,
  p_period_start date,
  p_period_end   date,
  p_run_id       uuid,
  p_unit_name    text    DEFAULT NULL,
  p_unit_count   numeric DEFAULT NULL,
  p_unit_team    text    DEFAULT NULL)
RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_currency     text;
  v_n_currency   integer;
  v_calc_version text;
  v_invoice_total numeric;
  v_billed       numeric;
  v_effective    numeric;
  v_unassigned   numeric;
  v_uncovered    integer;
  v_covered_cost numeric;
  v_marginal     numeric;
  v_full         numeric;
  v_ident_total  integer;
  v_ident_matched integer;
  v_report       jsonb;
  v_prev         uuid;
  v_id           uuid;
BEGIN
  IF NOT public.has_org_role(p_org_id, ARRAY['owner', 'admin']) THEN
    RAISE EXCEPTION 'only an owner or admin can build reports' USING ERRCODE = '42501';
  END IF;

  CREATE TEMP TABLE IF NOT EXISTS pg_temp.pilot_scope (charge_id uuid PRIMARY KEY) ON COMMIT DROP;
  TRUNCATE pg_temp.pilot_scope;
  INSERT INTO pg_temp.pilot_scope
  SELECT c.id FROM public.charge c
  JOIN public.invoice i ON i.org_id = c.org_id AND i.id = c.invoice_id
  WHERE c.org_id = p_org_id AND i.billing_period_start BETWEEN p_period_start AND p_period_end;

  SELECT count(DISTINCT currency), min(currency), coalesce(sum(total), 0)
    INTO v_n_currency, v_currency, v_invoice_total
  FROM public.invoice
  WHERE org_id = p_org_id AND billing_period_start BETWEEN p_period_start AND p_period_end;
  IF v_n_currency = 0 THEN
    RAISE EXCEPTION 'no invoices in % to %', p_period_start, p_period_end USING ERRCODE = 'P0002';
  ELSIF v_n_currency > 1 THEN
    RAISE EXCEPTION 'invoices in this period use % currencies; S3 has no FX', v_n_currency USING ERRCODE = '22023';
  END IF;

  SELECT min(calc_version) INTO v_calc_version FROM public.cost_assignment WHERE org_id = p_org_id AND run_id = p_run_id;
  IF v_calc_version IS NULL THEN
    RAISE EXCEPTION 'assignment run % not found', p_run_id USING ERRCODE = 'P0002';
  END IF;
  SELECT count(*) INTO v_uncovered FROM pg_temp.pilot_scope s
  WHERE NOT EXISTS (SELECT 1 FROM public.cost_assignment a
                    WHERE a.org_id = p_org_id AND a.run_id = p_run_id AND a.charge_id = s.charge_id);
  IF v_uncovered > 0 THEN
    RAISE EXCEPTION '% charges in the period are not covered by run %; run assignment again', v_uncovered, p_run_id
      USING ERRCODE = '22023';
  END IF;

  SELECT coalesce(sum(c.billed_cost), 0), coalesce(sum(c.effective_cost), 0)
    INTO v_billed, v_effective
  FROM public.charge c JOIN pg_temp.pilot_scope s ON s.charge_id = c.id WHERE c.org_id = p_org_id;

  SELECT coalesce(sum(a.assigned_cost), 0) INTO v_unassigned
  FROM public.cost_assignment a JOIN pg_temp.pilot_scope s ON s.charge_id = a.charge_id
  WHERE a.org_id = p_org_id AND a.run_id = p_run_id AND a.method = 'unassigned';

  -- Coverage: spend on (vendor, tool) pairs that have usage data in the period.
  SELECT coalesce(sum(c.effective_cost), 0) INTO v_covered_cost
  FROM public.charge c JOIN pg_temp.pilot_scope s ON s.charge_id = c.id
  WHERE c.org_id = p_org_id AND c.tool IS NOT NULL
    AND EXISTS (SELECT 1 FROM public.consumption co
                WHERE co.org_id = p_org_id AND co.superseded_by IS NULL
                  AND co.vendor_party_id = c.invoice_issuer_party_id AND co.tool = c.tool
                  AND co.usage_date BETWEEN p_period_start AND p_period_end);

  SELECT count(DISTINCT co.identity_id), count(DISTINCT co.identity_id) FILTER (WHERE idn.person_id IS NOT NULL)
    INTO v_ident_total, v_ident_matched
  FROM public.consumption co
  JOIN public.identity idn ON idn.org_id = co.org_id AND idn.id = co.identity_id
  WHERE co.org_id = p_org_id AND co.superseded_by IS NULL
    AND co.usage_date BETWEEN p_period_start AND p_period_end
    AND idn.kind = 'user'; -- API keys and service accounts are not people

  -- Unit metric: marginal = usage-based charges; fully loaded = everything
  -- (seats, usage, tax, credits). Team scope uses that team's assignments.
  IF p_unit_team IS NULL THEN
    SELECT coalesce(sum(c.effective_cost) FILTER (WHERE c.charge_category = 'Usage'), 0), coalesce(sum(c.effective_cost), 0)
      INTO v_marginal, v_full
    FROM public.charge c JOIN pg_temp.pilot_scope s ON s.charge_id = c.id WHERE c.org_id = p_org_id;
  ELSE
    SELECT coalesce(sum(a.assigned_cost) FILTER (WHERE c.charge_category = 'Usage'), 0), coalesce(sum(a.assigned_cost), 0)
      INTO v_marginal, v_full
    FROM public.cost_assignment a
    JOIN public.charge c ON c.org_id = a.org_id AND c.id = a.charge_id
    JOIN pg_temp.pilot_scope s ON s.charge_id = a.charge_id
    WHERE a.org_id = p_org_id AND a.run_id = p_run_id AND a.team = p_unit_team;
  END IF;

  v_report := jsonb_build_object(
    'schema', 'peek.pilot_report.v1',
    'period', jsonb_build_object('start', p_period_start, 'end', p_period_end),
    'run_id', p_run_id,
    'calc_version', v_calc_version,
    'currency', v_currency,
    'totals', jsonb_build_object(
      'invoice_total', v_invoice_total,
      'billed_cost', v_billed,
      'effective_cost', v_effective,
      'reconciled_to_invoices', v_invoice_total = v_billed),
    'invoices', (
      SELECT coalesce(jsonb_agg(jsonb_build_object(
               'vendor', p.name, 'invoice_number', i.invoice_number, 'total', i.total,
               'charges_sum', (SELECT coalesce(sum(c.billed_cost), 0) FROM public.charge c
                               WHERE c.org_id = i.org_id AND c.invoice_id = i.id))
             ORDER BY p.name, i.invoice_number), '[]'::jsonb)
      FROM public.invoice i JOIN public.party p ON p.org_id = i.org_id AND p.id = i.invoice_issuer_party_id
      WHERE i.org_id = p_org_id AND i.billing_period_start BETWEEN p_period_start AND p_period_end),
    'by_vendor', (
      SELECT coalesce(jsonb_agg(jsonb_build_object('vendor', x.name, 'cost', x.cost) ORDER BY x.cost DESC, x.name), '[]'::jsonb)
      FROM (SELECT p.name, sum(c.effective_cost) AS cost
            FROM public.charge c JOIN pg_temp.pilot_scope s ON s.charge_id = c.id
            JOIN public.party p ON p.org_id = c.org_id AND p.id = c.invoice_issuer_party_id
            WHERE c.org_id = p_org_id GROUP BY p.name) x),
    'by_model_maker', (
      SELECT coalesce(jsonb_agg(jsonb_build_object('publisher', x.name, 'cost', x.cost) ORDER BY x.cost DESC, x.name), '[]'::jsonb)
      FROM (SELECT coalesce(p.name, 'Not stated') AS name, sum(c.effective_cost) AS cost
            FROM public.charge c JOIN pg_temp.pilot_scope s ON s.charge_id = c.id
            LEFT JOIN public.party p ON p.org_id = c.org_id AND p.id = c.publisher_party_id
            WHERE c.org_id = p_org_id GROUP BY 1) x),
    'by_tool', (
      SELECT coalesce(jsonb_agg(jsonb_build_object('tool', x.tool, 'cost', x.cost) ORDER BY x.cost DESC, x.tool), '[]'::jsonb)
      FROM (SELECT coalesce(c.tool, 'unspecified') AS tool, sum(c.effective_cost) AS cost
            FROM public.charge c JOIN pg_temp.pilot_scope s ON s.charge_id = c.id
            WHERE c.org_id = p_org_id GROUP BY 1) x),
    'by_team', (
      SELECT coalesce(jsonb_agg(jsonb_build_object('team', x.team, 'cost', x.cost) ORDER BY x.cost DESC, x.team), '[]'::jsonb)
      FROM (SELECT CASE WHEN a.method = 'unassigned' THEN 'Unassigned' ELSE coalesce(a.team, 'No team') END AS team,
                   sum(a.assigned_cost) AS cost
            FROM public.cost_assignment a JOIN pg_temp.pilot_scope s ON s.charge_id = a.charge_id
            WHERE a.org_id = p_org_id AND a.run_id = p_run_id GROUP BY 1) x),
    'by_team_and_tool', (
      SELECT coalesce(jsonb_agg(jsonb_build_object('team', x.team, 'tool', x.tool, 'cost', x.cost)
                                ORDER BY x.team, x.tool), '[]'::jsonb)
      FROM (SELECT CASE WHEN a.method = 'unassigned' THEN 'Unassigned' ELSE coalesce(a.team, 'No team') END AS team,
                   coalesce(c.tool, 'unspecified') AS tool, sum(a.assigned_cost) AS cost
            FROM public.cost_assignment a JOIN pg_temp.pilot_scope s ON s.charge_id = a.charge_id
            JOIN public.charge c ON c.org_id = a.org_id AND c.id = a.charge_id
            WHERE a.org_id = p_org_id AND a.run_id = p_run_id GROUP BY 1, 2) x),
    'by_method', (
      SELECT coalesce(jsonb_agg(jsonb_build_object('method', x.method, 'cost', x.cost) ORDER BY x.method), '[]'::jsonb)
      FROM (SELECT a.method, sum(a.assigned_cost) AS cost
            FROM public.cost_assignment a JOIN pg_temp.pilot_scope s ON s.charge_id = a.charge_id
            WHERE a.org_id = p_org_id AND a.run_id = p_run_id GROUP BY 1) x),
    'idle_seats', (
      SELECT coalesce(jsonb_agg(jsonb_build_object(
               'tool', x.tool, 'plan', x.plan_name, 'email', x.email, 'team', x.team,
               'seat_type', x.seat_type, 'seat_rate', x.rate, 'status', x.status)
             ORDER BY x.status, x.tool, x.email), '[]'::jsonb)
      FROM (
        SELECT o.tool, o.plan_name, p.email, p.team, e.seat_type,
               (SELECT pc.rate FROM public.price_component pc
                WHERE pc.org_id = o.org_id AND pc.offering_id = o.id AND pc.type = 'seat_fee'
                ORDER BY pc.effective_from DESC LIMIT 1) AS rate,
               CASE WHEN EXISTS (SELECT 1 FROM public.consumption co
                                 WHERE co.org_id = o.org_id AND co.tool = o.tool AND co.superseded_by IS NULL
                                   AND co.vendor_party_id = ba.invoice_issuer_party_id
                                   AND co.usage_date BETWEEN p_period_start AND p_period_end)
                    THEN 'idle' ELSE 'no_usage_data' END AS status
        FROM public.entitlement e
        JOIN public.offering o ON o.org_id = e.org_id AND o.id = e.offering_id
        JOIN public.contract k ON k.org_id = o.org_id AND k.id = o.contract_id
        JOIN public.billing_account ba ON ba.org_id = k.org_id AND ba.id = k.billing_account_id
        JOIN public.person p ON p.org_id = e.org_id AND p.id = e.person_id
        WHERE e.org_id = p_org_id
          AND e.effective_from <= p_period_end AND (e.effective_to IS NULL OR e.effective_to >= p_period_start)
          -- A row with a NULL measure is "used, amount unknown"; only explicit zeros or no rows count as idle.
          AND NOT EXISTS (
            SELECT 1 FROM public.consumption co
            JOIN public.identity idn ON idn.org_id = co.org_id AND idn.id = co.identity_id
            WHERE co.org_id = p_org_id AND idn.person_id = p.id AND co.tool = o.tool
              AND co.superseded_by IS NULL AND co.usage_date BETWEEN p_period_start AND p_period_end
              AND (co.consumed_quantity IS NULL OR co.consumed_quantity > 0))
      ) x),
    'unassigned', jsonb_build_object(
      'cost', v_unassigned,
      'share', CASE WHEN v_effective <> 0 THEN round(v_unassigned / v_effective, 4) END),
    'coverage', jsonb_build_object(
      'spend_with_usage_data', v_covered_cost,
      'spend_with_usage_data_share', CASE WHEN v_effective <> 0 THEN round(v_covered_cost / v_effective, 4) END,
      'identities_seen', v_ident_total,
      'identities_matched', v_ident_matched,
      'identity_match_share', CASE WHEN v_ident_total > 0 THEN round(v_ident_matched::numeric / v_ident_total, 4) END,
      'unmatched_identities', (
        SELECT coalesce(jsonb_agg(jsonb_build_object('vendor', u.vendor, 'subject', u.external_subject)
                                  ORDER BY u.vendor, u.external_subject), '[]'::jsonb)
        FROM public.unmatched_identity u
        WHERE u.org_id = p_org_id AND EXISTS (
          SELECT 1 FROM public.consumption co WHERE co.org_id = p_org_id AND co.identity_id = u.identity_id
            AND co.superseded_by IS NULL AND co.usage_date BETWEEN p_period_start AND p_period_end))),
    'unit_metric', CASE WHEN p_unit_name IS NULL OR coalesce(p_unit_count, 0) <= 0 THEN NULL ELSE jsonb_build_object(
      'unit', p_unit_name, 'count', p_unit_count, 'scope', coalesce(p_unit_team, 'organization'),
      'marginal_cost', v_marginal, 'fully_loaded_cost', v_full,
      'marginal_per_unit', round(v_marginal / p_unit_count, 4),
      'fully_loaded_per_unit', round(v_full / p_unit_count, 4),
      'definition', 'marginal = usage-based charges; fully loaded = all charges incl. seats, tax and credits') END,
    'gate', jsonb_build_object(
      'reconciled_to_the_cent', v_invoice_total = v_billed,
      'unassigned_share_at_most_20pct', v_effective <> 0 AND v_unassigned / v_effective <= 0.20));

  SELECT id INTO v_prev FROM public.report_snapshot
  WHERE org_id = p_org_id AND period_start = p_period_start AND period_end = p_period_end
  ORDER BY created_at DESC, id LIMIT 1;

  INSERT INTO public.report_snapshot (org_id, period_start, period_end, run_id, calc_version, report,
                                      content_hash, supersedes_id)
  VALUES (p_org_id, p_period_start, p_period_end, p_run_id, v_calc_version, v_report,
          encode(extensions.digest(v_report::text, 'sha256'), 'hex'), v_prev)
  RETURNING id INTO v_id;

  PERFORM public.append_audit_event(p_org_id, 'pilot.report_built', 'report_snapshot', v_id::text,
    jsonb_build_object('run_id', p_run_id, 'period_start', p_period_start, 'period_end', p_period_end,
                       'supersedes', v_prev));
  RETURN v_id;
END;
$$;

-- ---------------------------------------------------------------------------
-- 15. Function privileges
-- ---------------------------------------------------------------------------
REVOKE ALL ON FUNCTION public.audit_event_hash(text, text, bigint, timestamptz, uuid, text, text, text, jsonb) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.audit_events_chain()                       FROM PUBLIC;
REVOKE ALL ON FUNCTION public.reject_mutation()                          FROM PUBLIC;
REVOKE ALL ON FUNCTION public.audit_events_guard()                       FROM PUBLIC;
REVOKE ALL ON FUNCTION public.append_audit_event(text, text, text, text, jsonb) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.verify_audit_chain(text)                   FROM PUBLIC;
REVOKE ALL ON FUNCTION public.assert_invoice_balanced(text, uuid)        FROM PUBLIC;
REVOKE ALL ON FUNCTION public.assert_charge_assigned(text, uuid, uuid)   FROM PUBLIC;
REVOKE ALL ON FUNCTION public.charge_conservation_trg()                  FROM PUBLIC;
REVOKE ALL ON FUNCTION public.invoice_conservation_trg()                 FROM PUBLIC;
REVOKE ALL ON FUNCTION public.assignment_conservation_trg()              FROM PUBLIC;
REVOKE ALL ON FUNCTION public.pilot_party(text, text, text)              FROM PUBLIC;
REVOKE ALL ON FUNCTION public.pilot_invoiced_vendor(text, text)          FROM PUBLIC;
REVOKE ALL ON FUNCTION public.pilot_derived_contract(text, uuid, date, uuid) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.pilot_offering(text, uuid, text, text, text)   FROM PUBLIC;
REVOKE ALL ON FUNCTION public.pilot_ingest(text, jsonb)                  FROM PUBLIC;
REVOKE ALL ON FUNCTION public.run_assignment_v0(text, date, date)        FROM PUBLIC;
REVOKE ALL ON FUNCTION public.build_pilot_report(text, date, date, uuid, text, numeric, text) FROM PUBLIC;

GRANT EXECUTE ON FUNCTION public.append_audit_event(text, text, text, text, jsonb) TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.verify_audit_chain(text)                   TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.pilot_ingest(text, jsonb)                  TO authenticated;
GRANT EXECUTE ON FUNCTION public.run_assignment_v0(text, date, date)        TO authenticated;
GRANT EXECUTE ON FUNCTION public.build_pilot_report(text, date, date, uuid, text, numeric, text) TO authenticated;
