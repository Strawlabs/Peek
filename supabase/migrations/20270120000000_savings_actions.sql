-- Act and prove: a customer marks a savings finding as done, and Peek shows
-- whether the key got cheaper. Spec: docs/architecture/savings-findings.md.
--
-- The measure is cost per request on that key and workspace, Messages API and
-- batches together, in the 30 days before the change and up to 90 days after.
-- Total cost would also fall when the customer simply uses less.

CREATE TABLE public.savings_action (
  org_id       text        NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
  id           uuid        NOT NULL DEFAULT gen_random_uuid(),
  rule         text        NOT NULL CHECK (rule IN ('batch', 'cache', 'model')),
  principal_id uuid,
  scope_id     uuid,
  model        text        NOT NULL,
  acted_on     date        NOT NULL,
  -- Changes to one key share one comparison, which starts at the first of
  -- them, so a saving is never counted twice.
  started_on   date        NOT NULL CHECK (started_on <= acted_on),
  currency     char(3)     NOT NULL,
  finding      jsonb       NOT NULL,   -- the finding as it was shown, frozen
  created_by   uuid        NOT NULL,
  created_at   timestamptz NOT NULL DEFAULT now(),
  undone_at    timestamptz,
  PRIMARY KEY (org_id, id),
  FOREIGN KEY (org_id, principal_id) REFERENCES public.principal (org_id, id),
  FOREIGN KEY (org_id, scope_id) REFERENCES public.provider_scope (org_id, id)
);
CREATE UNIQUE INDEX savings_action_open ON public.savings_action (org_id, rule, principal_id, scope_id, model, started_on)
  NULLS NOT DISTINCT WHERE undone_at IS NULL;
ALTER TABLE public.savings_action ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.savings_action FROM PUBLIC, anon, authenticated;

CREATE FUNCTION public.savings_action_record(p_org_id text, p_from date, p_to date, p_rule text, p_principal_id uuid, p_scope_id uuid, p_model text, p_acted_on date)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_today date := (now() AT TIME ZONE 'UTC')::date;
  v_rep   jsonb;
  v_item  jsonb;
  v_start date;
  v_id    uuid;
BEGIN
  IF NOT public.has_org_role(p_org_id, ARRAY['owner', 'admin']) THEN
    RAISE EXCEPTION 'only an owner or admin can record a change' USING ERRCODE = '42501';
  END IF;
  IF p_acted_on IS NULL OR p_acted_on > v_today OR p_acted_on < v_today - 90 THEN
    RAISE EXCEPTION 'the change must be dated within the last 90 days' USING ERRCODE = '22023';
  END IF;
  v_rep := public.finops_savings(p_org_id, p_from, p_to);
  SELECT i INTO v_item
  FROM jsonb_array_elements(v_rep -> 'findings') f, jsonb_array_elements(f -> 'items') i
  WHERE f ->> 'rule' = p_rule AND p_rule <> 'unowned' AND i ->> 'model' = p_model
    AND (i ->> 'principal_id')::uuid IS NOT DISTINCT FROM p_principal_id AND (i ->> 'scope_id')::uuid IS NOT DISTINCT FROM p_scope_id;
  IF v_item IS NULL THEN
    RAISE EXCEPTION 'this finding is no longer listed for the period' USING ERRCODE = '22023';
  END IF;

  -- One writer per organization, so two changes can't open two comparisons.
  PERFORM 1 FROM public.organizations WHERE id = p_org_id FOR UPDATE;
  SELECT max(a.started_on) INTO v_start FROM public.savings_action a
  WHERE a.org_id = p_org_id AND a.undone_at IS NULL AND a.started_on + 90 >= p_acted_on
    AND a.principal_id IS NOT DISTINCT FROM p_principal_id AND a.scope_id IS NOT DISTINCT FROM p_scope_id;
  IF v_start > p_acted_on THEN
    RAISE EXCEPTION 'a later change is already recorded for this key; undo it first' USING ERRCODE = '22023';
  END IF;

  BEGIN
    INSERT INTO public.savings_action (org_id, rule, principal_id, scope_id, model, acted_on, started_on, currency, finding, created_by)
    VALUES (p_org_id, p_rule, p_principal_id, p_scope_id, p_model, p_acted_on, coalesce(v_start, p_acted_on), v_rep ->> 'currency',
            v_item || jsonb_build_object('period_from', p_from, 'period_to', p_to), auth.uid())
    RETURNING id INTO v_id;
  EXCEPTION WHEN unique_violation THEN
    RAISE EXCEPTION 'this change is already recorded' USING ERRCODE = '23505';
  END;
  PERFORM public.append_audit_event(p_org_id, 'savings_action.recorded', 'savings_action', v_id::text,
    jsonb_build_object('rule', p_rule, 'model', p_model, 'acted_on', p_acted_on));
  RETURN v_id;
END;
$function$;

CREATE FUNCTION public.savings_action_undo(p_org_id text, p_action_id uuid)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v public.savings_action;
BEGIN
  IF NOT public.has_org_role(p_org_id, ARRAY['owner', 'admin']) THEN
    RAISE EXCEPTION 'only an owner or admin can undo a change' USING ERRCODE = '42501';
  END IF;
  PERFORM 1 FROM public.organizations WHERE id = p_org_id FOR UPDATE;
  UPDATE public.savings_action SET undone_at = now()
  WHERE org_id = p_org_id AND id = p_action_id AND undone_at IS NULL RETURNING * INTO v;
  IF v.id IS NULL THEN RAISE EXCEPTION 'change not found' USING ERRCODE = '22023'; END IF;
  -- The comparison now starts at the first change that is left.
  UPDATE public.savings_action a SET started_on = m.first
  FROM (SELECT min(x.acted_on) AS first FROM public.savings_action x
        WHERE x.org_id = p_org_id AND x.undone_at IS NULL AND x.started_on = v.started_on
          AND x.principal_id IS NOT DISTINCT FROM v.principal_id AND x.scope_id IS NOT DISTINCT FROM v.scope_id) m
  WHERE a.org_id = p_org_id AND a.undone_at IS NULL AND a.started_on = v.started_on AND m.first <> a.started_on
    AND a.principal_id IS NOT DISTINCT FROM v.principal_id AND a.scope_id IS NOT DISTINCT FROM v.scope_id;
  PERFORM public.append_audit_event(p_org_id, 'savings_action.undone', 'savings_action', p_action_id::text, '{}');
END;
$function$;

CREATE FUNCTION public.savings_results(p_org_id text)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v jsonb;
BEGIN
  IF NOT public.is_org_member(p_org_id) THEN
    RAISE EXCEPTION 'not a member of this organization' USING ERRCODE = '42501';
  END IF;
  WITH cmp AS (
    SELECT a.principal_id, a.scope_id, a.started_on, a.currency,
           jsonb_agg(jsonb_build_object('id', a.id, 'rule', a.rule, 'model', a.model, 'acted_on', a.acted_on, 'max_saving', a.finding -> 'max_saving')
                     ORDER BY a.acted_on, a.rule, a.model) AS actions
    FROM public.savings_action a WHERE a.org_id = p_org_id AND a.undone_at IS NULL
    GROUP BY 1, 2, 3, 4
  ),
  m AS (
    -- Days with both cost and requests; the day of the change is left out.
    SELECT c.*, w.*, CASE WHEN w.b_req > 0 THEN w.b_cost / w.b_req END AS b_unit, CASE WHEN w.a_req > 0 THEN w.a_cost / w.a_req END AS a_unit
    FROM cmp c CROSS JOIN LATERAL (
      SELECT count(*) FILTER (WHERE x.d < c.started_on) AS b_days, sum(x.cost) FILTER (WHERE x.d < c.started_on) AS b_cost,
             sum(x.req) FILTER (WHERE x.d < c.started_on) AS b_req,
             count(*) FILTER (WHERE x.d > c.started_on) AS a_days, sum(x.cost) FILTER (WHERE x.d > c.started_on) AS a_cost,
             sum(x.req) FILTER (WHERE x.d > c.started_on) AS a_req, max(x.d) FILTER (WHERE x.d > c.started_on) AS a_through
      FROM (SELECT f.d, f.cost, u.req FROM
              (SELECT cf.cost_date AS d, sum(cf.amount) AS cost FROM public.cost_fact cf
               WHERE cf.org_id = p_org_id AND cf.superseded_by IS NULL AND cf.is_usage AND cf.currency = c.currency AND cf.cost_type = 'tokens'
                 AND cf.provider = 'anthropic' AND cf.product IN ('messages_api', 'message_batches_api')
                 AND cf.principal_id IS NOT DISTINCT FROM c.principal_id AND cf.scope_id IS NOT DISTINCT FROM c.scope_id
                 AND cf.cost_date BETWEEN c.started_on - 30 AND c.started_on + 90 GROUP BY 1) f
              JOIN (SELECT uf.usage_date AS d, sum(uf.requests) AS req FROM public.usage_fact uf
               WHERE uf.org_id = p_org_id AND uf.superseded_by IS NULL
                 AND uf.provider = 'anthropic' AND uf.product IN ('messages_api', 'message_batches_api')
                 AND uf.principal_id IS NOT DISTINCT FROM c.principal_id AND uf.scope_id IS NOT DISTINCT FROM c.scope_id
                 AND uf.usage_date BETWEEN c.started_on - 30 AND c.started_on + 90 GROUP BY 1) u ON u.d = f.d
            WHERE u.req > 0) x) w
  )
  SELECT coalesce(jsonb_agg(jsonb_build_object(
           'label', CASE WHEN m.principal_id IS NULL THEN 'No key reported' ELSE public.finops_key_label(p_org_id, m.principal_id) END,
           'workspace', public.finops_scope_label(p_org_id, m.scope_id), 'principal_id', m.principal_id, 'scope_id', m.scope_id,
           'started_on', m.started_on, 'currency', m.currency, 'actions', m.actions,
           'before', jsonb_build_object('days', m.b_days, 'spend', coalesce(m.b_cost, 0), 'requests', coalesce(m.b_req, 0), 'per_request', m.b_unit),
           'after', jsonb_build_object('days', m.a_days, 'spend', coalesce(m.a_cost, 0), 'requests', coalesce(m.a_req, 0), 'per_request', m.a_unit, 'through', m.a_through),
           'status', s.status,
           'change', CASE WHEN s.status IN ('lower', 'same', 'higher') THEN round(m.a_unit / m.b_unit - 1, 4) END,
           'saved', CASE WHEN s.status IN ('lower', 'higher') THEN round((m.b_unit - m.a_unit) * m.a_req, 2) END)
           ORDER BY m.started_on DESC, m.principal_id, m.scope_id), '[]'::jsonb)
  INTO v
  FROM m CROSS JOIN LATERAL (SELECT CASE
      WHEN m.b_days < 7 OR coalesce(m.b_unit, 0) <= 0 THEN 'no_baseline'
      WHEN m.a_days < 7 THEN 'waiting'
      WHEN m.a_unit <= 0.95 * m.b_unit THEN 'lower'
      WHEN m.a_unit >= 1.05 * m.b_unit THEN 'higher'
      ELSE 'same' END AS status) s;
  RETURN v;
END;
$function$;

REVOKE ALL ON FUNCTION public.savings_action_record(text, date, date, text, uuid, uuid, text, date), public.savings_action_undo(text, uuid),
  public.savings_results(text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.savings_action_record(text, date, date, text, uuid, uuid, text, date), public.savings_action_undo(text, uuid),
  public.savings_results(text) TO authenticated;
