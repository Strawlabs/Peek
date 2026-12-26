-- Savings findings: where reported Claude API spend could be lower, and what
-- each change could save at most. Replaces the simulated recommendations.
-- Spec: docs/architecture/savings-findings.md.
--
-- Every saving is the customer's own reported cost times Anthropic's published
-- price ratios, so a negotiated discount carries through. Ratios used
-- (https://platform.claude.com/docs/en/about-claude/pricing, read 2026-12-26),
-- relative to base input: output 5, 5-minute cache write 1.25, 1-hour cache
-- write 2, cache read 0.1 unless the model says otherwise; batch is half price.
--
-- Scope: Messages API usage at the standard service tier. Sessions, Claude
-- Code, seats, Priority Tier and other vendors are not assessed.

CREATE FUNCTION public.savings_model_price(p_model text)
 RETURNS TABLE(input_price numeric, cache_read numeric, token_factor numeric)
 LANGUAGE sql
 IMMUTABLE
 SET search_path TO ''
AS $function$
  -- Models priced above Claude Sonnet 5.6 (input $2, cache read 0.05). token_factor:
  -- models up to 4.6 use the older tokenizer; the same text is about 30% more
  -- tokens on Sonnet 5.6.
  SELECT v.input_price, v.cache_read, v.token_factor
  FROM (VALUES
    ('claude-fable-5-2',          8.0, 0.025, 1.0),
    ('claude-fable-5-1',         10.0, 0.025, 1.0),
    ('claude-fable-5',           10.0, 0.1,   1.0),
    ('claude-opus-5-6',           4.0, 0.05,  1.0),
    ('claude-opus-5-5',           4.0, 0.05,  1.0),
    ('claude-opus-5',             5.0, 0.1,   1.0),
    ('claude-opus-4-8',           5.0, 0.1,   1.0),
    ('claude-opus-4-7',           5.0, 0.1,   1.0),
    ('claude-opus-4-6',           5.0, 0.1,   1.3),
    ('claude-opus-4-5-20251101',  5.0, 0.1,   1.3)
  ) v(id, input_price, cache_read, token_factor)
  WHERE v.id = p_model;
$function$;
REVOKE ALL ON FUNCTION public.savings_model_price(text) FROM PUBLIC, anon, authenticated;

CREATE FUNCTION public.finops_savings(p_org_id text, p_from date, p_to date)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_rep      jsonb;
  v_cur      text;
  v_usage    numeric;
  v_items    jsonb;
  v_findings jsonb;
  v_unowned  jsonb;
  v_base     numeric;
  v_no_tokens numeric;
BEGIN
  -- The report checks membership and the period, and is where unowned spend is
  -- defined: both pages show the same figure.
  v_rep := public.finops_report(p_org_id, p_from, p_to);
  v_cur := v_rep ->> 'currency';
  v_usage := (v_rep #>> '{summary,reported_usage}')::numeric;

  WITH cost AS MATERIALIZED (
    SELECT f.cost_date AS d, f.provider_account_id AS acc, f.scope_id, f.principal_id, f.provider_model_id AS model,
           coalesce(f.scope_id::text, '') AS s, coalesce(f.principal_id::text, '') AS p, sum(f.amount) AS amount
    FROM public.cost_fact f
    WHERE f.org_id = p_org_id AND f.superseded_by IS NULL AND f.is_usage AND f.currency = v_cur
      AND f.cost_date BETWEEN p_from AND p_to AND f.provider = 'anthropic'
      AND f.product = 'messages_api' AND f.service_tier = 'standard' AND f.cost_type = 'tokens'
    GROUP BY 1, 2, 3, 4, 5
  ),
  tok AS MATERIALIZED (
    SELECT u.usage_date AS d, u.provider_account_id AS acc, u.provider_model_id AS model,
           coalesce(u.scope_id::text, '') AS s, coalesce(u.principal_id::text, '') AS p,
           sum(coalesce(u.input_tokens, 0)) AS tin, sum(coalesce(u.output_tokens, 0)) AS tout, sum(coalesce(u.cache_read_tokens, 0)) AS cr,
           -- An unsplit cache write counts at the dearer rate, which keeps the savings lower.
           sum(coalesce(u.cache_write_5m_tokens, 0)) AS w5,
           sum(coalesce(u.cache_write_1h_tokens, 0)
               + CASE WHEN u.cache_write_5m_tokens IS NULL AND u.cache_write_1h_tokens IS NULL THEN coalesce(u.cache_write_tokens, 0) ELSE 0 END) AS w1,
           sum(u.requests) AS requests
    FROM public.usage_fact u
    WHERE u.org_id = p_org_id AND u.superseded_by IS NULL AND u.usage_date BETWEEN p_from AND p_to
      AND u.provider = 'anthropic' AND u.product = 'messages_api' AND u.service_tier = 'standard'
    GROUP BY 1, 2, 3, 4, 5
  ),
  cell AS (
    -- One key, workspace, model and day. weight: its tokens in base-input units.
    SELECT c.*, t.tin, t.tout, t.cr, t.w5, t.w1, t.requests, mp.input_price, coalesce(mp.token_factor, 1) AS tf, coalesce(mp.cache_read, 0.1) AS crm,
           t.tin + 5 * t.tout + coalesce(mp.cache_read, 0.1) * t.cr + 1.25 * t.w5 + 2 * t.w1 AS weight
    FROM cost c
    LEFT JOIN tok t ON t.d = c.d AND t.acc = c.acc AND t.model = c.model AND t.s = c.s AND t.p = c.p
    LEFT JOIN LATERAL public.savings_model_price(c.model) mp ON true
  ),
  grp AS (
    SELECT x.scope_id, x.principal_id, x.model, sum(x.amount) AS spend,
           sum(x.amount) FILTER (WHERE x.weight > 0) AS spend_tok,
           sum(x.tin) AS tin, sum(x.tout) AS tout, sum(x.cr) AS cr, sum(x.w5 + x.w1) AS cw, sum(x.requests) AS requests,
           -- Cost of the uncached input, less what reading it from the cache would cost.
           sum(x.amount * x.tin * (1 - x.crm) / x.weight) FILTER (WHERE x.weight > 0) AS cache_saving,
           -- The same tokens at Sonnet 5.6's prices.
           sum(x.amount - x.amount * 2 * x.tf * (x.tin + 5 * x.tout + 0.05 * x.cr + 1.25 * x.w5 + 2 * x.w1) / (x.input_price * x.weight))
             FILTER (WHERE x.weight > 0) AS model_saving
    FROM cell x GROUP BY 1, 2, 3
  ),
  found AS (
    SELECT 'batch' AS rule, g.*, g.spend AS on_spend, g.spend * 0.5 AS saving FROM grp g
    UNION ALL
    -- 4,096 tokens is the longest minimum prompt any current model needs to cache.
    SELECT 'cache', g.*, g.spend_tok, g.cache_saving FROM grp g
    WHERE g.requests > 0 AND g.tin / g.requests >= 4096 AND g.cr < 0.2 * (g.tin + g.cr + g.cw)
    UNION ALL
    SELECT 'model', g.*, g.spend_tok, g.model_saving FROM grp g
    WHERE g.requests >= 1000 AND g.tout / g.requests <= 500 AND (g.tin + g.cr + g.cw) / g.requests <= 4096
  ),
  item AS (
    SELECT f.rule, round(f.on_spend, 2) AS spend, round(f.saving, 2) AS saving,
           jsonb_build_object('principal_id', f.principal_id, 'scope_id', f.scope_id,
             'label', CASE WHEN f.principal_id IS NULL THEN 'No key reported' ELSE public.finops_key_label(p_org_id, f.principal_id) END,
             'workspace', public.finops_scope_label(p_org_id, f.scope_id), 'model', f.model,
             'owners', (SELECT coalesce(jsonb_agg(DISTINCT o.name), '[]'::jsonb) FROM (
                -- Who can act now: the live bindings the report uses, not the period's.
                SELECT coalesce(a.name, pe.display_name, pe.email) AS name
                FROM jsonb_array_elements(CASE WHEN f.principal_id IS NULL THEN public.binding_live_summary(p_org_id, 'scope', f.scope_id)
                       ELSE public.binding_live_summary(p_org_id, 'principal', f.principal_id) || public.binding_live_covering(p_org_id, f.principal_id) END) b
                LEFT JOIN public.application a ON b ->> 'target_type' = 'application' AND a.org_id = p_org_id AND a.id = (b ->> 'target_id')::uuid
                LEFT JOIN public.person pe ON b ->> 'target_type' = 'person' AND pe.org_id = p_org_id AND pe.id = (b ->> 'target_id')::uuid) o
                WHERE o.name IS NOT NULL),
             'spend', round(f.on_spend, 2), 'max_saving', round(f.saving, 2), 'requests', f.requests,
             'input_per_request', round(f.tin / nullif(f.requests, 0)), 'output_per_request', round(f.tout / nullif(f.requests, 0)),
             'cache_read_share', round(f.cr / nullif(f.tin + f.cr + f.cw, 0), 4)) AS j
    FROM found f
    -- Below 1% of usage spend a finding is noise.
    WHERE f.saving > 0 AND f.saving >= 0.01 * v_usage
  )
  SELECT (SELECT coalesce(jsonb_agg(r.j ORDER BY r.saving DESC, r.rule), '[]'::jsonb)
          FROM (SELECT i.rule, sum(i.saving) AS saving,
                       jsonb_build_object('rule', i.rule, 'spend', sum(i.spend), 'max_saving', sum(i.saving),
                                          'items', jsonb_agg(i.j ORDER BY i.saving DESC, i.j ->> 'label')) AS j
                FROM item i GROUP BY i.rule) r),
         (SELECT coalesce(sum(g.spend), 0) FROM grp g),
         (SELECT coalesce(sum(x.amount), 0) FROM cell x WHERE x.weight IS NULL OR x.weight <= 0)
  INTO v_findings, v_base, v_no_tokens;

  -- Spend nobody owns: no live binding on the key or its workspace.
  SELECT jsonb_agg(e || jsonb_build_object('spend', e -> 'amount') ORDER BY (e ->> 'amount')::numeric DESC)
  INTO v_unowned
  FROM (SELECT e FROM jsonb_array_elements(v_rep #> '{coverage,unattributed_keys}') e
        UNION ALL
        SELECT e FROM jsonb_array_elements(v_rep #> '{coverage,unattributed_workspaces}') e) u(e)
  WHERE e ->> 'bound_from' IS NULL;
  IF v_unowned IS NOT NULL THEN
    v_findings := v_findings || jsonb_build_array(jsonb_build_object('rule', 'unowned', 'max_saving', NULL,
      'spend', (SELECT sum((e ->> 'amount')::numeric) FROM jsonb_array_elements(v_unowned) e), 'items', v_unowned));
  END IF;

  RETURN jsonb_build_object('version', 'savings-v1', 'period', v_rep -> 'period', 'currency', v_cur,
    'reported_usage', v_usage, 'assessed', v_base, 'without_tokens', v_no_tokens, 'prices_read_on', '2026-12-26',
    'findings', v_findings);
END;
$function$;
REVOKE ALL ON FUNCTION public.finops_savings(text, date, date) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.finops_savings(text, date, date) TO authenticated, service_role;
