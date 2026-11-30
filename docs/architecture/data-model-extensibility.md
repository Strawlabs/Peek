# Data model extensibility: budgets, anomalies, unit economics and AI ops

**Status:** design check, 2026-11-30. These four uses are **later** features. This note checks whether the model in `data-model-billing-challenge.md` can carry them without a redesign, and lists the few hooks worth adding now because they are cheap today and impossible to backfill later. New entities are drawn in `db-schema-signals.mmd`.

## 1. Short answers

| Use | Can the model support it? | What decides how good it is |
|---|---|---|
| **1. Budgets (cost or tokens)** | Yes for **monitoring** budgets on any scope, by cost or tokens. **Enforcing** a budget is only possible on traffic that passes through Peek's proxy or gateway. | Data freshness. Provider data lags from 5 minutes to about 24 hours and is revised for about 7 days after month end. |
| **2. Anomalies (cost or tokens)** | Yes, for daily and hourly series per scope. Anomalies on individual requests need Peek's own proxy, gateway or OTel data. | Telling "no data yet" from "zero usage", and not raising false alarms when revisions arrive. |
| **3. Unit economics** | Yes **once business denominators come in** (tickets, PRs, customers, revenue). Today it has the cost half only. | The link keys (`task_id`, `customer_id`, `feature`) must be on usage data **at capture time**. Spend on seat-based tools can only ever be **allocated**, never measured, per unit. |
| **4. AI ops with prompt and model suggestions** | Partly. Cost-side suggestions work now: caching, batch, cheaper tier, deprecated models, retries. **Quality-safe model switches** need quality signals and experiments, which the model doesn't have yet. | Capturing prompt *features* without storing prompt *content*, and a record of whether a suggestion actually saved money. |

The point of the six-layer design is that all four become **consumers** of the same charges (L2), consumption (L3) and assignments (L4). They add one new layer, **L6 Signals and actions**, and don't change the money layers.

## 2. What the four uses have in common (build once)

All four need the same five building blocks. If these are built once, each use is mostly configuration.

| Building block | Purpose | Used by |
|---|---|---|
| **`scope`**: a saved, typed filter over registered dimensions (team = X AND tool = cursor AND model in [...]) | Says *what* a budget, detector, unit metric or suggestion covers. It's checked against `dimension_registry`, so new custom fields work at once. | All four |
| **`metric_def`**: versioned metric definitions with their grain (effective_cost, billed_cost, tokens_total, cache_hit_rate, cost_per_1k_tokens, cost_per_unit…) | One deterministic definition of each number. The LLM may only cite metric IDs. | All four |
| **`data_watermark`**: complete-through time per org × source adapter (× scope where needed) | Tells "not loaded yet" apart from "zero". Stops budget evaluations and anomaly checks from acting on partial data. | Budgets, anomalies |
| **`evaluation` snapshots**: the result of each check, with `as_of`, `data_revision` and `calc_version` | Reproducible: "why did this alert fire on the 3rd?" | All four |
| **`feedback`**: user verdict on an alert or suggestion (useful, false positive, dismissed, accepted) | Tunes thresholds and ranks suggestions. Also becomes evidence for "changed decision", the PRD success metric. | Anomalies, suggestions |

**Freshness has to be visible everywhere.** Every number in an alert or budget shows "data complete through 14:00 UTC (Anthropic), 2026-11-29 (Cursor CSV)".

## 3. Use 1: budgets

### What already works
- `cost_assignment_wide` holds `effective_cost` and `billed_cost` across every dimension. A budget on "Team Platform, all AI tools, effective cost, monthly" is a filter plus a sum.
- `consumption` holds tokens by type, so token budgets ("Agent X ≤ 50M output tokens a week") work the same way.
- `credit_lot` and `commitment` are budgets the vendor already enforces: prepaid credits, commit drawdown. Show burn-down and forecast against them.

### What to add
- **`budget`:** `scope_id`, `metric_def_id` (effective_cost | billed_cost | tokens | credits | requests), `period` (monthly, quarterly, or rolling N days, aligned to the billing cycle), `amount`, `currency`/`unit`, thresholds (50/80/100%), and `mode`.
  - `mode = monitor`: alert only.
  - `mode = mirror`: copy a limit set at the provider, read via Anthropic `read:spend_limits` and the ChatGPT Enterprise spend limits ⚠.
  - `mode = enforce`: Peek-routed traffic only.
- **`budget_evaluation`:** `as_of`, actual to date, data watermark, **forecast at period end** (run-rate plus a weekday pattern, deterministic), and status.
- **Enforcement path, kept separate on purpose:**
  - The analytics store is eventually consistent and must never be the enforcement gate.
  - Enforcement uses an atomic counter on the hot path, in the proxy or gateway. That is Postgres `UPDATE … RETURNING` at low volume, or Redis at high volume.
  - The counter is reconciled each hour against rated consumption.
  - **This replaces today's `budgets` table**, which has `team` as the primary key (so it can't hold multiple tenants) and a read-modify-write race in `v1-chat-completions/index.ts`.

### Limits to state honestly
- **Seat tools can't be enforced by Peek.** Cursor, ChatGPT and Claude apps can only be **monitored or mirrored**. Peek can recommend setting the provider's own spend limit.
- **Budget variance is held back until data is complete.** A budget at 98% on yesterday's data is "at risk", not "breached", until the watermark passes the period end.

## 4. Use 2: anomalies

### Anomalies worth detecting (not vanity)
| Anomaly | Signal | Grain needed |
|---|---|---|
| Spend or token spike | effective_cost or tokens vs a seasonal baseline | 1h / 1d per scope |
| **Rate anomaly** | cost per 1k tokens jumps with no volume change (long-context tier, priority tier, price change, missing cache) | 1d per model × key |
| Model mix shift | share of premium models rises | 1d |
| Cache efficiency drop | cache_read / (cache_read + input) falls | 1h per key or agent |
| Retry or error storm | requests per task rise, error rate rises | per request (proxy / OTel only) |
| New or unknown actor | spend from an unseen API key, service account or user | per sync |
| Idle capacity / idle seats | PTU utilisation low; seat with no activity for 30 days | 1d |
| Credit burn ahead of plan | lot balance forecast hits zero before the period ends | 1d |
| **Billing variance** | rated total ≠ billed total (from `rating_run.variance`) | per cycle |

### What to add
- **`anomaly_rule`:** `scope_id`, `metric_def_id`, `detector` (threshold | robust_z with MAD | seasonal_STL | rate_change | new_entity | forecast_breach), parameters, `min_volume` (to skip noise from tiny series), `cooldown`, `severity`.
- **`anomaly_event`:** observed vs expected, deviation, `as_of`, `data_revision`, watermark at detection, contributing dimensions (top movers), status, feedback.
- **Re-evaluation on revision:** when a late revision changes the series, events are re-scored and closed automatically if they no longer hold. That needs `revision` on facts, which the model already has.
- **The detectors are deterministic code.** The LLM only writes the explanation from the event's metric IDs and top movers.

### Hook to add now
Keep **a gap distinct from a zero**:
- missing buckets → `null` plus a watermark
- a real zero → `0`

Today's normaliser invents values (`aiUsageNormalizer.ts` defaults tokens to 150/100), so this has to be fixed early.

## 5. Use 3: unit economics

**Unit cost** = Σ effective_cost(scope, period) ÷ Σ units(scope, period). Both sides must be on the **same scope, period and grain**, and the evidence class is carried through.

| Unit | Denominator source | How the cost side is linked |
|---|---|---|
| Cost per customer (agencies and AI service providers in the ICP) | Customer list and revenue (Stripe or invoices) | `customer_id` on requests (proxy, OTel or gateway tag). Otherwise an allocation rule |
| Cost per ticket resolved / per accepted outcome | PRD work items and outcomes | `task_id` / `work_item_id` on consumption |
| Cost per merged PR / per feature | Git or Jira | Claude Code and Copilot activity per user, or `task_id` |
| Gross margin per AI feature | Revenue per feature | `feature` attr on requests |
| Cost per active user of an AI tool | `fact_activity_daily` | Seat charge assignment |

### What to add
- **`business_fact`:** a generic denominator fact with org, `metric_key` (tickets_resolved, revenue, prs_merged…), dimension tuple (customer, feature, team, workflow), period, value, unit, source and evidence class. It carries business numbers without a migration for each new KPI.
- **`unit_metric_def`:** numerator metric + denominator `metric_key` + scope + allocation policy.
  - `marginal` counts only directly assigned cost.
  - `fully_loaded` also includes allocated seat and capacity cost.
  - **Both views are always shown, never mixed.**
- These are the PRD's work item, attempt, outcome and intervention concepts. They join through `task_id` / `work_item_id`, which already exist on `consumption`.

### Hooks to add now
1. Reserve `customer_id`, `feature`, `work_item_id` and `workflow` as **registered dimensions**, and promote them to columns on `fact_request_event`.
2. Publish them in the SDK, OTel attribute names and gateway tag conventions **before the first customer instruments**. Re-tagging historic traffic is impossible.

### Limit
For seat tools (Cursor, ChatGPT, Claude apps), cost per customer or per ticket is **always allocated**. Label it that way.

## 6. Use 4: AI ops with prompt and model suggestions

### Suggestions the current data already supports (cost side, deterministic)
| Suggestion | Evidence needed | Available today? |
|---|---|---|
| Turn on or fix prompt caching | Repeated prefixes; low cache_read share | Needs a **prefix hash** (hook) |
| Move eligible work to batch (about 50% cheaper where offered) | Requests that aren't latency-sensitive (`environment`, agent type, time of day) | Partly. Needs a latency SLO per agent |
| Stay under the long-context price tier | Input tokens just over the tier boundary | Yes, from token counts |
| Replace a deprecated or retiring model | `model_catalog.deprecation_date` | Needs the catalogue |
| Cut retries and loops | Retries per task, repeated identical calls | Needs `retry_of` / `parent_request_id` (hook) |
| Right-size PTU or seats | Utilisation, idle seats | Yes |
| Use the cheapest channel for the same model (API vs Bedrock vs seat pool) | Rated cost per channel | Yes, from L2/L4 |

### Suggestions that need quality evidence (model switches, prompt rewrites)
"Use a cheaper model" is only safe if quality holds. The current engine (`src/utils/aiRecommendationEngine.ts`) makes this claim **without evidence**:
- it falls back to a hardcoded saving of `3200`
- it asserts "Over 80% … basic classifications" with no data behind it
- it reports a fixed `confidence: 94`

That's the vanity pattern to remove. The extensible version is:
- **`model_catalog`:** model, publisher, channels, price per SKU (from `sku_price`), context window, capabilities, deprecation date. Benchmarks only as cited reference data, never as proof.
- **`quality_signal` facts per request or task:**
  - eval score (customer evals, LLM judge with a stored rubric version)
  - human acceptance (tool accept/reject, PR merged, ticket reopened)
  - intervention (PRD)
  - error / finish reason
- **`recommendation`:** type, scope, the evidence `metric_def_id`s, **estimated** saving (evidence class = estimated, with method), risk, status. Then **realised saving**, measured after the fact against a baseline or holdout. That last step closes the loop with the ROI method used elsewhere in the doc.
- **`experiment`:** for model or prompt changes, a split or a canary.
  - `variant` rows: model / prompt_template_version.
  - Guardrail metrics: quality ≥ baseline − tolerance, latency SLO.
  - Decision rule and decision record.
  - Peek can only run experiments on traffic it routes. For other traffic it gives the customer a test plan to run.

### Prompt data: features by default, content only by opt-in
**Default capture (no content):**
- `prompt_template_id` and version (from SDK or OTel)
- `prefix_hash` (rolling hash of the first N tokens, which shows cache opportunities)
- token split by section (system / tools / context / user / output)
- `max_tokens`, temperature, `finish_reason`, tool-call count, time to first token, latency, status

**Opt-in only:**
- prompt and response **samples** in a separate store, encrypted under the tenant's key (BYOK where possible)
- separate retention, PII redaction applied first
- read only by the suggestion job; never in facts or logs
- needed for LLM-assisted prompt review ("this system prompt repeats 1.8k tokens of policy on every call")

The current `requests.prompt` / `requests.response` plaintext columns go against this, and should be removed in P0.

## 7. Hooks to add now (cheap today, impossible later)
Add these to `fact_request_event` / `consumption` and the SDK / OTel conventions before the first instrumented customer:

1. `request_id`, `parent_request_id`, `retry_of`, `trace_id`, `span_id`
2. `work_item_id`, `customer_id`, `feature`, `workflow` (registered dimensions)
3. `prompt_template_id`, `prompt_template_version`, `prefix_hash`
4. Token split: `system`, `tools`, `context`, `user`, `output`, `cache_read`, `cache_write`, `reasoning`
5. `max_tokens`, `finish_reason`, `ttft_ms`, `latency_ms`, `status`, `error_code`, `routing_decision`, `guardrail_outcome`
6. `data_watermark` per adapter from the first sync, with null-not-zero gaps
7. `model_catalog` seeded from the `sku` / `sku_price` catalogue, with deprecation dates

Map each one to an OpenTelemetry GenAI attribute where one exists (`gen_ai.request.max_tokens`, `gen_ai.response.finish_reasons`, `gen_ai.usage.*`). Peek-specific keys go under a `peek.*` namespace.

## 8. What each data source can support
| Source | Budgets | Anomalies | Unit economics | AI ops suggestions |
|---|---|---|---|---|
| Provider admin APIs (Anthropic, OpenAI, ChatGPT Enterprise) | Monitor / mirror, hourly to daily | Daily and hourly series, rate and mix | Allocated only | Channel, tier, deprecation, seat right-sizing |
| Seat tools via CSV or admin API (Claude Team, Cursor, Copilot, ChatGPT Business) | Monitor, daily | Daily per user | Allocated only | Seat right-sizing, pool usage |
| Cloud FOCUS exports (Bedrock, Azure, Vertex) | Monitor, daily | Daily, idle capacity | Allocated unless tagged | PTU right-sizing, channel choice |
| **Peek proxy / gateway / OTel** | **Enforce** + monitor, near real time | Per request: retries, cache, errors | **Measured** per customer / feature / work item | Full set, including experiments |

**Product consequence:** the deeper uses (enforcement, request-level anomalies, measured unit economics, safe model switching) all depend on traffic Peek can see. That supports the onboarding answer of "OTel and gateway as equal first-class routes", and makes instrumentation part of the paid offer rather than an extra.
