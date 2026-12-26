# S3 implementation: file-first pilot

**Goal:** run one pilot customer from files, in Postgres, with report totals that match their invoices to the cent.

**Exit gate (from the execution plan):**
- report totals match the invoices to the cent
- unassigned share is ≤ 20%
- the report is delivered within 5 working days of the data arriving
- the customer names at least one decision the report changes

The report computes the first two itself (`gate` in the snapshot). The last two are measured by people.

Builds on S1 (`20261201000000_tenant_isolation.sql`): every new table uses `is_org_member` / `has_org_role`.

## What was built

| Layer | Tables | Notes |
|---|---|---|
| L0 evidence | `raw_manifest`, bucket `pilot-files` | One row per uploaded file (sha256, schema version, errors, warnings). A file loads once per org. Rejected files are kept with their errors. The bucket is private; objects live under `<org_id>/…`; members read, owners/admins upload, nobody overwrites or deletes. |
| L1 commercial | `party`, `billing_account`, `contract`, `offering`, `price_component`, `entitlement` | `price_component.type` is limited to `seat_fee`, `included_pool`, `prepaid_credit`, `usage_rate`. Until an order form arrives, one contract per billing account is derived from its invoices (`source = 'derived_from_invoice'`). |
| L2 charges | `invoice`, `charge` | FOCUS columns: `billed_cost`, `effective_cost`, `list_cost`, `contracted_cost`, `charge_category`, `charge_class` + `corrects_charge_id`, pricing and consumed quantity/unit, `billing_currency`, issuer/provider/publisher parties, `origin`, `spend_identity`, `revision`. S3 has no amortisation, so `effective_cost = billed_cost`. |
| L3 consumption | `consumption` | Daily grain only (other grains get their own tables). `NULL` = not reported; `0` = reported as zero. `reported_cost` is the vendor's own figure: a measure, never money. Re-sent rows are skipped if identical, or become a new `revision` with the old row `superseded_by` it. |
| Identity | `person`, `identity`, view `unmatched_identity` | People come from the seat inventory. Provider identities are matched to people by email, including identities seen before the person existed. |
| L4 assignment | `cost_assignment` | Methods `direct`, `proportional`, `unassigned`, each row stamped with `run_id` and `calc_version`. |
| L5 semantics | `report_snapshot`, `audit_events` | Snapshots are never edited; a new one `supersedes_id` the old. Audit events are append-only and hash-chained per org (`verify_audit_chain`). |

Every table has `org_id` → `organizations`, a `(org_id, id)` primary key and composite foreign keys, so a row can never point at another tenant's row, even with a known id. All money is `numeric`, and every amount has a currency column next to it.

### Conservation invariants
Both are `DEFERRABLE INITIALLY DEFERRED` constraint triggers, so a whole load or run is checked at commit:
1. For each invoice, the `billed_cost` of its charges sums to `invoice.total`, in the invoice currency.
2. For each charge and assignment run, `assigned_cost` sums to the charge's `effective_cost`.

The RPCs also check both before returning, so the analyst gets a readable error.

### Import pipeline
`supabase/functions/_shared/pilot/` is plain TypeScript, shared by the edge function and the Vitest suite:
- `csv.ts`: an RFC 4180 reader. Handles quotes, embedded newlines, a BOM, CRLF, and `,` `;` or tab delimiters.
- `xlsx.ts`: a dependency-free `.xlsx` reader (zip and `DecompressionStream`). Supports shared and inline strings, Excel serial dates and the 1904 date system, and caps the size of each part.
- `schema.ts`: matches headers against a versioned schema (`<id>.v<n>`), with aliases, skips title rows above the header, and validates cells by type.
- `decimal.ts`: money stays a decimal string, summed as a scaled `BigInt`.
- `adapters.ts`:

| Kind | Schema | Produces |
|---|---|---|
| `generic_invoice_csv` | `generic_invoice.v1` | invoices + lines; rejects files where lines ≠ total, positive credits, or seat lines with no tool |
| `claude_team_spend_csv` | `claude_team_spend.v1` | consumption (tokens; spend kept as a measure) |
| `chatgpt_workspace_users_csv` | `chatgpt_workspace_users.v1` | consumption (messages); daily cadence only |
| `seat_inventory_csv` | `seat_inventory.v1` | people, identities, entitlements; CSV or XLSX |

`supabase/functions/pilot-import` takes `multipart/form-data` (`org_id`, `kind`, `file`, optional `sheet`). It stores the original in `pilot-files` and calls `pilot_ingest`, all as the caller.

**Invoices are the authority.** `pilot_ingest` refuses a usage file for a vendor with no invoice loaded. A seat inventory may load first (since `20261227000000_early_spend_view.sql`): the vendor's first invoice adopts its billing account. See [early-spend-view.md](early-spend-view.md). Re-loading an invoice number is refused: changes arrive as `Correction` lines (`corrects_invoice_number` and `corrects_line_number`) on a later invoice.

### Assignment v0 (`run_assignment_v0(org, period_start, period_end)`, `assign-v0.1`)
For each charge on an invoice whose billing period starts in the range:
1. **direct:** the line names `owner_email` of a known person, or an `owner_team`.
2. **proportional:** a `seat_fee` line is split across people by their share of `consumed_quantity` for that tool and vendor in the charge period. The share used by identities matched to no person stays `unassigned`. Usage in more than one unit, or no usage at all, makes the charge `unassigned`.
3. **unassigned:** everything else (tax, unknown owners, lines with no rule).

Amounts are split by largest remainder at the charge's own scale (at least cents), with ties broken by person id. The same inputs always give the same rows, and a charge's rows always add up to the charge.

### Report (`build_pilot_report(org, start, end, run_id, unit_name, unit_count, unit_team)`)
Writes a `report_snapshot` (`peek.pilot_report.v1`, with a `content_hash`) containing:
- totals and per-invoice reconciliation
- spend by vendor (invoice issuer) and by model maker (publisher)
- spend by tool, by team, and by team × tool
- spend by method
- idle seats: an explicit zero or no rows counts as idle; rows with a `NULL` measure don't. Seats with no usage file at all are listed as `no_usage_data`.
- unassigned cost and share
- coverage: spend on tools that have usage data, and the identity match rate with the list of unmatched identities
- one unit metric, marginal (usage charges) and fully loaded (all charges), per business unit
- the `gate` booleans

The report refuses periods with more than one currency, because S3 has no FX.

## Running a pilot
1. Upload the invoices (`generic_invoice_csv`), one file or several.
2. Upload the seat inventory (`seat_inventory_csv`).
3. Upload the provider exports (`claude_team_spend_csv`, `chatgpt_workspace_users_csv`).
4. Check `unmatched_identity` and fix the people list if needed, then re-upload it.
5. Run `select run_assignment_v0('<org>', '2026-10-01', '2026-10-31');`
6. Run `select build_pilot_report('<org>', '2026-10-01', '2026-10-31', '<run_id>', 'tickets resolved', 400, null);`

## Demo pages
- **Pilot Import** (owners and admins) uploads files through `pilot-import` and lists loaded files and unmatched identities.
- **Pilot Report** (every member) runs assignment and the report, and shows `pilot_conservation_check` pass or fail per invariant. The money shown always comes from the snapshot; the browser never adds amounts.
- See `docs/demo/local-demo.md`.

## Also in this change
- The demo seeding in `StateContext.tsx` and the Settings "Reset Simulation Data" action are removed. S1's owner-only `requests_delete` policy is dropped.
- The browser-side `AIUsageNormalizer.parseCSVImport` is removed.
- CI runs on PRs into `claude/**` branches (stacked PRs), and skips `supabase/functions/_shared` when it checks that each function has an entry point.

## Not built (by design)
- **Not built:** live provider APIs, KMS, ClickHouse, FX, amortisation, the rating engine (S4), `credit_lot`, `sku` and `sku_price`, and a UI for uploads, analyst mapping or the PDF.
- **Emails are stored in plain text, scoped by RLS.** The `email_hmac` in the design waits for KMS (S6).

## Assumptions to check against the pilot's real files
- The Claude Team spend and ChatGPT workspace layouts are our reading of the docs, not real exports. If the real files differ, add a `v2` schema; don't edit `v1`.
- The ChatGPT export is assumed to offer a daily cadence. If it doesn't, add a weekly consumption table rather than spreading weekly totals over days.
- Vendor and tool names are matched through the alias lists in `adapters.ts` (`canonicalVendor`, `canonicalTool`). The invoice, seat and usage files must resolve to the same names.
