# Financial adjustments and invoice reconciliation (Phase 1 W3.5)

Migration: `supabase/migrations/20270105000000_financial_adjustments.sql`. Spec: v3.1 §2.

Reported usage cost is the **operational** truth: daily, from the provider's cost API, allocated through cells ([allocation.md](allocation.md)). The invoice is the **financial** truth: monthly and final. Every invoice line that is not usage becomes a **financial adjustment** with a category and a treatment. Whatever is left is the **unexplained variance**, which is computed, stored, owned and never spread.

## Tables

| Table | What it holds |
|---|---|
| `financial_adjustment` | v3.1 §2.3. One current row per invoice line that is not usage, plus one current variance row per reconciled invoice. Insert-only: a change is a new revision that supersedes the old row. Adds `charge_id` (the line), `suggested_treatment` and `reason` (the reconciler's proposal), `refunds_charge_id`, and `confirmed_at`. |
| `invoice_reconciliation` | One current row per reconciled invoice: the terms of the equation, the reported basis, the tolerance, the status and the variance owner. A later revision is a **restatement**; old rows are never edited. |
| `charge.charge_type` | New column. The line type the invoice file gave (`discount`, `credit`, `tax`, `usage`, `seat_fee`, …). `charge_category` alone cannot tell a discount from a credit. `pilot_ingest` and the generic invoice adapter now keep it. |
| `billing_account.provider_account_id` | New column. The provider account whose reported usage the billing account's invoices are reconciled against. |
| `organizations` | New settings: `tax_recoverable` (default true), `recon_tolerance_pct` (0.5), `recon_tolerance_floor` (`{"USD": 25}`) and `credit_view` (`gross`). |

Members read both tables. Writes go only through the functions below; no client role has table privileges.

## The flow

1. **`reconcile_propose(org, invoice)`** (owner/admin)
   - If the invoice's billing account isn't linked yet, it is linked to the one provider account whose external id equals the invoice's account id. If there isn't exactly one, it returns `not_linked` and an admin calls `billing_account_link`.
   - It proposes one adjustment for each line that is not usage. A line that already has a current adjustment with the same amount and currency is left alone. A line that has changed gets a new proposal that supersedes the old row and says why.
2. **`adjustment_confirm(org, adjustment, [category], [treatment], [scope])`** (owner/admin, signed in)
   - Confirms the suggestion, or reclassifies the line.
   - Checks that the treatment is allowed for the category and that the scope fits the treatment.
   - Only a seat fee line, or a refund of one, can take a seat treatment.
   - Refuses if the line has changed since the proposal.
3. **`reconcile_close(org, invoice, [variance_owner])`** (owner/admin, signed in)
   - Needs every non-usage line confirmed.
   - Computes the variance, writes it as an `org_level` row, and writes the reconciliation.
   - If the variance is outside tolerance, an owner is required.
   - If nothing has changed it writes nothing. If something has, it writes a restated revision.
4. **`reconciliation_status(org, invoice)`** (members) reports one of:
   - `not_linked`
   - `needs_review`: a line is unproposed, only proposed, or changed since it was confirmed
   - `ready`
   - `stale`: reported usage, the adjustments, the reported basis or the tolerance have changed since the close
   - `reconciled`
   - `reconciled_with_variance`
5. **`financial_view(org, invoice, dimension, [gross|net])`** (members): the reconciled view of one invoice. It refuses an invoice that isn't reconciled or is stale.
6. **`operational_view(org, from, to, dimension)`** (members): reported usage as allocated now, per provider account and currency.

### The review screen (W4.3)

**Data sources → Invoices and contract** (`src/components/ReconciliationScreen.tsx`, owners and admins) runs the flow above. The database decides every rule; the screen shows what it decided.

- The invoice list shows each invoice's `reconciliation_status` badge.
- **Not linked:** the admin picks a provider account and calls `billing_account_link`.
  - From W4.3 (`20270108000000_recon_link_check.sql`), the account must belong to the invoice's vendor: its party is the invoice issuer, or the provider of one of the billing account's lines (a reseller's invoice). Before, any provider account of the org was accepted, so an OpenAI invoice could be reconciled against Anthropic usage.
- **Propose adjustments** calls `reconcile_propose`. It is never automatic (see below), so the button is the primary action while lines are unproposed or changed.
- Each invoice line shows its state (`lineStates` in `src/lib/reconciliation.ts`): usage, not proposed, proposed, confirmed, or changed since confirmation.
  - A proposed line has a category select and a treatment select limited to what `recon_treatment_ok` allows (`ALLOWED`). **Confirm** sends the suggestion as is, or the reclassification.
- **The equation** shows invoice total, reported usage (and its basis), confirmed adjustments, the unexplained variance and the tolerance, from `reconciliation_status.current`.
- **Close** (`reconcile_close`) appears when the status is `ready` or `stale`. A variance owner is required when |variance| > tolerance (`needsOwner`). A stale invoice closes again as a restated revision.
- After an invoice upload, **Upload files** links to this screen.

## The equation (v3.1 §2.4)

Per invoice (one provider account, one currency):

```
invoice_total = Σ reported usage cost (current usage cost facts, billing period, invoice currency)
              + Σ confirmed adjustments that are not in_reported (variance excluded)
              + unexplained_variance
```

- An `in_reported` adjustment explains part of the invoice that is already in reported usage. Examples: a discount the provider reports net of, or a commitment drawdown. It is listed (`in_reported_total`) but not added again.
- Tax is in the sum, because the invoice total includes it, but it is `excluded` from AI spend.
- `reconciled` means |variance| ≤ max(`recon_tolerance_pct` × |total|, the floor for the invoice's currency). Otherwise the status is `reconciled_with_variance`, which needs an owner.
- The database checks the equation on every reconciliation row.

## What the reconciler proposes

| Line | Category | Suggested treatment | Scope |
|---|---|---|---|
| usage (`charge_type` usage, or category Usage) | none (not an adjustment) | — | — |
| seat fee (price component `seat_fee`), ≥ 0 | `seat` | `allocate_with_seats` | the seat fee's offering |
| seat fee < 0 | `credit_service` | `org_level` | org |
| discount | `discount` | `in_reported` if reported usage is `contracted`; otherwise `allocate_with_usage`, with a reason naming the basis | all usage of the account |
| credit | `credit_service` | `org_level` | org |
| tax | `tax` | `excluded`, or `org_level` when the org's tax is not recoverable | org |
| adjustment | `contract_adjustment` | `org_level` | org |
| other purchase (prepaid credit, pool, other) | `contract_adjustment` | `org_level`; the reason asks for a classification | org |
| correction < 0 | `refund` | the original line's treatment and scope, in its service period. A refund of a usage line is spread with that period's usage. | as the original |
| correction ≥ 0 | `contract_adjustment` | `org_level` | org |

Treatments a person may confirm for each category (`recon_treatment_ok`):

| Category | Allowed treatments |
|---|---|
| discount | `allocate_with_usage`, `in_reported`, `org_level` |
| seat | `allocate_with_seats`, `org_level` |
| credit_promotional | `org_level` (the net view spreads it) |
| credit_service, commitment_shortfall, fx | `org_level` |
| revision, commitment_drawdown | `in_reported` |
| refund | any of the five (as the line it refunds) |
| contract_adjustment | `org_level`, `allocate_with_usage` |
| tax | `excluded`, `org_level` |

## The financial view

Rows per dimension. Σ of every row except `excluded` is AI spend excluding recoverable tax; Σ of all rows is the invoice total.

| Row | What it is |
|---|---|
| `usage` | Allocated usage per target, Unattributed included. `not_allocated` is reported usage that no committed run has allocated yet. |
| `seat` | A seat fee's current split to people (person dimension). |
| `adjustment_share` | A target's share of an `allocate_with_usage` adjustment, of a promotional credit in the net view, or of a seat refund. |
| `org_level` | Org-level adjustments. Promotional credits are here in the gross view. |
| `unapplied_credit` | The part of a negative adjustment beyond its scope's cost, so no target goes below zero. Also a negative adjustment whose scope has no usage. |
| `unapplied_adjustment` | A positive adjustment whose scope has no usage. |
| `allocation_gap` | Allocated usage above current reported usage. Re-run the allocation. |
| `seat_gap` | Seat fee money that no committed run has allocated. |
| `not_in_dimension` | Seat money, in a dimension other than person. |
| `variance` | The unexplained variance, with its owner. |
| `excluded` | Recoverable tax. |

**Spreading:**
- The denominator is all allocated usage in scope over the adjustment's service period, **including Unattributed and `not_allocated`**. Instrumented targets therefore don't absorb discounts meant for uninstrumented traffic.
- Largest remainder at max(2, the amount's significant scale). Ties go to the lower target id, then Unattributed, then `not_allocated`. This is the engine's rule, computed exactly with integer division.
- A usage scope may filter by `model` (provider model ids) and `workspace` (the provider's workspace ids).

**The worked example (v3.1 §2.5)** is the first test:
- Support, Coding, Sales and Unattributed reconcile to 3,800 / 2,850 / 1,425 / 1,425.
- At org level: promotional −300, SLA −50, variance +17.40.
- AI spend is 9,167.40; tax 1,656.00 is excluded.
- The net view spreads the promotional credit −120 / −90 / −45 / −45.

## Decisions (flagged in the PR)

- **A proposal never counts.**
  - Its `treatment` is `org_level` and the suggestion is kept in `suggested_treatment`.
  - Only confirmed rows enter the equation or the views. This keeps v3.1's check (`allocate_with_usage` only when confirmed) exactly as written.
- **One provider account per invoice, by an explicit link.**
  - The link is made automatically only on an exact external-id match.
  - It can't be changed once the account's invoices have a reconciliation.
- **Credits are proposed as service credits.**
  - An invoice file doesn't say whether a credit is promotional. The conservative default never reaches agents; a person reclassifies it as `credit_promotional`.
- **Tolerance floor per currency.**
  - The USD 25 floor applies to USD invoices. Other currencies get the percentage only until the org sets a floor for them (`{"EUR": 25}`).
  - No FX conversion is assumed.
- **Unapplied credit is a view line, not an allocation row.**
  - Allocation rows stay non-negative and conserve their cell or charge. A credit larger than its scope shows up only in the financial view.
- **Seat fees are allocated by the allocation run** (W3.4), and the view reads those rows. A seat refund is spread over the refunded charge's current seat rows.
- **The reported basis is part of the reconciliation's inputs.** If it changes (for example, a re-sync now reports list prices), the reconciliation becomes stale, because discount treatment depends on it.

## Not yet

- **Monthly close producing a `report_snapshot`:**
  - §2.6 says a month closes when its invoice is reconciled. The reconciliation row (and its restatements) is that event.
  - The snapshot itself belongs to the W4.4 report.
- **Reconciliation needs a provider account.**
  - An invoice with no connected provider account can't be reconciled here; seat-only ChatGPT Business is one example.
  - Those invoices stay on the S3 path (`build_pilot_report`).
- **Proposals are not automatic.** Uploading an invoice doesn't call `reconcile_propose`; the admin presses **Propose adjustments** on the review screen.
- **The review screen doesn't show the financial view** (`financial_view`, gross or net) or the operational view. Spend verification and the W4.4 report are where those figures are read.
- **Only Anthropic accounts can be linked**, because Peek connects only to Anthropic today. Other vendors' invoices stay `not_linked` (the demo's OpenAI invoice is one).
- **Not handled by the reconciler:**
  - `revision` (re-sync, then re-allocate) and `fx` lines are never proposed. Both categories exist and can be confirmed.
  - Usage facts in a currency other than the invoice's are counted (`other_currency_facts`) but not converted.
- **One invoice per account and period is assumed.**
  - Each invoice is reconciled against all reported usage in its billing period.
  - Two invoices for the same account and month would each count that usage.
- **Cost API rows that are not usage** (`is_usage = false`: credits the provider reports) are not used; the invoice's credit lines are the authority.
- **The golden reconciliation against a real org's invoice** (week 7 gate) needs the PoC P5 data.

## Tests

- `supabase/tests/database/financial_adjustments.test.sql` (76):
  - the worked example end to end;
  - proposals and their reasons;
  - insert-only rows, confirmation rules and access;
  - the variance row and tolerance, and restatement with an owner;
  - seat fees, a seat refund, a usage refund capped at its scope, and unapplied credit;
  - a discount with no usage in scope;
  - an `in_reported` discount with contracted usage;
  - an edited line;
  - the operational view;
  - the split helper.
- `src/test/pilot/pilotImport.test.ts`: the adapter keeps `charge_type`.
- `supabase/tests/database/recon_link_check.test.sql` (7): a provider account of another vendor is refused; direct and reseller invoices link; only accepted links are audited; analysts can't link.
- `src/test/reconciliationUi.test.ts` (9): line states, the owner rule, the allowed treatments, and the contract form's payload, mapping and price history.
