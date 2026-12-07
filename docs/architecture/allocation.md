# Allocation runs, epochs and conservation (Phase 1 W3.3)

An **allocation run** splits each reconciliation cell's usage cost across applications, people (and, from Phase 2, agents), with whatever can't be attributed shown as **Unattributed**. W3.3 is the storage and the guarantees; the engine that computes the rows is W3.4.

Migration `20270102000000_allocation_runs.sql`. Spec: Phase 1 plan W3.3; v3.2 C3 (epochs, cell factors); v3.2.1 §1.1 (run order), §4.1 (one allocation set per dimension); v3.1 §3 (C_u, the factor, flags, conservation); v3 §8.2 (versioning on each row).

## Tables

| Table | Holds |
|---|---|
| `alloc_run` | One run: day range, the dimensions it allocates, `calc_version`, `price_book_version`, its epoch, status (`running` → `committed`), a summary. |
| `alloc_cell` | The run's cells, snapshotted by the database when the run begins: the cell's usage cost **C_u** (Σ current usage cost facts in the cell; credits and refunds are not usage), its day, key and scope (NULL if absent or ambiguous), the highest cost revision, and the facts it came from. |
| `cell_factor` | Insert-only factors per `(cell, epoch_from)`: `f`, `E_pl`, `W`, the denominator used, and per-category multipliers `g_k = f · p_k` (fine token categories, coarse input, per-unit), status `closed` or `provisional` (`f = 1`, list price). Written only when a cell's factors change. |
| `allocation` | The output: per run, cell and **dimension**, one row per target and at most one Unattributed row, with `method` (`direct_1to1`, `priced_weight`, `priced_weight_coarse`, `unattributed`), `flag`, weight, factor, denominator, the binding behind a direct row, the rounded and unrounded amount, confidence, and the versions (`calc_version`, `price_book_version`, `source_revision`). |
| `alloc_epoch` | One row per committed run: the org's next epoch, and the telemetry and dedupe watermarks it used (Phase 2). |

`price_book_version()` is a hash over the price book; it changes whenever a price is added or its range closed.

## A run

One transaction, under REPEATABLE READ, so cells, coverage and allocation all read one snapshot:

1. `alloc_run_begin(org, from, to, dimensions, calc_version)`. It reserves the next epoch, records the price-book version, and snapshots the cells.
2. `prepare_scope_day_coverage(org, run, from, to, dimension)` once per dimension (W3.2).
3. The engine writes `cell_factor` and `allocation` rows. For each cell it uses `direct_target_for_cell`, and falls back to priced weights or Unattributed.
4. `alloc_run_commit(org, run, telemetry_watermark, dedupe_watermark)`. It records the epoch and audits the run (`allocation.committed`).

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

## Decisions

- **A new `allocation` table, not an in-place change to `cost_assignment`.** The plan says allocation "extends" `cost_assignment`. But the S3 pilot's assignment run, report and client-writable policies depend on `cost_assignment` as it is. `allocation` takes its shape plus the new columns, so the pilot is unaffected.
  - Cost cells come first.
  - Seat charges (seat → person, the S3 method) move here with the engine in W3.4.
  - Credits (`unapplied_credit`) move here with financial adjustments in W3.5.
- **The conservation key uses a `dimension` column.** v3.2.1 §4.1 keys conservation by target type, but gives each dimension its own Unattributed row. An Unattributed row therefore has to say which dimension it belongs to, so `dimension` carries the spec's target type in that key.
- **Epochs are reserved when the run begins**, so factor rows carry their epoch. A run that doesn't commit rolls back with its epoch, so committed epochs have no gaps.
- **Ambiguous cells are not attributed directly.** If a cell's facts carry more than one scope or key, the cell records none. Eligibility then sees no workspace or key and fails closed.
- **Who can run allocations.** Nobody can start or commit a run, or write these tables, until the engine role gets its grants in W3.4. Members read all of it.

## Not yet

- The engine: the factor `f = C_u / max(E_pl, W)`, largest-remainder rounding, and the zero-price, missing-price and over-coverage rules, with property tests (W3.4).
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
