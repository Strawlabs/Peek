-- A successful pull is the whole truth for the days it covers: rows it no
-- longer returns are brought to zero, so usage that Anthropic later moves to
-- a product (or removes) is never counted twice.
BEGIN;
CREATE EXTENSION IF NOT EXISTS pgtap WITH SCHEMA extensions;
SELECT plan(26);

INSERT INTO auth.users (id, email, raw_user_meta_data) VALUES ('c7c7c7c7-0000-0000-0000-000000000001', 'owner@rw.test', '{}');
INSERT INTO public.organizations (id, name) VALUES ('org_rw', 'Replace Org');
INSERT INTO public.org_members (org_id, user_id, role) VALUES ('org_rw', 'c7c7c7c7-0000-0000-0000-000000000001', 'owner');

CREATE SCHEMA rw;
GRANT USAGE ON SCHEMA rw TO authenticated;
-- One day of Enterprise usage: rows = [[day, product, tokens, dollars], ...].
CREATE FUNCTION rw.batch(sha text, rows jsonb, runs jsonb) RETURNS jsonb LANGUAGE sql AS $$
  SELECT jsonb_build_object('family', 'claude_enterprise', 'runs', runs,
    'manifest', jsonb_build_object('sha256', repeat(sha, 64), 'period_start', '2026-12-01', 'period_end', '2026-12-03'),
    'usage', coalesce(jsonb_agg(jsonb_build_object('usage_date', r ->> 0, 'tool', 'claude_app', 'product', r -> 1, 'model', 'claude-rw',
        'service_tier', 'standard', 'input_tokens', r -> 2, 'output_tokens', 0, 'consumed_quantity', r ->> 2, 'consumed_unit', 'tokens',
        'mapping_version', 3, 'attrs', '{}'::jsonb, 'dedupe_key', concat_ws('|', r ->> 0, coalesce(r ->> 1, '')))), '[]'),
    'costs', coalesce(jsonb_agg(jsonb_build_object('usage_date', r ->> 0, 'model', 'claude-rw', 'product', r -> 1, 'service_tier', 'standard',
        'cost_type', 'tokens', 'amount', r ->> 3, 'list_amount', r ->> 3, 'currency', 'USD', 'mapping_version', 3,
        'dedupe_key', concat_ws('|', r ->> 0, coalesce(r ->> 1, ''), 'tokens'))), '[]'),
    'attribution', coalesce(jsonb_agg(jsonb_build_object('usage_date', r ->> 0, 'tool', 'claude_app', 'product', r -> 1, 'model', 'claude-rw',
        'input_tokens', r -> 2, 'output_tokens', 0, 'reported_cost', r ->> 3, 'reported_currency', 'USD', 'mapping_version', 3,
        'attrs', '{}'::jsonb, 'dedupe_key', concat_ws('|', 'a', r ->> 0, coalesce(r ->> 1, '')))), '[]'))
  FROM jsonb_array_elements(rows) r;
$$;
CREATE FUNCTION rw.runs(status text DEFAULT 'ok', refreshed text DEFAULT '2026-12-05T08:00:00Z', w_from text DEFAULT '2026-12-01', w_to text DEFAULT '2026-12-03')
RETURNS jsonb LANGUAGE sql AS $$
  SELECT jsonb_agg(jsonb_build_object('adapter', a, 'status', status, 'window_start', w_from, 'window_end', w_to, 'data_refreshed_at', refreshed))
  FROM unnest(ARRAY['analytics_usage', 'analytics_cost', 'actor_usage', 'actor_cost']) a;
$$;
CREATE FUNCTION rw.go(sha text, rows jsonb, runs jsonb DEFAULT rw.runs()) RETURNS jsonb LANGUAGE sql AS $$
  SELECT public.connector_ingest('org_rw', current_setting('t.conn')::uuid, rw.batch(sha, rows, runs));
$$;
-- 'dollars/usage tokens/attribution tokens' currently counted.
CREATE FUNCTION rw.totals() RETURNS text LANGUAGE sql AS $$
  SELECT concat_ws('/', (SELECT sum(amount)::numeric(12,2) FROM public.cost_fact WHERE org_id = 'org_rw' AND superseded_by IS NULL),
    (SELECT sum(consumed_quantity)::int FROM public.consumption WHERE org_id = 'org_rw' AND superseded_by IS NULL),
    (SELECT sum(input_tokens) FROM public.actor_attribution WHERE org_id = 'org_rw' AND superseded_by IS NULL));
$$;
GRANT EXECUTE ON ALL FUNCTIONS IN SCHEMA rw TO authenticated;

SET LOCAL ROLE authenticated;
SELECT set_config('request.jwt.claims', '{"sub":"c7c7c7c7-0000-0000-0000-000000000001","role":"authenticated"}', true);
SELECT set_config('t.conn', public.connector_register('org_rw', 'anthropic', 'claude_enterprise', 'E', 'api_key', 'sk-ant-x', repeat('c', 64), NULL, '[]')::text, true);

-- 1. The documented case: usage first reported with no product, then assigned to one.
SELECT rw.go('1', '[["2026-12-01",null,1500,100],["2026-12-02","chat",10,5]]');
SELECT is(rw.totals(), '105.00/1510/1510', 'first pull: usage with no product yet');
SELECT is(rw.go('2', '[["2026-12-01","chat",1500,100],["2026-12-02","chat",10,5]]') ->> 'no_longer_reported', '3',
  'the re-pull says one usage, one cost and one attribution row are no longer reported');
SELECT is(rw.totals(), '105.00/1510/1510', 'usage moved to a product is counted once');
SELECT is((SELECT string_agg(revision || ':' || amount::numeric(12,2) || ':' || (superseded_by IS NULL), ',' ORDER BY revision)
           FROM public.cost_fact WHERE org_id = 'org_rw' AND dedupe_key = '2026-12-01||tokens'),
  '1:100.00:false,2:0.00:true', 'the old figure is kept as history, superseded by a zero revision');
SELECT is((SELECT attrs ->> 'not_in_latest_pull' FROM public.cost_fact WHERE org_id = 'org_rw' AND dedupe_key = '2026-12-01||tokens' AND superseded_by IS NULL),
  'true', 'the zero revision says why it is zero');
SELECT is((SELECT cell_key IS NOT NULL FROM public.cost_fact WHERE org_id = 'org_rw' AND dedupe_key = '2026-12-01||tokens' AND superseded_by IS NULL),
  true, 'the zero revision keeps its cell, so allocation takes the cell to zero');
SELECT is((SELECT count(*) FROM public.attrs_unregistered WHERE org_id = 'org_rw'), 0::bigint, 'the marker is a registered attribute');

-- 2. Pulling again changes nothing more.
SELECT is(rw.go('2', '[["2026-12-01","chat",1500,100],["2026-12-02","chat",10,5]]') ->> 'status', 'unchanged', 'the same pull again is unchanged');
SELECT is(rw.go('3', '[["2026-12-01","chat",1500,100],["2026-12-02","chat",11,5]]') ->> 'no_longer_reported', NULL,
  'a row already at zero is not retired again');
SELECT is((SELECT max(revision) FROM public.cost_fact WHERE org_id = 'org_rw' AND dedupe_key = '2026-12-01||tokens'), 2, '... and gets no new revision');

-- 3. Figures that go back to an earlier export are followed.
SELECT is(rw.go('1', '[["2026-12-01",null,1500,100],["2026-12-02","chat",10,5]]') ->> 'status', 'loaded', 'an earlier export coming back is loaded, not skipped');
SELECT is(rw.totals(), '105.00/1510/1510', '... and still counted once');
SELECT is((SELECT product IS NULL AND NOT attrs ? 'not_in_latest_pull' AND amount = 100 FROM public.cost_fact
           WHERE org_id = 'org_rw' AND dedupe_key = '2026-12-01||tokens' AND superseded_by IS NULL), true, 'the row is live again, without the marker');

-- 4. Only days a successful pull covers are replaced.
SELECT rw.go('4', '[]', rw.runs('failed'));
SELECT is(rw.totals(), '105.00/1510/1510', 'a failed pull retires nothing');
SELECT rw.go('5', '[]', rw.runs('ok', NULL));
SELECT is(rw.totals(), '105.00/1510/1510', 'no export for the range (data_refreshed_at null) retires nothing');
SELECT rw.go('6', '[]', rw.runs('ok', '2026-11-30T20:00:00Z'));
SELECT is(rw.totals(), '105.00/1510/1510', 'days after data_refreshed_at are left alone');
SELECT rw.go('7', '[]', '[]');
SELECT is(rw.totals(), '105.00/1510/1510', 'a batch that names no pull retires nothing');
SELECT rw.go('8', '[]', rw.runs('ok', '2026-12-05T08:00:00Z', '2026-12-03', '2026-12-03'));
SELECT is(rw.totals(), '105.00/1510/1510', 'days outside the window are left alone');

-- 5. Each pull answers only for its own rows.
SELECT rw.go('9', '[]', (SELECT jsonb_agg(CASE WHEN r ->> 'adapter' IN ('analytics_cost', 'actor_cost') THEN r || '{"status":"failed"}' ELSE r END)
                         FROM jsonb_array_elements(rw.runs('ok', '2026-12-05T08:00:00Z', '2026-12-02', '2026-12-02')) r));
SELECT is(rw.totals(), '105.00/1500/1510', 'usage is replaced, cost and attribution (whose pulls failed) are kept');

-- 6. A day that comes back empty goes to zero.
SELECT is(rw.go('a', '[["2026-12-01",null,1500,100]]') ->> 'no_longer_reported', '2', 'an emptied day is retired too');
SELECT is(rw.totals(), '100.00/1500/1500', '... with nothing left to point to');

-- 7. Another account of the same organization is untouched.
RESET ROLE;
SELECT set_config('t.other', (SELECT count(*)::text FROM public.cost_fact WHERE org_id = 'org_rw'), true);
SET LOCAL ROLE authenticated;
SELECT set_config('t.conn1', current_setting('t.conn'), true);
SELECT set_config('t.conn', public.connector_register('org_rw', 'anthropic', 'anthropic_console', 'E2', 'api_key', 'sk-ant-y', repeat('e', 64), NULL, '[]')::text, true);
SELECT isnt((SELECT provider_account_id FROM public.connector WHERE id = current_setting('t.conn')::uuid),
            (SELECT provider_account_id FROM public.connector WHERE id = current_setting('t.conn1')::uuid), 'a second provider account');
SELECT rw.go('b', '[["2026-12-01","cowork",7,1]]');
SELECT is(rw.totals(), '101.00/1507/1507', 'a pull of one account leaves the other account''s rows alone');

-- 8. History stays append-only and complete.
RESET ROLE;
SELECT is((SELECT count(*) FROM public.cost_fact o WHERE org_id = 'org_rw' AND superseded_by IS NOT NULL
           AND NOT EXISTS (SELECT 1 FROM public.cost_fact n WHERE n.org_id = o.org_id AND n.id = o.superseded_by AND n.dedupe_key = o.dedupe_key AND n.revision = o.revision + 1)),
  0::bigint, 'every superseded cost row points to its own next revision');
SELECT is((SELECT count(*) FROM public.consumption o WHERE org_id = 'org_rw' AND superseded_by IS NOT NULL
           AND NOT EXISTS (SELECT 1 FROM public.consumption n WHERE n.org_id = o.org_id AND n.id = o.superseded_by AND n.dedupe_key = o.dedupe_key AND n.revision = o.revision + 1)),
  0::bigint, 'every superseded usage row points to its own next revision');
SELECT is(public.verify_audit_chain('org_rw'), NULL::bigint, 'the audit chain verifies');

SELECT * FROM finish();
ROLLBACK;
