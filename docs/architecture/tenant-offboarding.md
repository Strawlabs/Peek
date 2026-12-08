# Tenant offboarding and the deletion certificate (Phase 1 W5.4)

Spec: target architecture v3.1 §6.2 ("Tenant offboarding") and v3.2 C5.
Code: `supabase/migrations/20270112000000_tenant_offboarding.sql`, `supabase/functions/tenant-offboard/`,
`supabase/functions/_shared/offboarding.ts`, and the offboarding ports in `_shared/erasurePorts.ts`.
Tests: `supabase/tests/database/tenant_offboarding.test.sql` (12), `src/test/offboarding.test.ts` (7).

> Off unless `PEEK_OFFBOARDING_ENABLED=1`. Offboarding is irreversible.

## Flow

1. An **owner** posts `{org_id, confirm_name}`, and `confirm_name` must be the organization's exact name (`offboard_authorize`).
2. **Tenant tombstone first.** `{tombstone_id, org_id, requested_at, scope: "tenant"}` goes to the ledger. It holds no personal data. If this write fails, nothing is deleted.
3. Every stored file under `<org_id>/` in every bucket except the ledger is deleted through the storage API, including files in subfolders.
4. `tenant_offboard` (service role only) runs in one transaction:
   - It refuses if any file is still stored, and counts rows per table.
   - It records the sign-in accounts that belong to no other organization.
   - It deletes every org table leaf-first, then the organization.
   - **It refuses to commit if any row with this `org_id` is left in any table.**
   - Connector credentials (ciphertext and wrapped data keys) go with the rows. That is the crypto-shred.
   - It keeps one `tenant_deletion` row: org id, timestamps, counts and file counts. Only the service role can read it.
   - Append-only guards step aside only while the transaction-local `peek.offboarding` flag is set.
5. Sign-in accounts with no other organization are deleted (auth admin API). An account that is also a member of another organization is kept.
6. The organization's person-erasure tombstones are removed from the ledger. Their keyed hashes were kept only while the instruction stood (v3.2.1 §3.1).
7. A completion record goes to the ledger, and the function returns the **deletion certificate**:
   - timestamps
   - rows, files and accounts deleted
   - what is covered and what is not
   - backup expiry (completion + 35 days)

## Verified
- **pgTAP:**
  - owner-only, exact name; the service role alone deletes
  - refuses while files remain
  - **no org row is left in any table**, including append-only facts, allocations, snapshot person lines and the audit trail
  - another organization is untouched
  - only accounts with no other organization are named
  - the record that outlives the tenant has counts only, and signed-in users cannot read it
  - cannot run twice
- **Vitest:**
  - order of operations: tombstone first
  - nothing deleted if the ledger write fails
  - stops before the database if file deletion fails
  - a database refusal leaves no completion record
  - accounts it could not delete appear on the certificate
  - recursive file listing that skips the ledger
- **Dry run on the full demo org** (rolled back): about 2,800 rows over 40 tables deleted, with no rows left and deferred constraints holding.
- **Live** (local stack): a throwaway org with an owner, a person and an uploaded file.
  - A wrong name was refused.
  - The correct name returned the certificate.
  - Afterwards: no org rows, no file and no account were left; the tenant tombstone and completion were in the ledger.

## Gaps and blockers
- **Ledger:** production needs write-once object storage outside the database backups. This depends on the cloud region (W5.1). The local bucket does not meet the requirement.
- **Keys:** v3.1 crypto-shreds a per-tenant data key for stored files, and v3.2.1 destroys `k_tomb[org]`. Neither is a separate KMS key yet, because both need KMS (W5.1). Credentials *are* shredded, because their wrapped keys are deleted.
- **Backups** hold the organization until they expire. A restore must replay the ledger, including tenant tombstones, before it serves traffic. The restore gate (`scripts/restore-gate.ts`, `docs/runbooks/restore-drill.md`) does this, and `tenant_offboard` accepts a replay of the original tombstone (20270113000000_restore_parity.sql).
- **No UI.** See `docs/runbooks/tenant-offboarding.md`.
