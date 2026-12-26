# Deploying the ingestion worker on Google Cloud (Phase 1 W2.5)

The worker decrypts stored provider keys and calls Anthropic. It runs on Cloud Run with:
- **a static egress IP**, so customers can allowlist it in Anthropic;
- **Cloud KMS** for the key-encryption key;
- **Cloud Storage** for evidence.

Supabase stays the database.

```
Cloud Run service (1 instance, CPU always on, ingress internal)
  │  Direct VPC egress, all traffic
  ▼
VPC subnet /26 ─► Cloud NAT ─► one reserved IPv4 ─► api.anthropic.com
                                                 └► Supabase pooler (Postgres, role peek_ingest_worker)
  ├─ Cloud KMS asymmetricDecrypt (credential-kek, HSM)   service account: useToDecrypt on this key only
  ├─ Cloud Storage evidence bucket (CMEK evidence-cmek)  service account: create objects only
  └─ Secret Manager: worker database URL                 service account: read this secret only
```

Both scripts only print what they would do unless `APPLY=1` is set. Run them with an account that can administer the project.

## 1. Provision (once)

```bash
PROJECT=your-project REGION=your-region deploy/gcp/provision.sh
```

```bash
PROJECT=your-project REGION=your-region APPLY=1 deploy/gcp/provision.sh
```

**Choose `REGION` close to the Supabase project.** The cloud region is still an open decision. Keys, the bucket and the worker all stay in that one region.

The script prints:
- the **static egress IP**;
- the **KEK reference**;
- the path of the **public key**, `deploy/gcp/out/credential-kek.pub.pem` (git-ignored, but not secret).

## 2. The worker's database login

Migrations create `peek_ingest_worker` as NOLOGIN without a password, so no password ever sits in the repository. On the hosted project:

1. Generate a password, then run this as `postgres` (SQL editor, or `psql` with the admin connection string):

   ```sql
   ALTER ROLE peek_ingest_worker LOGIN PASSWORD '<generated>';
   ```

2. Store the connection URL in Secret Manager. Don't put it on the command line; read it from a file or stdin:

   ```bash
   gcloud secrets versions add peek-worker-database-url --project=your-project --data-file=/path/to/url.txt
   ```

**Use the Supavisor session pooler**, not the direct database host. Supabase's direct host is IPv6 unless the IPv4 add-on is enabled, and Cloud NAT egress is IPv4. Copy the session-mode host from the project's **Connect** panel. The user name is `peek_ingest_worker.<project-ref>`:

```
postgres://peek_ingest_worker.<project-ref>:<password>@<session-pooler-host>:5432/postgres
```

The worker disables prepared statements and runs every database call in its own transaction, so it also works in transaction mode (port 6543).

**Optional:** Supabase **Network restrictions** can allowlist the static egress IP for Postgres connections. Every other client that connects to Postgres directly, including people running migrations, must then be allowlisted too. The REST API and edge functions are not affected.

## 3. Point the intake function at the KMS key

The `credential-intake` edge function seals keys with the **public** key. It cannot decrypt.

```bash
supabase secrets set --project-ref <project-ref> \
  PEEK_CREDENTIAL_KEK_REF="gcpkms:projects/your-project/locations/your-region/keyRings/peek/cryptoKeys/credential-kek/cryptoKeyVersions/1" \
  PEEK_CREDENTIAL_PUBLIC_KEY="$(cat deploy/gcp/out/credential-kek.pub.pem)"
```

Never set `PEEK_ALLOW_LOCAL_KEK` on a hosted project. Without it, the intake refuses a `local:` key.

## 4. Build and deploy the worker

```bash
PROJECT=your-project REGION=your-region APPLY=1 deploy/gcp/deploy-worker.sh
```

The script:
- builds `services/ingestion-worker/Dockerfile` for `linux/amd64` from the repository root;
- tags the image with the commit, and refuses to build with uncommitted worker or shared code;
- pushes it to Artifact Registry;
- deploys the Cloud Run service `peek-ingestion-worker`.

| Setting | Why |
|---|---|
| `--scaling=1 --no-cpu-throttling` | The worker polls the queue rather than serving requests, so it needs exactly one always-running instance. More instances are safe (leases use `SKIP LOCKED`), but per-provider-organization limits make one enough for the pilot. |
| `--ingress=internal --no-allow-unauthenticated` | The only endpoint is `/healthz` for Cloud Run's own probes. |
| `--network --subnet --vpc-egress=all-traffic` | All egress leaves through Cloud NAT on the reserved IP. |
| `PEEK_WORKER_DATABASE_URL` from Secret Manager | Never in plain environment variables or the image. |
| `PEEK_KEK_REF`, `PEEK_EVIDENCE_BUCKET` | Not secret. |

**On SIGTERM** (deploys, scale-down), an idle worker exits at once. A task still running when Cloud Run's 10 seconds are up is killed. Its lease runs out, `ingest_plan` requeues it within 5 minutes plus the lease length, and the reload is idempotent.

## 5. Check it

- **Logs** (Cloud Logging, service `peek-ingestion-worker`): `worker started`, then `task leased` and `task finished` per task. Logs are JSON, scrubbed of anything key-like, and contain ids and counts only.
- In Peek, store a key with **Keep connected**. History is queued at once, and the worker drains it.
- **Audit:**
  - Each lease writes `credential.used`.
  - Each KMS decrypt appears in Cloud Audit Logs for `cloudkms.googleapis.com`. Data Access logs must be enabled for KMS to see decrypts.

## Rotating the key-encryption key

1. Create a new version of `credential-kek` (`gcloud kms keys versions create`).
2. Fetch its public key (`gcloud kms keys versions get-public-key N …`).
3. Update the two intake secrets to version N.

New keys are sealed with version N. Every stored envelope records its own version, and the worker unwraps with that version, so older keys keep working until they are replaced. Disable an old version only once no stored credential references it:

```sql
SELECT kek_ref, count(*) FROM connector_credential WHERE status = 'active' GROUP BY 1;
```

## Not verified here

- These scripts were checked against the flags of `gcloud` 589.0.0 and dry-run. They have **not been applied to a real project**: there is no project to run them against yet.
- Not exercised against real Google Cloud: the KMS call (only unit-tested against its documented request and response) and the Cloud Storage upload.
- The Supavisor login for a custom role is untested against hosted Supabase.

Verify all three on the first deploy.
