# Runbook: restore drill and restore gate (W5.3)

Every database restore must pass the **restore gate** before it serves traffic. The gate is the same for a real recovery and for the quarterly drill (v3.1 §6.1).

The gate runs four steps, in this order:

1. **Restore** the database to staging, or to the recovery target.
2. **Replay the erasure ledger:**
   - **Tenant tombstones.** An organization deleted after the restore point is deleted again: its files, its rows, and any accounts left with no other organization. The replay uses the original tombstone. If the restored database still holds that tombstone's `tenant_deletion` row, the replay is counted on it (`replays`, `last_replayed_at`).
   - **Person tombstones.** For each organization in the ledger, every identifier in the restored database is hashed with `k_tomb` and matched against the tombstones. Each match is erased again, under the restored database's ids.
3. **Zero matches.** After the replay, no offboarded organization may exist and no identifier may match any tombstone.
4. **Parity.** Every organization left must still satisfy the invariants that the live system enforces on write (`restore_parity`):

   | Check | What it verifies |
   |---|---|
   | `audit_chain` | Every audit event's hash verifies and the chain is unbroken |
   | `invoices_balance` | Each invoice's charges sum to its total, in its currency |
   | `assignments_conserve` | For each run and charge, assignments sum to the charge's effective cost |
   | `snapshot_hashes` | Each report snapshot's hash and person-detail hash match the content |
   | `persons_totals` | Each FinOps snapshot's person lines sum to its total |

The gate **passes only if all four steps succeed**. Any error, any remaining match or any failed check fails it.

## Running the gate

You need:
- the restored project's URL and service-role key
- the ledger's location
- the tombstone key

```bash
RESTORE_SUPABASE_URL=… RESTORE_SERVICE_ROLE_KEY=… \
LEDGER_SUPABASE_URL=… LEDGER_SERVICE_ROLE_KEY=… \
PEEK_TOMB_KEY_LOCAL=… PEEK_ALLOW_LOCAL_KEK=1 \
node scripts/restore-gate.ts --report restore-gate-report.json
```

- **Exit 0:** passed. The restore may serve traffic.
- **Exit 1:** failed. Do not serve traffic. Read the report, fix the cause, and run the gate again. Running it again is safe, because every step is idempotent.
- **Exit 2:** a setup error, such as a missing variable or an unreachable project. Nothing was checked.

Keys are read only from the environment and are never printed. The JSON report holds org ids, tombstone ids, counts and check results; it contains no identifiers.

### Before production (blockers)
- **Ledger location.** The ledger must live in write-once object storage **outside the database backups**, in the cell's jurisdiction (W5.1). Locally it is the `erasure-ledger-dev` bucket of the same project. That is fine for drills but does not meet the requirement, because a restored project's storage would roll back with it.
- **Tombstone key.** Production needs `k_tomb` per tenant in KMS (W5.1). Only the local key is implemented. The script refuses to run without `PEEK_ALLOW_LOCAL_KEK=1`.
- **Serving traffic.** Keep the restored project unreachable (no DNS cut-over, API keys not issued) until the gate exits 0. That step depends on the cell's infrastructure, which does not exist yet.

## Quarterly drill (per cell)

| Step | Action | Pass criterion |
|---|---|---|
| 1 | Restore the newest backup, or a PITR point, to a fresh **staging** project in the same jurisdiction. Record the restore point and the time taken. | Restore completes within the RTO (4 h, Postgres) |
| 2 | Run the gate against staging, with the production ledger. | Exit 0 |
| 3 | Check that tombstones written after the restore point were replayed: the report shows `restored, deleted again` or `N person(s) erased again` where expected. | Matches the ledger |
| 4 | Compare the restore point with the newest data that was restored. | Data loss within the RPO (5 min, PITR) |
| 5 | File the report, the timings and any failure in the drill log. Destroy the staging project. | Report filed |

The first drill is due in week 9 (Phase 1 plan, milestone M4).

## Local drill (done 2026-12-08)

The local drill simulated a restore on the local stack:
1. A person was erased for real.
2. The person was then re-inserted under a new id with the same email.
3. A previously offboarded organization was re-created with a row.

Results:

| Run | Result |
|---|---|
| 1 | **Failed**, correctly. The tenant replay hit the `tenant_deletion` primary key. That is the bug the replay-safe `tenant_offboard` in `20270113000000_restore_parity.sql` fixes. The person was re-erased in this run. |
| 2 (after the fix) | **Passed.** The tenant was deleted again and its replay was counted. |
| 3 | **Passed** with nothing to do, so the gate is idempotent. |

## Limits
- **Parity checks internal consistency, not data loss.** A point-in-time restore cannot be compared row by row with production at that instant. Drill step 4 is a manual RPO check.
- **Person replay** needs every person to carry an identifier that can be hashed. Erasure already refuses a person without one (`no_identifiers`).
- **Re-ingestion suppression** is not wired into ingestion yet (see `person-erasure.md`). A provider sync between the restore and the gate could bring an identifier back. Run the gate before the ingestion worker starts against the restored project.
