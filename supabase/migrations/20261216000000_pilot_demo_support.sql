-- Migration: S3 pilot demo support
--
-- 1. pilot_conservation_check(): read-only pass/fail per conservation invariant
--    for a period and assignment run, so the UI never adds money in floats.
-- 2. ensure_pilot_files_bucket(): creates the private bucket and its policies.
--    Called here and again from seed.sql, because on a fresh local stack the
--    storage schema may only exist after migrations have run.

CREATE OR REPLACE FUNCTION public.pilot_conservation_check(
  p_org_id text, p_period_start date, p_period_end date, p_run_id uuid DEFAULT NULL)
RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_invoices jsonb;
  v_assign   jsonb;
  v_cover    jsonb;
BEGIN
  IF NOT public.is_org_member(p_org_id) THEN
    RAISE EXCEPTION 'not a member of this organization' USING ERRCODE = '42501';
  END IF;

  -- 1. Each invoice's charges sum to its total.
  SELECT jsonb_build_object(
           'invariant', 'invoice_charges_sum_to_total',
           'checked', count(*),
           'failures', coalesce(jsonb_agg(jsonb_build_object(
               'invoice_number', x.invoice_number, 'total', x.total, 'charges_sum', x.charges_sum))
             FILTER (WHERE x.charges_sum <> x.total), '[]'::jsonb))
    INTO v_invoices
  FROM (
    SELECT i.invoice_number, i.total,
           (SELECT coalesce(sum(c.billed_cost), 0) FROM public.charge c
            WHERE c.org_id = i.org_id AND c.invoice_id = i.id) AS charges_sum
    FROM public.invoice i
    WHERE i.org_id = p_org_id AND i.billing_period_start BETWEEN p_period_start AND p_period_end
  ) x;

  IF p_run_id IS NOT NULL THEN
    -- 2. Each charge's assignments in the run sum to the charge.
    -- 3. The run covers every charge in the period.
    WITH scope AS (
      SELECT c.id, c.effective_cost, c.description,
             (SELECT sum(a.assigned_cost) FROM public.cost_assignment a
              WHERE a.org_id = c.org_id AND a.charge_id = c.id AND a.run_id = p_run_id) AS assigned
      FROM public.charge c
      JOIN public.invoice i ON i.org_id = c.org_id AND i.id = c.invoice_id
      WHERE c.org_id = p_org_id AND i.billing_period_start BETWEEN p_period_start AND p_period_end
    )
    SELECT
      jsonb_build_object(
        'invariant', 'assignments_sum_to_charge',
        'checked', count(*) FILTER (WHERE assigned IS NOT NULL),
        'failures', coalesce(jsonb_agg(jsonb_build_object(
            'charge_id', id, 'description', description, 'effective_cost', effective_cost, 'assigned', assigned))
          FILTER (WHERE assigned IS NOT NULL AND assigned <> effective_cost), '[]'::jsonb)),
      jsonb_build_object(
        'invariant', 'run_covers_every_charge',
        'checked', count(*),
        'failures', coalesce(jsonb_agg(jsonb_build_object('charge_id', id, 'description', description))
          FILTER (WHERE assigned IS NULL), '[]'::jsonb))
      INTO v_assign, v_cover
    FROM scope;
  END IF;

  RETURN jsonb_build_object('run_id', p_run_id, 'checks',
    (SELECT jsonb_agg(c || jsonb_build_object('pass', jsonb_array_length(c -> 'failures') = 0))
     FROM unnest(ARRAY[v_invoices, v_assign, v_cover]) AS c WHERE c IS NOT NULL));
END;
$$;

CREATE OR REPLACE FUNCTION public.ensure_pilot_files_bucket()
RETURNS boolean
LANGUAGE plpgsql
SET search_path = ''
AS $$
BEGIN
  IF to_regclass('storage.buckets') IS NULL OR to_regclass('storage.objects') IS NULL THEN
    RETURN false;
  END IF;

  INSERT INTO storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
  VALUES ('pilot-files', 'pilot-files', false, 52428800,
          ARRAY['text/csv', 'text/plain', 'application/vnd.ms-excel',
                'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet',
                'application/octet-stream'])
  ON CONFLICT (id) DO UPDATE SET public = false;

  -- Files are evidence: members read, owners/admins upload, nobody overwrites or deletes.
  DROP POLICY IF EXISTS pilot_files_select ON storage.objects;
  DROP POLICY IF EXISTS pilot_files_insert ON storage.objects;
  CREATE POLICY pilot_files_select ON storage.objects FOR SELECT TO authenticated
    USING (bucket_id = 'pilot-files' AND public.is_org_member((storage.foldername(name))[1]));
  CREATE POLICY pilot_files_insert ON storage.objects FOR INSERT TO authenticated
    WITH CHECK (bucket_id = 'pilot-files'
                AND public.has_org_role((storage.foldername(name))[1], ARRAY['owner', 'admin']));
  RETURN true;
END;
$$;

SELECT public.ensure_pilot_files_bucket();

REVOKE ALL ON FUNCTION public.pilot_conservation_check(text, date, date, uuid) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.ensure_pilot_files_bucket()                      FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.pilot_conservation_check(text, date, date, uuid) TO authenticated;
