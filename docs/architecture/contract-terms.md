# Contract terms (Phase 1 W3.6)

Migration: `supabase/migrations/20270106000000_contract_terms.sql`.

**The form (W4.3)** is the *Contract terms* panel on **Data sources → Invoices and contract** (`src/components/ReconciliationScreen.tsx`). It lists every order form with its full price history (`priceHistory`) and creates or amends one through `contractPayload` (`src/lib/reconciliation.ts`), which checks the fields before `contract_terms_save` checks them again. On amend, vendor, account and term start are fixed; a changed price needs the date it starts, and lines can't be removed.

A customer's order form goes into the existing S3 commercial tables. No new store is added.

| Term | Where it goes |
|---|---|
| Term start / end, auto-renew, payment terms | `contract` (source `order_form`), on the vendor's billing account |
| Commitment (amount, currency) | `contract.commit_amount`, `commit_currency` |
| Seat price per tool and plan | an `offering` (`seat_plan`) with a `seat_fee` price component per `seat_month` |
| Usage discount % per tool | an `offering` (`api`) with a new `usage_discount` price component (`rate` = percent, unit `percent`, no currency) |

## Functions

**`contract_terms_save(org, terms)`** (owner or admin):
- **Creating:** omit `contract_id` and the function creates the order form.
- **Amending:** pass `contract_id`. The start date can't change; a different start is a new order form. There is one order form per account and start date.
- **Seat and discount lines are upserted.** A line that isn't sent is left as it is.
- **Price history is kept:**
  - A new price closes the previous one the day before it starts.
  - Sending a price that hasn't changed adds nothing.
  - A price may not start before the latest one, and must start inside the term.
- **Audited** as `contract.terms_saved`.

**`contract_terms(org)`** (members): every order form with every price, history included. The W4.3 form reads it.

## Estimated seat cost

The early spend view ([early-spend-view.md](early-spend-view.md)) prices a seat count from one of three sources, tried in order:

1. **The seat price book** (`seat_price`). This is the customer's explicit override.
2. **The order form in force for the month**, labelled with basis `contract` and a note such as *estimated from contract (order form from 2026-10-01, price from 2027-01-01)*.
   - If the seat count has no plan (an Enterprise API seat count), the contract price is used only when every plan has the same price.
3. **The vendor's last invoiced seat rate.** Only invoice-derived contracts count, so an order-form price is never mislabelled as an invoiced rate.

These lines stay `estimated`: they are never charges and are never added to invoice money.

## Not yet

- **The reconciler doesn't use the contract yet.**
  - A contracted discount % could check a discount line against usage.
  - A commitment could drive `commitment_drawdown` / `commitment_shortfall` proposals.
  - Today a person classifies those lines at confirmation ([reconciliation.md](reconciliation.md)).
- **Removing a seat line.** End it with `term_end`, or a later price, until the form needs a delete.
- **Prepaid-credit and included-pool terms.** They stay invoice-derived (S3).

## Tests

`supabase/tests/database/contract_terms.test.sql` (27): saving, amending and price history; validation; access; and the estimate's three sources and their order.
