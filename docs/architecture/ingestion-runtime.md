# Connect once: stored credentials and the ingestion runtime (Phase 1 W2)

Peek refreshes provider data on a schedule. To do that, it keeps the customer's provider key, encrypted. This document covers how the key is stored (W2.1–2.2). The scheduler, the worker and the deployment are covered in the sections added by the later W2 changes.

## Envelope encryption (W2.1)

Code: `supabase/functions/_shared/crypto/envelope.ts`, scheme `peek.envelope.v1`.

| Part | Choice |
|---|---|
| Data key (DEK) | 256 bits, new for every stored key version |
| Sealing the secret | AES-256-GCM, 96-bit random nonce, 128-bit tag |
| AAD | `peek.envelope.v1\|org\|connector\|credential id\|provider`. A ciphertext moved to another row, connector or tenant does not open. |
| Wrapping the DEK | RSA-OAEP-3072 with SHA-256 for OAEP and MGF1, no label |
| Key-encryption key (KEK), production | Google Cloud KMS key, purpose `ASYMMETRIC_DECRYPT`, algorithm `RSA_DECRYPT_OAEP_3072_SHA256`. Unwrapping is `asymmetricDecrypt` with CRC32C checks on the request and the response. |
| KEK, local development | an RSA-3072 key pair from `node scripts/dev-kek.mjs`, written to git-ignored env files |

**Why asymmetric.**
- The intake function only needs the **public** half to seal a key, so it can encrypt but never decrypt.
- Decryption needs `cloudkms.cryptoKeyVersions.useToDecrypt`. Only the ingestion worker's service account is granted it.
- A database dump, a leaked service-role key or a compromised edge function exposes ciphertext only.

**Plan change.** The plan's local adapter was Supabase Vault. We dropped it because Vault's root key sits with the database, and intake would no longer be encrypt-only. The local key pair keeps a single code path for local and production.

`kek_ref` names the key: `gcpkms:projects/…/cryptoKeyVersions/N` or `local:<id>`. The intake function refuses `local:` references unless `PEEK_ALLOW_LOCAL_KEK=1`, which only local development sets.

## Storage and access (W2.2)

Migration: `20261228000000_connector_credentials.sql`.

**`connector_credential`** holds one row per key version:
- Contents: the envelope (`wrapped_dek`, `nonce`, `ciphertext`), the fingerprint, `key_sha256`, `kek_ref`, the expiry and the status (`active`, `superseded` or `revoked`).
- Access:
  - RLS is on and forced, with no policies.
  - Every privilege is revoked from `anon`, `authenticated` and **`service_role`**.
  - Only SECURITY DEFINER functions touch it, and only the worker role reads envelopes (W2.3).
- Guard trigger:
  - metadata is immutable;
  - key material can only be **shredded** (set to NULL), never replaced;
  - status only moves forward;
  - rows go only through the connector or org cascade.
- One active version per connector.

**`connector`** gains `credential_status`, `credential_version`, `credential_stored_at` and `credential_expires_at`. Members can see these; they never see key material.

**RPCs** (all audited):

| Function | Who | What |
|---|---|---|
| `credential_store` | Owner or admin who **signed in within 5 minutes** (`auth_recent(300)` reads the `amr` sign-in time, which survives token refresh) | Stores a sealed key. A different key for the same connector is a **rotation**: it must belong to the same provider organization; the previous version is superseded and kept for 24 hours, so a running sync can finish. |
| `credential_revoke` | Owner or admin, no re-sign-in needed | Shreds every version now. Data already loaded stays. |
| `credential_shred_superseded` | Scheduler only | Shreds superseded versions after 24 hours |

**The `credential-intake` edge function** has two actions.

`store`:
1. Verifies the JWT.
2. Reads owner/admin from `org_members`, never from token metadata.
3. Checks the sign-in time, and answers `reauth_required` if it is too old.
4. Probes the key with Anthropic and registers the connector.
   - For a rotation (`connector_id` given), it probes only, and checks that the new key's family and Anthropic organization match.
5. Seals the key with the public KEK and calls `credential_store`.

`revoke`: calls `credential_revoke`.

The key is never logged, stored in plaintext or returned. Intake still calls Anthropic directly to probe, so an org with an IP allowlist must also allow the edge network. Probing from the worker's static IP is a later improvement.

**UI** (Data sources → Anthropic):
- **Keep connected**, with an optional expiry date.
- A password confirmation when the sign-in is older than 5 minutes.
- Per connection: key status, **Replace key** and **Disconnect**, which destroys the stored key.

**Shared code.** The probe-and-register and sync flows moved from `anthropic-sync` into `_shared/anthropic/run.ts`, behind an `IngestPort`. The `anthropic-sync` function (supabase-js with the caller's JWT) and the ingestion worker (its own Postgres role) run the same code.

## Scheduled refresh (W2.3)

Migration `20261229000000_ingestion_runtime.sql`. A planner turns the agreed cadence into tasks in a queue; the worker leases them.

**Cadence** is data (`ingest_cadence`), not code:

| Family | Runs | Each run covers | Month close | History on connect |
|---|---|---|---|---|
| Claude Console (`anthropic_console`) | every 6 hours, 00/06/12/18 UTC | last 3 days, to today | from day 8, the previous month again (once) | 31-day windows, from 2026-01-01 or 364 days back, whichever is later, to yesterday |
| Claude Enterprise (`claude_enterprise`) | daily 14:00 UTC | last 3 days, to yesterday | same | same, to the day before yesterday |
| Compliance metadata (`claude_compliance`) | daily 14:30 UTC | from the newest stored record (the adapter overlaps 7 days itself) | none | none |

**Planner.** `ingest_plan()` runs from `pg_cron` every 5 minutes. It:
1. Puts tasks whose lease ran out back in the queue, or marks them dead after `max_attempts` (5).
2. Shreds superseded keys older than 24 hours.
3. Warns about key expiry at 14, 7 and 1 days (the warning gives the time in UTC), and pauses the connector once the key has expired. The expired alert resolves the earlier warning.
4. Plans each connector that has a stored key and an active schedule (`ingest_plan_connector`): history the first time, the incremental at each slot, and the month close. A history window or month close whose tasks were all cancelled (by a pause, a rejected key or a revoke) is queued again; a window that failed is not, since it already raised an alert.

A unique index allows only one open task per connector, kind and window, so planning is idempotent. Storing a key starts the schedule at once. The trigger is deferred to commit, because `credential_store` marks the connector as stored after inserting the envelope. Revoking cancels what is queued.

**Queue.** `ingest_task` is a table leased with `FOR UPDATE SKIP LOCKED`. The plan named `pgmq`; a table was chosen instead because the lease rules need joins pgmq does not do:
- at most one running task per connector, and per provider organization (Anthropic's limits are per organization);
- a paused connector still runs a manual sync, but a task is never leased for an expired key;
- members can read the queue (for progress) through RLS.

Order: manual sync, then incremental, then month close, then history.

**Allocate tasks** (migration `20270116000000_allocation_tasks.sql`). A change to a live binding (attested, ended, revoked, or marked suspect by the binding checks) queues an org-level `allocate` task for the days the binding covers, up to today. See [allocation.md](allocation.md#re-allocation-after-a-binding-change).
- It has no connector: `connector_id` is NULL exactly for this kind.
- It is leased without a credential: no envelope is returned and no `credential.used` event is written. At most one runs per org.
- Finishing it touches no connector: no failure count, no pause, and `auth_failed` is refused. A run that gives up raises an org-level `task_dead` alert.
- Binding checks still follow syncs only, not allocate tasks.

**Outcomes** (`worker_finish`):

| Outcome | When | Effect |
|---|---|---|
| `succeeded` | | Result (counts only) recorded; failure count reset. **History loaded** is raised once every window has loaded or failed, none waiting only as cancelled. |
| `retry` | rate limit, network, 5xx, expired cursor, KMS unavailable; also a sync that returned but with a source that failed for one of these reasons | Back to the queue after 2, 4, 8 … minutes (at most 6 hours) plus up to 30 s jitter; dead after the 5th attempt, with an alert |
| `failed` | bad request, 4xx other than 401/403, a key that does not open | Failed, with an alert |
| `auth_failed` | 401/403 from Anthropic | Connector paused (`key_rejected`), queue cancelled, critical alert |

Five failures in a row pause the connector (`failing`). Retries that later succeed do not count.

**Owner and admin controls**:
- `ingest_request_sync(org, connector, start, end)` is **Sync now**. It allows dates from 2026-01-01 to today, at most 93 days, refuses an identical open request or an expired key, and is audited.
- `ingest_set_schedule(org, connector, active)` pauses or resumes. Pausing cancels the queue. Resuming clears the failure count and plans at once. A connector paused for an expired key resumes only after the key is replaced.

Members can read tasks and alerts; nobody else can.

## The ingestion worker (W2.4)

`services/ingestion-worker/` is a Deno service that runs the same sync code as the edge function (`_shared/anthropic/run.ts`).

**Its own Postgres role**, `peek_ingest_worker`:
- No table privileges.
- `EXECUTE` only on `worker_lease`, `worker_begin`, `worker_heartbeat`, `worker_finish` and the three ingest RPCs.
- `has_org_role` passes for this role **only** for the org of a task it holds a live lease on, and only as owner/admin.
  - `worker_begin(task, backend)` sets that task for the current transaction.
  - The check uses `session_user`, which `SET ROLE` and SECURITY DEFINER do not change. The API logs in as `authenticator`, so no API caller can take this path.
- Raw manifests loaded by the worker record where the evidence went (`gcs`, or `local` in development), and only for the task's org.

**Each task:**
1. `worker_lease` returns the task, its connector and the key envelope. Each lease is audited as `credential.used`.
2. The worker opens the envelope: Cloud KMS `asymmetricDecrypt` unwraps the data key, and AES-GCM decrypts with the org/connector/credential context. The key lives in memory for this task only.
3. It runs the sync. Each RPC runs in its own transaction that starts with `worker_begin`. A heartbeat extends the lease every third of its length.
4. `worker_finish` is called with the outcome. Errors are classified as in the table above and scrubbed of anything key-like before they are stored or logged.

The sync records a source that failed inside its result rather than throwing (only a 401 throws). The worker therefore checks the result's runs: a transient failure (`rate_limited`, `server_error`, `network`, `cursor_expired`) means the window is incomplete and the task is retried. Whatever did load is kept, since ingestion supersedes rows and never deletes them. Other failed sources (a missing scope, a cost breakdown that does not reconcile) will not change on a retry; they are already in the run history and warnings, so the task succeeds.

History windows that have aged past what Anthropic keeps are trimmed, or skipped if nothing is left.

**Evidence** goes to Cloud Storage (`PEEK_EVIDENCE_BUCKET`, objects written once with `ifGenerationMatch=0`), or to a local folder in development. Paths are checked to stay inside the org prefix.

**Configuration** is listed at the top of `services/ingestion-worker/main.ts`. `/healthz` answers on `PORT`. `PEEK_RUN_ONCE=1` drains the queue and exits.

**Tests:**
- `src/test/credentials/worker.test.ts` covers classification, windows, scrubbing, evidence paths, and a full task against the Anthropic mock.
- `supabase/tests/database/ingestion_runtime.test.sql` covers planner, slots, controls, expiry, leases and grants.
- `supabase/tests/database/ingestion_worker.test.sql` logs in as the real worker role over `dblink` and covers leasing, task context, outcomes and pausing. It commits a small fixture and deletes it again, and needs the local worker password from `supabase/seed.sql`. Stop the dev worker (`scripts/dev-worker.sh down`) first: it shares the database and could lease the fixture's tasks.
- `supabase/tests/database/ingestion_replan.test.sql` covers re-queuing cancelled windows, expiry, and resolving alerts.

**Fault testing against the mock.** The Anthropic mock answers by base URL: `…/anthropic-mock/outage/v1/…` returns 503 with `retry-after: 1` (the worker retries the task), and `…/anthropic-mock/revoked/v1/…` returns 401 (the connector pauses as `key_rejected`). Run a second worker with `ANTHROPIC_API_BASE` set to one of these to try either case end to end.

## Progress and alerts in the app (W2.6)

On the Anthropic screen (Data sources → Anthropic), each connection with a stored key shows its schedule:
- **Refreshing automatically**, with the next refresh time, or **Paused** with the reason.
- History progress: periods loaded, out of the total, and any that could not load.
- **Running now** while the worker holds one of its tasks.

Controls:
- **Sync now** (`ingest_request_sync`) syncs the window chosen in the Credential panel, ending no later than today. For Compliance, it reads from the newest record.
- **Pause** and **Resume** (`ingest_set_schedule`). Resume is not offered for a rejected or expired key, because the fix is **Replace key**.

Panels:
- **Alerts** lists the latest alerts, open ones first: history loaded, refresh gave up, paused, and key expiring or expired. An alert is marked **Resolved** (`ingest_alert.resolved_at`) when its cause is dealt with: a new key resolves pause and expiry alerts, resuming resolves a pause, and disconnecting resolves everything still open. If the same cause recurs, the alert reopens.
- **Background refresh** lists the latest tasks.

While anything is queued or running, the page re-reads connectors, tasks and alerts every 15 seconds.

Alerts are in-app only; email waits for the email-provider decision. Display logic is in `src/lib/ingestSchedule.ts`, tested in `src/test/credentials/ingestSchedule.test.ts`.

## Deployment on Google Cloud (W2.5)

`deploy/gcp/` holds the runbook (`README.md`) and two scripts that print their plan unless `APPLY=1` is set.

- `provision.sh` creates:
  - KMS: `credential-kek` (RSA-OAEP-3072, HSM) and `evidence-cmek`;
  - the worker's service account, allowed to decrypt with `credential-kek`, create evidence objects and read its database secret, and nothing else;
  - the evidence bucket (CMEK, no public access);
  - a VPC with a /26 subnet, a reserved IP, and Cloud NAT using only that IP;
  - an Artifact Registry repository and the database-URL secret.
- `deploy-worker.sh` builds the image and deploys a Cloud Run service:
  - one instance, CPU always on, internal ingress;
  - Direct VPC egress for all traffic, so Anthropic sees one static IP.
- The worker reaches Supabase through the Supavisor session pooler (IPv4), as `peek_ingest_worker`. Its password is set on the hosted project, never in migrations.



- **SSO-only users** can't confirm a password. They need to sign out and back in before storing a key.
- **Production KMS key.** Create it with `RSA_DECRYPT_OAEP_3072_SHA256`. Set its public PEM and `kek_ref` as edge-function secrets (`PEEK_CREDENTIAL_PUBLIC_KEY`, `PEEK_CREDENTIAL_KEK_REF`), and grant `useToDecrypt` only to the worker's service account. `deploy/gcp/provision.sh` does this.
- **Key expiry is entered by the customer.** Peek doesn't yet read `expires_at` from the provider.
- **Alerts are in-app only.** Email delivery waits for the email-provider decision.
- **Plan deviations.**
  - The queue is a table with `SKIP LOCKED`, not `pgmq`, for the reasons above.
  - Local development uses a local RSA key pair instead of Supabase Vault.
- **Not yet applied to a real Google Cloud project.** The scripts were checked against `gcloud` 589 and dry-run. The image was built for linux/amd64 and run against local Supabase. Still unverified until the first deploy: the KMS and Cloud Storage calls against real Google Cloud, and the pooler login.
