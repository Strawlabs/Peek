# Early spend view: provisional and estimated spend before the invoice

Migration `20261227000000_early_spend_view.sql`; screen **Verify → Spend overview** (`src/components/SpendViewScreen.tsx`).

Customers see their AI spend from the first sync, before any invoice arrives. The invoice stays the only source of billed spend. Until it arrives, Peek shows two other kinds of figure, each labelled for what it is. Once it arrives, they are replaced and the difference is recorded.

## Three kinds of figure, never added together

| Kind (`evidence_class`) | What it is | Source (`source`) | Shown as |
|---|---|---|---|
| `billed` | A financial fact: invoice charges | `invoice` (from `charge` and `invoice`) | **Billed** |
| `provisional` | A measurement reported by the provider, not billed | `anthropic_cost_api` (`cost_fact` rows where `is_usage`) | **Provisional** |
| `estimated` | Peek's calculation: seat count × seat price | `seat_inventory` (entitlements) or `anthropic_enterprise_seats` (Enterprise analytics) | **Estimated** |

- The three are kept in separate columns of the snapshot totals (`totals -> class -> currency`), separate cards on screen, and are never summed. CHECK constraints on `spend_view_line` tie each class to its allowed sources. Only an `estimated` line may have no amount (a seat with no known price).
- Early figures never create `charge` rows or touch the ledger, allocation or reports. They live only in `spend_view_*`.

## Precedence: no double counting

For each vendor and month:
1. **The vendor has an invoice for the month** (`billing_period_start` inside the month): only `billed` lines are built for it. Cost API rows and seat estimates for that vendor are left out entirely.
2. **No invoice yet:**
   - one `provisional` usage line per connected Anthropic organization, the sum of `cost_fact.amount` (post-discount, pre-credit) for the month;
   - `estimated` seat lines.

A deferred constraint trigger (`spend_view_line_exclusive`) refuses a snapshot that has both billed and early lines for the same vendor, so the rule holds even if the builder is wrong.

Negative cost rows (credits reported by the API) are not counted. The snapshot notes record their total as "reported but not counted", and the screen shows them in an alert.

## Seat estimates

**Count:**
- With a seat inventory file: people holding a seat at any time in the month, per tool, plan and seat type.
- Otherwise, for Claude Enterprise only: `assigned_seat_count` on the latest day reported in the month. This is used only when no seat inventory covers `claude_app`. The API does not report the plan.

**Price** (`spend_view_seat_price`), first match wins:
1. **Price book (`seat_price`):** an owner or admin enters it, with basis `contract` or `published_list` and a required source note, such as the order form section or the pricing page and the date it was read. The most specific plan and seat type in force during the month is used. Prices are never edited: they are retired and replaced. Both actions are audited.
2. **The vendor's last invoiced seat rate** (`last_invoice_rate`), from the latest `seat_fee` charge. When the plan is unknown, it is used only if every plan had the same rate.
3. **No price:** the seats are counted, the amount is left empty, and a note says why. Peek never invents a price.

## Data source, pricing basis and freshness

Each line carries:
- `source` and `source_ref`: invoice numbers, connector name and id, day count, list amount and last sync time.
- `price_basis` and `price_ref`.
- `data_through`: the last day of data covered.
- `as_of`, whose meaning depends on the source:

| Source | `as_of` means |
|---|---|
| invoice | when the invoice was loaded |
| Anthropic cost API | the provider's own "data refreshed" time (`connector.complete_through`); the last Peek sync is in `source_ref.last_sync_at` |
| seat inventory | when the file was loaded |
| Enterprise analytics | when Peek stored that day's summary |

## Snapshots and history

`build_spend_view(org, month)`:
- owner or admin only
- runs when the overview is opened or refreshed
- builds the lines and hashes their content
- if nothing changed since the latest snapshot, returns it
- otherwise inserts a new `spend_view_snapshot` that points to the previous one (`supersedes_id`)

Snapshots, lines and reconciliations are append-only. A trigger refuses UPDATE and DELETE, except when the org itself is deleted.

## Reconciliation when the invoice arrives

`spend_view_reconcile` runs from a deferred trigger at the end of the transaction that loads an invoice, and again on every build. For each invoiced vendor it does the following:
1. Takes the **latest snapshot that showed early figures** for that vendor.
2. Compares it with the vendor's billed charges, by category (usage, seats, tax, credits and adjustments, other) and currency, and writes one `spend_view_reconciliation` row per pair:
   - the early class and amount
   - whether every early line was priced (`early_complete`)
   - the billed amount
   - `variance = billed − early` and `variance_pct = variance / early × 100`
   - the invoice ids
3. Keys each comparison by a hash of the invoice set. Re-running changes nothing, while a later invoice for the same month (a credit note, for example) adds a new comparison and keeps the earlier one.

## Seats before invoices

The seat inventory may now load before any invoice:
- `pilot_seat_vendor` creates the vendor and a default billing account with no currency yet.
- The vendor's first invoice adopts that account and sets its currency.

Usage files still need an invoice first, because their rows are matched to invoice charges.

## Limitations

- **Calendar months only.** Invoices are matched to a month by `billing_period_start`.
- **Anthropic only, for provisional usage.**
  - Provisional usage comes from the Anthropic cost API only. Other vendors show seats until their invoice arrives.
  - Vendors are matched between connectors and invoices by party name (`connector.provider = lower(party.name)`), after the importer's vendor aliases.
- **No currency conversion.** Totals are per currency.
- **No early snapshot, no comparison.** An early snapshot exists only if an owner or admin opened or refreshed the overview before the invoice was loaded. There is no scheduled build yet, and without an early snapshot there is nothing to compare when the invoice arrives.
- **Plan unknown for Enterprise analytics seats.** The estimate uses a plan-agnostic price, or the last invoiced rate when all plans share it.
- **Reported cost is not the bill.** It is post-discount and pre-credit, and Anthropic revises it for about a week after month end. The variance shows how far apart they ended up.
