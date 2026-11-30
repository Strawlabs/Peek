# Peek data model: the multi-tool AI billing problem

**Status:** design challenge and revised proposal, 2026-11-30. It replaces the money tables (`billing_records`, `seat_inventory`, `allocation_runs`) in `db-schema-postgres.mmd`. The new commercial and charge layer is drawn in `db-schema-billing.mmd`.

## 1. Verdict on the current model

The model in `db-schema-postgres.mmd` and `db-schema-clickhouse.mmd` handles **one provider at a time** well. It breaks once one customer pays for AI through several tools, contracts and resellers at the same time, which is the normal case. Its failures:

| # | Failure | Why the current model can't express it |
|---|---|---|
| 1 | **The same model is paid for through several invoices.** One engineer uses Claude Sonnet through a Claude Team seat, Cursor's included pool, GitHub Copilot credits, and an internal agent on Bedrock. | `provider` is a single column, so the model maker, the tool, and whoever invoices are mixed together. "Spend on Anthropic models" and "spend with Anthropic" can't both be answered. |
| 2 | **There are about ten pricing mechanisms, not two.** | `billing_records.line_type` has six values and carries no pricing rules. There's nowhere to say "included pool of X, then overage at Y", "prepaid credits expiring in 12 months", or "PTU reservation covering N units". |
| 3 | **Units don't match.** Tokens, requests, credits, AI credits, PTU-hours, seats, messages, sessions. | Facts hold tokens and credits as fixed columns. There's no pricing unit, consumed unit, or conversion with provenance. |
| 4 | **Cash, accrual and amortised views are different numbers.** An annual prepay is paid once and used monthly. Buying credits is cash, but using them is cost. | The model has one `amount`. Counting both a credit purchase and its use double-counts the money. |
| 5 | **Usage isn't money until a rule turns it into money.** Usage inside an included pool costs a share of the seat fee. Usage over the pool is billed at a rate. | Allocation is one proportional rule run after the fact. There's no rating step that walks usage through the contract. |
| 6 | **Billing hierarchies don't match.** GitHub (enterprise → org → cost centre), Azure (subscription → resource group → deployment), AWS (payer → linked account), Cursor (team), Anthropic (org → workspace → key), OpenAI (org → project → key). | There's only a flat `workspace_id`. Nothing models a billing account tree, so cost centres and resellers can't be represented. |
| 7 | **The same person has many identities.** A GitHub login, a Cursor email, a Claude email, a ChatGPT email, an SSO subject, plus shared keys and service accounts. | `identity_map` covers one actor per row and assumes an email match. There's no merge or split history and no record of evidence for each link. |
| 8 | **Double-count paths go beyond overlapping APIs.** Cloud marketplace purchases, corporate-card expense claims, gateway logs that duplicate provider usage, and resold usage. | `source_precedence` only ranks sources within one provider. It can't spot the same spend arriving from two different vendors. |
| 9 | **Billing cycles, proration and corrections.** Each vendor uses a different anchor day. Seats added mid-cycle are prorated. Credit notes reverse earlier lines. | Periods are dates with no cycle anchor, there's no proration, and corrections overwrite instead of reversing. |
| 10 | **There's no conservation rule.** | Nothing proves that allocated money adds up to billed money, or that every billed dollar is either assigned or explicitly unassigned. |

## 2. The real-world billing mechanisms the model must cover

| Mechanism | Examples (verify per contract) | What has to be modelled |
|---|---|---|
| Flat seat | ChatGPT Business and Enterprise seats, Claude Team Standard | Seat count, seat type, proration, annual vs monthly, cycle anchor |
| Seat with an included usage pool, then overage | Cursor Teams (included usage, then on-demand at API rates)<br>Claude Team / seat-based Enterprise (usage credits after included limits)<br>GitHub Copilot (included credits, then budgeted extra usage since 2026-06-01) | Pool size, pool unit, whether the pool is shared or per seat, what happens at reset, drawdown order, overage rate |
| Prepaid credits with an expiry | Claude Team usage credits (12-month expiry, non-refundable)<br>Self-serve Claude Enterprise pool<br>ChatGPT credits | Credit lot, purchase price, remaining balance, expiry and breakage, drawdown priority |
| Postpaid usage at API rates | Claude seat-based Enterprise extra usage (billed monthly in arrears)<br>Usage-based Enterprise | Usage rating, invoice in arrears |
| Metered API SKUs | Anthropic and OpenAI APIs: input, output, cache write (by TTL), cache read, batch discount, long-context tier, priority or service tier, regional uplift, web search per call, code execution per hour | SKU and SKU price, tiered and conditional rates, the multiplier that applied |
| Provisioned capacity | Azure OpenAI PTU (billed hourly whether used or not; monthly or yearly reservations; unused coverage is wasted)<br>Bedrock provisioned throughput | Capacity-hours, reservation coverage, unused commitment shown as waste |
| Committed spend and private offers | AWS Marketplace and cloud-commit drawdown, enterprise minimum commits | Commitment, drawdown, shortfall true-up, which invoice issuer applies |
| Resold usage | Cursor and Copilot running Anthropic, OpenAI and Google models | **Publisher** (model maker) ≠ **invoice issuer** |
| Promotional and free credits | Launch promos, free tiers | A credit lot with zero purchase price and an expiry |
| Tax, FX, refunds, credit notes | Every vendor | Charge category, pricing vs billing currency, correction lines that reference the original line |

Every row has to land in one model without code specific to a provider in the calculation path.

## 3. Revised model: six layers and a conservation rule

The charge layer follows **FOCUS** (the FinOps Open Cost and Usage Specification). FOCUS already separates `ProviderName`, `PublisherName` and `InvoiceIssuerName`. It defines `BilledCost` vs `EffectiveCost` vs `ListCost` vs `ContractedCost`, charge categories (Usage, Purchase, Tax, Credit, Adjustment), pricing vs consumed quantity, and, since 1.2, SaaS and virtual-currency columns. FOCUS 1.4 was published in June 2026. Aligning with it gets us most of the vocabulary for free, and lets Peek ingest FOCUS exports from AWS, Azure and GCP directly.

```
L0 Evidence      raw payloads, files and invoices (immutable, hashed)
L1 Commercial    who sells what to whom, on what terms: contracts, price components, credit lots, entitlements
L2 Charges       every money line in FOCUS form: billed, effective and list cost, one row per charge
L3 Consumption   what was used, by whom, on which model, via which tool (no money)
L4 Assignment    edges from charges to consumption and owners, by a stated method
L5 Semantics     metric definitions, report snapshots, LLM may only cite
```

### L1 Commercial: what was agreed
| Entity | Key fields |
|---|---|
| `party` | Vendors, resellers, clouds, the customer's legal entities. Role: publisher, provider, invoice_issuer, customer. |
| `billing_account` | A tree (`parent_id`): AWS payer → linked account, GitHub enterprise → org → cost centre, Azure billing account → subscription, Anthropic org → workspace. Has `invoice_issuer_party_id`, `cycle_anchor_day`, `timezone`, `billing_currency`. |
| `contract` | Billing account, term start and end, auto-renew, commit amount, payment terms, `evidence_raw_id`. |
| `offering` | What was bought: a seat plan, API, provisioned capacity or credit pack. Has `service_category = AI` and `tool` (claude_app, cursor, copilot, chatgpt, api, bedrock…). |
| `price_component` | One rule each. `type` ∈ {seat_fee, included_pool, usage_rate, tier_rate, multiplier, provisioned_rate, commitment, prepaid_credit, discount, minimum, tax}. Also: `unit`, `rate`, `tier_from`/`tier_to`, `applies_to` (sku / model / product filter), `pool_scope` (per_seat / shared), `reset` (cycle / none), `priority`, `effective_from`/`effective_to`. |
| `credit_lot` | Purchased or granted credits: `qty`, `unit`, `purchase_cost`, `expires_at`, `drawdown_priority`, `source` (purchase / promo / commit). |
| `entitlement` | Seat assignment: `person_id`, `offering_id`, `seat_type`, `effective_from`/`effective_to`. This drives proration and per-seat pools. |
| `sku` / `sku_price` | The vendor's catalogue, versioned by date. `pricing_unit`, `list_unit_price`, conditions (batch, long context, tier, region). |

### L2 Charges: every money line, in FOCUS form
`charge` has one row per billed, accrued or amortised line. Key columns:

- **Who:** `invoice_issuer`, `provider`, `publisher`, `billing_account_id`, `sub_account_id`
- **What:** `charge_category` (Usage / Purchase / Tax / Credit / Adjustment), `charge_class` (null / Correction, plus `corrects_charge_id`), `charge_frequency` (one-time / recurring / usage-based), `sku_id`, `sku_price_id`, `commitment_id`, `credit_lot_id`
- **Periods:** `billing_period`, `charge_period_start`/`charge_period_end`
- **Quantities:** `pricing_quantity` + `pricing_unit`, `consumed_quantity` + `consumed_unit`
- **Money:**
  - `list_cost`, `contracted_cost`, `billed_cost`, `effective_cost`
  - `pricing_currency` + `pricing_currency_effective_cost` (credits as virtual currency)
  - `billing_currency`, `fx_rate`, `fx_source`
- **Lineage:** `origin` (invoice / cost_api / rated_by_peek / amortised_by_peek), `evidence_raw_id`, `revision`, `calc_version`

**Two views of the same money, never added together:**
- **Billed (cash):** what invoices say. A $12,000 annual prepay is a $12,000 Purchase line in month 1.
- **Effective (amortised):** what the period cost. Peek generates twelve $1,000 amortisation lines with `origin = amortised_by_peek`. Credit purchases work the same way: billed when bought, effective when used, and unused lots expire as an effective "breakage" cost.

### L3 Consumption: what was used, with no money
`consumption` records `period`, `grain`, the tool it came through, `publisher`, `model`, `product`, `actor_id`, `identity_id`, `api_key_id`, `agent_id`, `trace_id`, `task_id`, `consumed_quantity` with `consumed_unit`, typed measures (tokens by type, requests, sessions, messages, capacity-hours), `attrs`, `source_adapter`, `raw_ref` and `revision`.

Gateway, OTel and provider usage of the same calls can all be present. Each consumption row has a `dedupe_group` (for example a request ID or trace ID, or a bucket match), and one source wins per group by precedence. The rest are kept but flagged `superseded_by`.

### L4 Assignment: the join that makes combining possible
`cost_assignment(charge_id, target_type, target_id, consumption_ref, method, basis_qty, share, assigned_effective_cost, confidence, rating_run_id)`

`method` takes one of these values:
- `direct`: the charge already names its owner, such as an API key's project.
- `rated`: Peek priced the consumption through `price_component`s and matched it to a charge.
- `pool_drawdown`: usage inside an included pool or credit lot. Its cost is the share of the seat fee or lot price.
- `proportional`: shared fixed cost spread by a stated basis.
- `unassigned`: an explicit row whose target is "Unattributed".

**The rating engine** is deterministic and versioned. For each billing account and cycle it:
1. Loads entitlements and expands per-seat pools.
2. Walks consumption in time order, applying the `price_component`s by priority. Included pool comes first, then credit lots (earliest expiry first), then commitment drawdown, then overage rate.
3. Writes predicted charges (`origin = rated_by_peek`).
4. Matches predictions to the vendor's billed charges.
5. Assigns each billed charge to targets.
6. Reports the gap between predicted and billed as a **variance** that someone must look at, never one that disappears quietly.

### Conservation invariants (enforced in tests and checked on every run)
1. For each invoice: Σ `billed_cost` of its charges = the invoice total, including tax and credits.
2. For each charge: Σ `assigned_effective_cost` across its assignments = the charge's `effective_cost`, with `unassigned` rows included.
3. For each purchase with amortisation: Σ amortised `effective_cost` = the purchase's `billed_cost`, with breakage counted.
4. Each real-world cost is counted once. A `spend_identity` key (issuer, invoice, line) plus cross-issuer rules (§4) find duplicates arriving from two channels.
5. Consumption never adds money by itself. `list_equivalent` is a measure only.

## 4. The combining cases, worked

| Case | Billed by | Model maker | How it lands | Main trap |
|---|---|---|---|---|
| Claude Team Premium seat | Anthropic | Anthropic | Recurring Purchase charge per seat, amortised monthly, then `pool_drawdown` to the person by usage share | Adding usage `list_amount` on top |
| Claude Team extra usage | Anthropic | Anthropic | Prepaid `credit_lot`, drawn down by rated usage. Expiry becomes breakage | Counting both the lot purchase and the drawdown as cost |
| Cursor seat + pool + on-demand | Cursor | Anthropic / OpenAI / Google / Cursor | Seat charge plus `included_pool` drawdown, then on-demand usage charges. The model maker comes from Cursor usage events | Showing it as Anthropic spend with Anthropic as vendor. It's spend **on** Anthropic models, **with** Cursor |
| GitHub Copilot credits | GitHub | several | Seat plus included credits, then budgeted extra usage. Owner comes from the cost-centre account tree | Old multiplier units mixed with token-based credits after 2026-06-01. Keep `pricing_unit` per period |
| Claude via Bedrock | AWS | Anthropic | Comes from the AWS FOCUS/CUR export: `invoice_issuer = AWS`, `publisher = Anthropic` | Never appears in the Anthropic cost API. Don't treat it as missing data, and don't add it twice when an AWS Marketplace private offer also covers it |
| Azure OpenAI PTU reservation | Microsoft | OpenAI | Commitment charge per hour of capacity. Unused coverage becomes `effective_cost` assigned to "Idle capacity" | Splitting capacity cost per token without showing the idle share |
| Individual Cursor Pro claimed on expenses | Card / expense system | — | `invoice_issuer = Cursor`, source = expense import, flagged as a possible duplicate of any later team plan | Counted again after moving the person to a team seat |
| Gateway log + provider usage for the same calls | — | — | Same `dedupe_group`. Provider wins on cost and the gateway wins on attribution fields | Doubled tokens |
| Credit note in March for January | Vendor | — | A `Correction` charge that references the original line. January's report snapshot is marked superseded, not edited | Rewriting January |

**Questions this lets Peek answer that the old model couldn't:**
- What do we spend **on** Anthropic models across every tool? (by `publisher`)
- What do we pay **to** each vendor? (by `invoice_issuer`)
- Which tool is the cheapest way for the same team to get the same model? (cost per accepted outcome, by tool and model)
- How much committed or prepaid money is idle or about to expire? (breakage and idle capacity)

## 5. Database choice: what the workload actually is

**Writes:**
- Provider pulls arrive in small batches.
- Revisions and corrections are frequent, so storage must be versioned or append-only.
- Per-request telemetry can reach 1M–50M rows a day per large tenant.
- Rating writes predicted charges and assignments in batches per tenant and cycle.

**Reads:**
- Multi-tenant dashboards with many concurrent users.
- Custom filters on any number of fields.
- Join-heavy reconciliation: charges × assignments × consumption × entitlements.
- Point-in-time ("as issued") report reproduction.

**Design principle:** handle the combining complexity **at write time**, in the rating engine. The rating engine emits one wide, denormalised `cost_assignment_wide` fact with charge, consumption, identity and team columns already resolved, plus `as_of` revisions. The serving database then only filters and aggregates wide rows. Reconciliation joins run in batch, never per dashboard click.

### Market options, assessed for Peek
| Option | Write fit | Read fit | Verdict for Peek |
|---|---|---|---|
| **Postgres (Supabase)** | Excellent for OLTP and versioned small tables | Fine up to roughly tens of millions of rows per tenant with partitioning; poor for wide filtered aggregation beyond that | **Keep** for the control plane plus L1 commercial, L2 charges and snapshots, which need constraints, RLS and exact decimals. TimescaleDB is not an option: Supabase dropped it from Postgres 17. |
| **Supabase Warehouse / pg_duckdb / pg_mooncake** | Columnar tables in or next to Postgres; Iceberg in object storage | DuckDB speed, but it competes with OLTP for CPU when embedded | **Watch.** The Hydra team joined Supabase in Feb 2026 to build it, and pg_mooncake is still in preview. It could remove a second store later. Not production-safe for Peek today. |
| **ClickHouse (Cloud / Tinybird)** | Very high insert throughput. Updates come as new versions (ReplacingMergeTree), and reading the latest version needs `FINAL` or `argMax` | Top or near-top on ClickBench for scans and aggregations; the best fit for wide denormalised filtering; large managed ecosystem | **Default serving engine**, given write-time denormalisation. |
| **StarRocks / Apache Doris (CelerData / VeloDB)** | Primary-key tables with real upserts and partial updates | Cost-based optimiser, strong multi-table joins (vendor claims 3–5× on join-heavy work), reads Iceberg natively | **Main challenger.** Wins if the serving API must do live joins (charges × assignments × entitlements) instead of reading wide rows. |
| **Apache Pinot (StarTree)** | Streaming upserts, built for user-facing analytics | Very low latency at high concurrency; weaker ad-hoc joins; harder to run yourself | Overkill unless Peek needs Kafka-speed freshness for thousands of concurrent end users. Not now. |
| **Apache Druid** | Append-heavy | Fast time-series slicing | Revisions and corrections fit poorly. No. |
| **DuckDB / MotherDuck** | Single writer | Very fast analytics | Good for the analyst-assisted P1 pilot and the rating engine's batch compute. Not the multi-tenant serving store. |
| **Snowflake / BigQuery / Databricks** | Fine | Good for heavy batch; per-query cost and seconds of latency for interactive multi-tenant APIs | No for serving. Possibly a customer-side **export target** (share FOCUS tables into the customer's warehouse). |
| **TigerBeetle** | Built for double-entry transfers at very high throughput | Narrow query model | No. Peek **mirrors and reconciles** other vendors' bills; it doesn't move money or enforce balances. Reconsider only if Peek enforces real-time credit or budget balances in the proxy. |
| **Iceberg on object storage** | Open table format, cheap, versioned snapshots | Read by ClickHouse, StarRocks, DuckDB, Snowflake and Spark | **Use for L0 evidence and as the long-term archive of facts from P2.5.** It makes the serving engine swappable and gives customers their data in an open format. |

### Recommendation
1. **Postgres** for the control plane and L1–L2 (commercial terms, charges, snapshots, audit). Exact, constrained, protected by RLS.
2. **Object storage + Iceberg** for evidence and the history of facts (from P2.5).
3. **One serving OLAP engine** for L3 consumption, L4 wide assignments and rollups. Start with **ClickHouse Cloud**. Before committing, run a **two-week bake-off against StarRocks** (CelerData) on Peek's own query shapes:
   - 50 dashboard queries over the wide fact, with up to 8 custom-field filters.
   - 10 live-join reconciliation queries.
   - A revision storm: re-ingest one month with 5% of rows changed.
   - p95 measured at 50 concurrent tenants with one tenant 20× larger than the rest.
   - Cost per month at 1B and 10B rows.
   - **Decision rule:**
     - Choose StarRocks if live joins are needed and it is more than 2× faster on them.
     - Otherwise choose ClickHouse for its ecosystem and managed maturity.
4. **DuckDB** inside the rating engine for batch compute in each tenant's cycle.

This is still three stores (Postgres, object storage, one OLAP engine). There's no Kafka, no Redis and no second OLAP engine until a measured need appears.

## 6. Open questions
- ~~Cursor and Copilot API coverage~~ **Answered in S0** (`provider-capability-registry.md`):
  - **Cursor** `GET /v2/teams/billing-items` is priced per event, with charge category, usage type (included / on_demand / credits / free), principal and model. That fits L2 almost directly. But included usage shows `contracted = 0` outside Enterprise, so the pool cost still comes from seat-fee allocation.
  - **Copilot** per-user × per-model priced data is **web export only**; REST gives summaries. So Peek rates neither: it ingests their priced lines and uses `pool_drawdown` / `proportional` only for seat fees.
- Pool rules per vendor: shared vs per seat, rollover, and drawdown order. These are contractual, so they come from the customer's order form, not an API.
- How customers want resold usage shown: by publisher, by issuer, or both by default.
- Whether to emit FOCUS-conformant exports to customers as a product feature.

## Sources
- [GitHub Copilot moving to usage-based billing](https://github.blog/news-insights/enterprise-news/github-copilot-is-moving-to-usage-based-billing/) · [Copilot premium requests (legacy)](https://docs.github.com/en/copilot/reference/copilot-billing/request-based-billing-legacy/github-copilot-premium-requests)
- [Cursor team pricing docs](https://cursor.com/docs/account/teams/pricing) · [Cursor Teams pricing, June 2026](https://cursor.com/blog/teams-pricing-june-2026)
- [Claude extra usage for Team and seat-based Enterprise](https://support.claude.com/en/articles/12005970-extra-usage-for-team-and-seat-based-enterprise-plans) · [Claude Enterprise billing](https://support.claude.com/en/articles/11526368-how-am-i-billed-for-my-enterprise-plan)
- [Azure OpenAI provisioned throughput billing](https://learn.microsoft.com/azure/foundry/openai/concepts/provisioned-throughput-billing) · [Azure OpenAI reservations](https://learn.microsoft.com/en-my/azure/cost-management-billing/reservations/azure-openai)
- [FOCUS 1.2 announcement](https://www.finops.org/insights/focus-1-2-available/) · [FOCUS for SaaS](https://focus.finops.org/technology-categories/focus-for-saas/) · [FOCUS 1.4 spec (PDF)](https://focus.finops.org/wp-content/uploads/2026/06/FOCUS_spec-v1_4.pdf)
- [ClickBench](https://benchmark.clickhouse.com/) · [ClickHouse fastest OLAP 2026 (vendor)](https://clickhouse.com/resources/engineering/fastest-olap-databases) · [ClickHouse ReplacingMergeTree](https://clickhouse.com/docs/concepts/features/operations/update/replacing-merge-tree)
- [ClickHouse vs StarRocks (Tinybird)](https://www.tinybird.co/blog/clickhouse-vs-starrocks) · [ClickHouse alternatives (CelerData, vendor)](https://celerdata.com/clickhouse-alternatives-comparisons)
- [Apache Pinot in 2026 (StarTree, vendor)](https://startree.ai/resources/apache-pinot-in-2026/)
- [Supabase Postgres 17 extension removals](https://supabase.com/changelog/35851-forthcoming-postgres-17-release-notes) · [Hydra joins Supabase](https://supabase.com/blog/hydra-joins-supabase) · [pg_mooncake](https://github.com/Mooncake-Labs/pg_mooncake)
- [TigerBeetle](https://www.tigerbeetle.com/) · [Stigg AI credits engine (vendor)](https://www.stigg.io/product/ai-credits-engine)
