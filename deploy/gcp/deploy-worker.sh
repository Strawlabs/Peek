#!/usr/bin/env bash
# Builds the ingestion worker image and deploys it to Cloud Run (Phase 1 W2.5).
#
#   PROJECT=my-project REGION=europe-west2 deploy/gcp/deploy-worker.sh           # prints the plan
#   PROJECT=my-project REGION=europe-west2 APPLY=1 deploy/gcp/deploy-worker.sh   # does it
#
# Run from anywhere; builds from the repository root. Needs provision.sh first.
#
# Shape: a Cloud Run service with exactly one instance (manual scaling) and
# CPU always allocated, because the worker polls the queue rather than
# serving requests. Ingress is internal and unauthenticated calls are refused:
# the only HTTP endpoint is /healthz for Cloud Run's own probes. All egress
# goes through the VPC and Cloud NAT, so Anthropic sees one static IP.
set -euo pipefail

: "${PROJECT:?set PROJECT}"
: "${REGION:?set REGION}"
APPLY="${APPLY:-0}"
SERVICE="${SERVICE:-peek-ingestion-worker}"
KEYRING="${KEYRING:-peek}"
KEK="${KEK:-credential-kek}"
KEK_VERSION="${KEK_VERSION:-1}"
SA_NAME="${SA_NAME:-peek-ingest-worker}"
BUCKET="${BUCKET:-${PROJECT}-peek-evidence}"
NETWORK="${NETWORK:-peek-vpc}"
SUBNET="${SUBNET:-peek-run-egress}"
REPO="${REPO:-peek}"
DB_SECRET="${DB_SECRET:-peek-worker-database-url}"

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
TAG="${TAG:-$(git -C "$ROOT" rev-parse --short=12 HEAD)}"
IMAGE="${REGION}-docker.pkg.dev/${PROJECT}/${REPO}/ingestion-worker:${TAG}"
SA="${SA_NAME}@${PROJECT}.iam.gserviceaccount.com"
KEK_REF="gcpkms:projects/${PROJECT}/locations/${REGION}/keyRings/${KEYRING}/cryptoKeys/${KEK}/cryptoKeyVersions/${KEK_VERSION}"

run() {
  printf '+ %s\n' "$*"
  if [[ "$APPLY" == "1" ]]; then "$@"; fi
}

if [[ "$APPLY" == "1" && -n "$(git -C "$ROOT" status --porcelain -- services/ingestion-worker supabase/functions/_shared)" ]]; then
  echo "Uncommitted changes in the worker or shared code; commit first so the image tag means something." >&2
  exit 1
fi

run gcloud auth configure-docker "${REGION}-docker.pkg.dev" --quiet
run docker build --platform=linux/amd64 -f "${ROOT}/services/ingestion-worker/Dockerfile" -t "$IMAGE" "$ROOT"
run docker push "$IMAGE"

run gcloud run deploy "$SERVICE" --project="$PROJECT" --region="$REGION" --quiet \
  --image="$IMAGE" \
  --service-account="$SA" \
  --scaling=1 --no-cpu-throttling --cpu=1 --memory=512Mi \
  --ingress=internal --no-allow-unauthenticated \
  --network="$NETWORK" --subnet="$SUBNET" --vpc-egress=all-traffic \
  --set-secrets="PEEK_WORKER_DATABASE_URL=${DB_SECRET}:latest" \
  --set-env-vars="PEEK_KEK_REF=${KEK_REF},PEEK_EVIDENCE_BUCKET=${BUCKET}"
