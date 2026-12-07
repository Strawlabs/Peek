#!/usr/bin/env bash
# Runs the ingestion worker locally, continuously, against local Supabase
# (the same image as production, built for this machine). pg_cron in the
# local database plans refreshes every 5 minutes; this worker runs them.
#
#   scripts/dev-worker.sh up          start (or rebuild and restart); Anthropic calls go to the local mock
#   scripts/dev-worker.sh up --real   same, but call the real Anthropic API (a real key stored via Keep connected)
#   scripts/dev-worker.sh logs        follow the worker's log
#   scripts/dev-worker.sh status      container state and the queue
#   scripts/dev-worker.sh down        stop and remove
#   scripts/dev-worker.sh test-db [files]  run the database tests with the worker paused
#
# The worker leases every ready task in the local database, including the
# ones the database tests queue for their own worker connection
# (ingestion_worker, allocation_engine_worker). While it runs, those tests
# fail now and then, whenever a poll lands inside one. Run them with
# test-db, which pauses the worker for the run and resumes it after, or
# stop it first (down).
#
# Needs: Docker, `supabase start`, and `node scripts/dev-kek.mjs` (writes
# services/ingestion-worker/.env.local with the local key-encryption key).
# The worker's local database password exists only in supabase/seed.sql.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
NAME="peek-ingestion-worker-dev"
IMAGE="peek-ingestion-worker:dev"
ENV_FILE="${ROOT}/services/ingestion-worker/.env.local"
EVIDENCE="${ROOT}/services/ingestion-worker/.evidence"
DB_URL="postgres://peek_ingest_worker:peek-local-worker@host.docker.internal:54322/postgres"
MOCK_BASE="http://host.docker.internal:54321/functions/v1/anthropic-mock"

db_container() { docker ps --format '{{.Names}}' | grep -m1 '^supabase_db_' || true; }

case "${1:-}" in
  up)
    [[ -f "$ENV_FILE" ]] || { echo "Missing ${ENV_FILE}: run node scripts/dev-kek.mjs first." >&2; exit 1; }
    [[ -n "$(db_container)" ]] || { echo "Local Supabase is not running: run supabase start first." >&2; exit 1; }
    anthropic=(-e "ANTHROPIC_API_BASE=${MOCK_BASE}")
    mode="the local Anthropic mock"
    if [[ "${2:-}" == "--real" ]]; then
      anthropic=()
      mode="the real Anthropic API"
    fi
    docker build -q -f "${ROOT}/services/ingestion-worker/Dockerfile" -t "$IMAGE" "$ROOT" >/dev/null
    docker rm -f "$NAME" >/dev/null 2>&1 || true
    mkdir -p "$EVIDENCE"
    # The image runs as uid 1993 (deno); let it write evidence into the git-ignored folder.
    chmod 777 "$EVIDENCE"
    docker run -d --name "$NAME" --restart unless-stopped \
      --env-file "$ENV_FILE" \
      -e "PEEK_WORKER_DATABASE_URL=${DB_URL}" \
      -e PEEK_EVIDENCE_DIR=/evidence -v "${EVIDENCE}:/evidence" \
      -e PEEK_WORKER_ID=local-dev \
      "${anthropic[@]}" \
      "$IMAGE" run --allow-net --allow-env --allow-read --allow-write=/evidence --allow-sys=hostname main.ts >/dev/null
    echo "Worker running (${NAME}), calling ${mode}. Evidence: ${EVIDENCE}"
    echo "Logs: scripts/dev-worker.sh logs"
    ;;
  logs)
    docker logs -f "$NAME"
    ;;
  status)
    docker ps -a --filter "name=^${NAME}$" --format '{{.Names}}  {{.Status}}'
    db="$(db_container)"
    if [[ -n "$db" ]]; then
      docker exec -i "$db" psql -U postgres -Atq -F ' | ' -c \
        "SELECT o.name, c.name, c.schedule_state, coalesce(c.schedule_paused_reason, '-'), to_char(c.next_run_at, 'YYYY-MM-DD HH24:MI \"UTC\"'),
                (SELECT count(*) FROM public.ingest_task t WHERE t.connector_id = c.id AND t.status = 'queued') || ' queued',
                (SELECT count(*) FROM public.ingest_task t WHERE t.connector_id = c.id AND t.status = 'leased') || ' running'
         FROM public.connector c JOIN public.organizations o ON o.id = c.org_id
         WHERE c.credential_status = 'stored' ORDER BY 1, 2"
    fi
    ;;
  down)
    docker rm -f "$NAME" >/dev/null 2>&1 && echo "Worker stopped." || echo "Worker was not running."
    ;;
  test-db)
    shift
    if [[ "$(docker inspect -f '{{.State.Running}} {{.State.Paused}}' "$NAME" 2>/dev/null)" == "true false" ]]; then
      docker pause "$NAME" >/dev/null
      trap 'docker unpause "$NAME" >/dev/null && echo "Worker resumed."' EXIT
      echo "Worker paused for the database tests."
    fi
    (cd "$ROOT" && supabase test db "$@")
    ;;
  *)
    sed -n '2,22p' "$0" | sed 's/^# \{0,1\}//'
    exit 1
    ;;
esac
