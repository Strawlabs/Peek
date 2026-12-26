# The AI FinOps report (Phase 1 W4.4)

**Verify → AI FinOps report** (`src/components/FinopsReportScreen.tsx`) shows what AI usage cost in a period, where it went, how much of it Peek can attribute to an owner, and what to do next. Any member can read it.

- Migration: `supabase/migrations/20270109000000_finops_report.sql`.
- Spec: target architecture v3.2 P1 (journey, report contents, next-step rules), amended by v3.2.1 §4 (one allocation set per dimension, coverage per dimension, the union headline).

## One function builds the report

`finops_report(org, from, to)` returns the whole report as JSON (`version: finops-v1`). It is read-only and takes at most 367 days. W4.5 will freeze this JSON into a report snapshot. The page lays it out and adds words (`src/lib/finopsReport.ts`), but never computes a figure.

| Section | What it holds | From |
|---|---|---|
| `summary` | Reported spend (usage and other), the comparison period and its change, billed spend of reconciled invoices, estimated seat cost, explained and unexplained spend | `cost_fact`, `invoice` + `reconciliation_status`, `spend_view_snapshot`, allocation |
| `trends` | Daily spend and tokens in the period; weekly spend (ISO weeks, the period's days only); spend by month for the last 12 months; the **run-rate** for a month in progress | `cost_fact`, `usage_fact` |
| `breakdowns` | Spend (and tokens where the usage fact carries the same dimension) by provider, model, product, service tier, workspace and API key. Application and person come from the current allocation, each as its own view. | `cost_fact`, `usage_fact`, `allocation` |
| `tokens` | Input, output, cache read, cache write (5 min, 1 hour, and total), requests | `usage_fact` |
| `models` | Per model: spend, list amount, effective rate (reported ÷ list), cache-read share of input, output share of all tokens | `cost_fact.list_amount`, `usage_fact` |
| `coverage` | Attributed spend and share per dimension, the overall share (union by cell), spend not allocated yet, the top unattributed keys and workspaces and when each became bound | `allocation`, bindings |
| `pricing` | Whether each model used has a price-book entry for the period; spend by `reported_basis` | `price_entry`, `cost_fact` |
| `reconciliation` | Every invoice overlapping the period, with its status, variance and owner | `reconciliation_status` (W3.5) |
| `months_without_invoice` | Whole months in the period that have ended, with reported spend on a provider account and no invoice for it | `cost_fact`, `invoice` |
| `freshness` | Per connector: complete-through, Anthropic data as of, last sync, adapters that aren't available and why; other currencies; known gaps | `connector`, `sync_run` |
| `next_steps` | The v3.2 P1 rules, each with the spend it would explain | all of the above |

## Rules the report keeps

- **Dimensions are never summed** (v3.2.1 §4.1). Application and person coverage are each a share of reported usage spend. A cell attributed in both counts in both, so the two can add up to more than 100%.
- **The headline uses the union.** *"Peek can explain $X (p%) of your $T November 2026 AI spend. $U (q%) is not attributed…"*
  - Explained spend is, per cell, the larger of its application and person attributed amounts.
  - In Phase 1 a cell is attributed whole or not at all, so this equals the spec's Σ C_u · [attributed in ≥ 1 dimension].
  - With partial attribution (Phase 2 priced weights) it is the conservative choice. The spec's formula would count a partly attributed cell as fully explained.
- **Only current allocations count.** A cell is allocated in a dimension only if its latest committed run's rows still add up to the cell's current cost. A new cell, or one revised since its run, is **not allocated yet**: it is shown separately and never explained. The report names the latest committed `alloc_epoch`.
- **One currency.** The report uses the currency with the most reported spend in the period. Facts in other currencies are counted in `freshness.other_currencies`, not converted.
- **The comparison period:**
  - When the period is whole calendar months: the same number of months just before (month on month).
  - Otherwise: the same number of days just before.
  - A month in progress is compared with the same number of days at the start of the comparison period, not with the whole of it.
- **Run-rate:** only for a month in progress. Spend so far ÷ days of data × days in the month. Labelled *projection*; it is not a forecast.
- **Billed spend:** the totals of invoices that overlap the period and are reconciled, in the report's currency. It is shown next to reported spend, never added to it.
- **Estimated seat cost:** the early spend view's latest snapshot for each month of the period (`totals.estimated`): seat count × seat price, never invoice money. The report doesn't compute seat estimates itself. If no snapshot exists the card says *Not computed* and links to Spend overview.

## Next-step rules (v3.2 P1)

| Rule | Fires when | Amount |
|---|---|---|
| `bind_unbound` | A key with no live binding (direct, or covered by a workspace binding) carries more than 2% of usage spend unattributed. Or a workspace does, through spend that reports no key. | The unattributed spend of those keys and workspaces, with the explained share before and after |
| `split_shared_key` | A key is shared (active shared bindings) by two or more applications in the period | The key's spend |
| `add_contract_terms` | A Claude Enterprise connector exists and there is no Anthropic order form | none (seat cost is unknown) |
| `upload_invoice` | A whole month in the period has ended, with reported spend on a provider account and no invoice for it. An invoice counts if it is linked to the account, issued by the account's vendor, or has a line that vendor provides. | That month's reported spend |
| `claude_code_telemetry` | Claude Code spend in the period. Computed but not shown (`shownSteps`) until Peek can read that telemetry | The Claude Code spend |
| `agent_keys` | Always, until Phase 2 | none |

A key that is bound, but whose binding starts after some of its spend, is not a "bind" step. Its row in coverage says *Bound from …: earlier days stay unattributed*.

## Decisions

- **Effective rate uses the provider's list amount** (`cost_fact.list_amount`), on the rows that report both a reported and a list amount. Phase 1 has no `cell_factor` rows (allocation.md), and the Anthropic cost report gives the list amount directly. The price book is reported separately, as coverage.
- **Spend that isn't usage** (credits the provider reports, `is_usage = false`) is in reported spend but not in the coverage denominator. Coverage is a share of usage spend, because only usage is allocated. A gap line says so when it applies.
- **Labels:**
  - Keys use their Admin API name and hint (W4.2 listing), else the provider's key id.
  - Workspaces use their name, else their id.
  - Spend with no key or workspace is labelled as such.

## Not yet

- **Uploaded usage files** (Claude Team spend CSV, ChatGPT workspace exports) are in Spend verification (`build_pilot_report`), not in this report. `cost_fact` is written only by the Anthropic API sources. A gap line in the report says so.
- **Price book:** nothing seeds `price_entry`, so every model shows as *not in the price book* until prices are loaded. Reported cost is unaffected.
- **Seat estimates** need a Spend overview snapshot for the month (see above).
- **Snapshots, PDF and the emailed link** are W4.5. Until then the report is always built live.
- **Real-org check.** The report has only been read against the local mock data. The golden check against a real organisation still needs the PoC P5 data.

## Tests

- `supabase/tests/database/finops_report.test.sql` (29):
  - coverage per dimension and the union on cells attributed in both dimensions (v3.2.1 T10);
  - a cell that is not allocated yet, and a revised cell, are not explained;
  - breakdowns add up;
  - the effective rate;
  - every next-step rule, including the invoice removing the upload step;
  - the run-rate and the like-for-like comparison for a month in progress;
  - access (a viewer reads; an outsider can't) and period checks.
- `src/test/finopsReport.test.ts` (8): periods and their labels, the headline, and the text of each next step.
