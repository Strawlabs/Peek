-- Migration: early spend view (provisional and estimated), reconciled to the invoice.
--
-- Customers see their AI spend from day one, before an invoice arrives, without
-- an estimate ever becoming money. Three kinds of figure stay apart:
--
--   financial fact   charge / invoice (unchanged). The only source of billed
--                    spend. Reports (build_pilot_report) read nothing else.
--   provider-reported cost_fact (unchanged): what the Anthropic cost API
--                    reports ("post-discount, pre-credit"). A measurement.
--   estimate         spend_view_line rows with evidence_class 'provisional'
--                    (usage spend from the cost API) or 'estimated' (seat
--                    count x seat price). They live only in spend-view
--                    snapshots and are never written to charge.
--
-- Rules:
--   * The view is built per calendar month and per vendor. A vendor with an
--     invoice for the month gets 'billed' lines from its charges; a vendor
--     without one gets provisional / estimated lines. Never both in one
--     snapshot (a deferred check enforces it), so API cost and invoice charges
--     are never added together.
--   * Each build writes an immutable snapshot (unless nothing changed) that
--     points at the one it supersedes. History is kept.
--   * When a vendor's invoice for a month arrives, the latest snapshot that
--     showed that vendor as provisional/estimated is reconciled against the
--     invoice-backed figures (spend_view_reconciliation: early amount, billed
--     amount, variance). Rows are append-only; a later correcting invoice adds
--     new rows instead of changing old ones.
--   * Seat prices come from a price book the customer keeps (contract or
--     published list price, with where it came from), else from the vendor's
--     last invoiced seat rate. Without either, the seat count is shown and the
--     amount is left empty: Peek does not invent a price.
--   * The seat inventory may now load before the vendor's invoices: it says who
--     holds which seat, not what it costs. Usage files still need the invoice.

-- ---------------------------------------------------------------------------
-- 0. Append-only guard that still lets an organization be deleted
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.append_only_unless_org_deleted()
RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF TG_OP = 'DELETE' AND NOT EXISTS (SELECT 1 FROM public.organizations WHERE id = OLD.org_id) THEN
    RETURN OLD;
  END IF;
  RAISE EXCEPTION '% is append-only', TG_TABLE_NAME USING ERRCODE = '42501';
END;
$$;
REVOKE ALL ON FUNCTION public.append_only_unless_org_deleted() FROM PUBLIC;

-- ---------------------------------------------------------------------------
-- 1. Seat inventory before the invoice
--    A billing account created from a seat file has no currency until the
--    vendor's first invoice sets it.
-- ---------------------------------------------------------------------------
ALTER TABLE public.billing_account ALTER COLUMN billing_currency DROP NOT NULL;
COMMENT ON COLUMN public.billing_account.billing_currency IS
  'Set by the first invoice. NULL while the account is known only from a seat inventory file.';

CREATE OR REPLACE FUNCTION public.invoice_sets_account_currency()
RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  UPDATE public.billing_account SET billing_currency = NEW.currency
  WHERE org_id = NEW.org_id AND id = NEW.billing_account_id AND billing_currency IS NULL;
  RETURN NEW;
END;
$$;
REVOKE ALL ON FUNCTION public.invoice_sets_account_currency() FROM PUBLIC;
CREATE TRIGGER invoice_sets_account_currency BEFORE INSERT ON public.invoice
  FOR EACH ROW EXECUTE FUNCTION public.invoice_sets_account_currency();

-- The vendor of a seat file: its party and default billing account, created
-- if needed. Unlike pilot_invoiced_vendor it does not require an invoice.
CREATE OR REPLACE FUNCTION public.pilot_seat_vendor(p_org_id text, p_vendor text)
RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE v_id uuid;
BEGIN
  IF btrim(coalesce(p_vendor, '')) = '' THEN
    RAISE EXCEPTION 'seat row has no vendor' USING ERRCODE = '22023';
  END IF;
  v_id := public.pilot_party(p_org_id, p_vendor, 'provider');
  IF NOT EXISTS (SELECT 1 FROM public.billing_account WHERE org_id = p_org_id AND invoice_issuer_party_id = v_id) THEN
    INSERT INTO public.billing_account (org_id, invoice_issuer_party_id, external_id, billing_currency, name)
    VALUES (p_org_id, v_id, 'default', NULL, btrim(p_vendor));
  END IF;
  RETURN v_id;
END;
$$;
REVOKE ALL ON FUNCTION public.pilot_seat_vendor(text, text) FROM PUBLIC;

-- pilot_ingest, unchanged except that seat rows use pilot_seat_vendor.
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
-- 2. Seat price book: the customer's contract or published list prices
-- ---------------------------------------------------------------------------
CREATE TABLE public.seat_price (
  org_id          text          NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
  id              uuid          NOT NULL DEFAULT gen_random_uuid(),
  vendor_party_id uuid          NOT NULL,
  tool            text          NOT NULL CHECK (tool ~ '^[a-z0-9_]+$'),
  plan_name       text          NOT NULL DEFAULT '',   -- '' = any plan of the tool
  seat_type       text          NOT NULL DEFAULT '',   -- '' = any seat type
  unit            text          NOT NULL DEFAULT 'seat_month' CHECK (unit = 'seat_month'),
  unit_price      numeric(20,6) NOT NULL CHECK (unit_price >= 0),
  currency        char(3)       NOT NULL CHECK (currency ~ '^[A-Z]{3}$'),
  basis           text          NOT NULL CHECK (basis IN ('contract', 'published_list')),
  source_note     text          NOT NULL CHECK (btrim(source_note) <> ''),
  effective_from  date          NOT NULL,
  effective_to    date,
  retired_at      timestamptz,
  created_by      uuid          DEFAULT auth.uid(),
  created_at      timestamptz   NOT NULL DEFAULT now(),
  PRIMARY KEY (org_id, id),
  CHECK (effective_to IS NULL OR effective_to >= effective_from),
  FOREIGN KEY (org_id, vendor_party_id) REFERENCES public.party (org_id, id)
);

-- Prices are never edited: a new price is a new row; a wrong one is retired.
CREATE OR REPLACE FUNCTION public.seat_price_guard()
RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF TG_OP = 'DELETE' THEN
    IF NOT EXISTS (SELECT 1 FROM public.organizations WHERE id = OLD.org_id) THEN
      RETURN OLD;
    END IF;
    RAISE EXCEPTION 'seat prices are retired, not deleted' USING ERRCODE = '42501';
  END IF;
  IF OLD.retired_at IS NULL AND NEW.retired_at IS NOT NULL
     AND (to_jsonb(NEW) - 'retired_at') = (to_jsonb(OLD) - 'retired_at') THEN
    RETURN NEW;
  END IF;
  RAISE EXCEPTION 'seat prices are never edited; add a new price instead' USING ERRCODE = '42501';
END;
$$;
REVOKE ALL ON FUNCTION public.seat_price_guard() FROM PUBLIC;
CREATE TRIGGER seat_price_guard BEFORE UPDATE OR DELETE ON public.seat_price
  FOR EACH ROW EXECUTE FUNCTION public.seat_price_guard();

ALTER TABLE public.seat_price ENABLE ROW LEVEL SECURITY;
CREATE POLICY seat_price_select ON public.seat_price FOR SELECT TO authenticated
  USING (public.is_org_member(org_id));
REVOKE ALL ON public.seat_price FROM anon, authenticated;
GRANT SELECT ON public.seat_price TO authenticated;
GRANT ALL ON public.seat_price TO service_role;

CREATE OR REPLACE FUNCTION public.seat_price_add(
  p_org_id text, p_vendor text, p_tool text, p_plan_name text, p_seat_type text,
  p_unit_price numeric, p_currency text, p_basis text, p_source_note text, p_effective_from date,
  p_effective_to date DEFAULT NULL)
RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE v_id uuid;
BEGIN
  IF NOT public.has_org_role(p_org_id, ARRAY['owner', 'admin']) THEN
    RAISE EXCEPTION 'only an owner or admin can set seat prices' USING ERRCODE = '42501';
  END IF;
  INSERT INTO public.seat_price (org_id, vendor_party_id, tool, plan_name, seat_type, unit_price, currency, basis,
                                 source_note, effective_from, effective_to)
  VALUES (p_org_id, public.pilot_party(p_org_id, p_vendor, 'provider'), lower(btrim(p_tool)),
          btrim(coalesce(p_plan_name, '')), btrim(coalesce(p_seat_type, '')), p_unit_price, upper(btrim(p_currency)),
          p_basis, btrim(coalesce(p_source_note, '')), p_effective_from, p_effective_to)
  RETURNING id INTO v_id;
  PERFORM public.append_audit_event(p_org_id, 'seat_price.added', 'seat_price', v_id::text,
    jsonb_build_object('vendor', p_vendor, 'tool', p_tool, 'plan_name', p_plan_name, 'seat_type', p_seat_type,
                       'unit_price', p_unit_price, 'currency', p_currency, 'basis', p_basis, 'effective_from', p_effective_from));
  RETURN v_id;
END;
$$;

CREATE OR REPLACE FUNCTION public.seat_price_retire(p_org_id text, p_id uuid)
RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF NOT public.has_org_role(p_org_id, ARRAY['owner', 'admin']) THEN
    RAISE EXCEPTION 'only an owner or admin can retire seat prices' USING ERRCODE = '42501';
  END IF;
  UPDATE public.seat_price SET retired_at = now() WHERE org_id = p_org_id AND id = p_id AND retired_at IS NULL;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'seat price not found or already retired' USING ERRCODE = 'P0002';
  END IF;
  PERFORM public.append_audit_event(p_org_id, 'seat_price.retired', 'seat_price', p_id::text, '{}');
END;
$$;

-- ---------------------------------------------------------------------------
-- 3. Spend-view snapshots, lines and reconciliation (all append-only)
-- ---------------------------------------------------------------------------
CREATE TABLE public.spend_view_snapshot (
  org_id        text        NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
  id            uuid        NOT NULL DEFAULT gen_random_uuid(),
  period_start  date        NOT NULL,
  period_end    date        NOT NULL,
  calc_version  text        NOT NULL,
  totals        jsonb       NOT NULL,   -- per evidence class and currency; never one mixed total
  notes         jsonb       NOT NULL DEFAULT '[]',
  content_hash  text        NOT NULL,
  supersedes_id uuid,
  created_by    uuid        DEFAULT auth.uid(),
  created_at    timestamptz NOT NULL DEFAULT clock_timestamp(),
  PRIMARY KEY (org_id, id),
  CHECK (period_start = date_trunc('month', period_start)::date
         AND period_end = (date_trunc('month', period_start) + interval '1 month - 1 day')::date),
  FOREIGN KEY (org_id, supersedes_id) REFERENCES public.spend_view_snapshot (org_id, id)
);
CREATE INDEX spend_view_snapshot_period_idx ON public.spend_view_snapshot (org_id, period_start, created_at DESC);

CREATE TABLE public.spend_view_line (
  org_id          text          NOT NULL,
  snapshot_id     uuid          NOT NULL,
  line_no         integer       NOT NULL,
  evidence_class  text          NOT NULL CHECK (evidence_class IN ('billed', 'provisional', 'estimated')),
  category        text          NOT NULL CHECK (category IN ('usage', 'seats', 'tax', 'credits_adjustments', 'other')),
  vendor_party_id uuid          NOT NULL,
  vendor_name     text          NOT NULL,
  tool            text,
  plan_name       text,
  seat_type       text,
  quantity        numeric,
  unit            text,
  unit_price      numeric(20,6),
  amount          numeric(20,6),
  currency        char(3)       CHECK (currency ~ '^[A-Z]{3}$'),
  source          text          NOT NULL CHECK (source IN ('invoice', 'anthropic_cost_api', 'seat_inventory', 'anthropic_enterprise_seats')),
  price_basis     text          CHECK (price_basis IN ('contract', 'published_list', 'last_invoice_rate')),
  price_ref       uuid,
  source_ref      jsonb         NOT NULL DEFAULT '{}',
  data_through    date,
  as_of           timestamptz,
  note            text,
  PRIMARY KEY (org_id, snapshot_id, line_no),
  FOREIGN KEY (org_id, snapshot_id) REFERENCES public.spend_view_snapshot (org_id, id) ON DELETE CASCADE,
  FOREIGN KEY (org_id, vendor_party_id) REFERENCES public.party (org_id, id),
  -- Each class has exactly one kind of source.
  CHECK (evidence_class <> 'billed'      OR source = 'invoice'),
  CHECK (evidence_class <> 'provisional' OR (source = 'anthropic_cost_api' AND category = 'usage')),
  CHECK (evidence_class <> 'estimated'   OR (source IN ('seat_inventory', 'anthropic_enterprise_seats') AND category = 'seats')),
  -- Only an estimate may lack an amount (no price known), and then it has no price basis.
  CHECK (amount IS NOT NULL OR (evidence_class = 'estimated' AND price_basis IS NULL)),
  CHECK (amount IS NULL OR currency IS NOT NULL),
  CHECK (evidence_class <> 'estimated' OR amount IS NULL OR price_basis IS NOT NULL)
);

CREATE TABLE public.spend_view_reconciliation (
  org_id                  text          NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
  id                      uuid          NOT NULL DEFAULT gen_random_uuid(),
  early_snapshot_id       uuid          NOT NULL,   -- the last snapshot that showed the vendor before its invoice
  vendor_party_id         uuid          NOT NULL,
  period_start            date          NOT NULL,
  period_end              date          NOT NULL,
  category                text          NOT NULL,
  currency                char(3),
  early_class             text          CHECK (early_class IN ('provisional', 'estimated')),
  early_amount            numeric(20,6),
  early_complete          boolean       NOT NULL,   -- false when some early lines had no price
  billed_amount           numeric(20,6),
  variance                numeric(20,6),            -- billed - early; NULL when either side is missing
  variance_pct            numeric(12,4),
  invoice_ids             uuid[]        NOT NULL,
  billed_hash             text          NOT NULL,   -- which invoices were compared
  calc_version            text          NOT NULL,
  created_at              timestamptz   NOT NULL DEFAULT clock_timestamp(),
  PRIMARY KEY (org_id, id),
  UNIQUE NULLS NOT DISTINCT (org_id, early_snapshot_id, vendor_party_id, category, currency, billed_hash),
  FOREIGN KEY (org_id, early_snapshot_id) REFERENCES public.spend_view_snapshot (org_id, id),
  FOREIGN KEY (org_id, vendor_party_id)   REFERENCES public.party (org_id, id)
);

CREATE TRIGGER spend_view_snapshot_append_only BEFORE UPDATE OR DELETE ON public.spend_view_snapshot
  FOR EACH ROW EXECUTE FUNCTION public.append_only_unless_org_deleted();
CREATE TRIGGER spend_view_line_append_only BEFORE UPDATE OR DELETE ON public.spend_view_line
  FOR EACH ROW EXECUTE FUNCTION public.append_only_unless_org_deleted();
CREATE TRIGGER spend_view_reconciliation_append_only BEFORE UPDATE OR DELETE ON public.spend_view_reconciliation
  FOR EACH ROW EXECUTE FUNCTION public.append_only_unless_org_deleted();

-- A vendor is either billed or early in one snapshot, never both.
CREATE OR REPLACE FUNCTION public.spend_view_line_exclusive()
RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF EXISTS (
    SELECT 1 FROM public.spend_view_line l
    WHERE l.org_id = NEW.org_id AND l.snapshot_id = NEW.snapshot_id AND l.vendor_party_id = NEW.vendor_party_id
      AND (l.evidence_class = 'billed') <> (NEW.evidence_class = 'billed')
  ) THEN
    RAISE EXCEPTION 'a vendor''s billed charges and early figures cannot be in the same snapshot'
      USING ERRCODE = '23514';
  END IF;
  RETURN NULL;
END;
$$;
REVOKE ALL ON FUNCTION public.spend_view_line_exclusive() FROM PUBLIC;
CREATE CONSTRAINT TRIGGER spend_view_line_exclusive AFTER INSERT ON public.spend_view_line
  DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION public.spend_view_line_exclusive();

ALTER TABLE public.spend_view_snapshot       ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.spend_view_line           ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.spend_view_reconciliation ENABLE ROW LEVEL SECURITY;
CREATE POLICY spend_view_snapshot_select ON public.spend_view_snapshot FOR SELECT TO authenticated
  USING (public.is_org_member(org_id));
CREATE POLICY spend_view_line_select ON public.spend_view_line FOR SELECT TO authenticated
  USING (public.is_org_member(org_id));
CREATE POLICY spend_view_reconciliation_select ON public.spend_view_reconciliation FOR SELECT TO authenticated
  USING (public.is_org_member(org_id));
REVOKE ALL ON public.spend_view_snapshot, public.spend_view_line, public.spend_view_reconciliation FROM anon, authenticated;
GRANT SELECT ON public.spend_view_snapshot, public.spend_view_line, public.spend_view_reconciliation TO authenticated;
GRANT ALL ON public.spend_view_snapshot, public.spend_view_line, public.spend_view_reconciliation TO service_role;

-- ---------------------------------------------------------------------------
-- 4. Helpers
-- ---------------------------------------------------------------------------
-- The category of an invoice charge, for comparison with the early view.
CREATE OR REPLACE FUNCTION public.spend_category(p_charge_category text, p_price_type text, p_offering_kind text)
RETURNS text
LANGUAGE sql IMMUTABLE
SET search_path = ''
AS $$
  SELECT CASE
    WHEN p_price_type = 'seat_fee' OR (p_offering_kind = 'seat_plan' AND p_charge_category = 'Purchase') THEN 'seats'
    WHEN p_charge_category = 'Usage' THEN 'usage'
    WHEN p_charge_category = 'Tax' THEN 'tax'
    WHEN p_charge_category IN ('Credit', 'Adjustment') THEN 'credits_adjustments'
    ELSE 'other' END;
$$;

-- The seat price that applies to a month: the most specific price-book entry
-- in force during the month, else the vendor's latest invoiced seat rate for
-- the same tool and plan. NULL unit_price when neither exists.
CREATE OR REPLACE FUNCTION public.spend_view_seat_price(
  p_org_id text, p_vendor uuid, p_tool text, p_plan text, p_seat_type text, p_start date, p_end date,
  OUT unit_price numeric, OUT currency text, OUT basis text, OUT ref uuid, OUT note text)
LANGUAGE plpgsql STABLE
SET search_path = ''
AS $$
#variable_conflict use_column
DECLARE n_rates integer;
BEGIN
  SELECT sp.unit_price, sp.currency, sp.basis, sp.id, sp.source_note
    INTO unit_price, currency, basis, ref, note
  FROM public.seat_price sp
  WHERE sp.org_id = p_org_id AND sp.vendor_party_id = p_vendor AND sp.tool = p_tool AND sp.retired_at IS NULL
    AND sp.plan_name IN (coalesce(p_plan, ''), '') AND sp.seat_type IN (coalesce(p_seat_type, ''), '')
    AND sp.effective_from <= p_end AND (sp.effective_to IS NULL OR sp.effective_to >= p_start)
  ORDER BY (sp.plan_name <> '') DESC, (sp.seat_type <> '') DESC, sp.effective_from DESC, sp.created_at DESC
  LIMIT 1;
  IF unit_price IS NOT NULL THEN
    RETURN;
  END IF;

  -- Latest invoiced seat rate on or before the month. When the plan is not
  -- known (an API seat count), use it only if every plan had the same rate.
  WITH rates AS (
    SELECT pc.id, pc.rate, pc.currency, pc.effective_from, o.plan_name
    FROM public.price_component pc
    JOIN public.offering o        ON o.org_id = pc.org_id AND o.id = pc.offering_id
    JOIN public.contract k        ON k.org_id = o.org_id AND k.id = o.contract_id
    JOIN public.billing_account b ON b.org_id = k.org_id AND b.id = k.billing_account_id
    WHERE pc.org_id = p_org_id AND pc.type = 'seat_fee' AND pc.unit = 'seat_month' AND pc.rate IS NOT NULL
      AND b.invoice_issuer_party_id = p_vendor AND o.tool = p_tool
      AND (coalesce(p_plan, '') = '' OR o.plan_name = p_plan)
      AND pc.effective_from <= p_end
  ), latest AS (
    SELECT * FROM rates WHERE effective_from = (SELECT max(effective_from) FROM rates)
  )
  SELECT count(DISTINCT (rate, currency)) INTO n_rates FROM latest;
  IF n_rates = 1 THEN
    WITH rates AS (
      SELECT pc.id, pc.rate, pc.currency, pc.effective_from
      FROM public.price_component pc
      JOIN public.offering o        ON o.org_id = pc.org_id AND o.id = pc.offering_id
      JOIN public.contract k        ON k.org_id = o.org_id AND k.id = o.contract_id
      JOIN public.billing_account b ON b.org_id = k.org_id AND b.id = k.billing_account_id
      WHERE pc.org_id = p_org_id AND pc.type = 'seat_fee' AND pc.unit = 'seat_month' AND pc.rate IS NOT NULL
        AND b.invoice_issuer_party_id = p_vendor AND o.tool = p_tool
        AND (coalesce(p_plan, '') = '' OR o.plan_name = p_plan)
        AND pc.effective_from <= p_end
    )
    SELECT r.rate, r.currency, 'last_invoice_rate', r.id,
           'seat rate on the invoice for the period starting ' || r.effective_from
      INTO unit_price, currency, basis, ref, note
    FROM rates r ORDER BY r.effective_from DESC, r.id LIMIT 1;
  ELSIF n_rates > 1 THEN
    note := 'plans were invoiced at different rates and this seat count has no plan; add a seat price';
  ELSE
    note := 'no seat price: add one to the price book, or it is taken from the first invoice';
  END IF;
END;
$$;
REVOKE ALL ON FUNCTION public.spend_view_seat_price(text, uuid, text, text, text, date, date) FROM PUBLIC;

-- ---------------------------------------------------------------------------
-- 5. Reconciliation: early view against the invoice (internal)
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.spend_view_reconcile(p_org_id text, p_start date, p_end date)
RETURNS integer
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v        record;
  v_snap   uuid;
  v_ids    uuid[];
  v_hash   text;
  n        integer := 0;
  n_rows   integer;
BEGIN
  FOR v IN
    SELECT DISTINCT i.invoice_issuer_party_id AS vendor
    FROM public.invoice i
    WHERE i.org_id = p_org_id AND i.billing_period_start BETWEEN p_start AND p_end
  LOOP
    -- The latest snapshot of this month that showed the vendor's early figures.
    SELECT s.id INTO v_snap
    FROM public.spend_view_snapshot s
    WHERE s.org_id = p_org_id AND s.period_start = p_start
      AND EXISTS (SELECT 1 FROM public.spend_view_line l
                  WHERE l.org_id = s.org_id AND l.snapshot_id = s.id AND l.vendor_party_id = v.vendor
                    AND l.evidence_class <> 'billed')
    ORDER BY s.created_at DESC LIMIT 1;
    CONTINUE WHEN v_snap IS NULL;

    SELECT array_agg(i.id ORDER BY i.id) INTO v_ids
    FROM public.invoice i
    WHERE i.org_id = p_org_id AND i.invoice_issuer_party_id = v.vendor AND i.billing_period_start BETWEEN p_start AND p_end;
    v_hash := md5(array_to_string(v_ids, ','));

    CONTINUE WHEN EXISTS (SELECT 1 FROM public.spend_view_reconciliation r
                          WHERE r.org_id = p_org_id AND r.early_snapshot_id = v_snap
                            AND r.vendor_party_id = v.vendor AND r.billed_hash = v_hash);

    INSERT INTO public.spend_view_reconciliation (
      org_id, early_snapshot_id, vendor_party_id, period_start, period_end, category, currency, early_class,
      early_amount, early_complete, billed_amount, variance, variance_pct, invoice_ids, billed_hash, calc_version)
    WITH early AS (
      SELECT l.category, l.currency, min(l.evidence_class) AS cls,
             sum(l.amount) AS amount, bool_and(l.amount IS NOT NULL) AS complete
      FROM public.spend_view_line l
      WHERE l.org_id = p_org_id AND l.snapshot_id = v_snap AND l.vendor_party_id = v.vendor AND l.evidence_class <> 'billed'
      GROUP BY l.category, l.currency
    ), billed AS (
      SELECT public.spend_category(c.charge_category, pc.type, o.kind) AS category, c.billing_currency AS currency,
             sum(c.effective_cost) AS amount
      FROM public.charge c
      JOIN public.invoice i ON i.org_id = c.org_id AND i.id = c.invoice_id
      LEFT JOIN public.price_component pc ON pc.org_id = c.org_id AND pc.id = c.price_component_id
      LEFT JOIN public.offering o ON o.org_id = c.org_id AND o.id = c.offering_id
      WHERE c.org_id = p_org_id AND i.id = ANY (v_ids)
      GROUP BY 1, 2
    )
    SELECT p_org_id, v_snap, v.vendor, p_start, p_end,
           coalesce(e.category, b.category), coalesce(e.currency, b.currency), e.cls,
           e.amount, coalesce(e.complete, true), b.amount,
           CASE WHEN e.amount IS NOT NULL AND b.amount IS NOT NULL THEN b.amount - e.amount END,
           CASE WHEN e.amount IS NOT NULL AND b.amount IS NOT NULL AND e.amount <> 0
                THEN round(100 * (b.amount - e.amount) / e.amount, 4) END,
           v_ids, v_hash, 'spend-view-v1'
    FROM early e
    FULL JOIN billed b ON b.category = e.category AND b.currency IS NOT DISTINCT FROM e.currency;
    GET DIAGNOSTICS n_rows = ROW_COUNT;
    n := n + n_rows;

    PERFORM public.append_audit_event(p_org_id, 'spend_view.reconciled', 'spend_view_snapshot', v_snap::text,
      jsonb_build_object('vendor_party_id', v.vendor, 'period_start', p_start, 'invoices', to_jsonb(v_ids), 'rows', n_rows));
  END LOOP;
  RETURN n;
END;
$$;
REVOKE ALL ON FUNCTION public.spend_view_reconcile(text, date, date) FROM PUBLIC;

-- When an invoice is loaded, reconcile every month it starts in that has an
-- early view. Deferred: the invoice's charges are inserted after it.
CREATE OR REPLACE FUNCTION public.invoice_reconciles_spend_view()
RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE v_start date := date_trunc('month', NEW.billing_period_start)::date;
BEGIN
  IF EXISTS (SELECT 1 FROM public.spend_view_snapshot WHERE org_id = NEW.org_id AND period_start = v_start) THEN
    PERFORM public.spend_view_reconcile(NEW.org_id, v_start, (v_start + interval '1 month - 1 day')::date);
  END IF;
  RETURN NULL;
END;
$$;
REVOKE ALL ON FUNCTION public.invoice_reconciles_spend_view() FROM PUBLIC;
CREATE CONSTRAINT TRIGGER invoice_reconciles_spend_view AFTER INSERT ON public.invoice
  DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION public.invoice_reconciles_spend_view();

-- ---------------------------------------------------------------------------
-- 6. Build the view for a calendar month
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.build_spend_view(p_org_id text, p_month date)
RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  c_version CONSTANT text := 'spend-view-v1';
  v_start  date := date_trunc('month', p_month)::date;
  v_end    date := (date_trunc('month', p_month) + interval '1 month - 1 day')::date;
  v_snap   uuid := gen_random_uuid();
  v_prev   uuid;
  v_prev_hash text;
  v_hash   text;
  v_totals jsonb;
  v_notes  jsonb := '[]';
  ln       record;
  pr       record;
  n        integer := 0;
BEGIN
  IF NOT public.has_org_role(p_org_id, ARRAY['owner', 'admin']) THEN
    RAISE EXCEPTION 'only an owner or admin can refresh the spend view' USING ERRCODE = '42501';
  END IF;

  CREATE TEMP TABLE IF NOT EXISTS pg_temp.sv_line (LIKE public.spend_view_line) ON COMMIT DROP;
  TRUNCATE pg_temp.sv_line;
  CREATE TEMP TABLE IF NOT EXISTS pg_temp.sv_invoiced (vendor uuid PRIMARY KEY) ON COMMIT DROP;
  TRUNCATE pg_temp.sv_invoiced;
  INSERT INTO pg_temp.sv_invoiced
  SELECT DISTINCT invoice_issuer_party_id FROM public.invoice
  WHERE org_id = p_org_id AND billing_period_start BETWEEN v_start AND v_end;

  -- a. Billed: the vendor's invoice charges for the month (financial facts).
  INSERT INTO pg_temp.sv_line (org_id, snapshot_id, line_no, evidence_class, category, vendor_party_id, vendor_name, tool,
                               plan_name, amount, currency, source, source_ref, data_through, as_of)
  SELECT p_org_id, v_snap, 0, 'billed', public.spend_category(c.charge_category, pc.type, o.kind),
         i.invoice_issuer_party_id, p.name, c.tool, o.plan_name, sum(c.effective_cost), c.billing_currency, 'invoice',
         jsonb_build_object('invoices', jsonb_agg(DISTINCT i.invoice_number)), max(i.billing_period_end), max(i.created_at)
  FROM public.charge c
  JOIN public.invoice i ON i.org_id = c.org_id AND i.id = c.invoice_id
  JOIN public.party p ON p.org_id = i.org_id AND p.id = i.invoice_issuer_party_id
  LEFT JOIN public.price_component pc ON pc.org_id = c.org_id AND pc.id = c.price_component_id
  LEFT JOIN public.offering o ON o.org_id = c.org_id AND o.id = c.offering_id
  WHERE c.org_id = p_org_id AND i.billing_period_start BETWEEN v_start AND v_end
  GROUP BY 5, i.invoice_issuer_party_id, p.name, c.tool, o.plan_name, c.billing_currency;

  -- b. Provisional usage: cost reported by the Anthropic cost API, for vendors
  --    with no invoice for the month. One line per connected organization.
  INSERT INTO pg_temp.sv_line (org_id, snapshot_id, line_no, evidence_class, category, vendor_party_id, vendor_name,
                               amount, currency, source, source_ref, data_through, as_of, note)
  SELECT p_org_id, v_snap, 0, 'provisional', 'usage', p.id, p.name, sum(cf.amount), cf.currency, 'anthropic_cost_api',
         jsonb_build_object('connector_id', cn.id, 'connector', cn.name, 'family', cn.family,
                            'list_amount', sum(cf.list_amount), 'days', count(DISTINCT cf.cost_date),
                            'partial_rows', count(*) FILTER (WHERE (cf.attrs ->> 'partial')::boolean),
                            'last_sync_at', cn.last_sync_at, 'reported_basis', 'post-discount, pre-credit'),
         max(cf.cost_date), cn.complete_through,
         'reported by the provider; not billed until the invoice arrives'
  FROM public.cost_fact cf
  JOIN public.connector cn ON cn.org_id = cf.org_id AND cn.id = (cf.attrs ->> 'connector_id')::uuid
  JOIN public.party p ON p.org_id = cf.org_id AND lower(p.name) = cf.provider
  WHERE cf.org_id = p_org_id AND cf.superseded_by IS NULL AND cf.is_usage
    AND cf.cost_date BETWEEN v_start AND v_end
    AND NOT EXISTS (SELECT 1 FROM pg_temp.sv_invoiced x WHERE x.vendor = p.id)
  GROUP BY p.id, p.name, cn.id, cn.name, cn.family, cn.last_sync_at, cn.complete_through, cf.currency;

  -- Reported rows that are not usage (negative amounts) are not counted.
  SELECT v_notes || coalesce(jsonb_agg(jsonb_build_object('kind', 'reported_not_counted', 'currency', currency,
                                                          'amount', amt, 'rows', n_rows)), '[]')
    INTO v_notes
  FROM (SELECT cf.currency, sum(cf.amount) AS amt, count(*) AS n_rows
        FROM public.cost_fact cf
        WHERE cf.org_id = p_org_id AND cf.superseded_by IS NULL AND NOT cf.is_usage
          AND cf.cost_date BETWEEN v_start AND v_end
        GROUP BY cf.currency) x;

  -- c. Estimated seats from the seat inventory: seats held at any time in the
  --    month, by vendor, tool, plan and seat type.
  FOR ln IN
    SELECT b.invoice_issuer_party_id AS vendor, p.name AS vendor_name, o.tool, o.plan_name, e.seat_type,
           count(DISTINCT e.person_id) AS seats, max(r.received_at) AS as_of,
           jsonb_agg(DISTINCT e.evidence_raw_id) AS raws
    FROM public.entitlement e
    JOIN public.offering o        ON o.org_id = e.org_id AND o.id = e.offering_id
    JOIN public.contract k        ON k.org_id = o.org_id AND k.id = o.contract_id
    JOIN public.billing_account b ON b.org_id = k.org_id AND b.id = k.billing_account_id
    JOIN public.party p           ON p.org_id = b.org_id AND p.id = b.invoice_issuer_party_id
    LEFT JOIN public.raw_manifest r ON r.org_id = e.org_id AND r.id = e.evidence_raw_id
    WHERE e.org_id = p_org_id AND e.effective_from <= v_end AND (e.effective_to IS NULL OR e.effective_to >= v_start)
      AND NOT EXISTS (SELECT 1 FROM pg_temp.sv_invoiced x WHERE x.vendor = b.invoice_issuer_party_id)
    GROUP BY b.invoice_issuer_party_id, p.name, o.tool, o.plan_name, e.seat_type
  LOOP
    SELECT * INTO pr FROM public.spend_view_seat_price(p_org_id, ln.vendor, ln.tool, ln.plan_name, ln.seat_type, v_start, v_end);
    INSERT INTO pg_temp.sv_line (org_id, snapshot_id, line_no, evidence_class, category, vendor_party_id, vendor_name, tool,
                                 plan_name, seat_type, quantity, unit, unit_price, amount, currency, source, price_basis,
                                 price_ref, source_ref, as_of, note)
    VALUES (p_org_id, v_snap, 0, 'estimated', 'seats', ln.vendor, ln.vendor_name, ln.tool, ln.plan_name, ln.seat_type,
            ln.seats, 'seat_month', pr.unit_price, round(ln.seats * pr.unit_price, 6), pr.currency, 'seat_inventory',
            pr.basis, pr.ref, jsonb_build_object('raw_ids', ln.raws, 'count_basis', 'seats held at any time in the month'),
            ln.as_of, pr.note);
  END LOOP;

  -- d. Estimated seats from Claude Enterprise analytics (assigned seats on the
  --    latest day reported in the month), only where no seat inventory covers
  --    Anthropic's claude_app. The API does not report the plan.
  FOR ln IN
    SELECT p.id AS vendor, p.name AS vendor_name, cn.id AS connector_id, cn.name AS connector_name,
           s.summary_date, (s.metrics ->> 'assigned_seat_count')::numeric AS seats, s.updated_at
    FROM public.connector cn
    JOIN public.party p ON p.org_id = cn.org_id AND lower(p.name) = cn.provider
    JOIN LATERAL (
      SELECT * FROM public.analytics_daily_summary s
      WHERE s.org_id = cn.org_id AND s.connector_id = cn.id AND s.summary_date BETWEEN v_start AND v_end
        AND s.metrics ? 'assigned_seat_count'
      ORDER BY s.summary_date DESC LIMIT 1) s ON true
    WHERE cn.org_id = p_org_id AND cn.family = 'claude_enterprise'
      AND NOT EXISTS (SELECT 1 FROM pg_temp.sv_invoiced x WHERE x.vendor = p.id)
      AND NOT EXISTS (SELECT 1 FROM pg_temp.sv_line l
                      WHERE l.vendor_party_id = p.id AND l.source = 'seat_inventory' AND l.tool = 'claude_app')
  LOOP
    SELECT * INTO pr FROM public.spend_view_seat_price(p_org_id, ln.vendor, 'claude_app', '', '', v_start, v_end);
    INSERT INTO pg_temp.sv_line (org_id, snapshot_id, line_no, evidence_class, category, vendor_party_id, vendor_name, tool,
                                 plan_name, seat_type, quantity, unit, unit_price, amount, currency, source, price_basis,
                                 price_ref, source_ref, data_through, as_of, note)
    VALUES (p_org_id, v_snap, 0, 'estimated', 'seats', ln.vendor, ln.vendor_name, 'claude_app', '', '',
            ln.seats, 'seat_month', pr.unit_price, round(ln.seats * pr.unit_price, 6), pr.currency,
            'anthropic_enterprise_seats', pr.basis, pr.ref,
            jsonb_build_object('connector_id', ln.connector_id, 'connector', ln.connector_name,
                               'count_basis', 'assigned seats on ' || ln.summary_date),
            ln.summary_date, ln.updated_at, pr.note);
  END LOOP;

  -- Number the lines deterministically.
  WITH numbered AS (
    SELECT ctid, row_number() OVER (ORDER BY vendor_name, evidence_class, category, coalesce(tool, ''), coalesce(plan_name, ''),
                                             coalesce(seat_type, ''), source, coalesce(currency, ''), source_ref::text) AS rn
    FROM pg_temp.sv_line)
  UPDATE pg_temp.sv_line l SET line_no = numbered.rn FROM numbered WHERE l.ctid = numbered.ctid;

  SELECT coalesce(jsonb_object_agg(evidence_class, by_cur), '{}') INTO v_totals
  FROM (SELECT evidence_class,
               jsonb_build_object('amounts', coalesce(jsonb_object_agg(currency, amt) FILTER (WHERE currency IS NOT NULL), '{}'),
                                  'unpriced_lines', sum(unpriced)) AS by_cur
        FROM (SELECT evidence_class, currency, sum(amount) AS amt, count(*) FILTER (WHERE amount IS NULL) AS unpriced
              FROM pg_temp.sv_line GROUP BY evidence_class, currency) a
        GROUP BY evidence_class) t;

  v_hash := md5(coalesce((SELECT jsonb_agg(to_jsonb(l) - 'snapshot_id' - 'org_id' ORDER BY l.line_no)::text
                          FROM pg_temp.sv_line l), '[]') || v_notes::text);

  SELECT id, content_hash INTO v_prev, v_prev_hash
  FROM public.spend_view_snapshot WHERE org_id = p_org_id AND period_start = v_start
  ORDER BY created_at DESC LIMIT 1;

  IF v_prev IS NOT NULL AND v_prev_hash = v_hash THEN
    PERFORM public.spend_view_reconcile(p_org_id, v_start, v_end);
    RETURN v_prev;   -- nothing changed since the last snapshot
  END IF;

  INSERT INTO public.spend_view_snapshot (org_id, id, period_start, period_end, calc_version, totals, notes, content_hash, supersedes_id)
  VALUES (p_org_id, v_snap, v_start, v_end, c_version, v_totals, v_notes, v_hash, v_prev);
  INSERT INTO public.spend_view_line SELECT * FROM pg_temp.sv_line;
  GET DIAGNOSTICS n = ROW_COUNT;

  PERFORM public.spend_view_reconcile(p_org_id, v_start, v_end);
  PERFORM public.append_audit_event(p_org_id, 'spend_view.built', 'spend_view_snapshot', v_snap::text,
    jsonb_build_object('period_start', v_start, 'lines', n, 'supersedes', v_prev, 'calc_version', c_version));
  RETURN v_snap;
END;
$$;

REVOKE ALL ON FUNCTION public.seat_price_add(text, text, text, text, text, numeric, text, text, text, date, date) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.seat_price_retire(text, uuid) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.build_spend_view(text, date) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.spend_category(text, text, text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.seat_price_add(text, text, text, text, text, numeric, text, text, text, date, date) TO authenticated;
GRANT EXECUTE ON FUNCTION public.seat_price_retire(text, uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.build_spend_view(text, date) TO authenticated;
GRANT EXECUTE ON FUNCTION public.spend_category(text, text, text) TO authenticated;
