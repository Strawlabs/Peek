-- Phase 1 W4.3: a billing account links only to a provider account of the
-- same vendor. Found while building the reconciliation review: the W3.5
-- billing_account_link took any provider account of the org, so an OpenAI
-- invoice could be reconciled against Anthropic usage.
--
-- The provider account's party must be the invoice issuer, or the provider
-- of one of the billing account's charges (a reseller's invoice, e.g. a
-- marketplace billing for Anthropic). Parties are one row per name per org
-- (pilot_party), so issuer and provider of a direct invoice are the same row.
-- An existing link is not re-checked: relinking is already refused once an
-- invoice is reconciled (billing_account_link_guard).

CREATE OR REPLACE FUNCTION public.billing_account_link(p_org_id text, p_billing_account_id uuid, p_provider_account_id uuid)
RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_party  uuid;
  v_ba     public.billing_account%ROWTYPE;
BEGIN
  IF NOT public.has_org_role(p_org_id, ARRAY['owner', 'admin']) THEN
    RAISE EXCEPTION 'only an owner or admin can link billing accounts' USING ERRCODE = '42501';
  END IF;
  SELECT party_id INTO v_party FROM public.provider_account WHERE org_id = p_org_id AND id = p_provider_account_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'provider account not found' USING ERRCODE = 'P0002';
  END IF;
  SELECT * INTO v_ba FROM public.billing_account WHERE org_id = p_org_id AND id = p_billing_account_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'billing account not found' USING ERRCODE = 'P0002';
  END IF;
  IF v_ba.invoice_issuer_party_id IS DISTINCT FROM v_party
     AND NOT EXISTS (SELECT 1 FROM public.charge c
                     WHERE c.org_id = p_org_id AND c.billing_account_id = p_billing_account_id AND c.provider_party_id = v_party) THEN
    RAISE EXCEPTION 'this provider account belongs to another vendor than the invoice''s' USING ERRCODE = '23514';
  END IF;
  UPDATE public.billing_account SET provider_account_id = p_provider_account_id
  WHERE org_id = p_org_id AND id = p_billing_account_id;
  PERFORM public.append_audit_event(p_org_id, 'recon.account_linked', 'billing_account', p_billing_account_id::text,
    jsonb_build_object('provider_account_id', p_provider_account_id));
END $$;
