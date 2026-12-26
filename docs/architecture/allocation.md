# Allocation runs, epochs, conservation and the engine (Phase 1 W3.3–W3.4)

An **allocation run** splits each reconciliation cell's usage cost across applications, people (and, from Phase 2, agents), with whatever can't be attributed shown as **Unattributed**. W3.3 is the storage and the guarantees; W3.4 is the engine that computes the rows, and the worker that runs it after each load.

Migrations `20270102000000_allocation_runs.sql` (W3.3), `20270103000000_allocation_engine.sql` and `20270104000000_allocation_seats.sql` (W3.4). Spec: Phase 1 plan W3.3; v3.2 C3 (epochs, cell factors); v3.2.1 §1.1 (run order), §4.1 (one allocation set per dimension); v3.1 §3 (C_u, the factor, flags, conservation); v3 §8.2 (versioning on each row).

## Tables

| Table | Holds |
|---|---|
| `alloc_run` | One run: day range, the dimensions it allocates, `calc_version`, `price_book_version`, its epoch, status (`running` → `committed`), a summary. |
| `alloc_cell` | The run's cells, snapshotted by the database when the run begins: the cell's usage cost **C_u** (Σ current usage cost facts in the cell; credits and refunds are not usage), its day, key and scope (NULL if absent or ambiguous), the highest cost revision, and the facts it came from. |
| `cell_factor` | Insert-only factors per `(cell, epoch_from)`: `f`, `E_pl`, `W`, the denominator used, and per-category multipliers `g_k = f · p_k` (fine token categories, coarse input, per-unit), status `closed` or `provisional` (`f = 1`, list price). Written only when a cell's factors change. |
| `allocation` | The output: per run, cell and **dimension**, one row per target and at most one Unattributed row, with `method` (`direct_1to1`, `priced_weight`, `priced_weight_coarse`, `unattributed`), `flag`, weight, factor, denominator, the binding behind a direct row, the rounded and unrounded amount, confidence, and the versions (`calc_version`, `price_book_version`, `source_revision`). |
| `alloc_seat_charge` | The run's seat charges (W3.4), snapshotted when it begins: the charge, its period, amount, currency and revision, the tool, and the owner its invoice line names (a person, a team, or an email that is not a known person). |
| `alloc_epoch` | One row per committed run: the org's next epoch, and the telemetry and dedupe watermarks it used (Phase 2). |

`price_book_version()` is a hash over the price book; it changes whenever a price is added or its range closed.

## A run

One transaction, under REPEATABLE READ, so cells, coverage and allocation all read one snapshot:

1. `alloc_run_begin(org, from, to, dimensions, calc_version)`. It reserves the next epoch, records the price-book version, and snapshots the cells and, when the run allocates people, the seat charges.
2. `prepare_scope_day_coverage(org, run, from, to, dimension)` once per dimension (W3.2).
3. `alloc_cell_eligibility(org, run)`: per cell and dimension, the direct target (`direct_target_for_cell`) and the binding behind it, or none.
4. `alloc_seat_basis(org, run)`: per seat charge, its owner and the tool's usage by person over the charge period.
5. The engine computes the rows of each cell and seat charge and sends them with `alloc_rows_insert(org, run, rows jsonb)`. Every guarantee below applies to each row.
6. `alloc_run_commit(org, run, telemetry_watermark, dedupe_watermark)`. It records the epoch and audits the run (`allocation.committed`).

## Guarantees, enforced by the database

- **Conservation per run, cell and dimension.**
  - In each dimension the run allocates, a cell's rows add up to C_u exactly. A deferred check enforces this at the end of the transaction.
  - Commit refuses a run where any cell is missing in any dimension.
  - Dimensions are never summed together: a cell can be attributed to an application *and* a person.
- **Direct attribution only where eligible.**
  - A `direct_1to1` row must take the whole cell, to the target `direct_target_for_cell` returns for that cell's key and scopes.
  - It must name an exclusive binding on that chain, valid that day, to that target.
- **C_u comes from the facts, not the engine.**
  - At commit, the cells must still match the current usage cost facts.
  - If facts changed during the run, the commit fails with a retryable error (40001).
- **Derived columns are filled by the database.** Day, currency, revision, calc and price-book version come from the cell and the run, whatever the engine sends.
- **Insert-only.**
  - Runs, cells, factors, allocations and epochs are never changed or deleted.
  - Rows can only be added while their run is open.
  - A run must end committed, or the transaction fails.
- **One run per org at a time.** A second concurrent run waits, then fails on the epoch; the retry gets the next epoch.
- **Reproducible.**
  - A provider revision is restated by a new run at a later epoch; earlier runs keep their figures.
  - `cell_factor_at(org, cell, epoch)` returns the factors as of any epoch.

## The engine (W3.4)

`services/ingestion-worker/src/allocation/engine.ts`: `allocateCell` allocates one cell in one dimension. It is pure, and exact: integer arithmetic on decimal strings, no floating point.

- **Direct 1:1.** An eligible exclusive binding takes the whole cell (`direct_1to1`, confidence high). No prices are needed.
- **Priced weights** (v3.1 §3.1). With `W = Σ w_a`, `D = max(E_pl, W)` and `f = C_u / D`, each target gets `A_a = f · w_a`, and Unattributed gets `U = f · (D − W)`, which is never negative.
  - Flags: `within_tolerance` when `W > E_pl`; `over_coverage` when `W > E_pl · (1 + τ)` (τ = 2%). `denominator_kind` is `W` or `E_pl`.
  - Confidence: medium; low when a weight was priced at a coarse category.
- **Edge cases** (v3.1 §3.2).
  - No positive weights: the whole cell is Unattributed.
  - Price missing (`E_pl` unknown, or 0 while `C_u > 0`): the whole cell is Unattributed, flagged `price_missing`. Nothing is guessed.
  - Negative amounts are refused. Credits and refunds are not usage (`cost_fact` checks `amount ≥ 0` for usage), so they never reach a cell.
- **Rounding.** Largest remainder at the amount's own precision, at least cents (`max(2, scale)`, the S3 rule), so the rows add up exactly. Only significant places count: `100.010000`, as `numeric(20,6)` returns it, rounds in cents.
  - Ties go to the lower target id, and Unattributed last.
  - The unrounded amount is kept to 12 places.

**Seat charges → people** (`allocateSeat`, the S3 method assign-v0.2, now in the run). A seat fee on an invoice (price component `seat_fee`) whose charge period overlaps the run's days is allocated in the person dimension:
1. whole to the person its invoice line names as owner (`seat_owner`, high);
2. otherwise across people by their share of the tool's usage over the charge period (`seat_usage_share`, medium, with `basis_qty` and `basis_unit`). The usage is S3's `seat_usage_basis`, so the actor pull counts and nothing is counted twice. Usage by identities not matched to a person goes to Unattributed;
3. otherwise to Unattributed, with the reason: the line names a team, names an owner who is not a known person, or names no tool; usage is in more than one unit; or there was no usage.

On the same data the engine gives the same split as `run_assignment_v0`, to the cent, including which people get the spare cents. That was checked live against local Supabase.

**The driver** (`allocation/run.ts`, `runAllocation`) runs the steps above in one transaction.
- In Phase 1 there is no runtime telemetry, so there are no priced weights. A cell is either `direct_1to1` or Unattributed, in both dimensions (`application`, `person`). The priced path is covered by unit and property tests until Phase 2 supplies weights.
- `calc_version` is `alloc-v1.0`.

**The worker** (`worker.ts`). After an analytics sync succeeds, it allocates the synced window (inclusive days) through `WorkerDb.allocate`. Compliance syncs and windows that will be retried are not allocated.
- `db.ts` opens a REPEATABLE READ transaction and binds it to the task with `worker_begin`.
- It retries up to three times on a stale snapshot (40001) or a taken epoch (23505 on `alloc_run_org_id_epoch_key`).
- Allocation is derived data, so its failure never fails the sync. The task records `allocation_error` (code and scrubbed message) instead of the `allocation` summary, and the next successful sync over those days allocates them again.

### Re-allocation after a binding change

Migration `20270116000000_allocation_tasks.sql`. Before it, a binding changed nothing until a later sync happened to cover its days, so a key bound from Nov 8 still read as "no owner" in the November report.

- **What queues it.** An AFTER trigger on `principal_binding` fires when a binding is live (active or suspect) before or after the change: attested, ended, revoked, or marked suspect by the binding checks. It calls `ingest_allocate_request(org, from, to, reason)` with the union of the old and new ranges.
- **The window.** It ends today (UTC); an unbounded shared range also runs to today. It starts at most 399 days back, the 400-day limit of `alloc_run_begin`.
- **Only when there is something to allocate.** Nothing is queued when the org has no usage cost in the window.
- **One waiting task per org.** A request widens the waiting task's window to the union and adds its reason (`binding:insert`, `binding:update`), so a burst of changes costs one run. A new task waits 20 s before it can be leased.
- **The worker** runs the allocation alone, over the task's window: no connector, no key, no provider call. Database errors that are worth retrying (stale snapshot, taken epoch, lost connection) are retried with the queue's backoff; a refused row fails the task and raises an org-level alert.
- **A failure never undoes the binding.** If queuing fails, the trigger logs a warning; the next sync over those days allocates them again, as before.
- **The app.** While an allocate task touches the period, the FinOps report says so instead of "no owner". It polls, and rebuilds itself when the task finishes. Key ownership says the affected days are re-allocated in the background.

**Who may call what.** `peek_ingest_worker` may execute begin, coverage, eligibility, rows and commit, and nothing else. It still has no table privileges.
- Inside those functions, `alloc_caller_ok(org)` holds the worker to the org of the task it holds a live lease on, in this transaction.
- No API role (`anon`, `authenticated`, `service_role`) may call them.

## Decisions

- **A new `allocation` table, not an in-place change to `cost_assignment`.** The plan says allocation "extends" `cost_assignment`. But the S3 pilot's assignment run, report and client-writable policies depend on `cost_assignment` as it is. `allocation` takes its shape plus the new columns, so the pilot is unaffected.
  - Cost cells come first.
  - Seat charges (seat → person, the S3 method) move here with the engine in W3.4.
  - Credits went to financial adjustments instead (W3.5, [reconciliation.md](reconciliation.md)). Allocation rows stay non-negative; a credit larger than its scope's cost shows as an `unapplied_credit` line of the financial view, not as an allocation row.
- **The conservation key uses a `dimension` column.** v3.2.1 §4.1 keys conservation by target type, but gives each dimension its own Unattributed row. An Unattributed row therefore has to say which dimension it belongs to, so `dimension` carries the spec's target type in that key.
- **Epochs are reserved when the run begins**, so factor rows carry their epoch. A run that doesn't commit rolls back with its epoch, so committed epochs have no gaps.
- **Ambiguous cells are not attributed directly.** If a cell's facts carry more than one scope or key, the cell records none. Eligibility then sees no workspace or key and fails closed.
- **Who can run allocations.** Only the worker, through the functions above, for its leased task's org. Members read all of it.
- **The binding behind a direct row is checked at commit (W3.4).** Checked per statement, the check fired before deleting an organization had cascaded down to its allocation rows, so an org with direct rows could not be deleted. A binding is still never deleted on its own (`principal_binding_no_delete`).
- **No `cell_factor` rows yet.** Factors only matter once there are priced weights and run-level cost (Phase 2). Phase 1 rows are direct or Unattributed and need no factor.
- **The person dimension is by binding only.** Weighting people by Claude Code actor usage needs runtime weights, so it comes with them.
- **Seat charges are a second source kind in `allocation`** (`source_kind = 'seat_charge'`, `charge_id` instead of `cell_key`), allocated to people only. Conservation, completeness and "unchanged since begin" apply per charge as they do per cell. Usage cells and seat charges are summed apart in the run summary (`by_dimension` is cells only; `seat_charges` is its own block).
- **A seat charge whose line names a team goes to Unattributed.** S3 assigned it to the team, but teams are not an allocation target: a team is a roll-up of people (`person.team`), and splitting the charge across the team's people is a rule the spec does not give.
- **Seat credits are not allocated here.** A seat line with a negative effective cost is a financial adjustment (v3.1 §2, W3.5: see [reconciliation.md](reconciliation.md)). The run summary counts them (`credits_not_allocated`).
- **Which run's seat rows are current.** Each run takes every seat charge whose period overlaps its days, so a daily sync re-allocates the month's seat fees with the latest usage. The latest committed epoch that took a charge holds its current split.
- **The S3 pilot is unchanged.** `run_assignment_v0` still writes to `cost_assignment`, and the pilot report reads it until the W4.4/4.5 report moves to `allocation`.

## Not yet

- Priced weights at runtime, and the `cell_factor` rows that go with them (Phase 2 telemetry).
- The pilot report reading seat splits from `allocation` instead of `cost_assignment` (W4.4/4.5).
- Uploading an invoice doesn't start an allocation run; its seat charges are allocated by the next successful sync. `ingest_allocate_request` is the hook for that change.
- Reports pinning an epoch (W4.5), and the ClickHouse replica of `cell_factor` (Phase 2).

## Tests

- `supabase/tests/database/allocation_runs.test.sql` (51, REPEATABLE READ) covers:
  - the price-book version;
  - begin, the cell snapshot, and that credits are not cells;
  - direct writes refused;
  - allocation rows: derived columns, eligibility of direct rows, the binding behind them, dimensions, targets and method rules;
  - conservation at the end of the transaction, uniqueness, and commit completeness;
  - cell factors (epoch, provisional at list price, cells of the run);
  - commit, the summary and the audit;
  - committed runs being final;
  - a provider revision restated at epoch 2 while epoch 1 reproduces;
  - facts changing during a run;
  - a run left open;
  - access.
- `supabase/tests/database/allocation_runs_concurrency.test.sql` (4): two concurrent runs on two real connections. The second waits and fails on the epoch, and the retry commits as epoch 2.
- `supabase/tests/database/scope_day_coverage_isolation.test.sql`: a run refuses to start outside REPEATABLE READ.
- `supabase/tests/database/allocation_engine.test.sql` (25, W3.4) covers:
  - grants;
  - eligibility per cell and dimension (exclusive, shared, no key);
  - rows sent as JSON and refused where W3.3 refuses them;
  - a full run, its summary and audit;
  - a committed run being closed;
  - the deferred binding check.
- `supabase/tests/database/allocation_engine_worker.test.sql` (12, W3.4), as the real worker login over dblink, covers:
  - no run outside REPEATABLE READ or without a bound task;
  - no run or coverage for another org;
  - a whole run as the driver makes it;
  - no table reads;
  - nothing after the task is finished.
- `supabase/tests/database/allocation_seats.test.sql` (32, W3.4) covers:
  - which charges a run takes (dimensions, days, credits, non-seat lines) and the snapshot;
  - the usage basis, which is S3's for the same charge;
  - the row rules (owner, team, unknown owner, people only, charges outside the run, basis required);
  - completeness, commit and the summary;
  - access;
  - a charge edited during the run (40001).
- `src/test/allocation/engine.test.ts`: the spec's worked examples, the edge cases, and seeded property tests over 3,000 random cells:
  - the rows add up to C_u exactly;
  - nothing is negative;
  - each target is within one unit of its exact share and never above `C_u · w / E_pl`;
  - U matches its formula;
  - the result does not depend on input order;
  - the seat rules, and the same properties for seat charges over 3,000 random charges.
- `src/test/allocation/run.test.ts`: the driver's call order, rows (cells and seat charges) and batching, and the adapter's transaction and retry rule.
- `src/test/credentials/worker.test.ts`: allocation after a successful sync; a failed allocation recorded without failing the sync; no allocation for retried or compliance syncs.
  Allocate tasks run the allocation alone (no key, no provider call, no ingest write), with database errors classified as retry or fail. The same is covered in Deno (`services/ingestion-worker/worker_test.ts`).
- `supabase/tests/database/allocation_tasks.test.sql` (24), with the worker login over dblink, covers:
  - the task's shape, and that only triggers can queue one;
  - which binding changes queue days, and the window: to today, widened rather than duplicated, nothing for a proposed binding or an org without cost;
  - leasing with no connector, no envelope and no key-use audit, one per org at a time;
  - finishing: reasons kept, `auth_failed` refused, a failure alerting the org without touching the connector.
- `src/test/finopsReport.test.ts`: the headline while a re-allocation is pending, and which pending tasks touch a period.
