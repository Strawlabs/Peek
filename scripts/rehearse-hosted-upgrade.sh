#!/usr/bin/env bash
# Rehearses the upgrade of the hosted database on a throwaway local one.
#
# Rebuilds the hosted structure from this repository's history: the June 26
# schema that was run by hand, then the deployments of August 5, 11 and 15,
# which must stop with the same errors Supabase reported on GitHub. Then it
# adds sample rows, applies this branch's migrations with `supabase db push`,
# compares every legacy row before and after, and runs the database tests on
# the result. Takes about a minute.
#
#   scripts/rehearse-hosted-upgrade.sh          run, then remove the database
#   scripts/rehearse-hosted-upgrade.sh --keep   leave it running on port 55322
#
# This is a reconstruction. The hosted project may have been changed by hand
# since; compare its real structure first (docs/runbooks/hosted-upgrade.md).
# Never connects to a hosted project. Needs Docker, the Supabase CLI and full
# git history. The database is separate from the development one.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
PROJECT="PeekHostedCopy"
DB_CONTAINER="supabase_db_${PROJECT}"
DB_URL="postgresql://postgres:postgres@127.0.0.1:55322/postgres?sslmode=disable"
WORK="$(mktemp -d)"
MIG="${WORK}/supabase/migrations"
mkdir -p "$MIG"

cleanup() {
  if [[ "${KEEP:-}" != 1 ]]; then supabase --workdir "$WORK" stop --no-backup >/dev/null 2>&1 || true; fi
  rm -rf "$WORK"
}
[[ "${1:-}" == "--keep" ]] && KEEP=1
if docker ps -a --format '{{.Names}}' | grep -qx "$DB_CONTAINER"; then
  echo "${DB_CONTAINER} already exists: remove it first." >&2; rm -rf "$WORK"; exit 1
fi
trap cleanup EXIT

python3 - "$WORK/supabase/config.toml" "$PROJECT" <<'PY'
import re, sys
s = open('supabase/config.toml').read()
s = re.sub(r'^project_id\s*=.*$', f'project_id = "{sys.argv[2]}"', s, flags=re.M)
s = re.sub(r'\b543(\d\d)\b', r'553\1', s)
s = re.sub(r'(\[db\.seed\][^\[]*?enabled\s*=\s*)true', r'\1false', s, flags=re.S)
open(sys.argv[1], 'w').write(s)
PY

sql() { docker exec -i "$DB_CONTAINER" psql -U postgres -v ON_ERROR_STOP=1 -qAt "$@"; }
push() { supabase --workdir "$WORK" db push --db-url "$DB_URL" --yes 2>&1; }
fail() { echo "FAIL: $*" >&2; exit 1; }

supabase --workdir "$WORK" db start >/dev/null 2>&1 || fail "the local database did not start"

echo "1. Rebuild the hosted structure"
git show "502e6f2:supabase_schema.sql" | sql >/dev/null
replay() { # date commit expected-error
  find "$MIG" -name '*.sql' -delete
  local f out
  for f in $(git ls-tree -r --name-only "$2" supabase/migrations); do git show "$2:$f" > "$MIG/$(basename "$f")"; done
  out="$(push)" && fail "$1: expected this deployment to stop"
  grep -qF "$3" <<<"$out" || fail "$1: stopped with a different error: $out"
  echo "   $1: stops as it did on the hosted project ($3)"
}
replay "Aug 5 " 971a0bf 'organizations_owner_id_fkey'
replay "Aug 11" 6dccd7c 'relation \"public.api_keys\" does not exist'
replay "Aug 15" 173b7a1 'operator does not exist: uuid = text'

echo "2. Add sample rows and record every legacy row"
sql < scripts/fixtures/hosted-legacy-rows.sql
# Each legacy table's rows as JSON, limited to the columns it has now, so
# columns added later do not count as a difference. Ids compare as text.
sql -c "CREATE SCHEMA rehearsal" -c "
  CREATE TABLE rehearsal.cols AS
  SELECT table_name::text AS t, column_name::text AS c FROM information_schema.columns WHERE table_schema = 'public'" -c "
  CREATE FUNCTION rehearsal.snapshot() RETURNS TABLE (t text, row_data text) LANGUAGE plpgsql AS \$f\$
  DECLARE x text;
  BEGIN
    FOR x IN SELECT DISTINCT c.t FROM rehearsal.cols c LOOP
      RETURN QUERY EXECUTE format('SELECT %L::text, (SELECT jsonb_object_agg(e.key, e.value ORDER BY e.key)
        FROM jsonb_each_text(to_jsonb(s)) e WHERE e.key IN (SELECT c FROM rehearsal.cols WHERE t = %L))::text FROM public.%I s', x, x, x);
    END LOOP;
  END \$f\$" -c "CREATE TABLE rehearsal.before AS SELECT * FROM rehearsal.snapshot()"
echo "   $(sql -c "SELECT count(*) || ' rows in ' || count(DISTINCT t) || ' tables' FROM rehearsal.before")"

echo "3. Upgrade"
find "$MIG" -name '*.sql' -delete
cp supabase/migrations/*.sql "$MIG/"
if [[ -n "${WITHOUT_FIX:-}" ]]; then rm "$MIG/20260729000000_hosted_legacy_ids.sql"; fi
out="$(push)" || fail "$(tail -c 900 <<<"$out")"
echo "   $(sql -c "SELECT count(*) FROM supabase_migrations.schema_migrations") migrations recorded"

echo "4. Compare"
sql -c "CREATE TABLE rehearsal.after AS SELECT * FROM rehearsal.snapshot()"
sql -F '  ' -c "
  SELECT '   ' || rpad(t, 16), count(*) FILTER (WHERE side = 'b') || ' before', count(*) FILTER (WHERE side = 'a') || ' after'
  FROM (SELECT t, 'b' AS side FROM rehearsal.before UNION ALL SELECT t, 'a' FROM rehearsal.after) x GROUP BY t ORDER BY t"
echo "   Rows that differ (- before, + after):"
sql -c "
  (SELECT '   - ' || t || ' ' || left(row_data, 160) FROM (SELECT * FROM rehearsal.before EXCEPT ALL SELECT * FROM rehearsal.after) d)
  UNION ALL
  (SELECT '   + ' || t || ' ' || left(row_data, 160) FROM (SELECT * FROM rehearsal.after EXCEPT ALL SELECT * FROM rehearsal.before) d)"
lost="$(sql -c "SELECT count(*) FROM (SELECT * FROM rehearsal.before WHERE t <> 'api_keys' EXCEPT ALL SELECT * FROM rehearsal.after) d")"
[[ "$lost" == 0 ]] || fail "$lost legacy rows were lost or changed"
echo "   Memberships created (check these against people you know):"
sql -F ' | ' -c "SELECT '   ' || o.name, a.email, m.role FROM public.org_members m JOIN public.organizations o ON o.id = m.org_id JOIN auth.users a ON a.id = m.user_id ORDER BY 1, 2"
echo "   Organizations nobody can open:"
sql -c "SELECT '   ' || name || ' (' || id || ')' FROM public.organizations o WHERE NOT EXISTS (SELECT 1 FROM public.org_members m WHERE m.org_id = o.id)"
echo "   Visitor access left: $(sql -c "SELECT count(*) FROM information_schema.role_table_grants WHERE grantee = 'anon' AND table_schema = 'public'") table grants"
sql -c "DROP SCHEMA rehearsal CASCADE" 2>/dev/null
echo "   Every legacy row survived"

echo "5. Database tests on the upgraded copy"
# The worker tests sign in with the local password that seed.sql sets.
grep '^ALTER ROLE peek_ingest_worker' supabase/seed.sql | sql
if ! supabase test db --db-url "$DB_URL" > "$WORK/tests.log" 2>&1 </dev/null; then
  grep -E 'Failed test|ERROR|Parse errors|^Files=' "$WORK/tests.log" >&2 || tail -20 "$WORK/tests.log" >&2
  fail "database tests failed on the upgraded copy"
fi
echo "   $(grep -E '^Files=' "$WORK/tests.log" | cut -d, -f1-2)"
echo "PASS"
