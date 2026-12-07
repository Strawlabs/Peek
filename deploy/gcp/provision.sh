#!/usr/bin/env bash
# One-time Google Cloud setup for the Peek ingestion worker (Phase 1 W2.5).
# Safe to re-run: each step checks before it creates.
#
#   PROJECT=my-project REGION=europe-west2 deploy/gcp/provision.sh           # prints the plan
#   PROJECT=my-project REGION=europe-west2 APPLY=1 deploy/gcp/provision.sh   # does it
#
# Creates, in one region:
#   * Cloud KMS key ring with
#       - credential-kek  RSA_DECRYPT_OAEP_3072_SHA256, HSM: wraps each stored provider key's data key
#       - evidence-cmek   AES-256, HSM, rotated every 90 days: encrypts the evidence bucket
#   * service account peek-ingest-worker, allowed only to decrypt with credential-kek,
#     create evidence objects, and read its database secret
#   * evidence bucket (uniform access, public access prevented, CMEK)
#   * VPC, a /26 subnet for Cloud Run Direct VPC egress, a reserved static IP and Cloud NAT using only that IP
#   * Artifact Registry repository for the worker image
#   * Secret Manager secret for the worker's database URL (value added separately, see README)
# and writes deploy/gcp/out/credential-kek.pub.pem (the public half, for the intake function).
set -euo pipefail

: "${PROJECT:?set PROJECT}"
: "${REGION:?set REGION (the Cloud region is still an open decision; choose one close to the Supabase project)}"
APPLY="${APPLY:-0}"
KEYRING="${KEYRING:-peek}"
KEK="${KEK:-credential-kek}"
CMEK="${CMEK:-evidence-cmek}"
SA_NAME="${SA_NAME:-peek-ingest-worker}"
BUCKET="${BUCKET:-${PROJECT}-peek-evidence}"
NETWORK="${NETWORK:-peek-vpc}"
SUBNET="${SUBNET:-peek-run-egress}"
SUBNET_RANGE="${SUBNET_RANGE:-10.8.0.0/26}"
ADDRESS="${ADDRESS:-peek-egress-ip}"
ROUTER="${ROUTER:-peek-router}"
NAT="${NAT:-peek-nat}"
REPO="${REPO:-peek}"
DB_SECRET="${DB_SECRET:-peek-worker-database-url}"

SA="${SA_NAME}@${PROJECT}.iam.gserviceaccount.com"
KEY_PATH="projects/${PROJECT}/locations/${REGION}/keyRings/${KEYRING}/cryptoKeys"
OUT="$(cd "$(dirname "$0")" && pwd)/out"
G=(gcloud --project="$PROJECT" --quiet)

run() {
  printf '+ %s\n' "$*"
  if [[ "$APPLY" == "1" ]]; then "$@"; fi
}
# exists <describe command...>: true if the resource is there (only checked when applying).
exists() { [[ "$APPLY" == "1" ]] && "$@" >/dev/null 2>&1; }

echo "Project ${PROJECT}, region ${REGION}$([[ "$APPLY" == "1" ]] || echo ' (plan only; APPLY=1 to run)')"

run "${G[@]}" services enable run.googleapis.com cloudkms.googleapis.com storage.googleapis.com compute.googleapis.com \
  artifactregistry.googleapis.com secretmanager.googleapis.com iam.googleapis.com

# --- KMS -------------------------------------------------------------------
exists "${G[@]}" kms keyrings describe "$KEYRING" --location="$REGION" ||
  run "${G[@]}" kms keyrings create "$KEYRING" --location="$REGION"
exists "${G[@]}" kms keys describe "$KEK" --keyring="$KEYRING" --location="$REGION" ||
  run "${G[@]}" kms keys create "$KEK" --keyring="$KEYRING" --location="$REGION" \
    --purpose=asymmetric-encryption --default-algorithm=rsa-decrypt-oaep-3072-sha256 --protection-level=hsm
exists "${G[@]}" kms keys describe "$CMEK" --keyring="$KEYRING" --location="$REGION" ||
  run "${G[@]}" kms keys create "$CMEK" --keyring="$KEYRING" --location="$REGION" \
    --purpose=encryption --protection-level=hsm --rotation-period=90d \
    --next-rotation-time="$(date -u -v+90d +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u -d '+90 days' +%Y-%m-%dT%H:%M:%SZ)"

# --- Service account and its only permissions --------------------------------
exists "${G[@]}" iam service-accounts describe "$SA" ||
  run "${G[@]}" iam service-accounts create "$SA_NAME" --display-name="Peek ingestion worker"
# roles/cloudkms.cryptoKeyDecrypter = cloudkms.cryptoKeyVersions.useToDecrypt, on this key only.
run "${G[@]}" kms keys add-iam-policy-binding "$KEK" --keyring="$KEYRING" --location="$REGION" \
  --member="serviceAccount:${SA}" --role=roles/cloudkms.cryptoKeyDecrypter

# --- Evidence bucket ---------------------------------------------------------
run "${G[@]}" storage service-agent --authorize-cmek="${KEY_PATH}/${CMEK}"
exists "${G[@]}" storage buckets describe "gs://${BUCKET}" ||
  run "${G[@]}" storage buckets create "gs://${BUCKET}" --location="$REGION" \
    --uniform-bucket-level-access --public-access-prevention --default-encryption-key="${KEY_PATH}/${CMEK}"
# Create only: the worker writes each object once (ifGenerationMatch=0) and never reads, lists or deletes.
run "${G[@]}" storage buckets add-iam-policy-binding "gs://${BUCKET}" \
  --member="serviceAccount:${SA}" --role=roles/storage.objectCreator

# --- Network: Direct VPC egress through Cloud NAT on one reserved IP ---------
exists "${G[@]}" compute networks describe "$NETWORK" ||
  run "${G[@]}" compute networks create "$NETWORK" --subnet-mode=custom
exists "${G[@]}" compute networks subnets describe "$SUBNET" --region="$REGION" ||
  run "${G[@]}" compute networks subnets create "$SUBNET" --network="$NETWORK" --region="$REGION" --range="$SUBNET_RANGE"
exists "${G[@]}" compute addresses describe "$ADDRESS" --region="$REGION" ||
  run "${G[@]}" compute addresses create "$ADDRESS" --region="$REGION"
exists "${G[@]}" compute routers describe "$ROUTER" --region="$REGION" ||
  run "${G[@]}" compute routers create "$ROUTER" --network="$NETWORK" --region="$REGION"
exists "${G[@]}" compute routers nats describe "$NAT" --router="$ROUTER" --region="$REGION" ||
  run "${G[@]}" compute routers nats create "$NAT" --router="$ROUTER" --region="$REGION" \
    --nat-custom-subnet-ip-ranges="$SUBNET" --nat-external-ip-pool="$ADDRESS"

# --- Image repository and the database secret --------------------------------
exists "${G[@]}" artifacts repositories describe "$REPO" --location="$REGION" ||
  run "${G[@]}" artifacts repositories create "$REPO" --repository-format=docker --location="$REGION"
exists "${G[@]}" secrets describe "$DB_SECRET" ||
  run "${G[@]}" secrets create "$DB_SECRET" --replication-policy=user-managed --locations="$REGION"
run "${G[@]}" secrets add-iam-policy-binding "$DB_SECRET" \
  --member="serviceAccount:${SA}" --role=roles/secretmanager.secretAccessor

# --- Outputs -----------------------------------------------------------------
run mkdir -p "$OUT"
run "${G[@]}" kms keys versions get-public-key 1 --key="$KEK" --keyring="$KEYRING" --location="$REGION" \
  --output-file="${OUT}/credential-kek.pub.pem"
if [[ "$APPLY" == "1" ]]; then
  IP="$("${G[@]}" compute addresses describe "$ADDRESS" --region="$REGION" --format='value(address)')"
  cat <<EOF

Done.
  Static egress IP (give customers for their Anthropic IP allowlist): ${IP}
  KEK reference:  gcpkms:${KEY_PATH}/${KEK}/cryptoKeyVersions/1
  Public key:     ${OUT}/credential-kek.pub.pem
  Evidence:       gs://${BUCKET}
Next: README steps 2–4 (worker database password, edge-function secrets, deploy-worker.sh).
EOF
fi
