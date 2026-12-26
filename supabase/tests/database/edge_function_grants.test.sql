-- The edge functions call these tables as service_role. A missing grant shows
-- up only at runtime, so check each one here.
BEGIN;
SELECT plan(11);

SELECT ok(has_table_privilege('service_role', 'public.' || t, p), format('service_role can %s %s', p, t))
FROM (VALUES
  ('api_keys', 'SELECT'), ('policies', 'SELECT'), ('requests', 'INSERT'),
  ('users', 'SELECT'), ('users', 'INSERT'), ('users', 'UPDATE'),
  ('org_members', 'SELECT'), ('org_members', 'INSERT'), ('org_members', 'DELETE'),
  ('connector', 'SELECT'), ('compliance_activity', 'SELECT')
) AS need(t, p);

SELECT * FROM finish();
ROLLBACK;
