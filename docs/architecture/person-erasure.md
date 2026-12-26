# Person erasure (Phase 1 W5.2)

Spec: target architecture v3.2 C5 ("Erasure procedure") and v3.2.1 §3 (classification, minimised tombstone, split snapshot, test T7).
Code: `supabase/migrations/20270111000000_person_erasure.sql`, `supabase/functions/person-erasure/`,
`supabase/functions/_shared/erasure.ts`, `supabase/functions/_shared/erasurePorts.ts`.
Tests: `supabase/tests/database/person_erasure.test.sql` (22), `src/test/erasure.test.ts` (10).

> **Off by default. Do not enable in production before legal review.** The function answers 503 unless
> `PEEK_ERASURE_ENABLED=1`. The production key and ledger do not exist yet (see "Blockers").

## Flow

1. An **owner** of the org (the controller's representative) posts `{org_id, person_id, controller_ref}` to `person-erasure`. `erasure_authorize` checks the caller from the database, never from token metadata.
2. `erasure_identifiers` returns the person's identifiers as `email:<lower>` and `<provider>_user:<id>`.
   - The function hashes them with **k_tomb[org]**: HMAC-SHA256 with a per-tenant key.
   - The identifiers go nowhere else.
   - A person with no hashable identifier is refused, because a restore could not find them again (v3.2.1 §3.2).
3. **Tombstone first.** `{tombstone_id, org_id, subject_hmacs, requested_at, scope, controller_ref}` is written to the ledger, write-once.
   - It holds no person id and no identifier.
   - If this write fails, nothing is erased.
4. `person_erase` (service role only) does the database part in **one transaction**:
   - The person's principals lose their subject (`erased:<id>`) and point at the org's **erased_person bucket**: a person row with no identifier, one per org.
   - Bindings, allocations, cost assignments and seats are re-keyed to the bucket, with totals unchanged:
     - an allocation that collides with a bucket row in the same cell or charge is added to that row;
     - a seat that collides with a bucket seat (same offering and start date, the ingestion key) is folded in and counted.
   - Identifier text is removed from provider members, group memberships, compliance activity, `consumption.actor_subject` and `attrs`, `actor_attribution.attrs`, `charge.owner_email` and reconciliation variance owners.
   - FinOps snapshot person lines are merged into `erased_person`:
     - the detail hash is recomputed and the core is untouched;
     - pilot snapshots (from before the split) have the email in `idle_seats` redacted and their hash recomputed.
   - The person row is deleted.
   - **Self-check:**
     - `erasure_residue` scans every text and jsonb column of every org table for the identifiers (substring) and the names (whole value).
     - Any hit aborts the whole transaction.
     - The audit trail is hash-chained and is not changed; its hits are counted in the result.
   - The keyed hashes go to `erasure_suppression` and the request to `erasure_request`, with counts only. The erasure is audited as `person.erased`.
5. A completion record goes to the ledger, and the function returns a **deletion certificate**:
   - tombstone id
   - requested and completed timestamps
   - what was covered and what was not
   - backup expiry (completion + 35 days)
   - counts
6. **Restore replay** (`replayLedger`, used by the W5.3 gate):
   - for every tombstone, hash every identifier in the restored database;
   - erase each match again, using the restored database's own ids;
   - `clean` is true only when nothing matches any more.

   A tombstone whose erasure failed is finished by the next replay.

Append-only guards on `allocation`, `principal_binding`, `compliance_activity`, `actor_attribution`, `report_snapshot` and `invoice_reconciliation` skip their check only while `peek.erasure = 'on'`:
- The flag is transaction-local and set only by `person_erase` (SECURITY DEFINER, service role).
- The deferred conservation checks still run at commit.

## Verified

- **pgTAP:**
  - owner-only request; the service role alone erases
  - the identifiers that get hashed
  - an identifier left in a free-text field aborts the erasure and erases nothing
  - **no uuid column of any table still references the person**
  - no identifier remains
  - the principal belongs to the bucket
  - other people are untouched
  - allocation totals per run and dimension are unchanged
  - the binding is re-keyed
  - the snapshot core hash is unchanged, and the person detail adds up and reads "Erased person"
  - the suppression hashes are kept
  - the request holds no identifier
- **Vitest:**
  - per-tenant deterministic hashes
  - the tombstone is written before the erasure, then the completion
  - nothing is erased if the ledger write fails
  - the tombstone is kept if the database refuses
  - a person with no identifier is refused
  - replay finds a person **re-created under a new id**
  - the ledger never overwrites and refuses unsafe paths
- **Live** (local stack): erased a throwaway person through the function.
  - Got the certificate and the ledger objects, an audit `person.erased`, and one suppression hash.
  - The first attempt exposed a bug: the audit writer refused the service role. The SQL test had run as superuser. Both are fixed: the test now runs as the real service role, and the tombstone of the failed attempt stayed in the ledger as designed.

## Decisions to make (raised, not guessed)

1. **Principal UUIDs in the cost ledger.**
   - The person's former principal UUIDs remain on cost facts, now with no identifier and linked to the bucket.
   - v3.2 asks for facts to be re-keyed to a per-org target with no per-person key.
   - Doing that rewrites `cost_fact` cell keys and every historical allocation built on them, which also changes what a re-run of an old epoch reproduces.
   - Options:
     - (a) merge into a bucket principal and accept the rewrite;
     - (b) keep the UUIDs (random, no identifier, pseudonymous at most) and record that in the classification table.
2. **Raw evidence objects** (uploaded files, provider payloads): redact and delete prior versions, or keep under a legal hold. This is the v3.2 [DECISION]. Not done; it is listed on the certificate.
3. **Re-ingestion suppression.**
   - The default is to map to erased_person (v3.2 C5 step 6), but matching needs k_tomb in the ingestion path: the worker and the pilot-import function.
   - `erasure_suppressed(org, hmacs)` and the hashing are ready; the adapters do not call them yet.
   - **This must be closed before erasure is enabled**, or the next sync re-creates the person.
4. **Audit trail entries** that contain an identifier are hash-chained and are kept. The count is reported. Legal review should confirm.
5. **Tombstone retention**: lock = backup retention + 10 days, then kept while the instruction stands. Needs legal review.

## Blockers (infrastructure)

- **k_tomb:**
  - Production needs a KMS HMAC key per tenant in the cell's region, used through the KMS API and never exported.
  - Locally: `PEEK_TOMB_KEY_LOCAL` with `PEEK_ALLOW_LOCAL_KEK=1`.
- **Ledger:**
  - Production needs write-once object storage with a retention lock (for example S3 Object Lock), in-region and **outside the database backup domain**.
  - Locally: the private `erasure-ledger-dev` bucket, which is inside the project and therefore does not satisfy the requirement.
- Both depend on the cloud region (W5.1).
- **No UI.** Erasure is requested through the function, by an owner, following `docs/runbooks/person-erasure.md`.
