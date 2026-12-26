-- Phase 1 W3.6: the contract-terms form backend.
--
-- A customer's order form (seat prices, usage discount %, commitment, term)
-- goes into the existing S3 commercial tables:
--   contract         source 'order_form': term, commitment, payment terms
--   offering         one per tool and plan (seat_plan), or per tool (api)
--   price_component  seat_fee (per seat_month) and, new, usage_discount (%)
-- Prices are never overwritten: a new price closes the previous one the day
-- before it starts.
--
-- Estimated seat cost: the early spend view (20261227) prices a seat count,
-- in this order:
--   1. the customer's seat price book (seat_price), the explicit override;
--   2. the order-form contract in force: basis 'contract', note
--      'estimated from contract …';
--   3. the vendor's last invoiced seat rate.
-- Estimates stay estimates (spend_view_line evidence_class 'estimated'); they
-- never become charges.

-- ---------------------------------------------------------------------------
-- 1. Usage discount as a price component (rate = percent off usage)
ALTER TABLE public.price_component DROP CONSTRAINT price_component_type_check;
ALTER TABLE public.price_component ADD CONSTRAINT price_component_type_check
  CHECK (type IN ('seat_fee', 'included_pool', 'prepaid_credit', 'usage_rate', 'usage_discount'));
ALTER TABLE public.price_component DROP CONSTRAINT price_component_check;
ALTER TABLE public.price_component ADD CONSTRAINT price_component_check
  CHECK (rate IS NULL OR currency IS NOT NULL OR type = 'usage_discount');
ALTER TABLE public.price_component ADD CONSTRAINT price_component_usage_discount_check
  CHECK (type <> 'usage_discount' OR (unit = 'percent' AND currency IS NULL AND rate > 0 AND rate <= 100));

-- One order form per billing account and start date: an amendment edits it.
CREATE UNIQUE INDEX contract_order_form_uidx ON public.contract (org_id, billing_account_id, term_start)
  WHERE source = 'order_form';

-- ---------------------------------------------------------------------------
-- 2. A price on an offering, from a day: kept if unchanged, else the open
-- price is closed the day before and the new one added.
CREATE OR REPLACE FUNCTION public.contract_price_set(
  p_org_id text, p_offering uuid, p_type text, p_unit text, p_rate numeric, p_currency text, p_from date)
RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  cur public.price_component%ROWTYPE;
  v_id uuid;
BEGIN
  SELECT * INTO cur FROM public.price_component
  WHERE org_id = p_org_id AND offering_id = p_offering AND type = p_type AND unit = p_unit
    AND (effective_to IS NULL OR effective_to >= p_from)
  ORDER BY effective_from DESC LIMIT 1;
  IF FOUND THEN
    IF cur.rate = p_rate AND cur.currency IS NOT DISTINCT FROM p_currency AND cur.effective_from <= p_from THEN
      RETURN cur.id;
    END IF;
    IF cur.effective_from >= p_from THEN
      RAISE EXCEPTION 'a % price already starts on % for this offering; a new price must start later', p_type, cur.effective_from
        USING ERRCODE = '22023';
    END IF;
    UPDATE public.price_component SET effective_to = p_from - 1 WHERE org_id = p_org_id AND id = cur.id;
  END IF;
  INSERT INTO public.price_component (org_id, offering_id, type, unit, rate, currency, effective_from, effective_to)
  VALUES (p_org_id, p_offering, p_type, p_unit, p_rate, p_currency, p_from, cur.effective_to)
  RETURNING id INTO v_id;
  RETURN v_id;
END $$;
REVOKE ALL ON FUNCTION public.contract_price_set(text, uuid, text, text, numeric, text, date) FROM PUBLIC, anon, authenticated, service_role;

-- ---------------------------------------------------------------------------
-- 3. Save the form (owner or admin)
--
-- p_terms:
--   { "contract_id": uuid?            -- amend this order form; omit to create
--     "vendor": "Anthropic",          -- required when creating
--     "account_external_id": "…"?,    -- the vendor's account id ('default' if omitted)
--     "term_start": "2026-11-01", "term_end": "2027-10-31"?,
--     "auto_renew": bool?, "payment_terms": "prepaid"|"arrears"|"annual_upfront"?,
--     "commitment": {"amount": "120000.00", "currency": "USD"}?,   -- null clears it
--     "seats": [{"tool": "claude_app", "plan_name": "Enterprise", "unit_price": "60.00",
--                "currency": "USD", "effective_from": "2026-11-01"?}],
--     "usage_discounts": [{"tool": "anthropic_api", "pct": "5", "effective_from": …?}] }
-- Seat and discount lines are upserted; a line not sent is left as it is.
CREATE OR REPLACE FUNCTION public.contract_terms_save(p_org_id text, p_terms jsonb)
RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_id       uuid := nullif(p_terms ->> 'contract_id', '')::uuid;
  k          public.contract%ROWTYPE;
  v_vendor   text := btrim(coalesce(p_terms ->> 'vendor', ''));
  v_acct_ext text := coalesce(nullif(btrim(p_terms ->> 'account_external_id'), ''), 'default');
  v_issuer   uuid;
  v_acct     uuid;
  v_start    date;
  v_end      date;
  v_commit   numeric;
  v_ccy      text;
  v_pay      text := nullif(p_terms ->> 'payment_terms', '');
  s          jsonb;
  v_tool     text;
  v_from     date;
  v_rate     numeric;
  v_off      uuid;
  n_seats    integer := 0;
  n_disc     integer := 0;
BEGIN
  IF NOT public.has_org_role(p_org_id, ARRAY['owner', 'admin']) THEN
    RAISE EXCEPTION 'only an owner or admin can save contract terms' USING ERRCODE = '42501';
  END IF;
  IF p_terms IS NULL OR jsonb_typeof(p_terms) <> 'object' THEN
    RAISE EXCEPTION 'contract terms must be a JSON object' USING ERRCODE = '22023';
  END IF;

  BEGIN
    v_start := (p_terms ->> 'term_start')::date;
    v_end   := nullif(p_terms ->> 'term_end', '')::date;
  EXCEPTION WHEN others THEN
    RAISE EXCEPTION 'term_start and term_end must be dates (YYYY-MM-DD)' USING ERRCODE = '22023';
  END;
  IF v_start IS NULL THEN
    RAISE EXCEPTION 'term_start is required' USING ERRCODE = '22023';
  END IF;
  IF v_end IS NOT NULL AND v_end < v_start THEN
    RAISE EXCEPTION 'the term ends before it starts' USING ERRCODE = '22023';
  END IF;
  IF v_pay IS NOT NULL AND v_pay NOT IN ('prepaid', 'arrears', 'annual_upfront') THEN
    RAISE EXCEPTION 'payment_terms must be prepaid, arrears or annual_upfront' USING ERRCODE = '22023';
  END IF;
  IF p_terms ? 'auto_renew' AND jsonb_typeof(p_terms -> 'auto_renew') NOT IN ('boolean', 'null') THEN
    RAISE EXCEPTION 'auto_renew must be true, false or null' USING ERRCODE = '22023';
  END IF;
  IF jsonb_typeof(p_terms -> 'commitment') = 'object' THEN
    v_commit := (p_terms #>> '{commitment,amount}')::numeric;
    v_ccy := upper(btrim(p_terms #>> '{commitment,currency}'));
    IF v_commit IS NULL OR v_commit < 0 OR v_ccy IS NULL OR v_ccy !~ '^[A-Z]{3}$' THEN
      RAISE EXCEPTION 'a commitment needs a non-negative amount and a currency' USING ERRCODE = '22023';
    END IF;
  ELSIF p_terms ? 'commitment' AND jsonb_typeof(p_terms -> 'commitment') <> 'null' THEN
    RAISE EXCEPTION 'commitment must be an object or null' USING ERRCODE = '22023';
  END IF;

  IF v_id IS NOT NULL THEN
    SELECT * INTO k FROM public.contract WHERE org_id = p_org_id AND id = v_id FOR UPDATE;
    IF NOT FOUND OR k.source <> 'order_form' THEN
      RAISE EXCEPTION 'order-form contract not found' USING ERRCODE = 'P0002';
    END IF;
    IF k.term_start <> v_start THEN
      RAISE EXCEPTION 'an order form''s start date cannot change; save a new order form instead' USING ERRCODE = '22023';
    END IF;
    UPDATE public.contract SET term_end = v_end,
      auto_renew = CASE WHEN p_terms ? 'auto_renew' THEN (p_terms ->> 'auto_renew')::boolean ELSE auto_renew END,
      payment_terms = CASE WHEN p_terms ? 'payment_terms' THEN v_pay ELSE payment_terms END,
      commit_amount = CASE WHEN p_terms ? 'commitment' THEN v_commit ELSE commit_amount END,
      commit_currency = CASE WHEN p_terms ? 'commitment' THEN v_ccy ELSE commit_currency END
    WHERE org_id = p_org_id AND id = v_id;
  ELSE
    IF v_vendor = '' THEN
      RAISE EXCEPTION 'vendor is required' USING ERRCODE = '22023';
    END IF;
    v_issuer := public.pilot_party(p_org_id, v_vendor, 'invoice_issuer');
    PERFORM public.pilot_party(p_org_id, v_vendor, 'provider');
    INSERT INTO public.billing_account (org_id, invoice_issuer_party_id, external_id, billing_currency, name)
    VALUES (p_org_id, v_issuer, v_acct_ext, NULL, v_vendor)
    ON CONFLICT (org_id, invoice_issuer_party_id, external_id) DO NOTHING;
    SELECT id INTO v_acct FROM public.billing_account
    WHERE org_id = p_org_id AND invoice_issuer_party_id = v_issuer AND external_id = v_acct_ext;
    IF EXISTS (SELECT 1 FROM public.contract WHERE org_id = p_org_id AND billing_account_id = v_acct
               AND source = 'order_form' AND term_start = v_start) THEN
      RAISE EXCEPTION 'an order form for this account already starts on %; pass its contract_id to amend it', v_start
        USING ERRCODE = '23505';
    END IF;
    INSERT INTO public.contract (org_id, billing_account_id, source, term_start, term_end, auto_renew, commit_amount,
                                 commit_currency, payment_terms)
    VALUES (p_org_id, v_acct, 'order_form', v_start, v_end, (p_terms ->> 'auto_renew')::boolean, v_commit, v_ccy, v_pay)
    RETURNING id INTO v_id;
  END IF;

  -- Seat prices
  IF p_terms ? 'seats' AND jsonb_typeof(p_terms -> 'seats') <> 'array' THEN
    RAISE EXCEPTION 'seats must be an array' USING ERRCODE = '22023';
  END IF;
  FOR s IN SELECT value FROM jsonb_array_elements(coalesce(p_terms -> 'seats', '[]')) LOOP
    v_tool := lower(btrim(coalesce(s ->> 'tool', '')));
    v_rate := (s ->> 'unit_price')::numeric;
    v_ccy  := upper(btrim(coalesce(s ->> 'currency', '')));
    v_from := coalesce(nullif(s ->> 'effective_from', '')::date, v_start);
    IF v_tool !~ '^[a-z0-9_]+$' THEN
      RAISE EXCEPTION 'seat line: tool must be a lower-case id such as claude_app' USING ERRCODE = '22023';
    END IF;
    IF v_rate IS NULL OR v_rate < 0 OR v_ccy !~ '^[A-Z]{3}$' THEN
      RAISE EXCEPTION 'seat line for %: unit_price (per seat per month, not negative) and currency are required', v_tool
        USING ERRCODE = '22023';
    END IF;
    IF v_from < v_start OR (v_end IS NOT NULL AND v_from > v_end) THEN
      RAISE EXCEPTION 'seat line for %: effective_from must be inside the term', v_tool USING ERRCODE = '22023';
    END IF;
    v_off := public.pilot_offering(p_org_id, v_id, v_tool, btrim(coalesce(s ->> 'plan_name', '')), 'seat_plan');
    UPDATE public.offering SET kind = 'seat_plan' WHERE org_id = p_org_id AND id = v_off AND kind = 'other';
    PERFORM public.contract_price_set(p_org_id, v_off, 'seat_fee', 'seat_month', v_rate, v_ccy, v_from);
    n_seats := n_seats + 1;
  END LOOP;

  -- Usage discounts
  IF p_terms ? 'usage_discounts' AND jsonb_typeof(p_terms -> 'usage_discounts') <> 'array' THEN
    RAISE EXCEPTION 'usage_discounts must be an array' USING ERRCODE = '22023';
  END IF;
  FOR s IN SELECT value FROM jsonb_array_elements(coalesce(p_terms -> 'usage_discounts', '[]')) LOOP
    v_tool := lower(btrim(coalesce(s ->> 'tool', '')));
    v_rate := (s ->> 'pct')::numeric;
    v_from := coalesce(nullif(s ->> 'effective_from', '')::date, v_start);
    IF v_tool !~ '^[a-z0-9_]+$' THEN
      RAISE EXCEPTION 'discount line: tool must be a lower-case id such as anthropic_api' USING ERRCODE = '22023';
    END IF;
    IF v_rate IS NULL OR v_rate <= 0 OR v_rate > 100 THEN
      RAISE EXCEPTION 'discount line for %: pct must be more than 0 and at most 100', v_tool USING ERRCODE = '22023';
    END IF;
    IF v_from < v_start OR (v_end IS NOT NULL AND v_from > v_end) THEN
      RAISE EXCEPTION 'discount line for %: effective_from must be inside the term', v_tool USING ERRCODE = '22023';
    END IF;
    v_off := public.pilot_offering(p_org_id, v_id, v_tool, '', 'api');
    PERFORM public.contract_price_set(p_org_id, v_off, 'usage_discount', 'percent', v_rate, NULL, v_from);
    n_disc := n_disc + 1;
  END LOOP;

  PERFORM public.append_audit_event(p_org_id, 'contract.terms_saved', 'contract', v_id::text,
    jsonb_build_object('term_start', v_start, 'term_end', v_end, 'commitment', v_commit, 'currency', v_ccy,
                       'seat_lines', n_seats, 'discount_lines', n_disc));
  RETURN v_id;
EXCEPTION WHEN invalid_text_representation OR invalid_datetime_format OR datetime_field_overflow THEN
  RAISE EXCEPTION 'contract terms: a number or date is not valid (%)', SQLERRM USING ERRCODE = '22023';
END $$;

-- ---------------------------------------------------------------------------
-- 4. Read the form back (members): the order forms, with every price
CREATE OR REPLACE FUNCTION public.contract_terms(p_org_id text)
RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF NOT public.is_org_member(p_org_id) THEN
    RAISE EXCEPTION 'not a member of this organization' USING ERRCODE = '42501';
  END IF;
  RETURN coalesce((
    SELECT jsonb_agg(jsonb_build_object(
      'contract_id', k.id, 'vendor', p.name, 'account_external_id', b.external_id,
      'term_start', k.term_start, 'term_end', k.term_end, 'auto_renew', k.auto_renew, 'payment_terms', k.payment_terms,
      'commitment', CASE WHEN k.commit_amount IS NOT NULL THEN jsonb_build_object('amount', k.commit_amount, 'currency', k.commit_currency) END,
      'prices', coalesce((
        SELECT jsonb_agg(jsonb_build_object('type', pc.type, 'tool', o.tool, 'plan_name', o.plan_name, 'rate', pc.rate,
                                            'unit', pc.unit, 'currency', pc.currency, 'effective_from', pc.effective_from,
                                            'effective_to', pc.effective_to)
                         ORDER BY pc.type, o.tool, o.plan_name, pc.effective_from)
        FROM public.offering o JOIN public.price_component pc ON pc.org_id = o.org_id AND pc.offering_id = o.id
        WHERE o.org_id = k.org_id AND o.contract_id = k.id), '[]'))
      ORDER BY p.name, k.term_start)
    FROM public.contract k
    JOIN public.billing_account b ON b.org_id = k.org_id AND b.id = k.billing_account_id
    JOIN public.party p ON p.org_id = b.org_id AND p.id = b.invoice_issuer_party_id
    WHERE k.org_id = p_org_id AND k.source = 'order_form'), '[]');
END $$;

REVOKE ALL ON FUNCTION public.contract_terms_save(text, jsonb), public.contract_terms(text) FROM PUBLIC, anon, service_role;
GRANT EXECUTE ON FUNCTION public.contract_terms_save(text, jsonb), public.contract_terms(text) TO authenticated;

-- ---------------------------------------------------------------------------
-- 5. The seat price for an estimate: price book, then the order form in force,
-- then the last invoiced rate (only from invoice-derived contracts).
CREATE OR REPLACE FUNCTION public.spend_view_seat_price(
  p_org_id text, p_vendor uuid, p_tool text, p_plan text, p_seat_type text, p_start date, p_end date,
  OUT unit_price numeric, OUT currency text, OUT basis text, OUT ref uuid, OUT note text)
LANGUAGE plpgsql STABLE
SET search_path = ''
AS $$
#variable_conflict use_column
DECLARE n_rates integer;
BEGIN
  -- 1. The price book.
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

  -- 2. The order form in force during the month. Without a plan (an API seat
  --    count), only if every plan has the same price.
  WITH cand AS (
    SELECT pc.id, pc.rate, pc.currency, pc.effective_from, o.plan_name, k.term_start
    FROM public.price_component pc
    JOIN public.offering o        ON o.org_id = pc.org_id AND o.id = pc.offering_id
    JOIN public.contract k        ON k.org_id = o.org_id AND k.id = o.contract_id AND k.source = 'order_form'
    JOIN public.billing_account b ON b.org_id = k.org_id AND b.id = k.billing_account_id
    WHERE pc.org_id = p_org_id AND pc.type = 'seat_fee' AND pc.unit = 'seat_month' AND pc.rate IS NOT NULL
      AND b.invoice_issuer_party_id = p_vendor AND o.tool = p_tool
      AND k.term_start <= p_end AND (k.term_end IS NULL OR k.term_end >= p_start)
      AND pc.effective_from <= p_end AND (pc.effective_to IS NULL OR pc.effective_to >= p_start)
      AND (coalesce(p_plan, '') = '' OR o.plan_name IN (p_plan, ''))
  )
  SELECT count(DISTINCT (rate, currency)) INTO n_rates FROM cand;
  IF n_rates >= 1 AND (coalesce(p_plan, '') <> '' OR n_rates = 1) THEN
    WITH cand AS (
      SELECT pc.id, pc.rate, pc.currency, pc.effective_from, o.plan_name, k.term_start
      FROM public.price_component pc
      JOIN public.offering o        ON o.org_id = pc.org_id AND o.id = pc.offering_id
      JOIN public.contract k        ON k.org_id = o.org_id AND k.id = o.contract_id AND k.source = 'order_form'
      JOIN public.billing_account b ON b.org_id = k.org_id AND b.id = k.billing_account_id
      WHERE pc.org_id = p_org_id AND pc.type = 'seat_fee' AND pc.unit = 'seat_month' AND pc.rate IS NOT NULL
        AND b.invoice_issuer_party_id = p_vendor AND o.tool = p_tool
        AND k.term_start <= p_end AND (k.term_end IS NULL OR k.term_end >= p_start)
        AND pc.effective_from <= p_end AND (pc.effective_to IS NULL OR pc.effective_to >= p_start)
        AND (coalesce(p_plan, '') = '' OR o.plan_name IN (p_plan, ''))
    )
    SELECT c.rate, c.currency, 'contract', c.id,
           'estimated from contract (order form from ' || c.term_start || ', price from ' || c.effective_from || ')'
      INTO unit_price, currency, basis, ref, note
    FROM cand c ORDER BY (c.plan_name <> '') DESC, c.effective_from DESC, c.id LIMIT 1;
    RETURN;
  END IF;

  -- 3. The latest invoiced seat rate on or before the month.
  WITH rates AS (
    SELECT pc.id, pc.rate, pc.currency, pc.effective_from, o.plan_name
    FROM public.price_component pc
    JOIN public.offering o        ON o.org_id = pc.org_id AND o.id = pc.offering_id
    JOIN public.contract k        ON k.org_id = o.org_id AND k.id = o.contract_id AND k.source = 'derived_from_invoice'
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
      JOIN public.contract k        ON k.org_id = o.org_id AND k.id = o.contract_id AND k.source = 'derived_from_invoice'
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
    note := 'no seat price: add one to the price book or the contract terms, or it is taken from the first invoice';
  END IF;
END;
$$;
REVOKE ALL ON FUNCTION public.spend_view_seat_price(text, uuid, text, text, text, date, date) FROM PUBLIC;
