-- Phase 1 W3.5: financial adjustments and the invoice reconciler (v3.1 §2).
--
-- Reported usage cost is the operational truth (daily); the invoice is the
-- financial truth (monthly). Every invoice line that is not usage becomes a
-- financial adjustment with a category and a treatment; what is left is the
-- unexplained variance, which is computed, stored, owned and never spread.
--
--   financial_adjustment    v3.1 §2.3: one current row per invoice line that is
--                           not usage, plus one variance row per invoice.
--                           Insert-only; a change is a new revision.
--   invoice_reconciliation  one current row per reconciled invoice: the
--                           equation's terms, the tolerance, the status and
--                           the variance owner. A later revision is a
--                           restatement; old rows are never edited.
--   reconcile_propose       invoice lines -> proposed adjustments
--   adjustment_confirm      a person confirms (or reclassifies) a proposal
--   reconcile_close         computes the variance row and the status (§2.4)
--   reconciliation_status   where an invoice stands
--   financial_view          the reconciled view of one invoice (§2.4, §2.6)
--   operational_view        reported -> allocated, by day range (§2.6)
--
-- The equation, per invoice (one provider account, one currency):
--   invoice_total = Σ reported usage cost in the billing period
--                 + Σ confirmed adjustments that are not in_reported
--                 + unexplained_variance
-- An in_reported adjustment (a discount the provider already reports net of,
-- a commitment drawdown) explains part of the invoice that is already in the
-- reported usage, so it is listed but not added again.
--
-- Decisions taken here (flagged in the PR):
--   * A proposal never counts: its treatment is org_level and the
--     reconciler's suggestion is kept in suggested_treatment. Only a
--     confirmed row enters the equation or the financial view. This keeps
--     v3.1's check (allocate_with_usage only when confirmed) as written.
--   * An invoice is reconciled against one provider account: its billing
--     account is linked to the account (billing_account.provider_account_id).
--     reconcile_propose links it when exactly one provider account has the
--     invoice's account id as its external id; otherwise an admin links it.
--   * The invoice file's charge_type (discount / credit / tax / …) is now
--     stored on the charge, because charge_category alone cannot tell a
--     discount from a credit.
--   * A credit line is proposed as credit_service (org_level, never spread);
--     a person may reclassify it as credit_promotional. Tolerance is
--     max(pct × |total|, the floor for the invoice's currency); the default
--     floor is USD 25 only, so other currencies get the percentage alone
--     until the org sets a floor for them.
--   * allocate_with_seats: a seat fee is allocated to people by the
--     allocation run (W3.4); the view reads those rows. A seat refund is
--     spread over the refunded charge's seat rows.

-- ---------------------------------------------------------------------------
-- 1. Org settings (p1plan: configurable per org)
CREATE OR REPLACE FUNCTION public.recon_floor_ok(p jsonb)
RETURNS boolean
LANGUAGE sql IMMUTABLE
SET search_path = ''
AS $$
  SELECT jsonb_typeof(p) = 'object'
     AND NOT EXISTS (SELECT 1 FROM jsonb_each(p) e
                     WHERE e.key !~ '^[A-Z]{3}$' OR jsonb_typeof(e.value) <> 'number' OR (e.value)::text::numeric < 0);
$$;

ALTER TABLE public.organizations
  ADD COLUMN tax_recoverable       boolean NOT NULL DEFAULT true,
  ADD COLUMN recon_tolerance_pct   numeric NOT NULL DEFAULT 0.5 CHECK (recon_tolerance_pct >= 0 AND recon_tolerance_pct <= 100),
  ADD COLUMN recon_tolerance_floor jsonb   NOT NULL DEFAULT '{"USD": 25}' CHECK (public.recon_floor_ok(recon_tolerance_floor)),
  ADD COLUMN credit_view           text    NOT NULL DEFAULT 'gross' CHECK (credit_view IN ('gross', 'net'));
COMMENT ON COLUMN public.organizations.tax_recoverable IS
  'true: tax lines are excluded from AI spend (default). false: non-recoverable, shown at org level.';
COMMENT ON COLUMN public.organizations.recon_tolerance_floor IS
  'Per-currency minimum variance tolerance, e.g. {"USD": 25}. A currency not listed has the percentage only.';
COMMENT ON COLUMN public.organizations.credit_view IS
  'Default financial view: gross (promotional credits at org level) or net (spread with usage).';

-- ---------------------------------------------------------------------------
-- 2. The invoice line's own type, from the file
ALTER TABLE public.charge ADD COLUMN charge_type text
  CHECK (charge_type IN ('seat_fee', 'included_pool', 'prepaid_credit', 'usage', 'tax', 'credit', 'discount', 'adjustment', 'other'));
COMMENT ON COLUMN public.charge.charge_type IS
  'The line type the invoice file gave (generic invoice CSV charge_type). NULL: the file did not say.';

-- ---------------------------------------------------------------------------
-- 3. pilot_ingest, as in 20261227000000_early_spend_view.sql except that an
-- invoice line's charge_type is stored.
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

    -- A seat file loaded before any invoice created the vendor's only account,
    -- with no currency yet. The first invoice adopts it, so its seats and
    -- the invoice's lines share one account and contract.
    UPDATE public.billing_account ba SET external_id = coalesce(nullif(inv ->> 'account_external_id', ''), 'default')
    WHERE ba.org_id = p_org_id AND ba.invoice_issuer_party_id = v_issuer AND ba.billing_currency IS NULL
      AND (SELECT count(*) FROM public.billing_account x WHERE x.org_id = p_org_id AND x.invoice_issuer_party_id = v_issuer) = 1
      AND NOT EXISTS (SELECT 1 FROM public.invoice i WHERE i.org_id = p_org_id AND i.billing_account_id = ba.id);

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
        publisher_party_id, description, charge_category, charge_type, charge_class, corrects_charge_id, charge_frequency,
        tool, model, offering_id, price_component_id, billing_period_start, charge_period_start, charge_period_end,
        pricing_quantity, pricing_unit, list_cost, billed_cost, effective_cost, billing_currency,
        owner_email, owner_team, origin, spend_identity, evidence_raw_id)
      VALUES (
        p_org_id, v_inv, (ln ->> 'line_number')::integer, v_acct, v_issuer, v_prov,
        v_pub, ln ->> 'description', ln ->> 'charge_category', nullif(ln ->> 'charge_type', ''),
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
    -- Seats may load before the invoice (they are not money); usage still may not.
    v_vendor := public.pilot_seat_vendor(p_org_id, s ->> 'vendor');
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
-- 4. Billing account -> provider account
ALTER TABLE public.billing_account ADD COLUMN provider_account_id uuid;
ALTER TABLE public.billing_account ADD CONSTRAINT billing_account_provider_account_fkey
  FOREIGN KEY (org_id, provider_account_id) REFERENCES public.provider_account (org_id, id);
COMMENT ON COLUMN public.billing_account.provider_account_id IS
  'The provider account whose reported usage this billing account''s invoices are reconciled against.';

-- ---------------------------------------------------------------------------
-- 5. Financial adjustments (v3.1 §2.3)
CREATE TABLE public.financial_adjustment (
  org_id              text        NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
  id                  uuid        NOT NULL DEFAULT gen_random_uuid(),
  provider_account_id uuid        NOT NULL,
  invoice_id          uuid,                         -- NULL for contract-derived adjustments (none yet)
  invoice_line_ref    text,                         -- the line number on the invoice
  charge_id           uuid,                         -- the invoice line; NULL for the variance row
  service_period      daterange   NOT NULL,         -- canonical [) days
  category            text        NOT NULL CHECK (category IN ('usage', 'revision', 'discount', 'commitment_drawdown',
                        'commitment_shortfall', 'seat', 'credit_promotional', 'credit_service', 'refund',
                        'contract_adjustment', 'tax', 'fx', 'unexplained_variance')),
  amount              numeric     NOT NULL,         -- signed: credits, discounts and refunds are negative
  currency            char(3)     NOT NULL CHECK (currency ~ '^[A-Z]{3}$'),
  scope               jsonb       NOT NULL,         -- {"level":"usage","filter":{"model":[…],"workspace":[…]}}
                                                    -- | {"level":"seat_pool","offering_id":"…"} | {"level":"org"}
  treatment           text        NOT NULL CHECK (treatment IN ('in_reported', 'allocate_with_usage', 'allocate_with_seats', 'org_level', 'excluded')),
  suggested_treatment text        CHECK (suggested_treatment IN ('in_reported', 'allocate_with_usage', 'allocate_with_seats', 'org_level', 'excluded')),
  reason              text,                         -- why the reconciler proposed this
  refunds_adjustment  uuid,                         -- for refunds: the adjustment of the line it reverses, if it had one
  refunds_charge_id   uuid,                         -- for refunds: the line it reverses
  status              text        NOT NULL CHECK (status IN ('proposed', 'confirmed')),
  confirmed_by        uuid,
  confirmed_at        timestamptz,
  revision            integer     NOT NULL DEFAULT 1 CHECK (revision >= 1),
  superseded_by       uuid,
  created_at          timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (org_id, id),
  -- v3.1 §2.3
  CHECK (category <> 'unexplained_variance' OR treatment = 'org_level'),
  CHECK (treatment <> 'allocate_with_usage' OR status = 'confirmed'),
  -- a proposal is inert until confirmed
  CHECK (status <> 'proposed' OR (treatment = 'org_level' AND suggested_treatment IS NOT NULL)),
  CHECK ((status = 'confirmed') = (confirmed_at IS NOT NULL)),
  CHECK (status <> 'confirmed' OR confirmed_by IS NOT NULL),
  -- an invoice adjustment is a line, or the invoice's variance
  CHECK (CASE WHEN category = 'unexplained_variance' THEN charge_id IS NULL AND invoice_id IS NOT NULL AND status = 'confirmed'
              ELSE (invoice_id IS NULL) = (charge_id IS NULL) END),
  CHECK (lower(service_period) IS NOT NULL AND upper(service_period) IS NOT NULL),
  CHECK (scope ->> 'level' IN ('usage', 'seat_pool', 'org')),
  CHECK (status = 'proposed' OR CASE treatment
           WHEN 'allocate_with_usage' THEN scope ->> 'level' = 'usage'
           WHEN 'allocate_with_seats' THEN scope ->> 'level' = 'seat_pool'
           WHEN 'in_reported'         THEN scope ->> 'level' IN ('usage', 'org')
           ELSE scope ->> 'level' = 'org' END),
  CHECK ((category = 'refund') = (refunds_charge_id IS NOT NULL)),
  FOREIGN KEY (org_id, provider_account_id) REFERENCES public.provider_account (org_id, id),
  FOREIGN KEY (org_id, invoice_id)          REFERENCES public.invoice (org_id, id) ON DELETE CASCADE,
  FOREIGN KEY (org_id, charge_id)           REFERENCES public.charge (org_id, id) ON DELETE CASCADE,
  FOREIGN KEY (org_id, refunds_charge_id)   REFERENCES public.charge (org_id, id),
  FOREIGN KEY (org_id, refunds_adjustment)  REFERENCES public.financial_adjustment (org_id, id),
  FOREIGN KEY (org_id, superseded_by)       REFERENCES public.financial_adjustment (org_id, id) DEFERRABLE INITIALLY DEFERRED
);
-- One current row per invoice line, and one current variance row per invoice.
CREATE UNIQUE INDEX financial_adjustment_line_current_uidx ON public.financial_adjustment (org_id, charge_id)
  WHERE superseded_by IS NULL AND charge_id IS NOT NULL;
CREATE UNIQUE INDEX financial_adjustment_variance_current_uidx ON public.financial_adjustment (org_id, invoice_id)
  WHERE superseded_by IS NULL AND category = 'unexplained_variance';
CREATE INDEX financial_adjustment_invoice_idx ON public.financial_adjustment (org_id, invoice_id) WHERE superseded_by IS NULL;

-- Insert-only: a row may only be superseded, once. Deleted only with its
-- invoice, line or organization.
CREATE OR REPLACE FUNCTION public.recon_insert_only() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF TG_OP = 'DELETE' THEN
    -- pg_trigger_depth() > 1: a cascade from the invoice, line or organization.
    IF pg_trigger_depth() > 1 OR NOT EXISTS (SELECT 1 FROM public.organizations WHERE id = OLD.org_id) THEN
      RETURN OLD;
    END IF;
    RAISE EXCEPTION '% rows are never deleted; a revision supersedes them', TG_TABLE_NAME USING ERRCODE = '42501';
  END IF;
  IF OLD.superseded_by IS NOT NULL OR NEW.superseded_by IS NULL
     OR (to_jsonb(NEW) - 'superseded_by') IS DISTINCT FROM (to_jsonb(OLD) - 'superseded_by') THEN
    RAISE EXCEPTION '% rows can only be superseded, once', TG_TABLE_NAME USING ERRCODE = '23514';
  END IF;
  RETURN NEW;
END $$;
REVOKE ALL ON FUNCTION public.recon_insert_only() FROM PUBLIC;
CREATE TRIGGER financial_adjustment_insert_only BEFORE UPDATE OR DELETE ON public.financial_adjustment
  FOR EACH ROW EXECUTE FUNCTION public.recon_insert_only();

-- ---------------------------------------------------------------------------
-- 6. Reconciliations (v3.1 §2.4)
CREATE TABLE public.invoice_reconciliation (
  org_id                 text        NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
  id                     uuid        NOT NULL DEFAULT gen_random_uuid(),
  invoice_id             uuid        NOT NULL,
  provider_account_id    uuid        NOT NULL,
  currency               char(3)     NOT NULL,
  billing_period         daterange   NOT NULL,
  invoice_total          numeric     NOT NULL,
  reported_usage         numeric     NOT NULL,   -- Σ current usage cost facts, billing period, invoice currency
  reported_basis         text        NOT NULL CHECK (reported_basis IN ('list', 'contracted', 'unknown', 'mixed', 'none')),
  adjustments_total      numeric     NOT NULL,   -- Σ confirmed adjustments, not in_reported, not variance
  in_reported_total      numeric     NOT NULL,   -- Σ confirmed in_reported adjustments (explained, already in usage)
  excluded_total         numeric     NOT NULL,   -- part of adjustments_total excluded from AI spend (recoverable tax)
  variance               numeric     NOT NULL,
  tolerance              numeric     NOT NULL CHECK (tolerance >= 0),
  status                 text        NOT NULL CHECK (status IN ('reconciled', 'reconciled_with_variance')),
  variance_owner         text        CHECK (variance_owner IS NULL OR btrim(variance_owner) <> ''),
  variance_adjustment_id uuid        NOT NULL,
  adjustment_ids         uuid[]      NOT NULL,   -- the confirmed line adjustments used, sorted
  inputs_hash            text        NOT NULL,
  revision               integer     NOT NULL DEFAULT 1 CHECK (revision >= 1),   -- > 1: restated
  superseded_by          uuid,
  created_by             uuid        NOT NULL,
  created_at             timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (org_id, id),
  CHECK (invoice_total = reported_usage + adjustments_total + variance),
  CHECK ((status = 'reconciled') = (abs(variance) <= tolerance)),
  CHECK (status = 'reconciled' OR variance_owner IS NOT NULL),
  FOREIGN KEY (org_id, invoice_id)             REFERENCES public.invoice (org_id, id) ON DELETE CASCADE,
  FOREIGN KEY (org_id, provider_account_id)    REFERENCES public.provider_account (org_id, id),
  FOREIGN KEY (org_id, variance_adjustment_id) REFERENCES public.financial_adjustment (org_id, id),
  FOREIGN KEY (org_id, superseded_by)          REFERENCES public.invoice_reconciliation (org_id, id) DEFERRABLE INITIALLY DEFERRED
);
CREATE UNIQUE INDEX invoice_reconciliation_current_uidx ON public.invoice_reconciliation (org_id, invoice_id)
  WHERE superseded_by IS NULL;
CREATE TRIGGER invoice_reconciliation_insert_only BEFORE UPDATE OR DELETE ON public.invoice_reconciliation
  FOR EACH ROW EXECUTE FUNCTION public.recon_insert_only();

-- A billing account that has a reconciliation keeps its provider account.
CREATE OR REPLACE FUNCTION public.billing_account_link_guard() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF OLD.provider_account_id IS NOT NULL AND NEW.provider_account_id IS DISTINCT FROM OLD.provider_account_id
     AND EXISTS (SELECT 1 FROM public.invoice_reconciliation r
                 JOIN public.invoice i ON i.org_id = r.org_id AND i.id = r.invoice_id
                 WHERE i.org_id = OLD.org_id AND i.billing_account_id = OLD.id) THEN
    RAISE EXCEPTION 'this billing account''s invoices are reconciled against its provider account; it cannot be relinked'
      USING ERRCODE = '23514';
  END IF;
  RETURN NEW;
END $$;
REVOKE ALL ON FUNCTION public.billing_account_link_guard() FROM PUBLIC;
CREATE TRIGGER billing_account_link_guard BEFORE UPDATE OF provider_account_id ON public.billing_account
  FOR EACH ROW EXECUTE FUNCTION public.billing_account_link_guard();

-- Members read; writes only through the functions below.
ALTER TABLE public.financial_adjustment ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.invoice_reconciliation ENABLE ROW LEVEL SECURITY;
CREATE POLICY financial_adjustment_member_read ON public.financial_adjustment FOR SELECT TO authenticated
  USING (public.is_org_member(org_id));
CREATE POLICY invoice_reconciliation_member_read ON public.invoice_reconciliation FOR SELECT TO authenticated
  USING (public.is_org_member(org_id));
REVOKE ALL ON TABLE public.financial_adjustment, public.invoice_reconciliation FROM PUBLIC, anon, authenticated, service_role;
GRANT SELECT ON TABLE public.financial_adjustment, public.invoice_reconciliation TO authenticated, service_role;

-- ---------------------------------------------------------------------------
-- 7. Helpers (internal: no API role calls them)

-- Money at its own significant scale, at least cents: 17.400000 -> 17.40,
-- 54.117000 -> 54.117. Exact: only trailing zeros go.
CREATE OR REPLACE FUNCTION public.recon_money(p numeric)
RETURNS numeric
LANGUAGE sql IMMUTABLE
SET search_path = ''
AS $$
  SELECT round(p, greatest(2, scale(trim_scale(p))));
$$;

-- The variance tolerance for an invoice: max(pct × |total|, the currency's floor).
CREATE OR REPLACE FUNCTION public.recon_tolerance(p_org text, p_currency text, p_total numeric)
RETURNS numeric
LANGUAGE sql STABLE
SET search_path = ''
AS $$
  SELECT greatest(o.recon_tolerance_pct / 100 * abs(p_total), coalesce((o.recon_tolerance_floor ->> p_currency)::numeric, 0))
  FROM public.organizations o WHERE o.id = p_org;
$$;

-- Reported usage cost: current usage cost facts of the account, in the
-- currency, on the days. basis: the facts' reported_basis, or mixed / none.
CREATE OR REPLACE FUNCTION public.recon_reported_usage(p_org text, p_account uuid, p_currency text, p_from date, p_to date,
  OUT amount numeric, OUT basis text, OUT other_currency_facts integer)
LANGUAGE sql STABLE
SET search_path = ''
AS $$
  SELECT coalesce(sum(f.amount) FILTER (WHERE f.currency = p_currency), 0),
         CASE count(DISTINCT f.reported_basis) FILTER (WHERE f.currency = p_currency)
           WHEN 0 THEN 'none'
           WHEN 1 THEN min(f.reported_basis) FILTER (WHERE f.currency = p_currency)
           ELSE 'mixed' END,
         (count(*) FILTER (WHERE f.currency <> p_currency))::integer
  FROM public.cost_fact f
  WHERE f.org_id = p_org AND f.provider_account_id = p_account AND f.superseded_by IS NULL AND f.is_usage
    AND f.cost_date BETWEEN p_from AND p_to;
$$;

-- A usage scope's filter: {} (all usage of the account), or lists of models
-- (provider model ids) and workspaces (the provider's workspace ids).
CREATE OR REPLACE FUNCTION public.recon_scope_ok(p_scope jsonb)
RETURNS boolean
LANGUAGE sql IMMUTABLE
SET search_path = ''
AS $$
  SELECT CASE p_scope ->> 'level'
    WHEN 'org' THEN p_scope = '{"level":"org"}'::jsonb
    WHEN 'seat_pool' THEN (SELECT array_agg(k ORDER BY k) FROM jsonb_object_keys(p_scope) k) = ARRAY['level', 'offering_id']
                          AND (p_scope ->> 'offering_id') ~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
    WHEN 'usage' THEN (SELECT array_agg(k ORDER BY k) FROM jsonb_object_keys(p_scope) k) = ARRAY['filter', 'level']
                      AND jsonb_typeof(p_scope -> 'filter') = 'object'
                      AND NOT EXISTS (SELECT 1 FROM jsonb_each(p_scope -> 'filter') e
                                      WHERE e.key NOT IN ('model', 'workspace') OR jsonb_typeof(e.value) <> 'array'
                                         OR jsonb_array_length(e.value) = 0
                                         OR EXISTS (SELECT 1 FROM jsonb_array_elements(e.value) v
                                                    WHERE jsonb_typeof(v) <> 'string' OR btrim(v #>> '{}') = ''))
    ELSE false END;
$$;

CREATE OR REPLACE FUNCTION public.recon_fact_in_scope(p_model text, p_workspace text, p_filter jsonb)
RETURNS boolean
LANGUAGE sql IMMUTABLE
SET search_path = ''
AS $$
  SELECT (NOT (coalesce(p_filter, '{}') ? 'model')
          OR p_model IN (SELECT jsonb_array_elements_text(p_filter -> 'model')))
     AND (NOT (coalesce(p_filter, '{}') ? 'workspace')
          OR p_workspace IN (SELECT jsonb_array_elements_text(p_filter -> 'workspace')));
$$;

-- Which treatments a category may have (v3.1 §2.2). credit_promotional is
-- org_level when stored; the net view spreads it at read time.
CREATE OR REPLACE FUNCTION public.recon_treatment_ok(p_category text, p_treatment text)
RETURNS boolean
LANGUAGE sql IMMUTABLE
SET search_path = ''
AS $$
  SELECT p_treatment = ANY (CASE p_category
    WHEN 'revision'             THEN ARRAY['in_reported']
    WHEN 'discount'             THEN ARRAY['allocate_with_usage', 'in_reported', 'org_level']
    WHEN 'commitment_drawdown'  THEN ARRAY['in_reported']
    WHEN 'commitment_shortfall' THEN ARRAY['org_level']
    WHEN 'seat'                 THEN ARRAY['allocate_with_seats', 'org_level']
    WHEN 'credit_promotional'   THEN ARRAY['org_level']
    WHEN 'credit_service'       THEN ARRAY['org_level']
    WHEN 'refund'               THEN ARRAY['allocate_with_usage', 'allocate_with_seats', 'in_reported', 'org_level', 'excluded']
    WHEN 'contract_adjustment'  THEN ARRAY['org_level', 'allocate_with_usage']
    WHEN 'tax'                  THEN ARRAY['excluded', 'org_level']
    WHEN 'fx'                   THEN ARRAY['org_level']
    ELSE ARRAY[]::text[] END);   -- usage lines are not adjustments; variance is computed
$$;

-- What an invoice line is, for the reconciler. The file's charge_type wins
-- over charge_category; a seat fee is known by its price component.
CREATE OR REPLACE FUNCTION public.recon_line_kind(
  p_category text, p_type text, p_price_type text, p_corrects uuid, p_amount numeric)
RETURNS text
LANGUAGE sql IMMUTABLE
SET search_path = ''
AS $$
  SELECT CASE
    WHEN p_corrects IS NOT NULL THEN 'correction'
    WHEN p_price_type = 'seat_fee' THEN CASE WHEN p_amount >= 0 THEN 'seat' ELSE 'seat_credit' END
    ELSE CASE coalesce(nullif(p_type, 'other'), '')
      WHEN 'usage'      THEN 'usage'
      WHEN 'discount'   THEN 'discount'
      WHEN 'credit'     THEN 'credit'
      WHEN 'tax'        THEN 'tax'
      WHEN 'adjustment' THEN 'adjustment'
      WHEN ''           THEN CASE p_category
                               WHEN 'Usage' THEN 'usage' WHEN 'Tax' THEN 'tax' WHEN 'Credit' THEN 'credit'
                               WHEN 'Adjustment' THEN 'adjustment' ELSE 'purchase' END
      ELSE 'purchase' END   -- seat_fee without a price component, prepaid_credit, included_pool
  END;
$$;

-- The invoice's lines with their kind.
CREATE OR REPLACE FUNCTION public.recon_lines(p_org text, p_invoice uuid)
RETURNS TABLE (charge_id uuid, line_number integer, kind text, amount numeric, currency char(3), period daterange,
               offering_id uuid, corrects_charge_id uuid)
LANGUAGE sql STABLE
SET search_path = ''
AS $$
  SELECT c.id, c.line_number,
         public.recon_line_kind(c.charge_category, c.charge_type, pc.type, c.corrects_charge_id, c.effective_cost),
         c.effective_cost, c.billing_currency, daterange(c.charge_period_start, c.charge_period_end, '[]'),
         c.offering_id, c.corrects_charge_id
  FROM public.charge c
  LEFT JOIN public.price_component pc ON pc.org_id = c.org_id AND pc.id = c.price_component_id
  WHERE c.org_id = p_org AND c.invoice_id = p_invoice;
$$;

-- Split an amount over weights by largest remainder, exactly: shares at
-- max(2, the amount's significant scale) decimals, remainders by size, ties
-- to the lower key (the engine's rule; callers key Unattributed last).
CREATE OR REPLACE FUNCTION public.recon_split(p_amount numeric, p_keys text[], p_weights numeric[])
RETURNS TABLE (key text, share numeric)
LANGUAGE plpgsql IMMUTABLE
SET search_path = ''
AS $$
DECLARE
  v_scale integer := greatest(2, scale(trim_scale(p_amount)));
  v_units numeric := abs(p_amount) * power(10::numeric, v_scale);   -- an integer
  v_sign  integer := CASE WHEN p_amount < 0 THEN -1 ELSE 1 END;
  v_total numeric;
BEGIN
  IF cardinality(p_keys) IS DISTINCT FROM cardinality(p_weights)
     OR EXISTS (SELECT 1 FROM unnest(p_weights) w WHERE w IS NULL OR w < 0) THEN
    RAISE EXCEPTION 'recon_split needs one non-negative weight per key' USING ERRCODE = '22023';
  END IF;
  SELECT sum(w) INTO v_total FROM unnest(p_weights) w;
  IF coalesce(v_total, 0) = 0 THEN
    RAISE EXCEPTION 'recon_split has nothing to split over' USING ERRCODE = '22023';
  END IF;
  RETURN QUERY
  WITH base AS (
    SELECT u.k, div(v_units * u.w, v_total) AS q, mod(v_units * u.w, v_total) AS r
    FROM unnest(p_keys, p_weights) AS u(k, w)),
  ranked AS (
    SELECT b.k, b.q, row_number() OVER (ORDER BY b.r DESC, b.k) AS rn, v_units - sum(b.q) OVER () AS left_over
    FROM base b)
  SELECT x.k, round(v_sign * (x.q + CASE WHEN x.rn <= x.left_over THEN 1 ELSE 0 END) / power(10::numeric, v_scale), v_scale)
  FROM ranked x;
END $$;

-- The current allocation of usage: per day, the committed run with the
-- highest epoch that covers the day and allocates the dimension. Cells of the
-- account and currency whose cost facts are all in the filter, summed per
-- target; then 'not_allocated' = reported usage in scope − allocated (days no
-- run has covered yet, or facts revised since the run). It may be negative.
CREATE OR REPLACE FUNCTION public.recon_cell_usage(p_org text, p_account uuid, p_currency text, p_from date, p_to date,
  p_dimension text, p_filter jsonb)
RETURNS TABLE (target_type text, target_id uuid, amount numeric)
LANGUAGE sql STABLE
SET search_path = ''
AS $$
  WITH runs AS (
    SELECT r.id, r.epoch, r.from_day, r.to_day FROM public.alloc_run r
    WHERE r.org_id = p_org AND r.status = 'committed' AND p_dimension = ANY (r.dimensions)
      AND r.from_day <= p_to AND r.to_day >= p_from),
  pick AS (
    SELECT DISTINCT ON (g.day) g.day, r.id AS run_id
    FROM (SELECT d::date AS day FROM generate_series(p_from::timestamp, p_to::timestamp, interval '1 day') d) g
    JOIN runs r ON g.day BETWEEN r.from_day AND r.to_day
    ORDER BY g.day, r.epoch DESC),
  cells AS (
    SELECT c.alloc_run_id, c.cell_key FROM pick p
    JOIN public.alloc_cell c ON c.org_id = p_org AND c.alloc_run_id = p.run_id AND c.cell_day = p.day
    WHERE c.provider_account_id = p_account AND c.currency = p_currency
      AND NOT EXISTS (SELECT 1 FROM public.cost_fact f
                      WHERE f.org_id = p_org AND f.id = ANY (c.cost_fact_ids)
                        AND NOT public.recon_fact_in_scope(f.provider_model_id, f.workspace_external_id, p_filter))),
  alloc AS (
    SELECT a.target_type, a.target_id, sum(a.amount) AS amount
    FROM cells c
    JOIN public.allocation a ON a.org_id = p_org AND a.alloc_run_id = c.alloc_run_id AND a.cell_key = c.cell_key
     AND a.source_kind = 'cost_cell' AND a.dimension = p_dimension
    GROUP BY a.target_type, a.target_id),
  gap AS (
    SELECT coalesce(sum(f.amount), 0) - coalesce((SELECT sum(x.amount) FROM alloc x), 0) AS amount
    FROM public.cost_fact f
    WHERE f.org_id = p_org AND f.provider_account_id = p_account AND f.currency = p_currency AND f.superseded_by IS NULL
      AND f.is_usage AND f.cost_date BETWEEN p_from AND p_to
      AND public.recon_fact_in_scope(f.provider_model_id, f.workspace_external_id, p_filter))
  SELECT a.target_type, a.target_id, a.amount FROM alloc a WHERE a.amount <> 0
  UNION ALL
  SELECT 'not_allocated', NULL, g.amount FROM gap g WHERE g.amount <> 0;
$$;

-- A seat charge's current allocation: the committed person run with the
-- highest epoch that took the charge.
CREATE OR REPLACE FUNCTION public.recon_seat_rows(p_org text, p_charge uuid)
RETURNS TABLE (target_type text, target_id uuid, amount numeric)
LANGUAGE sql STABLE
SET search_path = ''
AS $$
  WITH run AS (
    SELECT r.id FROM public.alloc_seat_charge s
    JOIN public.alloc_run r ON r.org_id = s.org_id AND r.id = s.alloc_run_id
    WHERE s.org_id = p_org AND s.charge_id = p_charge AND r.status = 'committed' AND 'person' = ANY (r.dimensions)
    ORDER BY r.epoch DESC LIMIT 1)
  SELECT a.target_type, a.target_id, a.amount
  FROM run JOIN public.allocation a ON a.org_id = p_org AND a.alloc_run_id = run.id
   AND a.source_kind = 'seat_charge' AND a.charge_id = p_charge;
$$;

-- The figures the equation uses for an invoice, from its current confirmed
-- adjustments and the reported usage now.
CREATE OR REPLACE FUNCTION public.recon_terms(p_org text, p_invoice uuid, p_variance_owner text,
  OUT provider_account_id uuid, OUT currency text, OUT period_from date, OUT period_to date, OUT invoice_total numeric,
  OUT reported_usage numeric, OUT reported_basis text, OUT other_currency_facts integer,
  OUT adjustments_total numeric, OUT in_reported_total numeric, OUT excluded_total numeric,
  OUT variance numeric, OUT tolerance numeric, OUT adjustment_ids uuid[], OUT inputs_hash text)
LANGUAGE plpgsql STABLE
SET search_path = ''
AS $$
BEGIN
  SELECT ba.provider_account_id, i.currency, i.billing_period_start, i.billing_period_end, i.total
    INTO provider_account_id, currency, period_from, period_to, invoice_total
  FROM public.invoice i JOIN public.billing_account ba ON ba.org_id = i.org_id AND ba.id = i.billing_account_id
  WHERE i.org_id = p_org AND i.id = p_invoice;
  IF provider_account_id IS NULL THEN
    RETURN;
  END IF;
  SELECT u.amount, u.basis, u.other_currency_facts INTO reported_usage, reported_basis, other_currency_facts
  FROM public.recon_reported_usage(p_org, provider_account_id, currency, period_from, period_to) u;
  SELECT coalesce(sum(a.amount) FILTER (WHERE a.treatment <> 'in_reported'), 0),
         coalesce(sum(a.amount) FILTER (WHERE a.treatment = 'in_reported'), 0),
         coalesce(sum(a.amount) FILTER (WHERE a.treatment = 'excluded'), 0),
         coalesce(array_agg(a.id ORDER BY a.id), ARRAY[]::uuid[])
    INTO adjustments_total, in_reported_total, excluded_total, adjustment_ids
  FROM public.financial_adjustment a
  LEFT JOIN public.recon_lines(p_org, p_invoice) l ON l.charge_id = a.charge_id
  WHERE a.org_id = p_org AND a.invoice_id = p_invoice AND a.superseded_by IS NULL AND a.status = 'confirmed'
    AND a.category <> 'unexplained_variance'
    AND l.kind IS DISTINCT FROM 'usage';   -- a line edited into a usage line no longer has an adjustment
  reported_usage := public.recon_money(reported_usage);
  adjustments_total := public.recon_money(adjustments_total);
  in_reported_total := public.recon_money(in_reported_total);
  excluded_total := public.recon_money(excluded_total);
  variance := public.recon_money(invoice_total - reported_usage - adjustments_total);
  tolerance := public.recon_money(public.recon_tolerance(p_org, currency, invoice_total));
  inputs_hash := encode(extensions.digest(concat_ws('|', provider_account_id, currency, invoice_total, reported_usage,
                   reported_basis, array_to_string(adjustment_ids, ','), tolerance, coalesce(btrim(p_variance_owner), '')), 'sha256'), 'hex');
END $$;

REVOKE ALL ON FUNCTION public.recon_money(numeric), public.recon_tolerance(text, text, numeric),
  public.recon_reported_usage(text, uuid, text, date, date), public.recon_scope_ok(jsonb),
  public.recon_fact_in_scope(text, text, jsonb), public.recon_treatment_ok(text, text),
  public.recon_line_kind(text, text, text, uuid, numeric), public.recon_lines(text, uuid),
  public.recon_split(numeric, text[], numeric[]),
  public.recon_cell_usage(text, uuid, text, date, date, text, jsonb), public.recon_seat_rows(text, uuid),
  public.recon_terms(text, uuid, text)
  FROM PUBLIC, anon, authenticated, service_role;

-- ---------------------------------------------------------------------------
-- 8. Linking a billing account to a provider account (owner or admin)
CREATE OR REPLACE FUNCTION public.billing_account_link(p_org_id text, p_billing_account_id uuid, p_provider_account_id uuid)
RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF NOT public.has_org_role(p_org_id, ARRAY['owner', 'admin']) THEN
    RAISE EXCEPTION 'only an owner or admin can link billing accounts' USING ERRCODE = '42501';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.provider_account WHERE org_id = p_org_id AND id = p_provider_account_id) THEN
    RAISE EXCEPTION 'provider account not found' USING ERRCODE = 'P0002';
  END IF;
  UPDATE public.billing_account SET provider_account_id = p_provider_account_id
  WHERE org_id = p_org_id AND id = p_billing_account_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'billing account not found' USING ERRCODE = 'P0002';
  END IF;
  PERFORM public.append_audit_event(p_org_id, 'recon.account_linked', 'billing_account', p_billing_account_id::text,
    jsonb_build_object('provider_account_id', p_provider_account_id));
END $$;

-- ---------------------------------------------------------------------------
-- 9. The reconciler: one proposal per invoice line that is not usage
CREATE OR REPLACE FUNCTION public.reconcile_propose(p_org_id text, p_invoice_id uuid)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_inv       public.invoice%ROWTYPE;
  v_ba        public.billing_account%ROWTYPE;
  v_account   uuid;
  v_n         integer;
  v_tax_rec   boolean;
  ln          record;
  cur         public.financial_adjustment%ROWTYPE;
  v_has_cur   boolean;
  orig        public.financial_adjustment%ROWTYPE;
  v_orig      record;
  v_basis     text;
  v_cat       text;
  v_treat     text;
  v_scope     jsonb;
  v_reason    text;
  v_period    daterange;
  v_ref_adj   uuid;
  v_ref_line  uuid;
  v_new       uuid;
  n_proposed  integer := 0;
  n_unchanged integer := 0;
  n_usage     integer := 0;
BEGIN
  IF NOT public.has_org_role(p_org_id, ARRAY['owner', 'admin']) THEN
    RAISE EXCEPTION 'only an owner or admin can reconcile invoices' USING ERRCODE = '42501';
  END IF;
  SELECT * INTO v_inv FROM public.invoice WHERE org_id = p_org_id AND id = p_invoice_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'invoice not found' USING ERRCODE = 'P0002';
  END IF;
  SELECT * INTO v_ba FROM public.billing_account WHERE org_id = p_org_id AND id = v_inv.billing_account_id FOR UPDATE;

  -- The provider account: linked, or the one whose external id is the
  -- invoice's account id.
  v_account := v_ba.provider_account_id;
  IF v_account IS NULL THEN
    SELECT count(*), (array_agg(pa.id))[1] INTO v_n, v_account FROM public.provider_account pa
    WHERE pa.org_id = p_org_id AND pa.external_account_id = v_ba.external_id;
    IF v_n <> 1 THEN
      RETURN jsonb_build_object('status', 'not_linked', 'invoice_id', p_invoice_id, 'billing_account_id', v_ba.id,
        'account_external_id', v_ba.external_id, 'matching_provider_accounts', v_n);
    END IF;
    UPDATE public.billing_account SET provider_account_id = v_account WHERE org_id = p_org_id AND id = v_ba.id;
  END IF;
  SELECT tax_recoverable INTO v_tax_rec FROM public.organizations WHERE id = p_org_id;

  FOR ln IN SELECT * FROM public.recon_lines(p_org_id, p_invoice_id) ORDER BY line_number, charge_id LOOP
    IF ln.kind = 'usage' THEN
      n_usage := n_usage + 1;
      CONTINUE;
    END IF;
    SELECT * INTO cur FROM public.financial_adjustment
    WHERE org_id = p_org_id AND charge_id = ln.charge_id AND superseded_by IS NULL FOR UPDATE;
    v_has_cur := FOUND;
    IF v_has_cur AND cur.amount = ln.amount AND cur.currency = ln.currency AND cur.provider_account_id = v_account THEN
      n_unchanged := n_unchanged + 1;
      CONTINUE;
    END IF;

    v_period := ln.period;
    v_ref_adj := NULL;
    v_ref_line := NULL;
    v_scope := '{"level":"org"}';
    CASE ln.kind
      WHEN 'correction' THEN
        SELECT o.kind, o.period, o.line_number, i.invoice_number INTO v_orig
        FROM public.charge c
        JOIN public.invoice i ON i.org_id = c.org_id AND i.id = c.invoice_id
        CROSS JOIN LATERAL public.recon_lines(p_org_id, c.invoice_id) o
        WHERE c.org_id = p_org_id AND c.id = ln.corrects_charge_id AND o.charge_id = c.id;
        IF ln.amount < 0 THEN
          v_cat := 'refund';
          v_ref_line := ln.corrects_charge_id;
          v_period := coalesce(v_orig.period, ln.period);   -- the original service period
          SELECT * INTO orig FROM public.financial_adjustment
          WHERE org_id = p_org_id AND charge_id = ln.corrects_charge_id AND superseded_by IS NULL;
          IF FOUND THEN
            v_ref_adj := orig.id;
            v_treat := CASE WHEN orig.status = 'confirmed' THEN orig.treatment ELSE orig.suggested_treatment END;
            v_scope := orig.scope;
            v_period := orig.service_period;
            v_reason := format('refund of line %s of invoice %s: the same scope and treatment as that line, in its service period',
                               v_orig.line_number, v_orig.invoice_number);
          ELSIF v_orig.kind = 'usage' THEN
            v_treat := 'allocate_with_usage';
            v_scope := '{"level":"usage","filter":{}}';
            v_reason := format('refund of usage line %s of invoice %s: spread with that period''s usage',
                               v_orig.line_number, v_orig.invoice_number);
          ELSE
            v_treat := 'org_level';
            v_reason := format('refund of line %s of invoice %s, which has no adjustment yet: org level',
                               v_orig.line_number, v_orig.invoice_number);
          END IF;
        ELSE
          v_cat := 'contract_adjustment';
          v_treat := 'org_level';
          v_reason := format('a correction that adds to line %s of invoice %s: classify it', v_orig.line_number, v_orig.invoice_number);
        END IF;
      WHEN 'seat' THEN
        v_cat := 'seat';
        v_treat := 'allocate_with_seats';
        v_scope := jsonb_build_object('level', 'seat_pool', 'offering_id', ln.offering_id);
        v_reason := 'seat fee: allocated to people by the allocation run';
      WHEN 'seat_credit' THEN
        v_cat := 'credit_service';
        v_treat := 'org_level';
        v_reason := 'seat credit: a service credit unless it is promotional';
      WHEN 'discount' THEN
        v_cat := 'discount';
        SELECT u.basis INTO v_basis
        FROM public.recon_reported_usage(p_org_id, v_account, ln.currency, lower(ln.period), upper(ln.period) - 1) u;
        v_scope := '{"level":"usage","filter":{}}';
        IF v_basis = 'contracted' THEN
          v_treat := 'in_reported';
          v_reason := 'the provider reports usage after negotiated discounts (contracted), so this discount is already in reported cost';
        ELSE
          v_treat := 'allocate_with_usage';
          v_reason := CASE v_basis WHEN 'list' THEN 'reported usage is at list price: spread the discount with usage'
                        ELSE format('reported basis is %s: confirm that reported cost does not already include this discount', v_basis) END;
        END IF;
      WHEN 'credit' THEN
        v_cat := 'credit_service';
        v_treat := 'org_level';
        v_reason := 'credit: a service credit unless it is promotional (promotional credits are spread in the net view)';
      WHEN 'tax' THEN
        v_cat := 'tax';
        v_treat := CASE WHEN v_tax_rec THEN 'excluded' ELSE 'org_level' END;
        v_reason := CASE WHEN v_tax_rec THEN 'tax: recoverable (org setting), excluded from AI spend'
                         ELSE 'tax: not recoverable (org setting), shown at org level' END;
      WHEN 'adjustment' THEN
        v_cat := 'contract_adjustment';
        v_treat := 'org_level';
        v_reason := 'contract adjustment: org level unless finance assigns a scope';
      ELSE
        v_cat := 'contract_adjustment';
        v_treat := 'org_level';
        v_reason := 'a purchase that is not a seat fee (prepaid credit, pool or other): classify it';
    END CASE;

    v_new := gen_random_uuid();
    IF v_has_cur THEN
      UPDATE public.financial_adjustment SET superseded_by = v_new WHERE org_id = p_org_id AND id = cur.id;
      v_reason := 'the line changed since its last adjustment; ' || v_reason;
    END IF;
    INSERT INTO public.financial_adjustment (org_id, id, provider_account_id, invoice_id, invoice_line_ref, charge_id,
      service_period, category, amount, currency, scope, treatment, suggested_treatment, reason, refunds_adjustment,
      refunds_charge_id, status, revision)
    VALUES (p_org_id, v_new, v_account, p_invoice_id, ln.line_number::text, ln.charge_id, v_period, v_cat, ln.amount,
      ln.currency, v_scope, 'org_level', v_treat, v_reason, v_ref_adj, v_ref_line, 'proposed',
      CASE WHEN v_has_cur THEN cur.revision + 1 ELSE 1 END);
    n_proposed := n_proposed + 1;
  END LOOP;

  IF n_proposed > 0 THEN
    PERFORM public.append_audit_event(p_org_id, 'recon.proposed', 'invoice', p_invoice_id::text,
      jsonb_build_object('proposed', n_proposed, 'unchanged', n_unchanged, 'provider_account_id', v_account));
  END IF;
  RETURN jsonb_build_object('status', 'proposed', 'invoice_id', p_invoice_id, 'provider_account_id', v_account,
    'proposed', n_proposed, 'unchanged', n_unchanged, 'usage_lines', n_usage);
END $$;

-- ---------------------------------------------------------------------------
-- 10. Confirmation: a person confirms a proposal, or reclassifies an
-- adjustment. Either way a new confirmed revision supersedes the row.
CREATE OR REPLACE FUNCTION public.adjustment_confirm(p_org_id text, p_adjustment_id uuid,
  p_category text DEFAULT NULL, p_treatment text DEFAULT NULL, p_scope jsonb DEFAULT NULL)
RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_uid    uuid := auth.uid();
  cur      public.financial_adjustment%ROWTYPE;
  v_cat    text;
  v_treat  text;
  v_scope  jsonb;
  v_line   record;
  v_seat_offering uuid;
  v_amount numeric;
  v_ccy    text;
  v_new    uuid;
BEGIN
  IF NOT public.has_org_role(p_org_id, ARRAY['owner', 'admin']) THEN
    RAISE EXCEPTION 'only an owner or admin can confirm adjustments' USING ERRCODE = '42501';
  END IF;
  IF v_uid IS NULL THEN
    RAISE EXCEPTION 'a confirmation needs a signed-in user' USING ERRCODE = '42501';
  END IF;
  -- Serialise with reconcile_propose and reconcile_close on the same invoice.
  PERFORM 1 FROM public.invoice i JOIN public.financial_adjustment a ON a.org_id = i.org_id AND a.invoice_id = i.id
  WHERE a.org_id = p_org_id AND a.id = p_adjustment_id FOR UPDATE OF i;
  SELECT * INTO cur FROM public.financial_adjustment WHERE org_id = p_org_id AND id = p_adjustment_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'adjustment not found' USING ERRCODE = 'P0002';
  END IF;
  IF cur.superseded_by IS NOT NULL THEN
    RAISE EXCEPTION 'this adjustment has been superseded; confirm the current one' USING ERRCODE = '55000';
  END IF;
  IF cur.category = 'unexplained_variance' THEN
    RAISE EXCEPTION 'the variance is computed by reconcile_close, never confirmed or reclassified' USING ERRCODE = '22023';
  END IF;
  IF cur.charge_id IS NOT NULL THEN
    SELECT effective_cost, billing_currency INTO v_amount, v_ccy FROM public.charge WHERE org_id = p_org_id AND id = cur.charge_id;
    IF v_amount IS DISTINCT FROM cur.amount OR v_ccy IS DISTINCT FROM cur.currency THEN
      RAISE EXCEPTION 'the invoice line changed since this adjustment was proposed; run reconcile_propose again' USING ERRCODE = '55000';
    END IF;
  END IF;

  v_cat := coalesce(p_category, cur.category);
  v_treat := coalesce(p_treatment, CASE WHEN cur.status = 'proposed' THEN cur.suggested_treatment ELSE cur.treatment END);
  IF NOT public.recon_treatment_ok(v_cat, v_treat) THEN
    RAISE EXCEPTION 'a % adjustment cannot be %', v_cat, v_treat USING ERRCODE = '22023';
  END IF;
  v_scope := coalesce(p_scope, CASE v_treat
    WHEN 'allocate_with_usage' THEN CASE WHEN cur.scope ->> 'level' = 'usage' THEN cur.scope ELSE '{"level":"usage","filter":{}}' END
    WHEN 'allocate_with_seats' THEN CASE WHEN cur.scope ->> 'level' = 'seat_pool' THEN cur.scope END
    WHEN 'in_reported'         THEN CASE WHEN cur.scope ->> 'level' = 'usage' THEN cur.scope ELSE '{"level":"org"}' END
    ELSE '{"level":"org"}' END);
  IF v_scope IS NULL OR NOT public.recon_scope_ok(v_scope) THEN
    RAISE EXCEPTION 'invalid scope %', coalesce(v_scope::text, '(none)') USING ERRCODE = '22023';
  END IF;
  IF (CASE v_treat
        WHEN 'allocate_with_usage' THEN v_scope ->> 'level' <> 'usage'
        WHEN 'allocate_with_seats' THEN v_scope ->> 'level' <> 'seat_pool'
        WHEN 'in_reported'         THEN v_scope ->> 'level' NOT IN ('usage', 'org')
        ELSE v_scope ->> 'level' <> 'org' END) THEN
    RAISE EXCEPTION 'a % adjustment cannot have a % scope', v_treat, v_scope ->> 'level' USING ERRCODE = '22023';
  END IF;

  -- Refunds are correction lines; seat treatments belong to seat fees.
  IF v_cat = 'refund' AND cur.refunds_charge_id IS NULL THEN
    RAISE EXCEPTION 'only a correction line that reduces an earlier line can be a refund' USING ERRCODE = '22023';
  END IF;
  IF v_cat = 'seat' OR v_treat = 'allocate_with_seats' THEN
    SELECT l.kind, l.offering_id INTO v_line
    FROM public.charge c CROSS JOIN LATERAL public.recon_lines(p_org_id, c.invoice_id) l
    WHERE c.org_id = p_org_id AND c.id = CASE WHEN v_cat = 'refund' THEN cur.refunds_charge_id ELSE cur.charge_id END
      AND l.charge_id = c.id;
    IF v_line.kind IS DISTINCT FROM 'seat' THEN
      RAISE EXCEPTION 'only a seat fee line, or a refund of one, is a seat adjustment' USING ERRCODE = '22023';
    END IF;
    v_seat_offering := v_line.offering_id;
    IF v_treat = 'allocate_with_seats' AND (v_scope ->> 'offering_id')::uuid IS DISTINCT FROM v_seat_offering THEN
      RAISE EXCEPTION 'the seat pool must be the seat fee''s offering %', v_seat_offering USING ERRCODE = '22023';
    END IF;
  END IF;

  IF cur.status = 'confirmed' AND v_cat = cur.category AND v_treat = cur.treatment AND v_scope = cur.scope THEN
    RETURN cur.id;
  END IF;

  v_new := gen_random_uuid();
  UPDATE public.financial_adjustment SET superseded_by = v_new WHERE org_id = p_org_id AND id = cur.id;
  INSERT INTO public.financial_adjustment (org_id, id, provider_account_id, invoice_id, invoice_line_ref, charge_id,
    service_period, category, amount, currency, scope, treatment, suggested_treatment, reason, refunds_adjustment,
    refunds_charge_id, status, confirmed_by, confirmed_at, revision)
  VALUES (p_org_id, v_new, cur.provider_account_id, cur.invoice_id, cur.invoice_line_ref, cur.charge_id,
    cur.service_period, v_cat, cur.amount, cur.currency, v_scope, v_treat, cur.suggested_treatment, cur.reason,
    CASE WHEN v_cat = 'refund' THEN cur.refunds_adjustment END, CASE WHEN v_cat = 'refund' THEN cur.refunds_charge_id END,
    'confirmed', v_uid, now(), cur.revision + 1);
  PERFORM public.append_audit_event(p_org_id, 'recon.adjustment_confirmed', 'financial_adjustment', v_new::text,
    jsonb_build_object('replaces', cur.id, 'invoice_id', cur.invoice_id, 'charge_id', cur.charge_id, 'category', v_cat,
                       'treatment', v_treat, 'amount', cur.amount, 'currency', cur.currency));
  RETURN v_new;
END $$;

-- ---------------------------------------------------------------------------
-- 11. Closing: the computed variance row and the status (v3.1 §2.4)
CREATE OR REPLACE FUNCTION public.reconcile_close(p_org_id text, p_invoice_id uuid, p_variance_owner text DEFAULT NULL)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_uid     uuid := auth.uid();
  v_owner   text := nullif(btrim(p_variance_owner), '');
  t         record;
  v_status  text;
  n_missing integer;
  n_pending integer;
  n_changed integer;
  cur_rec   public.invoice_reconciliation%ROWTYPE;
  v_has_rec boolean;
  cur_var   public.financial_adjustment%ROWTYPE;
  v_has_var boolean;
  v_var_id  uuid;
  v_rec_id  uuid;
BEGIN
  IF NOT public.has_org_role(p_org_id, ARRAY['owner', 'admin']) THEN
    RAISE EXCEPTION 'only an owner or admin can reconcile invoices' USING ERRCODE = '42501';
  END IF;
  IF v_uid IS NULL THEN
    RAISE EXCEPTION 'reconciling needs a signed-in user' USING ERRCODE = '42501';
  END IF;
  PERFORM 1 FROM public.invoice WHERE org_id = p_org_id AND id = p_invoice_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'invoice not found' USING ERRCODE = 'P0002';
  END IF;

  SELECT * INTO t FROM public.recon_terms(p_org_id, p_invoice_id, v_owner);
  IF t.provider_account_id IS NULL THEN
    RAISE EXCEPTION 'link the invoice''s billing account to a provider account first' USING ERRCODE = '55000';
  END IF;
  SELECT count(*) FILTER (WHERE a.id IS NULL), count(*) FILTER (WHERE a.status = 'proposed'),
         count(*) FILTER (WHERE a.status = 'confirmed' AND (a.amount <> l.amount OR a.currency <> l.currency
                                                            OR a.provider_account_id <> t.provider_account_id))
    INTO n_missing, n_pending, n_changed
  FROM public.recon_lines(p_org_id, p_invoice_id) l
  LEFT JOIN public.financial_adjustment a ON a.org_id = p_org_id AND a.charge_id = l.charge_id AND a.superseded_by IS NULL
  WHERE l.kind <> 'usage';
  IF n_missing + n_pending + n_changed > 0 THEN
    RAISE EXCEPTION '% line(s) still need a confirmed adjustment (% not proposed, % proposed, % changed since confirmed)',
      n_missing + n_pending + n_changed, n_missing, n_pending, n_changed USING ERRCODE = '55000';
  END IF;

  v_status := CASE WHEN abs(t.variance) <= t.tolerance THEN 'reconciled' ELSE 'reconciled_with_variance' END;
  IF v_status = 'reconciled_with_variance' AND v_owner IS NULL THEN
    RAISE EXCEPTION 'the variance of % % is outside the tolerance of % %: name its owner', t.variance, t.currency,
      t.tolerance, t.currency USING ERRCODE = '22023';
  END IF;

  SELECT * INTO cur_rec FROM public.invoice_reconciliation
  WHERE org_id = p_org_id AND invoice_id = p_invoice_id AND superseded_by IS NULL FOR UPDATE;
  v_has_rec := FOUND;
  IF v_has_rec AND cur_rec.inputs_hash = t.inputs_hash THEN
    RETURN jsonb_build_object('reconciliation_id', cur_rec.id, 'status', cur_rec.status, 'unchanged', true,
      'revision', cur_rec.revision, 'variance', cur_rec.variance);
  END IF;

  -- The variance row: kept if unchanged, else a new revision.
  SELECT * INTO cur_var FROM public.financial_adjustment
  WHERE org_id = p_org_id AND invoice_id = p_invoice_id AND category = 'unexplained_variance' AND superseded_by IS NULL FOR UPDATE;
  v_has_var := FOUND;
  IF v_has_var AND cur_var.amount = t.variance AND cur_var.provider_account_id = t.provider_account_id THEN
    v_var_id := cur_var.id;
  ELSE
    v_var_id := gen_random_uuid();
    IF v_has_var THEN
      UPDATE public.financial_adjustment SET superseded_by = v_var_id WHERE org_id = p_org_id AND id = cur_var.id;
    END IF;
    INSERT INTO public.financial_adjustment (org_id, id, provider_account_id, invoice_id, service_period, category, amount,
      currency, scope, treatment, reason, status, confirmed_by, confirmed_at, revision)
    VALUES (p_org_id, v_var_id, t.provider_account_id, p_invoice_id, daterange(t.period_from, t.period_to, '[]'),
      'unexplained_variance', t.variance, t.currency, '{"level":"org"}', 'org_level',
      'computed: invoice total − reported usage − confirmed adjustments', 'confirmed', v_uid, now(),
      CASE WHEN v_has_var THEN cur_var.revision + 1 ELSE 1 END);
  END IF;

  v_rec_id := gen_random_uuid();
  IF v_has_rec THEN
    UPDATE public.invoice_reconciliation SET superseded_by = v_rec_id WHERE org_id = p_org_id AND id = cur_rec.id;
  END IF;
  INSERT INTO public.invoice_reconciliation (org_id, id, invoice_id, provider_account_id, currency, billing_period,
    invoice_total, reported_usage, reported_basis, adjustments_total, in_reported_total, excluded_total, variance,
    tolerance, status, variance_owner, variance_adjustment_id, adjustment_ids, inputs_hash, revision, created_by)
  VALUES (p_org_id, v_rec_id, p_invoice_id, t.provider_account_id, t.currency, daterange(t.period_from, t.period_to, '[]'),
    t.invoice_total, t.reported_usage, t.reported_basis, t.adjustments_total, t.in_reported_total, t.excluded_total,
    t.variance, t.tolerance, v_status, v_owner, v_var_id, t.adjustment_ids, t.inputs_hash,
    CASE WHEN v_has_rec THEN cur_rec.revision + 1 ELSE 1 END, v_uid);

  PERFORM public.append_audit_event(p_org_id, 'recon.closed', 'invoice', p_invoice_id::text,
    jsonb_build_object('reconciliation_id', v_rec_id, 'status', v_status, 'variance', t.variance, 'tolerance', t.tolerance,
                       'currency', t.currency, 'restated', v_has_rec));
  RETURN jsonb_build_object('reconciliation_id', v_rec_id, 'status', v_status, 'unchanged', false, 'restated', v_has_rec,
    'revision', CASE WHEN v_has_rec THEN cur_rec.revision + 1 ELSE 1 END,
    'invoice_total', t.invoice_total, 'reported_usage', t.reported_usage, 'reported_basis', t.reported_basis,
    'adjustments_total', t.adjustments_total, 'in_reported_total', t.in_reported_total, 'excluded_total', t.excluded_total,
    'variance', t.variance, 'tolerance', t.tolerance, 'variance_owner', v_owner, 'variance_adjustment_id', v_var_id,
    'other_currency_facts', t.other_currency_facts);
END $$;

-- ---------------------------------------------------------------------------
-- 12. Where an invoice stands (members)
--   not_linked        no provider account to reconcile against
--   needs_review      a line has no adjustment, an unconfirmed one, or one the line no longer matches
--   ready             every line confirmed; not reconciled yet
--   stale             reconciled, but reported usage or the adjustments have changed since
--   reconciled / reconciled_with_variance
CREATE OR REPLACE FUNCTION public.reconciliation_status(p_org_id text, p_invoice_id uuid)
RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  t         record;
  rec       public.invoice_reconciliation%ROWTYPE;
  v_has_rec boolean;
  n_usage   integer;
  n_adj     integer;
  n_missing integer;
  n_pending integer;
  n_changed integer;
  v_status  text;
BEGIN
  IF NOT public.is_org_member(p_org_id) THEN
    RAISE EXCEPTION 'not a member of this organization' USING ERRCODE = '42501';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.invoice WHERE org_id = p_org_id AND id = p_invoice_id) THEN
    RAISE EXCEPTION 'invoice not found' USING ERRCODE = 'P0002';
  END IF;
  SELECT * INTO rec FROM public.invoice_reconciliation
  WHERE org_id = p_org_id AND invoice_id = p_invoice_id AND superseded_by IS NULL;
  v_has_rec := FOUND;
  SELECT * INTO t FROM public.recon_terms(p_org_id, p_invoice_id, rec.variance_owner);
  SELECT count(*) FILTER (WHERE l.kind = 'usage'), count(*) FILTER (WHERE l.kind <> 'usage'),
         count(*) FILTER (WHERE l.kind <> 'usage' AND a.id IS NULL),
         count(*) FILTER (WHERE l.kind <> 'usage' AND a.status = 'proposed'),
         count(*) FILTER (WHERE l.kind <> 'usage' AND a.status = 'confirmed'
                            AND (a.amount <> l.amount OR a.currency <> l.currency OR a.provider_account_id IS DISTINCT FROM t.provider_account_id))
    INTO n_usage, n_adj, n_missing, n_pending, n_changed
  FROM public.recon_lines(p_org_id, p_invoice_id) l
  LEFT JOIN public.financial_adjustment a ON a.org_id = p_org_id AND a.charge_id = l.charge_id AND a.superseded_by IS NULL;

  v_status := CASE
    WHEN t.provider_account_id IS NULL THEN 'not_linked'
    WHEN n_missing + n_pending + n_changed > 0 THEN 'needs_review'
    WHEN NOT v_has_rec THEN 'ready'
    WHEN rec.inputs_hash <> t.inputs_hash THEN 'stale'
    ELSE rec.status END;
  RETURN jsonb_build_object('invoice_id', p_invoice_id, 'status', v_status, 'provider_account_id', t.provider_account_id,
    'lines', jsonb_build_object('usage', n_usage, 'adjustments', n_adj, 'not_proposed', n_missing, 'proposed', n_pending,
                                'changed', n_changed),
    'current', CASE WHEN t.provider_account_id IS NOT NULL THEN jsonb_build_object('reported_usage', t.reported_usage,
      'reported_basis', t.reported_basis, 'adjustments_total', t.adjustments_total, 'variance', t.variance,
      'tolerance', t.tolerance, 'other_currency_facts', t.other_currency_facts) END,
    'reconciliation', CASE WHEN v_has_rec THEN jsonb_build_object('id', rec.id, 'status', rec.status, 'revision', rec.revision,
      'variance', rec.variance, 'tolerance', rec.tolerance, 'variance_owner', rec.variance_owner, 'created_at', rec.created_at) END);
END $$;

-- ---------------------------------------------------------------------------
-- 13. The financial view of one reconciled invoice (v3.1 §2.4–2.6)
--
-- Rows, per dimension:
--   usage              allocated usage per target (incl. Unattributed), and
--                      not_allocated: reported usage no run has allocated
--   seat               a seat fee's current allocation to people
--   adjustment_share   a target's share of an allocate_with_usage
--                      adjustment (or of a promotional credit, net view), or
--                      of a seat refund
--   org_level          org-level adjustments (and promotional credits, gross)
--   unapplied_credit   the part of a negative adjustment beyond its scope's cost
--   unapplied_adjustment  a positive adjustment whose scope has no usage
--   allocation_gap     allocated usage above current reported usage (re-run)
--   seat_gap           a seat fee not (fully) allocated by a committed run
--   not_in_dimension   seat money, in a dimension other than person
--   variance           the unexplained variance (never spread)
--   excluded           outside AI spend (recoverable tax)
-- Σ amount over every row but excluded = AI spend excl. recoverable tax;
-- Σ over all rows = the invoice total.

-- Spread an amount over targets by their weights (largest remainder; ties to
-- the lower id, Unattributed then not_allocated last). A negative amount is
-- capped at the scope's cost; the rest is unapplied credit.
CREATE OR REPLACE FUNCTION public.recon_spread(p_amount numeric, p_types text[], p_ids uuid[], p_weights numeric[])
RETURNS TABLE (line_kind text, target_type text, target_id uuid, amount numeric)
LANGUAGE plpgsql IMMUTABLE
SET search_path = ''
AS $$
DECLARE
  v_total   numeric;
  v_applied numeric;
  v_keys    text[];
  v_w       numeric[];
BEGIN
  SELECT coalesce(sum(w), 0), array_agg(CASE ty WHEN 'unattributed' THEN '2' WHEN 'not_allocated' THEN '3' ELSE '1|' || id::text END),
         array_agg(w)
    INTO v_total, v_keys, v_w
  FROM unnest(p_types, p_ids, p_weights) AS u(ty, id, w) WHERE w > 0;
  IF v_total = 0 THEN
    RETURN QUERY SELECT CASE WHEN p_amount < 0 THEN 'unapplied_credit' ELSE 'unapplied_adjustment' END, NULL::text, NULL::uuid, p_amount;
    RETURN;
  END IF;
  v_applied := public.recon_money(CASE WHEN p_amount < 0 THEN greatest(p_amount, -v_total) ELSE p_amount END);
  RETURN QUERY
  SELECT 'adjustment_share', u.ty, u.id, s.share
  FROM public.recon_split(v_applied, v_keys, v_w) s
  JOIN unnest(p_types, p_ids) AS u(ty, id)
    ON s.key = CASE u.ty WHEN 'unattributed' THEN '2' WHEN 'not_allocated' THEN '3' ELSE '1|' || u.id::text END;
  IF v_applied <> p_amount THEN
    RETURN QUERY SELECT 'unapplied_credit', NULL::text, NULL::uuid, public.recon_money(p_amount - v_applied);
  END IF;
END $$;
REVOKE ALL ON FUNCTION public.recon_spread(numeric, text[], uuid[], numeric[]) FROM PUBLIC, anon, authenticated, service_role;

CREATE OR REPLACE FUNCTION public.financial_view(p_org_id text, p_invoice_id uuid, p_dimension text, p_credit_view text DEFAULT NULL)
RETURNS TABLE (line_kind text, category text, target_type text, target_id uuid, amount numeric, adjustment_id uuid, note text)
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_view text;
  rec    public.invoice_reconciliation%ROWTYPE;
  t      record;
  a      public.financial_adjustment%ROWTYPE;
  v_sum  numeric;
BEGIN
  IF NOT public.is_org_member(p_org_id) THEN
    RAISE EXCEPTION 'not a member of this organization' USING ERRCODE = '42501';
  END IF;
  IF p_dimension IS NULL OR p_dimension NOT IN ('application', 'person', 'agent') THEN
    RAISE EXCEPTION 'dimension must be application, person or agent' USING ERRCODE = '22023';
  END IF;
  v_view := coalesce(p_credit_view, (SELECT o.credit_view FROM public.organizations o WHERE o.id = p_org_id));
  IF v_view NOT IN ('gross', 'net') THEN
    RAISE EXCEPTION 'credit view must be gross or net' USING ERRCODE = '22023';
  END IF;
  SELECT * INTO rec FROM public.invoice_reconciliation r
  WHERE r.org_id = p_org_id AND r.invoice_id = p_invoice_id AND r.superseded_by IS NULL;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'the invoice is not reconciled yet' USING ERRCODE = '55000';
  END IF;
  SELECT * INTO t FROM public.recon_terms(p_org_id, p_invoice_id, rec.variance_owner);
  IF t.inputs_hash IS DISTINCT FROM rec.inputs_hash THEN
    RAISE EXCEPTION 'the reconciliation is stale (reported usage or adjustments changed); reconcile the invoice again'
      USING ERRCODE = '55000';
  END IF;

  -- Usage, as allocated now.
  RETURN QUERY
  SELECT CASE WHEN u.target_type = 'not_allocated' AND u.amount < 0 THEN 'allocation_gap' ELSE 'usage' END, 'usage',
         CASE WHEN u.target_type = 'not_allocated' AND u.amount < 0 THEN NULL ELSE u.target_type END,
         u.target_id, u.amount, NULL::uuid,
         CASE WHEN u.target_type = 'not_allocated' THEN
           CASE WHEN u.amount > 0 THEN 'reported usage that no committed allocation run has allocated'
                ELSE 'allocated usage above current reported usage: re-run the allocation' END END
  FROM public.recon_cell_usage(p_org_id, t.provider_account_id, t.currency, t.period_from, t.period_to, p_dimension, '{}') u;

  -- Exactly the adjustments the reconciliation used (it is not stale, so they are current).
  FOR a IN SELECT * FROM public.financial_adjustment x
           WHERE x.org_id = p_org_id AND (x.id = ANY (rec.adjustment_ids) OR x.id = rec.variance_adjustment_id)
           ORDER BY x.category = 'unexplained_variance', nullif(x.invoice_line_ref, '')::integer NULLS LAST, x.id LOOP
    IF a.category = 'unexplained_variance' THEN
      RETURN QUERY SELECT 'variance', a.category, NULL::text, NULL::uuid, a.amount, a.id,
        CASE WHEN rec.variance_owner IS NOT NULL THEN 'owner: ' || rec.variance_owner END;
    ELSIF a.treatment = 'in_reported' THEN
      CONTINUE;   -- already in reported usage
    ELSIF a.treatment = 'excluded' THEN
      RETURN QUERY SELECT 'excluded', a.category, NULL::text, NULL::uuid, a.amount, a.id, a.reason;
    ELSIF a.treatment = 'org_level' AND NOT (v_view = 'net' AND a.category = 'credit_promotional') THEN
      RETURN QUERY SELECT 'org_level', a.category, NULL::text, NULL::uuid, a.amount, a.id, NULL::text;
    ELSIF a.treatment = 'allocate_with_seats' AND p_dimension <> 'person' THEN
      RETURN QUERY SELECT 'not_in_dimension', a.category, NULL::text, NULL::uuid, a.amount, a.id,
        'seat fees are allocated to people only';
    ELSIF a.treatment = 'allocate_with_seats' AND a.category = 'seat' THEN
      RETURN QUERY SELECT 'seat', a.category, s.target_type, s.target_id, s.amount, a.id, NULL::text
                   FROM public.recon_seat_rows(p_org_id, a.charge_id) s;
      SELECT coalesce(sum(s.amount), 0) INTO v_sum FROM public.recon_seat_rows(p_org_id, a.charge_id) s;
      IF v_sum <> a.amount THEN
        RETURN QUERY SELECT 'seat_gap', a.category, NULL::text, NULL::uuid, a.amount - v_sum, a.id,
          'the seat fee is not (fully) allocated by a committed allocation run';
      END IF;
    ELSIF a.treatment = 'allocate_with_seats' THEN   -- a refund of a seat fee
      RETURN QUERY SELECT sp.line_kind, a.category, sp.target_type, sp.target_id, sp.amount, a.id, NULL::text
      FROM (SELECT array_agg(s.target_type) AS ty, array_agg(s.target_id) AS ids, array_agg(s.amount) AS w
            FROM public.recon_seat_rows(p_org_id, a.refunds_charge_id) s) b
      CROSS JOIN LATERAL public.recon_spread(a.amount, coalesce(b.ty, ARRAY[]::text[]), coalesce(b.ids, ARRAY[]::uuid[]),
                                             coalesce(b.w, ARRAY[]::numeric[])) sp;
    ELSE   -- allocate_with_usage, or a promotional credit in the net view
      RETURN QUERY SELECT sp.line_kind, a.category, sp.target_type, sp.target_id, sp.amount, a.id, NULL::text
      FROM (SELECT array_agg(u.target_type) AS ty, array_agg(u.target_id) AS ids, array_agg(u.amount) AS w
            FROM public.recon_cell_usage(p_org_id, t.provider_account_id, t.currency, lower(a.service_period),
                   upper(a.service_period) - 1, p_dimension,
                   CASE WHEN a.scope ->> 'level' = 'usage' THEN a.scope -> 'filter' ELSE '{}'::jsonb END) u) b
      CROSS JOIN LATERAL public.recon_spread(a.amount, coalesce(b.ty, ARRAY[]::text[]), coalesce(b.ids, ARRAY[]::uuid[]),
                                             coalesce(b.w, ARRAY[]::numeric[])) sp;
    END IF;
  END LOOP;
END $$;

-- ---------------------------------------------------------------------------
-- 14. The operational view: reported usage as allocated now, per provider
-- account and currency (v3.1 §2.6). Daily and fast; not reconciled.
CREATE OR REPLACE FUNCTION public.operational_view(p_org_id text, p_from date, p_to date, p_dimension text)
RETURNS TABLE (provider_account_id uuid, currency text, target_type text, target_id uuid, amount numeric)
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF NOT public.is_org_member(p_org_id) THEN
    RAISE EXCEPTION 'not a member of this organization' USING ERRCODE = '42501';
  END IF;
  IF p_dimension IS NULL OR p_dimension NOT IN ('application', 'person', 'agent') THEN
    RAISE EXCEPTION 'dimension must be application, person or agent' USING ERRCODE = '22023';
  END IF;
  IF p_from IS NULL OR p_to IS NULL OR p_to < p_from OR p_to - p_from > 366 THEN
    RAISE EXCEPTION 'the day range must be at most 367 days' USING ERRCODE = '22023';
  END IF;
  RETURN QUERY
  SELECT x.provider_account_id, x.currency::text, u.target_type, u.target_id, u.amount
  FROM (SELECT DISTINCT f.provider_account_id, f.currency FROM public.cost_fact f
        WHERE f.org_id = p_org_id AND f.superseded_by IS NULL AND f.is_usage AND f.cost_date BETWEEN p_from AND p_to) x
  CROSS JOIN LATERAL public.recon_cell_usage(p_org_id, x.provider_account_id, x.currency, p_from, p_to, p_dimension, '{}') u
  ORDER BY 1, 2, 3, 4;
END $$;

-- ---------------------------------------------------------------------------
-- 15. Privileges: members read, owners and admins reconcile.
REVOKE ALL ON FUNCTION public.billing_account_link(text, uuid, uuid), public.reconcile_propose(text, uuid),
  public.adjustment_confirm(text, uuid, text, text, jsonb), public.reconcile_close(text, uuid, text),
  public.reconciliation_status(text, uuid), public.financial_view(text, uuid, text, text),
  public.operational_view(text, date, date, text)
  FROM PUBLIC, anon, service_role;
GRANT EXECUTE ON FUNCTION public.billing_account_link(text, uuid, uuid), public.reconcile_propose(text, uuid),
  public.adjustment_confirm(text, uuid, text, text, jsonb), public.reconcile_close(text, uuid, text),
  public.reconciliation_status(text, uuid), public.financial_view(text, uuid, text, text),
  public.operational_view(text, date, date, text)
  TO authenticated;
