# Runbook: restore drill and restore gate (W5.3)

Every database restore must pass the **restore gate** before it serves traffic. The gate is the same for a real recovery and for the quarterly drill (v3.1 §6.1).

The gate runs six steps, in this order:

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

5. **Setup.** Permissions, row security and the rules on stored files must match the migrations (`restore_setup`). A restore can lose these without losing a row.
6. **Files.** The gate opens every file the database lists and reports the ones storage no longer has. This does not fail the gate, because no database backup contains them.

The gate **passes only if steps 1 to 5 succeed**. Any error, any remaining match or any failed check fails it.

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
- **Files backup.** See Limits.
- **Ledger location.** The ledger must live in write-once object storage **outside the database backups**, in the cell's jurisdiction (W5.1). Locally it is the `erasure-ledger-dev` bucket of the same project. That is fine for drills but does not meet the requirement, because a restored project's storage would roll back with it.
- **Tombstone key.** Production needs `k_tomb` per tenant in KMS (W5.1). Only the local key is implemented. The script refuses to run without `PEEK_ALLOW_LOCAL_KEK=1`.
- **Serving traffic.** Keep the restored project unreachable (no DNS cut-over, API keys not issued) until the gate exits 0. That step depends on the cell's infrastructure, which does not exist yet.

## Which restore to use

| Way | Brings back | Watch out for |
|---|---|---|
| **Supabase "Restore to a new project"** (paid plans, daily backup or PITR). Use this for a real recovery | The whole database, with roles, jobs and rules | **Scheduled jobs start at once**, before the gate has run. Run `SELECT cron.unschedule(jobname) FROM cron.job;` first, and add the jobs back after the gate |
| **Logical backup** (steps below). For a copy kept outside Supabase | Rows and the `public` schema | Needs all the steps below |

**Neither brings back** ([Supabase docs](https://supabase.com/docs/guides/platform/backups)):
- **Stored files.** Backups only hold their names.
- **The worker's database password.** Set a new one.
- **Project settings:** sign-in settings (`hosted-sign-in.md`) and edge function secrets.

## Restoring a logical backup

These are the steps rehearsed on 2026-12-26. Supabase's own instructions, followed as written, failed or gave a less protected copy.

**Back up**, all at about the same time:

```bash
supabase db dump --db-url "$SOURCE" -f roles.sql --role-only
supabase db dump --db-url "$SOURCE" -f schema.sql
supabase db dump --db-url "$SOURCE" -f data.sql --use-copy --data-only -x storage.buckets_vectors -x storage.vector_indexes
supabase storage cp -r ss:///pilot-files files --linked --experimental
```

The dumps leave out the file rules and the scheduled jobs. Save the output of each query, as `file-rules.sql` and `jobs.sql`:

```sql
SELECT format('CREATE POLICY %I ON %I.%I AS %s FOR %s TO %s%s%s;', policyname, schemaname, tablename, permissive, cmd,
              array_to_string(roles, ', '), ' USING (' || qual || ')', ' WITH CHECK (' || with_check || ')')
FROM pg_policies WHERE schemaname = 'storage';

SELECT format('SELECT cron.schedule(%L, %L, %L);', jobname, schedule, command) FROM cron.job WHERE active;
```

**Restore** into a new, empty project:

1. Remove the platform's own line from the roles file, or the restore stops with `permission denied for parameter log_min_messages`:

   ```bash
   sed '/^GRANT SET ON PARAMETER/d' roles.sql > roles.clean.sql
   ```

2. Save this as `defaults.sql`. Without it, the new project's defaults let visitors and members TRUNCATE every table:

   ```sql
   ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public REVOKE ALL ON TABLES    FROM anon, authenticated, service_role;
   ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public REVOKE ALL ON SEQUENCES FROM anon, authenticated, service_role;
   ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public REVOKE ALL ON FUNCTIONS FROM anon, authenticated, service_role;
   ```

3. Load everything in one transaction, so a failure leaves nothing behind:

   ```bash
   psql "$TARGET" --single-transaction -v ON_ERROR_STOP=1 -f defaults.sql -f roles.clean.sql -f schema.sql \
     -c 'SET session_replication_role = replica' -f data.sql \
     -c 'SET session_replication_role = origin' -f file-rules.sql
   ```

4. Apply any migrations newer than the backup.
5. **Run the gate** (above). It must exit 0.
6. Put the files back. The script skips files of customers deleted since the backup:

   ```bash
   RESTORE_SUPABASE_URL=… RESTORE_SERVICE_ROLE_KEY=… node scripts/restore-files.ts files
   ```

7. Run the gate again. It should now say `none missing`.
8. Go live: run `jobs.sql`, set the worker's password (`deploy/gcp/README.md`, step 2), and set the sign-in settings and secrets. The health check (`monitoring.md`) must then answer 200.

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

## Restore rehearsal (done 2026-12-26)

The first drill that restored a real backup, from the local stack into a separate, empty one.

**Setup:** two throwaway customers were created and backed up. Then one customer and one person were deleted through the real functions, so the backup still held them.

| Try | Result |
|---|---|
| 1. Supabase's instructions as written | **Failed** on a platform line in the roles file. Nothing was left behind |
| 2. Without that line | All 83 tables identical, but TRUNCATE open to visitors and members on 85 tables and views, both file rules and both scheduled jobs gone, and no file could be opened. **The gate passed it.** That is why steps 5 and 6 of the gate exist |
| 3. The steps above | **Passed.** All 83 tables identical to the moment of the backup. Permissions, rules, triggers, constraints and indexes match. The deleted customer and person were deleted again. 13 of 13 files back, and a file of the deleted customer stayed out. Sign-in, customer data and the worker's login work |

**Time:** 5 s to back up and 6 s to restore and pass the gate, for an 89 MB database on a laptop. This says nothing about the 4-hour target with real data.

**Not rehearsed:** a hosted project, PITR and "Restore to a new project". They need access to the hosted project.

## Limits
- **Stored files have no backup in production yet.** They are the customers' original invoices and exports, kept as evidence. The figures taken from them are in the database and would survive. Until a scheduled copy to storage outside Supabase exists, losing the project loses the originals.
- **Parity checks internal consistency, not data loss.** A point-in-time restore cannot be compared row by row with production at that instant. Drill step 4 is a manual RPO check.
- **Person replay** needs every person to carry an identifier that can be hashed. Erasure already refuses a person without one (`no_identifiers`).
- **Re-ingestion suppression** is not wired into ingestion yet (see `person-erasure.md`). A provider sync between the restore and the gate could bring an identifier back. Run the gate before the ingestion worker starts against the restored project.
