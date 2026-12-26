# Peek target architecture v3.1: correctness, financial integrity, enterprise readiness

**Status:** amendment to `target-architecture-v3.md`, for founder sign-off, 2026-12-06.

> **Amended by `target-architecture-v3.2.md`:** §1.1–1.3 (scope binding rule, constraints), §4.2 (sample-size totals), §5.1–5.2 (versioned factors, fingerprint dedupe) and §6.2 (person erasure). Where they disagree, v3.2 wins.

- **Scope:** it closes six gaps found in review. Where v3.1 and v3 disagree, **v3.1 wins**.
- **Unchanged:** every other v3 decision (ADR-1 to ADR-8, the phases, the stores, the telemetry contract).
- **New components:** none. Every change is a table, a constraint, a rule or a corrected formula inside components v3 already has.

Labels are as in v3: ✅ verified · 📘 published, not re-checked · 🧪 needs a PoC · 🔶 assumption.

## Summary of changes

| # | Gap | Change | Amends v3 |
|---|---|---|---|
| 1 | A shared key, workspace or role could be treated as one agent's | `principal_binding` with **exclusive vs shared** modes, a database exclusion constraint, validation states, mandatory expiry, conflict detection. `direct_1to1` only under an active, unconflicted exclusive binding. | §6.2, §7.1, §8.2 |
| 2 | No model for the gap between reported cost and the invoice | `financial_adjustment` with categories and **treatments**. Reconciliation equation per invoice. **Unexplained variance is org-level only, never allocated.** Operational vs financial views. | §5 (v2), §8.1 |
| 3 | ROI statistics were under-specified | Pre-registration, power and minimum detectable effect, verification gates, revenue evidence table, labour-savings evidence rules, a **two-sided ROI classification** (value *and* cost). Support example corrected. | §9.2–§9.6 |
| 4 | The allocation formula produced a **negative residual** inside the 2% tolerance; edge cases undefined | One formula with denominator `D = max(E_pl, Σw)`. Rules for zero prices, credits, refunds, negative amounts and mismatched token categories. Conservation checks enforced. | §8.2–§8.5 |
| 5 | Run-level money placement; dedupe without IDs; async cross-provider joins | Postgres keeps **cell × target** allocations only. Run and span cost are computed in ClickHouse from a small **cell-factor dictionary** (no span rewrites on revision). A dedupe ladder. Workflow-key propagation through queues. FX. | §6.3, §7.2–§7.3, §10.2 |
| 6 | Regional operations and self-hosted disclosure | Backup and DR per cell inside its jurisdiction, a deletion ledger, a cross-region transfer policy, and an **egress manifest** for self-hosted components | §10.4–§10.5 |

---

## 1. Principal-to-agent binding

### 1.1 Rule

`direct_1to1` attribution (cell cost → one agent, with no runtime weights) is allowed only when **all** of these hold for the whole cell day:

1. The cell's principal (or a scope containing it) has an **exclusive** binding to that agent.
2. The binding is in state `active`. Not `proposed`, `suspect` or `expired`.
3. No validation check (§1.3) has raised a conflict for that principal on that day.
4. For a **scope** binding (workspace, project, deployment, inference profile), every principal that used the scope that day is either unbound or exclusively bound to the **same** agent.

Otherwise:
- **Shared principals** (`mode = shared`, or any binding failing 1–4) can only be allocated by priced runtime weights (`priced_weight`).
- With no runtime weights, the cost stays attributed to the principal, scope and application (if those bindings are valid), and is **Unattributed at agent level**.

### 1.2 Schema

```sql
CREATE EXTENSION IF NOT EXISTS btree_gist;

CREATE TABLE public.principal_binding (
  org_id          text        NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
  id              uuid        NOT NULL DEFAULT gen_random_uuid(),
  subject_type    text        NOT NULL CHECK (subject_type IN ('principal', 'scope', 'ingest_token', 'otel_selector')),
  subject_id      uuid        NOT NULL,                -- principal / scope / token id; otel selectors live in their own table
  target_type     text        NOT NULL CHECK (target_type IN ('agent', 'application', 'person')),
  target_id       uuid        NOT NULL,
  mode            text        NOT NULL CHECK (mode IN ('exclusive', 'shared')),
  state           text        NOT NULL CHECK (state IN ('proposed', 'active', 'suspect', 'expired', 'revoked')),
  valid_days      daterange   NOT NULL,                -- UTC days, the same calendar as reconciliation cells
  attested_by     uuid,                                -- the org admin who confirmed it
  attested_at     timestamptz,
  evidence        jsonb       NOT NULL DEFAULT '{}',   -- e.g. {"key_name":"support-bot-prod","created_by":"…"}
  suspect_since   date,
  suspect_reason  text,
  created_at      timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (org_id, id),
  -- An exclusive binding must have an end date, at most 180 days after attestation (org-configurable, max 365).
  CHECK (mode <> 'exclusive' OR (NOT upper_inf(valid_days) AND attested_at IS NOT NULL)),
  CHECK (state <> 'active' OR attested_at IS NOT NULL),
  -- No two live exclusive bindings of the same subject to the same target type may overlap in time.
  EXCLUDE USING gist (org_id WITH =, subject_type WITH =, subject_id WITH =, target_type WITH =, valid_days WITH &&)
    WHERE (mode = 'exclusive' AND state IN ('active', 'suspect'))
);
```

**Extra rules:**
- A trigger rejects a `shared` binding that overlaps a live `exclusive` binding of the same subject and target type, and the reverse.
- All writes go through `binding_attest()` / `binding_revoke()` RPCs (owner/admin only), and each writes an audit event.
- Suggested bindings are inserted as `proposed` by the system and **never** become `active` without attestation.

### 1.3 Validation and conflict detection (a nightly job, plus a run after each sync)

| Check | Detects | Data needed | Status |
|---|---|---|---|
| **B1 Overlap** | Two exclusive bindings, same subject, overlapping days | Constraint | Enforced on write |
| **B2 Hierarchy** | Workspace W exclusive to agent A, while key K in W is exclusive to agent B, or K is used that day and is unbound | Provider scope tree + platform usage grouped by `api_key_id` within `workspace_id` | ✅ Anthropic groupings |
| **B3 Platform plurality** | A principal bound exclusively, but the platform shows sub-actors that point elsewhere (for example, several user actors through one key) | Platform `actor` grouping | ✅ Anthropic `actor`; 🧪 per other provider |
| **B4 Runtime contradiction** | Runtime spans whose provider-key fingerprint matches an exclusively bound principal, but which resolve (by ingest token or OTel agent ID) to a **different** agent, making up > 1% of the principal's priced weight that day | Runtime key fingerprint (SDK and gateway send an HMAC of the provider key, never the key) | 🔶 to build |
| **B5 Lifecycle** | The key was revoked or expired at the provider, or the workspace was archived | Anthropic `api_keys` / workspaces listing | ✅ Anthropic Admin API |
| **B6 Expiry** | `valid_days` ends | Clock | Enforced |
| **B7 Role sharing** (Phase 4) | One IAM role assumed by several workloads | CloudTrail session names | 🧪 |

**What happens:**
- **B2–B4:**
  - The binding becomes `suspect` from the first conflicting day.
  - Cells from that day are **re-allocated** in a new allocation version (priced weights if telemetry exists, otherwise Unattributed at agent level).
  - The owner is notified, and must re-attest after fixing the cause, or convert the binding to `shared`.
- **B5:** `expired`, with the end date set to the lifecycle date.
- **B6:** reminders 14 and 3 days before. After expiry, no direct attribution. Renewal is a new attestation.

### 1.4 Effect on the v3 example

In v3 cell C, the Triage agent got `direct_1to1` on key K3. Under v3.1 that's valid only with an active exclusive binding K3 → Triage, attested, and with B2–B4 clean that day. If B4 had found 3% of K3's weight coming from a "Summariser" service, the cell would switch to `priced_weight`: Triage gets ρ × its weight, Summariser gets its share, and any remainder is Unattributed.

---

## 2. Invoice reconciliation: the financial adjustment model

### 2.1 Principle

Reported usage cost is the **operational** truth, daily and fast. The invoice is the **financial** truth, monthly and final. Everything between them is an **adjustment** with a category and a treatment. Anything we can't explain is **variance**, which is shown, owned and never spread.

### 2.2 Categories and default treatments

| Category | Examples | Default treatment | Reaches agents? |
|---|---|---|---|
| `usage` | Invoice usage line | `in_reported`: already allocated through cells | Already in |
| `revision` | Invoice usage differs from reported, and a later provider revision explains it | Re-sync the cells, then re-allocate | Yes, via cells |
| `discount` | Negotiated % on usage, volume tier | `allocate_with_usage` (pro rata within scope) **if not already reflected in reported cost** (🧪 whether Anthropic's cost API reports contracted or list amounts; the adapter flags `reported_basis`) | Yes |
| `commitment_drawdown` | Usage consumed against a prepaid commitment | `in_reported` (recognised at the drawdown rate) | Already in |
| `commitment_shortfall` | Paid for unused commitment | `org_level` ("unused commitment") | **No**: it's procurement waste, not agent consumption |
| `seat` | Enterprise seat fees, mid-cycle seat additions (prorated) | `allocate_with_seats`: seat pool → persons (existing S3 path) | Only agents bound to seat principals (low confidence) |
| `credit_promotional` | Promotional or onboarding credits | `org_level` in the **gross** view; `allocate_with_usage` in the optional **net** view | Net view only |
| `credit_service` | SLA credits, goodwill | `org_level` | No |
| `refund` | Refund of a prior charge | Same scope and treatment as the charge it refunds. Posted to the **original service period** (restated snapshot) when the reference is known, otherwise `org_level` in the period received. | If the original was allocated |
| `contract_adjustment` | True-ups, minimums, rounding, manual corrections | `org_level` unless finance assigns a scope | Only with an explicit scope |
| `tax` | GST/VAT, withholding | `excluded` from AI spend when recoverable (default). `org_level` when non-recoverable (org setting). | No |
| `fx` | Invoice currency ≠ reporting currency | `org_level` FX difference line. Facts keep their native currency. | No |
| `unexplained_variance` | The remainder | **`org_level`, enforced** | **Never** |

### 2.3 Schema

```sql
CREATE TABLE public.financial_adjustment (
  org_id              text        NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
  id                  uuid        NOT NULL DEFAULT gen_random_uuid(),
  provider_account_id uuid        NOT NULL,
  invoice_id          uuid,                         -- null for contract-derived adjustments
  invoice_line_ref    text,
  service_period      daterange   NOT NULL,
  category            text        NOT NULL CHECK (category IN ('usage','revision','discount','commitment_drawdown',
                        'commitment_shortfall','seat','credit_promotional','credit_service','refund',
                        'contract_adjustment','tax','fx','unexplained_variance')),
  amount              numeric     NOT NULL,         -- signed: credits, discounts and refunds are negative
  currency            char(3)     NOT NULL,
  scope               jsonb       NOT NULL,         -- {"level":"usage","filter":{"model":["…"],"workspace":["…"]}}
                                                    -- | {"level":"seat_pool","offering_id":"…"} | {"level":"org"}
  treatment           text        NOT NULL CHECK (treatment IN ('in_reported','allocate_with_usage','allocate_with_seats','org_level','excluded')),
  refunds_adjustment  uuid,                         -- for refunds: the charge or adjustment it reverses
  status              text        NOT NULL CHECK (status IN ('proposed','confirmed')),
  confirmed_by        uuid,
  revision            integer     NOT NULL DEFAULT 1,
  superseded_by       uuid,
  created_at          timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (org_id, id),
  CHECK (category <> 'unexplained_variance' OR treatment = 'org_level'),
  CHECK (treatment <> 'allocate_with_usage' OR status = 'confirmed')   -- only confirmed adjustments reach agents
);
```

The existing S3 tables `invoice` and `charge` stay as they are. Invoice lines are parsed into `charge`, and the reconciler proposes one `financial_adjustment` per line that isn't usage, plus one variance row.

### 2.4 Reconciliation equation (per invoice, per provider account, per currency)

```
invoice_total = Σ reported usage cost (service period, in_reported)
              + Σ confirmed adjustments (all categories except variance)
              + unexplained_variance
```

- The variance is computed, never typed in. It's stored as an adjustment row (`org_level`) so the equation always balances to the cent.
- **Status:**
  - `reconciled` if |variance| ≤ tolerance (default: the greater of 0.5% and USD 25, 🔶 founder decision)
  - otherwise `reconciled_with_variance`, with an owner and a resolution workflow (re-classify into a category, or leave it as variance)
- **Variance is never allocated, at any threshold.**

**Agent reconciled cost** for period P:

```
recon_cost(a) = allocated_usage(a)
              + Σ_{adj ∈ allocate_with_usage, scope ∋ a} adj.amount × allocated_usage_in_scope(a) / total_usage_in_scope
```

- The denominator includes the **Unattributed** bucket, so Unattributed receives its share too. Conservation holds, and instrumented agents don't absorb discounts or credits meant for uninstrumented traffic.
- **Negative adjustments larger than the cost in their scope** (a credit bigger than usage): allocation is capped at the scope's usage cost. The excess becomes an `org_level` "unapplied credit" line, so **no agent shows negative cost**.
- Rounding: largest remainder within each adjustment.

### 2.5 Worked example: Anthropic Console, November 2026 (USD)

**Reported usage** (cost API, sum of the month's cells), allocated to agents through cells:

| Target | Allocated usage |
|---|---|
| Support agent | 4,000.00 |
| Coding agent | 3,000.00 |
| Sales agent | 1,500.00 |
| Unattributed | 1,500.00 |
| **Total reported** | **10,000.00** |

**Invoice** (total **$10,823.40**). Assume reported cost is at list price (`reported_basis = list`):

| Line | Amount | Category | Treatment |
|---|---|---|---|
| API usage | 10,000.00 | usage | in_reported |
| Enterprise discount 5% | −500.00 | discount | allocate_with_usage (scope: all API usage) |
| Promotional credit | −300.00 | credit_promotional | org_level (gross view) |
| SLA credit | −50.00 | credit_service | org_level |
| GST 18% on (10,000 − 500 − 300) | 1,656.00 | tax | excluded (recoverable) |
| *(computed)* | **17.40** | unexplained_variance | org_level |
| **Total** | **10,823.40** ✔ | | |

**Reconciled view (gross of credits, the default):**

| Target | Usage | Discount share | **Reconciled cost** |
|---|---|---|---|
| Support | 4,000.00 | −200.00 | **3,800.00** |
| Coding | 3,000.00 | −150.00 | **2,850.00** |
| Sales | 1,500.00 | −75.00 | **1,425.00** |
| Unattributed | 1,500.00 | −75.00 | **1,425.00** |
| Org-level: promotional credit | | | −300.00 |
| Org-level: SLA credit | | | −50.00 |
| Org-level: unexplained variance | | | **+17.40** (owner: FinOps; status `reconciled` because it's within tolerance) |
| **AI spend excl. recoverable tax** | | | **9,167.40** |
| Tax (excluded) | | | 1,656.00 |
| **Invoice total** | | | **10,823.40** ✔ |

**Net view** (optional): the promotional −$300 is spread pro rata as −120 / −90 / −45 / −45. The $17.40 variance still stays at org level.

### 2.6 Reporting views

| View | Cadence | Money basis | Used for |
|---|---|---|---|
| **Operational** | Daily | Reported → allocated. Estimated for open cells. | Agent FinOps, runs, anomalies |
| **Financial** | Monthly, after the invoice | Reconciled: allocated + allocated adjustments + org-level lines | Chargeback, finance close, ROI denominators when available |

- A month **closes** when the invoice is reconciled. That produces a `report_snapshot`.
- Later revisions or refunds create a new snapshot **version** with a "restated" marker. Old snapshots are never edited.

---

## 3. Cost allocation: corrected algorithm and edge cases

### 3.1 The corrected formula (replaces v3 §8.2 steps 2–6)

For reconciliation cell `c`, with **usage-type cost only** (`C_u(c) ≥ 0`; credits, refunds and other negative rows are routed to `financial_adjustment`, never into cells):

```
E_pl  = Σ_k Q_k · p_k                     platform quantities × price book
W     = Σ_a w_a,  w_a = Σ_k q_{a,k} · p_k   runtime (or 1:1-bound platform) weights
D     = max(E_pl, W)                      the denominator can't be smaller than the weights it divides
f(c)  = C_u / D                           the cell factor (v3's ρ when W ≤ E_pl)

A_a   = f · w_a
U     = C_u − Σ_a A_a = f · (D − W)  ≥ 0  never negative, by construction

flag  = 'over_coverage'  if W > E_pl·(1+τ)    (τ = 2%: data-quality alert)
        'within_tolerance' if E_pl < W ≤ E_pl·(1+τ)  (logged, U = 0, no alert)
```

**Why v3 was wrong:** v3 used ρ = C/E_pl for all `W ≤ E_pl·(1+τ)`. When telemetry exceeds platform usage by up to 2%, Σ A > C, which made the residual U negative.

**Corrected example (new cell E):** `C_u` = $50.00, `E_pl` = $50.00, weights: agent P $30.45, agent Q $20.30, so W = $50.75 (1.5% over).

| | v3 (wrong) | **v3.1** |
|---|---|---|
| Factor | 50 / 50 = 1.000 | 50 / 50.75 = 0.98522 |
| Agent P | 30.45 | **30.00** |
| Agent Q | 20.30 | **20.00** |
| Unattributed | **−0.75** ✗ | **0.00** |
| Σ | 50.00 | **50.00** ✔ |
| Flag | — | within_tolerance |

**v3 cells A–D are unchanged by the formula:**
- A: W < E_pl.
- B: W = E_pl.
- C: direct, now subject to §1.
- D: already scaled.

### 3.2 Edge cases

| Case | Rule | Result |
|---|---|---|
| **Direct 1:1 cell** (§1.1 satisfied) | `A_agent = C_u`. No prices needed. | Exact |
| **Zero-priced usage** (free model, free tier, promotional zero-rating) with C_u = 0 | Quantities are attributed normally. Cost is 0. A "list-equivalent value" is shown separately when a reference price exists. | No cost to allocate |
| **E_pl = 0 but C_u > 0** (price book gap) | `price_missing` alert. C_u → Unattributed (reason `price_missing`) until the price book is fixed, then the cell is re-allocated (new version). **No guessing.** | Conserves; visible |
| **E_pl > 0, C_u = 0** (fully credited at source, or free) | f = 0, so A = 0 for all. A credit shown in an invoice goes through §2. | Conserves |
| **Negative cost rows from the provider** (credits, refunds, corrections) | Excluded from `C_u`. Routed to `financial_adjustment` (`refund` / `credit_*` / `revision`) with the cell's scope. | Cells stay ≥ 0 |
| **Provider revision lowers or raises C_u** | New `cost_fact` revision → new allocation version for that cell. Old snapshot kept. | Restated, not edited |
| **Server tools / non-token cost types** (web search, code execution) | A separate cell per `cost_type`, with weights from runtime counts × unit price | Same formula |
| **Batch / priority / tier pricing** | `service_tier` is part of the cell key, and the price book is per tier | Same formula |
| **Mixed currencies across providers** | Cells are in native currency. Conversion happens only in reports, using a daily FX table (`fx_rate(date, from, to, source)`); FX differences against the invoice → `fx` adjustment | No FX inside allocation |

### 3.3 Mismatched token categories between platform and runtime

**Category lattice:**

```
input_total = input_uncached + cache_read + cache_write
cache_write = cache_write_5m + cache_write_1h
output_total = output (reasoning is informational, already inside output)
```

**Rule:** price each agent at the **finest level its runtime data supports**. At a coarser level, use the **cell's platform mix** to price the coarse category:

```
p̄_G(c) = Σ_{k∈G} Q_k·p_k / Σ_{k∈G} Q_k     for a coarse group G (e.g. input_total)
w_a    = Σ_{fine k reported} q_{a,k}·p_k + Σ_{coarse G reported} q_{a,G}·p̄_G(c)
```

- The method is recorded per agent as `priced_weight_coarse` (confidence: medium → low).
- Additional per-group coverage check: if runtime `cache_read` > platform `cache_read` × (1 + τ), flag `category_conflict` (usually an OpenAI-style "cached included in input" normalisation error, §7.4 of v3).
- If an agent reports **no** token quantities at all (only request counts), it gets no weight, and its usage remains in U. It is **never** weighted by request count unless the org opts into a labelled rule.

**Worked example (cell A from v3, but the Coding agent's OTel library reports only `input_total` = 23M and `output` = 3M):**

- Platform input mix in cell A: uncached 40M at $3, cache read 100M at $0.30, cache write 8M at $3.75.
- That gives Σ = $180.00 over 148M tokens, so p̄_input = **$1.2162/M**.

| Target | Weight | Factor 0.9 | Allocated | Method |
|---|---|---|---|---|
| Support (fine categories) | 129.00 | × 0.9 | **116.10** | priced_weight |
| Coding (coarse) | 23 × 1.2162 + 3 × 15 = **72.97** | × 0.9 | **65.68** | priced_weight_coarse · low |
| Unattributed | 270 − 201.97 = 68.03 | × 0.9 | **61.22** | — |
| Σ | | | **243.00** ✔ | |

- With fine categories, the Coding agent's allocation was $80.33. The coarse method under-states it by **$14.65**, because this agent uses less cache than the cell average.
- The UI shows "Coding agent: coarse token categories, upgrade instrumentation to get exact cost".
- The total still conserves exactly.

### 3.4 Conservation guarantees (enforced, not just intended)

| Level | Invariant | Enforcement |
|---|---|---|
| Cell | Σ allocations (incl. Unattributed) = C_u, to the cent | The allocation function asserts this before commit; a deferred constraint trigger on `allocation` per `(alloc_run_id, cell_key)` |
| Adjustment | Σ allocated shares + unapplied excess = adjustment amount | Same pattern |
| Invoice | Equation §2.4 balances to the cent | The variance row is computed. A CHECK that the variance exists before status `reconciled*`. |
| Run ↔ cell | Σ unrounded run costs in ClickHouse = unrounded `A_a(c)` | Nightly parity job per cell. Any difference > $0.005 per cell raises an alert. |
| Snapshot | A report total reproduces from the stored allocation version | Snapshot stores the `alloc_run_id`s and query hashes (v3) |

---

## 4. Statistical credibility of ROI

### 4.1 Experiment pre-registration (required for V3)

The `experiment` table is frozen at `status = running`:

- outcome definition and **primary metric**, with its unit of randomisation (lead, ticket, team) and analysis unit
- arms and allocation ratio, start date and **planned end** (fixed horizon)
- α, power and **minimum detectable effect (MDE)**, with the **required sample** computed by Peek before launch
- guardrail metrics (quality, CSAT, revert rate, refunds)
- the business-cycle minimum (default: 2 full weeks, and at least one month-end for revenue metrics)

**Defaults:**
- 90% two-sided confidence intervals, so the lower bound is a one-sided 95% bound
- power 80%
- verified value uses the **CI lower bound** of the effect

### 4.2 Sample size and minimum detectable effect

For a two-proportion test with holdout `n0`, treatment `n1 = k·n0`, baseline `p0` and absolute MDE `δ`:

```
n0 = (z_{1−α/2} + z_{1−β})² · [ p1(1−p1)/k + p0(1−p0) ] / δ²        z = 1.645, z_β = 0.842
```

- **Continuous metrics** (handle time, PR cycle time): Welch's t-test.
- **Ratio metrics:** delta method.
- **Cluster randomisation** (by team or queue): cluster-robust SEs. With fewer than 8 clusters per arm, wild-cluster bootstrap. With fewer than 4 per arm, the evidence is capped at **E1**.

**Sales example (v3 §9.6), recomputed:** p0 = 1.2%, target MDE δ = 0.30 pp (25% relative), k = 4 (80/20 split).

| | Value |
|---|---|
| Required holdout leads | **10,682** |
| Required AI-arm leads | **42,729** |
| Total leads | **53,411**, so **≈ 5.3 months** at 10,000 leads a month: plan for **6 months** |
| MDE achievable after 1 / 3 / 6 months | 0.69 pp / 0.40 pp / **0.28 pp** |

This confirms v3's conclusion: one month can't detect the expected effect. The 6-month cohort lower bound (0.11 pp, about 9 incremental deals a month, ₹90 lakh revenue, ₹54 lakh contribution) stands.

### 4.3 Verification gates: all must pass for V3 (or V2) value

| Gate | V3 experimental | V2 quasi-experimental / system |
|---|---|---|
| Pre-registered design | Required | Comparison group and pre-period fixed before analysis |
| Planned sample reached / horizon complete | Required (no early stop unless sequential, always-valid CIs were pre-registered) | ≥ 8 pre-period weeks, ≥ 4 post-period weeks |
| Sample-ratio check | χ² p > 0.001 (otherwise invalid: likely a routing bug) | n/a |
| Validity | Randomisation unit = analysis unit (or clustered SEs) | Parallel-trend test on the pre-period passes. Seasonality-adjusted for pre/post. |
| Effect | CI lower bound > 0 | CI lower bound > 0 |
| Guardrails | No guardrail significantly worse | Same |
| Data source | System of record | System of record or cash record |

Before every gate passes, results show as **"provisional"** and stay out of verified value.

### 4.4 Revenue: influenced vs attributed

| Metric | Definition | Evidence | Counts in verified value? |
|---|---|---|---|
| Revenue influenced | Σ revenue of won deals with any agent touch | CRM | **Never** (context) |
| Revenue attributed: rule-based | Influenced × position or time-decay weight (all touchpoints incl. humans; Σ ≤ 100%) | E1 | No |
| Revenue attributed: quasi-experimental | Uplift from difference-in-differences or a staggered rollout on revenue | E1 for revenue (revenue is too noisy and lagged for V2 without randomisation) | No |
| **Revenue attributed: verified** | Incremental conversion (CI lower bound) × CRM deal value, **cohort level**, at contribution margin | **V3 only** | **Yes** |

No individual deal is ever "verified attributed". Verification exists only at cohort level.

### 4.5 Labour savings and avoided hiring: evidence requirements

| Claim | Required evidence (all items) | Level if met | Otherwise |
|---|---|---|---|
| **Avoided hire** | (1) Requisition or approved headcount plan **dated before** the agent's go-live (HRIS / ATS record). (2) Requisition cancelled or closed after go-live, with reason "automation / AI". (3) **Capacity check:** FTEs claimed ≤ the CI lower bound of measured capacity freed (V2/V3 productivity). (4) Named finance approver. | V2 cash: loaded cost of **that role** from finance, from the planned start date, re-attested every 12 months | D0 (declared) |
| **Contractor / BPO reduction** | Vendor invoices or AP vs the baseline, **volume-normalised** (hours per unit of work), ≤ measured capacity freed | V2 cash | E1 |
| **Overtime reduction** | Payroll overtime vs the baseline, volume-normalised | V2 cash | E1 |
| **Attrition not backfilled** | As for avoided hire, with the leaver record and the decision not to backfill | V2 cash | D0 |
| **Time saved, redeployed** | Productivity measurement only | **E1 capacity value, never cash** | — |

**Coding example update (v3 §9.5):**
- Suppose the difference-in-differences estimate is +13% with an illustrative 90% CI of [+7%, +19%].
- The capacity lower bound is then 7% × 40 = **2.8 FTE**. The 2 avoided hires pass the capacity check (2 ≤ 2.8).
- With the pre-dated requisitions, the closure reason and finance sign-off, this becomes **V2 $24,000 / month**, and verified ROI is 3.0×, as in v3.
- Without the pre-dated requisition record, it stays D0, and ROI is "not stated".

### 4.6 ROI classification: both numerator and denominator

**Cost (denominator) evidence classes:**

| Class | Meaning |
|---|---|
| **K1** | Reconciled to an invoice (§2) |
| **K2** | Reported/allocated AI cost + system-recorded costs (timesheets, vendor invoices, cloud bills) |
| **K3** | Estimated (contract / price book) **or** declared components > 20% of total operating cost |

**ROI label = the weaker of value and cost:**

| Value ↓ / Cost → | K1 | K2 | K3 |
|---|---|---|---|
| **V3 / V2** | **Verified ROI** | **Verified ROI** | *Provisional ROI*: shown with a sensitivity (ROI if declared costs are +50%) |
| **E1** | Estimated ROI (potential band) | Estimated ROI | Estimated ROI |
| **D0** | Not shown as ROI | Not shown | Not shown |

**Further rules:**
- **Scope match:** the denominator must cover the **same system as the numerator**. If the experiment tested research agent + SDR agent + human review, the cost includes all three.
- **Conservative direction:** gains use CI lower bounds. Penalties (reopens, reverts, refunds) use point estimates, or the CI upper bound when available. Declared costs are taken as stated, and the sensitivity is shown.

### 4.7 Support example, corrected (v3 §9.4)

v3 used the **point estimate** of incremental deflection (3,500 tickets), which contradicts its own lower-bound rule.

| Step | v3 | **v3.1** |
|---|---|---|
| Uplift in resolution without a human, treatment 40% (n = 10,000) vs holdout 5% (n = 1,111) | 35 pp | 35 pp, SE 0.82 pp, **90% CI lower bound 33.66 pp** |
| Incremental deflected tickets | 3,500 | **3,365** (lower bound) |
| Capacity freed | 700 h | **673 h** |
| Verified cash (BPO invoice, volume-normalised) | 500 h → $15,000 | 500 h → **$15,000** (passes 500 ≤ 673) |
| Quality penalty (point estimate) | −$300 | −$300 |
| **Verified value** | $14,700 | **$14,700** (unchanged: cash-capped) |
| Operating cost: AI $1,800 (K2) + infra $600 (declared, 16.7% ≤ 20%) + QA $1,200 (timesheets) | $3,600 | $3,600 → class **K2** |
| **Verified ROI** | 3.1× | **3.1×**, label *Verified* |
| E1 capacity (remaining) | 200 h = $6,000 | **173 h = $5,190** |
| Potential ROI (estimated band) | 4.75× | **4.5×** |
| Cost per incremental deflected ticket | $1.03 | **$1.07** |

---

## 5. Storage placement and event correlation

### 5.1 What lives where

| Data | Store | Grain | Why |
|---|---|---|---|
| `cost_fact`, `usage_fact` (platform) | Postgres | Cell (day × key × model × …) | Low volume, money |
| `allocation` (cell × target, incl. Unattributed) | Postgres | Cell × target | **Authoritative** money breakdown. About 500 cells × 5 targets = 2.5k rows / day for a large tenant (🔶). |
| **`cell_factor`** `(cell_key, alloc_run_id, f, method, price_book_version)` | Postgres → **ClickHouse dictionary** | Cell | Small. The only per-revision write. |
| `financial_adjustment`, `invoice`, `charge`, `report_snapshot`, `value_claim`, `experiment` | Postgres | — | Money and decisions |
| Spans with **estimated** cost (`Σ q_k · p_k`, Decimal(38,10)) | ClickHouse | Span | High volume; written once |
| **Run / span allocated cost** | **ClickHouse, computed at query time** as `span.estimated_cost × dictGet('cell_factor', f, cell_key)`. Rollup materialised views are rebuilt per affected day when a factor changes. | Run, span | **No span rewrites on revision.** Postgres never receives run-level money. |
| Agent × day allocated cost (for ROI) | Postgres (from `allocation`) | Agent × cell → day | ROI and the financial view read Postgres only |
| Outcome events | Postgres (ClickHouse past 10M/month/tenant) | Event | References `run_id` / `workflow_key` **by value** (no cross-store foreign keys) |

**Consequences:**
- A provider revision for one day touches about 500 factor rows. It never touches millions of spans.
- **Rounding:** ClickHouse keeps unrounded run cost, and Postgres stores cents by largest remainder per cell. Run totals displayed in the UI are labelled *allocated* and may differ from the cell total by under half a cent per cell (documented).
- **Coarse-category weights** (§3.3) need the cell's p̄, so a span's estimate is provisional (list price for `input_total`) until the cell closes. The dictionary carries a per-cell `coarse_price` map to re-price at query time.

### 5.2 Deduplication ladder (when trace or span IDs are missing)

Applied in order. The first matching rule decides:

| Rank | Key | Scope | Typical source |
|---|---|---|---|
| 1 | `(org, trace_id, span_id)` | All sources | OTel, SDK, gateway |
| 2 | `(org, provider, provider_response_id)`: Anthropic `msg_…` / batch `custom_id`, OpenAI response ID, Bedrock `x-amzn-RequestId` (📘) | All sources | SDK, gateway, most gateway logs |
| 3 | `(org, source, source_event_id)`, e.g. a gateway's own request ID, or a client `Idempotency-Key` | **Within one source** | Log drains, outcome API |
| 4 | **Fingerprint:** `(org, principal fingerprint, provider, model, request start rounded to 1 s, input, output, cache_read, cache_write tokens, status)` | **Only across different sources**, ±2 s window | Duplicate reporting by two modes |
| — | Nothing matches | — | Kept as a distinct event |

**Rank 4 is never applied within a single source:** two identical requests in the same second from one agent are real and both billed. Rank-4 merges are counted and shown in data quality. If they exceed 1% of events, the customer is asked to send response IDs.

### 5.3 Asynchronous, cross-provider workflows

- **The workflow key is the join, not the trace.** A workflow (for example ticket 48213: triage on Anthropic → retrieval on Bedrock → draft on OpenAI → human approval two days later) is joined by `peek.workflow.key`, carried as:
  - OTel **baggage** within synchronous call chains
  - **message headers/attributes** on queues: Kafka headers, SQS message attributes, Pub/Sub attributes, following OTel messaging propagation (📘). The Peek SDK injects and extracts them automatically.
  - **OTel span links** for fan-in (one run consuming several upstream messages)
  - an explicit field in the outcome API and in business-system connectors
- **Cost of a workflow instance** = Σ allocated run cost across all its runs. Each span is valued in its **own** provider cell (currency native). Conversion happens at report time (§3.2).
- **Missing key:**
  - fallback 1: `gen_ai.conversation.id`
  - fallback 2: registry extraction rules over tags (for example, regex `ticket-(\d+)` on `peek.tags.ref`)
  - otherwise the run is **unlinked**: it counts in agent cost, not in any workflow, and appears in the run-linkage metric
- **Lifetime:** a workflow instance stays open until its outcome closes it, or for a TTL (default 90 days). Later events with the same key start a new instance marked `reopened`.
- **Time:** all cells and buckets use UTC days. Spans use provider response timestamps when present (avoids client clock skew), with the receive time as fallback.

---

## 6. Regional security

### 6.1 Backup and disaster recovery (per cell, inside its jurisdiction)

| Component | Backup | Target RPO / RTO (🔶) | Location |
|---|---|---|---|
| Postgres (control plane, money) | Point-in-time recovery + daily snapshots, 35-day retention | **5 min / 4 h** | Primary region, with a copy in a **paired region in the same jurisdiction** |
| ClickHouse (spans, rollups) | Daily backups to object storage. Derived data can also be rebuilt from raw batches. | 24 h / 24 h (rollups rebuilt) | Same jurisdiction |
| Object storage (raw evidence, buffer, archive) | Versioning + cross-region replication **within the jurisdiction** | ~15 min / 4 h | Same |
| KMS keys | Multi-Region keys **only between paired regions in the same jurisdiction** | — | Same |

**Pairs:**

| Cell | Pair | Status |
|---|---|---|
| US | us-east-1 ↔ us-west-2 | 📘 standard |
| EU | eu-central-1 ↔ eu-west-1 | 📘 standard |
| India | ap-south-1 (Mumbai) ↔ ap-south-2 (Hyderabad) | 📘 AWS regions exist; 🧪 whether Supabase and ClickHouse Cloud support the pair |

If a managed service has no in-jurisdiction pair, that cell runs with **single-region backups plus a documented RTO**. It never silently replicates out of the jurisdiction.

**DR drills** run quarterly per cell, and include a restore → deletion-ledger replay → parity check.

### 6.2 Data deletion

| Event | Live data | Backups | Proof |
|---|---|---|---|
| **Tenant offboarding** | Postgres rows deleted. ClickHouse `DELETE WHERE org_id` mutation (sort key starts with `org_id`). Object storage prefix deleted. **Tenant data key crypto-shredded**, so archives are unreadable immediately. Within 30 days. | Expire within the 35-day backup retention. On any restore, the **deletion ledger** (org ID + timestamp only, kept in the cell) is replayed before the restore serves traffic. | Deletion certificate with timestamps |
| **Person request (DSAR)** | Person record and email deleted. Facts keep only the pseudonymous principal ID, which becomes anonymous. Within 30 days. | Ledger replay on restore | Audit event |
| **Connector disconnect** | Credential crypto-shredded immediately (v2). Ingested history kept unless deletion is requested. | — | Audit event |
| **Retention expiry** | Partition drops (ClickHouse), lifecycle rules (object storage) | Ages out | — |

**Object storage** uses a per-tenant data key wrapped by the cell's KMS key, so shredding is per tenant.

### 6.3 Cross-region transfer policy

| Data | Leaves the cell? |
|---|---|
| Customer data (facts, spans, outcomes, evidence, credentials, people) | **Never** |
| Global directory: org ID → cell, Peek's own billing contact for the customer | Yes (global). Contains no customer AI data. |
| Peek service telemetry (logs, metrics) | Yes, after scrubbing: no org-identifying payloads, no customer metrics |
| Notifications (email, Slack) | Content is **links only**, with no figures or names, unless the org enables rich notifications |
| Support access | Just-in-time, audited, read-only sessions. From outside the region this counts as a transfer: it's covered by the DPA/SCCs, and an **in-region-support-only** option is available for regulated customers. |
| Future LLM features over customer metadata | Must run on an in-region model endpoint (🔶 for example Claude through an in-region cloud provider). Opt-in. |
| Provider APIs | Peek calls them from the cell. Where the **provider** processes the data is the provider's own residency, and is disclosed as such. |

### 6.4 Self-hosted components: what still leaves the customer network

Self-hosting the gateway or collector keeps **prompts, completions, tool arguments and tool results** inside the customer network. **Usage metadata is still sent to Peek's regional cell.** That is how Peek works, and it's stated plainly in the product, the DPA and the security pack.

Each self-hosted component ships an **egress manifest**: a versioned, machine-readable list of every field it sends, with per-field controls:

| Field group | Sent by default | Customer controls |
|---|---|---|
| Org, environment, agent ID, application ID | Yes | — |
| Provider, model, service tier, region | Yes | — |
| Token counts by category, request counts, latency, status, error type | Yes | — |
| Trace / span / run IDs | Yes | — |
| Principal | **HMAC fingerprint** only | — |
| Workflow key (ticket, lead, PR IDs may be personal or confidential) | **HMAC with a customer-held salt** by default | Plain text opt-in. The SDK applies the same HMAC to outcome events, so joins still work. |
| Tool names | Yes | Allowlist / denylist / hash (names like `lookup_patient_record` can leak information) |
| Custom tags | Only registered keys (registry, v3 §6.4) | Allowlist, hash, drop |
| Prompts, completions, tool args/results | **Never** | — (content capture isn't available from self-hosted components) |

**Dry-run mode** writes exactly what *would* be sent to a local file, for the customer's security review. The manifest version is recorded on every batch.

**Platform ingestion is separate.** Provider admin APIs return the provider's own metadata, which includes user emails on Anthropic. Peek fetches that SaaS-side from the cell, and the security pack discloses it separately.

---

## 7. Schema changes (summary)

| Change | Type | Phase |
|---|---|---|
| `principal_binding` (exclusive/shared, states, validity, exclusion constraint, attest/revoke RPCs) | New table, replaces v3 `binding` | **1** (key → application now; agents in 2) |
| `binding_conflict(org_id, binding_id, check, day, detail)` | New table | 1 |
| `financial_adjustment` (+ reconciliation status on `invoice`) | New table | **1** (schema), UI with the first finance-grade pilot |
| `fx_rate(date, from, to, rate, source)` | New table | 1 |
| `cost_fact`: `is_usage` (negative rows routed out), `reported_basis` (list / contracted / unknown) | Columns | 1 |
| `allocation` (from `cost_assignment`): `method` adds `priced_weight_coarse`; `flag` (`within_tolerance`, `over_coverage`, `price_missing`, `category_conflict`); `factor`; `denominator_kind` (`E_pl` / `W`); target `unapplied_credit` | Columns / enum | 1–2 |
| Deferred conservation trigger per `(alloc_run_id, cell_key)` and per adjustment | Constraint | 1 |
| `cell_factor` (+ `coarse_price jsonb`) and its ClickHouse dictionary | New table + dictionary | **2, before run cost is shown** |
| `experiment`: pre-registration fields, frozen at `running`; `experiment_result` with CI, SRM p-value, gates | Table changes | **2** (so holdouts can start early); analysis in 3 |
| `value_claim`: `value_class` (V3/V2/E1/D0), `cost_class` (K1–K3), `roi_label`, `gates jsonb` | Columns | 3 |
| `labour_claim_evidence(claim_id, requisition_ref, requisition_date, closed_date, reason, capacity_check, approver)` | New table | 3 |
| `deletion_ledger(org_id, kind, requested_at, completed_at)` per cell | New table | 1 |
| Egress manifest schema (versioned JSON) | Artefact | With M4 / collector |

---

## 8. Updated implementation dependencies

**Changes from v3 §11 are marked ▲.**

| Must exist… | …before | Why |
|---|---|---|
| ▲ `principal_binding` with exclusivity + B1/B2/B5/B6 checks | Any `direct_1to1` allocation (Phase 1: key → application) | Prevents wrong attribution from day one |
| ▲ Corrected allocation formula + conservation trigger | The first allocation run | Prevents negative residuals and drift |
| ▲ `financial_adjustment` schema + variance rule | The first invoice upload | Stops ad hoc invoice handling |
| ▲ Deletion ledger + in-jurisdiction backup config | The first enterprise tenant in a cell | Retrofitting DR and deletion proofs is costly |
| ▲ `cell_factor` dictionary | Showing run-level cost (Phase 2) | Avoids per-span writes |
| ▲ Experiment pre-registration + arm tagging (`peek.experiment.id` / `.arm`) in the telemetry contract | **Phase 2**, not Phase 3 | Holdouts need ~6 months (§4.2), so they must start while agent FinOps ships, for verified ROI to exist when Phase 3 lands |
| ▲ B4 runtime contradiction check (needs the key-fingerprint attribute) | M0 + M1 running together (Phase 2) | — |
| ▲ Egress manifest + HMAC workflow keys | The first self-hosted component | Security review gate |
| ▲ Labour-claim evidence + ROI classification | Any ROI shown to a customer (Phase 3) | — |

**Phase scope changes (no change to phase order or exit criteria except as noted):**

- **Phase 1** adds:
  - binding (key/scope → application)
  - the corrected allocation formula with conservation enforcement
  - the adjustment schema
  - `fx_rate`, the deletion ledger, regional backups
- **Phase 2** adds:
  - `cell_factor` dictionary
  - the coarse-category method
  - the dedupe ladder
  - B4
  - **experiment registry and arm tagging**
  - the egress manifest (if M4 ships)
- **Phase 3** adds:
  - gates
  - the K-class / V-class ROI matrix
  - labour-claim evidence
- **Exit criterion added to Phase 3:** automated tests prove that a D0/E1 value, or a K3 cost, can never produce a "Verified ROI" label.

---

## 9. Final decisions for founder approval

Still open from v3 §14 and not reopened here: cloud provider and first cell, integration priority, ClickHouse vs StarRocks, OpenAI timing, retention, labour-rate entry. The decisions below are new:

| # | Decision | Recommendation |
|---|---|---|
| 1 | **Credits in agent cost:** gross view (credits at org level) or net view (credits spread) by default | **Gross by default**, net as an option. Credits are funding, not agent efficiency. |
| 2 | **Tax:** excluded from AI spend by default (recoverable) | Exclude by default; org setting for non-recoverable tax |
| 3 | **Variance tolerance** for the `reconciled` status | max(0.5%, USD 25). Variance is never allocated regardless. |
| 4 | **Refund posting:** restate the original period, or post to the period received | Restate when the reference is known (new snapshot version), otherwise the received period at org level |
| 5 | **Exclusive binding validity:** default and maximum | 180 days default, 365 maximum, with re-attestation |
| 6 | **Statistical defaults:** 90% two-sided CI, 80% power, fixed horizon; sequential testing only if pre-registered | Adopt |
| 7 | **Revenue verification:** V3 (randomised) only | Adopt. Quasi-experimental revenue stays E1. |
| 8 | **Labour savings:** pre-dated requisition + capacity check + named finance approver required for cash value | Adopt |
| 9 | **Declared-cost threshold** in the ROI denominator before ROI becomes "provisional" | 20% |
| 10 | **DR targets** (Postgres RPO 5 min / RTO 4 h) and in-jurisdiction pairs; a single-region fallback where no pair exists | Adopt. Confirm India pairing in a PoC. |
| 11 | **Workflow keys hashed by default** in self-hosted and SDK modes | Adopt (plain text opt-in) |
| 12 | **In-region-support-only** as an enterprise add-on | Offer for EU/India regulated customers |

### New PoC items

| Item | Why |
|---|---|
| Does the Anthropic cost API report list or contracted amounts? | Decides whether the `discount` treatment is `allocate_with_usage` or `in_reported` |
| Do Supabase and ClickHouse Cloud support the India pairing (Mumbai ↔ Hyderabad)? | India cell DR design |
| Response-ID availability in Kong, APIM and LiteLLM logs | Dedupe rank 2 for M5 |
