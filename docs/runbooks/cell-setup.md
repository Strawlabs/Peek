# Runbook: regional cell setup (W5.1)

**Status: blocked.** The cloud and region decision has not been made. This runbook is the checklist and the targets the cell must meet. Nothing in it has been provisioned. Requirements come from target architecture v3.1 §6.1–6.3 and the Phase 1 plan (W5.1).

## Decisions needed first (owner: founder)

| Decision | Options in the architecture | Blocks |
|---|---|---|
| Cloud and first cell | AWS. US (us-east-1 ↔ us-west-2), EU (eu-central-1 ↔ eu-west-1), India (ap-south-1 ↔ ap-south-2) | Everything below |
| Supabase plan and region | Must offer PITR and a region inside the cell. Not verified for ap-south-2. | Postgres, backups |
| KMS ownership | Peek-managed key per cell; BYOK for Enterprise (v2 §2.2) | Credentials, `k_tomb`, the tenant data keys |
| Ledger store | Object storage with object lock (compliance mode), outside the database backups | Production erasure and offboarding, the restore gate |

## What the cell contains

| Component | Setup | Target RPO / RTO | Location |
|---|---|---|---|
| Postgres (Supabase) | PITR enabled, plus daily snapshots, 35-day retention (`BACKUP_RETENTION_DAYS` in `erasure.ts`) | **5 min / 4 h** | Primary region. Copy in the paired region of the **same jurisdiction**. |
| Object storage (evidence, uploads, report PDFs) | Versioning. Replication across regions only within the jurisdiction. Per-tenant data key wrapped by the cell's KMS key. | ~15 min / 4 h | Same jurisdiction |
| Erasure ledger | Separate bucket with object lock (write-once), outside the database backups. No delete permission for application roles. Retention set by legal review. | Must survive any database restore | Same jurisdiction |
| KMS | Multi-Region keys **only between the paired regions**. Keys: credential root key, `k_tomb` per tenant, the tenant data keys. Automatic rotation. Decrypt only by the worker role. | — | Same jurisdiction |
| Ingestion worker | Static egress IP (provider allowlists), the only role allowed to decrypt | Stateless; redeploy | Same region |
| ClickHouse (P2.5, later) | Daily backups to object storage; can be rebuilt from raw batches | 24 h / 24 h | Same jurisdiction |

If a managed service has no pair inside the jurisdiction, the cell runs **single-region backups with a documented RTO**. It must **never** replicate out of the jurisdiction silently.

## Setup checklist (once the decisions are made)

1. Create the Supabase project in the cell's region, and enable PITR.
2. Apply the migrations: `supabase db push`.
3. Run the database tests against a branch: `supabase test db`.
4. Create the buckets: evidence and uploads (versioned, replicated within the jurisdiction), and the ledger (object lock, compliance mode).
5. Create the KMS keys and the IAM policies (decrypt for the worker role only), and turn on CloudTrail.
6. Replace the local tombstone key: implement a KMS `TombKey` behind the existing interface in `supabase/functions/_shared/erasure.ts`.
7. Point `storageLedger` and `storageTenantLedger` at the ledger bucket instead of `erasure-ledger-dev`.
8. Set the function secrets:
   - `PEEK_APP_URL`
   - the email provider keys (provider not chosen)
   - `PEEK_ERASURE_ENABLED` and `PEEK_OFFBOARDING_ENABLED`, which stay **unset until legal review**
9. Set up monitoring. `monitoring.md` covers ingestion freshness and the nightly binding checks; the rest is still to do:
   - backup job success
   - PITR lag
   - ingestion freshness (W2)
   - the nightly binding checks
   - error rates on the edge functions
   - KMS decrypt anomalies
10. Run the first restore drill (`restore-drill.md`) before the first pilot's data arrives.

## What has been built without the cell
- The erasure, offboarding and restore-gate logic, all behind interfaces (`Ledger`, `TenantLedger`, `TombKey`, `LedgerIndex`), with local adapters and tests.
- The restore parity check, `restore_parity`.
- The backup retention constant (35 days). It is used on certificates, as `backups_expire_by`.
