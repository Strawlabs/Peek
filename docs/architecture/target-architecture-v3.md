# Peek target architecture v3: AI FinOps and business value

**Status:** proposal for founder review, 2026-12-06. It supersedes `target-architecture-v2.md`.

> **Amended by `target-architecture-v3.1.md`.** It changes principal binding (§7.1), the allocation formula and edge cases (§8.2–8.5), invoice adjustments (§8.1), ROI statistics and the support example (§9.2–9.6), storage placement and dedupe (§6.3, §7, §10.2), and regional operations (§10.4–10.5). Where the two disagree, v3.1 wins.

**Kept from v2:**
- credentials collected once and decrypted only by the worker
- background ingestion through a queue
- the invoice as an optional true-up
- the platform and runtime streams kept separate until the canonical model

**What v3 changes:**
- the gateway becomes optional
- cost attribution becomes pricing-aware
- value and ROI are split into ten separately evidenced metrics
- the canonical model gets a typed dimension registry
- runtime telemetry gets its own store and scaling path

Peek must answer three questions:

1. How much are we spending on AI?
2. Which agents and business workflows consume that spend?
3. What measurable business value do those agents deliver in return?

### Labels used for provider and standard facts

| Label | Meaning |
|---|---|
| ✅ **Verified** | Checked against official docs in S0 (2026-11-30) or today (2026-12-06), and recorded in `anthropic-ingestion.md` / `provider-capability-registry.md` |
| 📘 **Published, not re-checked** | A public standard, pricing structure or product feature known from documentation, but not re-read for this document. Confirm in the adapter's fixture tests. |
| 🧪 **Needs a PoC** | Plausible, but must be proven against a real account before we commit to it |
| 🔶 **Assumption** | A design or market assumption, not a provider fact |

---

## Contents

1. Pushback on the brief
2. End-to-end architecture
3. Customer onboarding and integration journey
4. Provider (platform) ingestion
5. Telemetry integration patterns, with the gateway as one option
6. Canonical data model and dimension registry
7. Event correlation and identity resolution
8. Cost attribution methodology, with worked examples
9. Business outcome and ROI methodology, with worked examples
10. Enterprise security and scalability
11. Roadmap and phase dependencies
12. Impact on the existing v2 implementation
13. Decision records
14. Open questions and founder decisions

---

## 1. Pushback on the brief

The brief is right on the substance. Five points needed adjusting rather than adopting as written:

| Brief says | Pushback | What v3 does |
|---|---|---|
| Support hosted gateway, self-hosted gateway, OTel, SDK **and** existing API gateways | Each existing-gateway connector (Kong, Apigee, APIM, LiteLLM, Portkey…) is a separate mapping to maintain. Five integration modes at launch spreads a small team thin. | One **telemetry contract**: OTel GenAI plus a few Peek attributes. Every mode emits it. The first wave is **key-per-agent mapping (no code)** plus OTel. The gateway and the SDK come next. Existing-gateway connectors are built one at a time, on customer demand. |
| Control groups for outcomes | Many customers can't or won't run holdouts, especially for support and engineering. Requiring them blocks every ROI report. | An **evidence ladder**: experiment > quasi-experiment (difference-in-differences, pre/post) > system-of-record count > estimate > declared. Every figure shows its rung. ROI headlines use only verified rungs. |
| Exact agent-level cost | Providers report cost per day × key × model, not per request. Per-agent and per-run cost is always **allocated**, so it can't be measured exactly. | Pricing-aware allocation that reconciles to the provider figure to the cent, labelled *allocated*. An explicit unattributed residual. |
| "Customer-hosted deployments" | A fully self-hosted Peek (control plane, stores, UI) is a second product and a support burden we can't carry pre-Series A. | **Self-hosted data-plane components only**: gateway, OTel collector, redaction. They ship metadata to a Peek regional cell. The full platform stays SaaS, with an optional dedicated cell. |
| Ten value metrics | Correct as a model. But ten numbers on a dashboard means nobody reads any of them. | All ten are computed and stored. The UI headlines three: **AI spend, verified net value, ROI on verified value**. The rest are a drill-down. |

---

## 2. End-to-end architecture

```mermaid
flowchart LR
  subgraph Sources
    PA[Provider admin & billing APIs<br/>Anthropic · later OpenAI, Bedrock, Azure]
    FILES[Files<br/>CSV exports · invoices · contracts]
    RT[Runtime telemetry<br/>OTel · SDK · Peek gateway · existing gateways]
    BIZ[Business systems<br/>outcome API · webhooks · CRM / ticketing / Git]
  end

  subgraph "Platform plane (pull, batch)"
    SCH[Scheduler pg_cron] --> Q[(Job queue pgmq)]
    Q --> W[Ingestion workers<br/>static egress IP, KMS decrypt]
  end

  subgraph "Runtime plane (push, streaming)"
    IN[Ingest edge<br/>OTLP/HTTP · REST · log drains] --> BUF[(Durable buffer<br/>object storage now, Kafka later)]
  end

  subgraph Stores
    PG[(Postgres<br/>control plane · registry · money · facts at day grain)]
    CH[(ClickHouse<br/>spans · runs · request-grain facts · rollups)]
    OBJ[(Object storage<br/>raw evidence · archive)]
  end

  subgraph "Derivation (deterministic, versioned)"
    IR[Identity & binding resolution]
    AL[Cost allocation engine]
    VE[Value engine<br/>baselines · experiments · attribution]
  end

  SEM[Semantic layer<br/>versioned metrics with grain + evidence class]
  APP[Product: FinOps · Agent FinOps · Business Value · API · exports]

  PA --> W --> PG
  W --> OBJ
  FILES --> W
  RT --> IN
  BUF --> CH
  BUF --> OBJ
  BIZ --> IN
  PG <--> IR
  CH <--> IR
  PG --> AL
  CH --> AL
  AL --> PG
  AL --> CH
  PG --> VE
  CH --> VE
  VE --> PG
  PG --> SEM
  CH --> SEM
  SEM --> APP
```

**Principles:**

1. **Two collection planes, one model.**
   - The platform plane *pulls* provider-reported truth. The runtime plane *receives* what customers' systems emit.
   - They never write to each other's tables. They meet only through canonical keys (§7) in the derivation layer.
2. **Money lives in Postgres; volume lives in ClickHouse.**
   - Postgres holds: provider cost at day grain, contracts, invoices, allocations, value claims and report snapshots.
   - ClickHouse holds: spans, runs and request-grain facts.
3. **Every number carries provenance:** source kind, mapping version, evidence class, and the raw evidence it came from.
4. **Derivations are reproducible.** Allocation and value runs are versioned. Inputs are revisioned and never edited in place. A report snapshot can be recomputed as of its date.

---

## 3. Customer onboarding and integration journey

| Step | Who at the customer | Effort | What Peek returns | Phase |
|---|---|---|---|---|
| 1. **Connect provider** | Anthropic org admin / Enterprise primary owner | ~10 min, one read-only key, entered once | Capability probe: what Peek can and can't see, and why | 1 |
| 2. **Baseline** | none (background) | 0 | Up to 12 months of spend by model, product, workspace, API key and person. Seat utilisation for Enterprise. Email when the backfill finishes. | 1 |
| 3. **Contract terms** (optional) | FinOps / procurement | 5 min form | Seat price, discounts, commits, so Enterprise seat cost and effective rates are *estimated from contract* | 1 |
| 4. **Map applications and agents** | Platform engineering | 15–30 min, no code | Peek suggests applications and agents from the workspaces and API keys it sees, for the customer to confirm. Where keys are already per agent, agent cost is reported cost straight away. | 2 |
| 5. **Choose a telemetry path** (decision tree in §5.3) | Platform engineering | From an env var to a few lines per agent | Run-level visibility: calls, tools, retries, latency, allocated cost per run | 2 |
| 6. **Define outcomes and evidence** | Business owner + analyst | 30–60 min per agent, guided templates | Outcome definitions, value method, baseline or experiment design | 3 |
| 7. **Connect outcome sources** | Ops / RevOps / Eng | API call, webhook, CSV, later native connectors | Verified, estimated and declared value. ROI and payback, each with its evidence class. | 3 |
| 8. **Invoice true-up** (optional) | Finance | Monthly upload | Reconciled month with an explicit variance line | Any |

**Value is delivered after steps 2, 4, 5 and 7.** A customer who stops at step 4 still has agent-level FinOps, with no traffic going through Peek and no code changes.

---

## 4. Provider (platform) ingestion

This is unchanged from v2 §2–§3 in substance. It's restated here, with the changes marked.

### 4.1 What Anthropic exposes (✅ verified unless marked)

| Org type | Credential | Endpoints | Grain | Gaps |
|---|---|---|---|---|
| Claude Console (API platform) | Admin key `sk-ant-admin01…`, ≤ 90-day expiry, not scope-limited | `/v1/organizations/analytics/usage`, `/cost` (beta header `analytics-usage-cost-2026-08-24`). Claude Code Analytics (one day per call). `/organizations/me`, users, workspaces, api_keys. | Day (1 h available) × `group_by` ≤ 5 of actor, model, product, workspace_id, api_key_id, … | Data from 2026-01-01 only; 365-day lookback; windows ≤ 31 days; HIPAA-ready orgs get 400; beta API may change |
| Claude Enterprise | Key with `read:analytics` (+ `read:members`), created by the primary owner after enabling the Analytics API | Same usage/cost, plus `/analytics/users` (one date per call) and `/analytics/summaries` | Day; per user | 60 requests/min per org. **Seat fees are in no API**, and cost covers usage credits only. No agent concept. |
| Claude Team | none | Spend CSV export | Day × user × model | No API: files only |

- Cost amounts are cent strings with 6 dp (✅). Cost rows can fan out by `cost_type` (✅).
- **Whether cost can be split by token category** (input / output / cache) at the API level, rather than derived from usage × price, is 🧪. The allocation method (§8) doesn't depend on it.

### 4.2 Runtime: kept from v2

- **Credentials:**
  - an encrypt-only intake edge function (it holds only the public key)
  - decryption only in the worker, via KMS
  - AAD bound to org, connector and credential
  - fingerprint-only display, rotation with 24-hour overlap, expiry alerts, crypto-shred on disconnect
- **Queue and workers:**
  - `pg_cron` → `pgmq` → stateless workers with a static egress IP
  - each job is split into tasks of under 60 s (a 31-day window, one Enterprise day), each idempotent and resumable
  - a per-provider-org token bucket shared across workers
- **Schedules:** backfill on connect, hourly or daily increments with a 3-day overlap, a revision sweep on day 8 of each month.
- **Failures:**
  - retry with jitter on 429 and 5xx
  - pause and notify on 401 or 403
  - circuit breaker, dead-letter queue, freshness and coverage shown on every page

### 4.3 What changes in v3

| Change | Why |
|---|---|
| Platform facts get the canonical keys `provider_account_id`, `scope_id`, `principal_id`, `model_id`, plus token categories as **separate measures** (input_uncached, cache_read, cache_write_5m, cache_write_1h, output) | Pricing-aware allocation (§8) needs categories. Bindings (§7) need principals. |
| `reported_cost` moves from `consumption` into `cost_fact` | Usage and cost arrive at different grains on Bedrock and Azure (CUR has dollars but no tokens; metrics have tokens but no dollars). |
| Normalisation is versioned per source (`mapping_version`) and can be re-run from raw evidence | The beta API will change. Re-deriving beats re-fetching outside the 365-day window. |
| Every adapter declares its **reconciliation cell**, the finest grain at which it reports money (Anthropic: day × api_key × workspace × model × product) | This is the unit the allocation engine conserves (§8). |

---

## 5. Telemetry integration patterns, with the gateway as one option

### 5.1 One telemetry contract, many transports

Every runtime integration emits the same **Peek telemetry contract**:

- **OTel GenAI semantic conventions** (📘, still in *Development* status in OpenTelemetry, so Peek pins a version and maps old attribute names):
  - spans with `gen_ai.operation.name` of `invoke_agent`, `chat`, `execute_tool` or `embeddings`
  - attributes `gen_ai.provider.name`, `gen_ai.request.model`, `gen_ai.response.model`, `gen_ai.usage.input_tokens`, `gen_ai.usage.output_tokens`, `gen_ai.agent.id`, `gen_ai.agent.name`, `gen_ai.conversation.id`, `gen_ai.tool.name`, `gen_ai.tool.call.id`, `error.type`
- **Peek extensions** (namespaced, optional):
  - `peek.agent.key`: a registered agent reference
  - `peek.run.id`
  - `peek.workflow.key`: a business key such as `ticket:48213` or `lead:0091`
  - `peek.attempt`
  - `peek.usage.cache_read_tokens`, `peek.usage.cache_write_tokens`
  - Cache-token attributes are 🧪 against the pinned semconv version: if the standard defines them, Peek uses those instead.
- **Transport:** OTLP/HTTP (protobuf or JSON) to the regional ingest endpoint, authenticated by an **ingest token** scoped to org, environment and optionally agent.

Because the contract, not the transport, is the integration point, an agent instrumented once works with any combination of gateway, collector or SDK, and provider changes don't affect it.

### 5.2 Integration modes compared

| Mode | How | In the request path? | Tokens by category | Run & tool grouping | Retries | Can enforce (budgets, blocking) | Customer effort | If Peek is down | Status |
|---|---|---|---|---|---|---|---|---|---|
| **M0 Key / workspace mapping** | Each agent uses its own provider API key or workspace. Peek binds key → agent in the registry. | No | ✅ (from provider usage API) | ❌ (day grain only) | ❌ | ❌ | Minutes, no code | No effect | ✅ Anthropic `api_key_id` / `workspace_id` grouping |
| **M1 OTel (existing collector or Peek collector)** | Customer's OTel collector adds an exporter to Peek. Or framework auto-instrumentation (OpenLLMetry, OpenInference, vendor SDK). | No | Depends on instrumentation (🧪 per library) | ✅ if spans are nested under `invoke_agent` | ✅ (span per attempt) | ❌ | Low if OTel already exists | Collector buffers and retries. Data may be delayed, never lost within buffer limits. | 📘 standard; 🧪 per library |
| **M2 Peek SDK** | Thin wrapper over the Anthropic / OpenAI SDKs. Emits the contract via OTel. Provides `with peek.run(...)`. | No | ✅ (reads the provider response `usage`) | ✅ | ✅ | Soft (client-side budget checks) | A few lines per agent | No effect (async export) | 🔶 to build |
| **M3 Hosted Peek gateway** | Change `base_url` and key. Anthropic-native `/v1/messages` + OpenAI-compatible. | **Yes** | ✅ | ✅ with headers | ✅ | ✅ hard | Two config lines | Fail-open only if the client has a fallback route (see §10.6) | 🔶 to rebuild (today's gateway is OpenAI-shaped only) |
| **M4 Self-hosted Peek gateway** | The same container in the customer's VPC. Ships metadata only. | Yes (theirs) | ✅ | ✅ | ✅ | ✅ | Deploy + config | Their availability; telemetry buffered locally | 🔶 |
| **M5 Existing API gateway** | Log drain or plugin from Kong AI Gateway, Azure APIM (token-metric policies), LiteLLM (callbacks/OTel), Cloudflare AI Gateway (logs) → Peek ingest, with a per-gateway mapping template | Their gateway | Varies (🧪 each) | Usually no run concept: needs header pass-through | Partial | Their gateway | Config on their side | No effect | 📘 features; 🧪 each mapping |
| **M6 Claude Code OTel** | `CLAUDE_CODE_ENABLE_TELEMETRY` + OTLP exporter env vars. `OTEL_RESOURCE_ATTRIBUTES` carries team / agent. | No | ✅ token metrics by type (📘) | Session-level | n/a | ❌ | Managed settings push | No effect | 📘; 🧪 mapping on Enterprise seats |

**Recommendation:**

- **Launch with M0 and M1, and use M6 for coding agents.** Together they cover "we already have gateways and observability" and "nothing may go through a third party" without Peek touching the request path.
- **M2 and M3 follow,** for customers who want the simplest path or need enforcement.
- **M4 and M5** are built when a signed customer needs them.

### 5.3 Choosing a path (shown to the customer)

```mermaid
flowchart TD
  S[Agent in production] --> K{Has its own provider key<br/>or workspace?}
  K -- yes --> M0[M0: bind key → agent<br/>daily agent cost, no code]
  K -- no --> K2{Can you give it one?}
  K2 -- yes --> M0
  M0 --> R{Need run-level detail<br/>tools, retries, cost per run?}
  K2 -- no --> R
  R -- no --> DONE[Done]
  R -- yes --> O{Already run OTel<br/>or an observability stack?}
  O -- yes --> M1[M1: add Peek exporter]
  O -- no --> G{Existing AI/API gateway?}
  G -- yes --> M5[M5: gateway log drain]
  G -- no --> T{Allowed to route<br/>LLM traffic via a SaaS?}
  T -- yes --> M3[M3: hosted gateway]
  T -- no --> M24[M2 SDK or M4 self-hosted gateway]
```

### 5.4 Consistent attribution across modes

Consistency comes from **the registry, not the transport**:

1. Every mode resolves to the same canonical `agent_id` through **bindings** (§7.1): a provider key, an ingest token, an OTel `service.name` + `gen_ai.agent.id`, a gateway key or a gateway consumer ID. Each binding has a validity window and a confidence level.
2. Every mode produces the same span shape, so run, tool and retry semantics are identical.
3. When two modes report the same call (for example, an existing gateway **and** the SDK), dedupe on `(trace_id, span_id)`, or on the provider response ID (Anthropic `msg_…`, OpenAI response ID). The precedence is configurable, and **gateway > SDK > OTel library > log drain** by default.
4. Whatever the mode, **money always comes from the platform plane** through allocation (§8). Runtime telemetry provides weights, never final cost. So switching from M1 to M3 changes the precision of attribution, never the totals.

---

## 6. Canonical data model and dimension registry

### 6.1 Entity definitions (and why each exists)

| Entity | Definition | Examples | Not to be confused with |
|---|---|---|---|
| **Organization** | A Peek tenant: the customer company | Acme Corp | — |
| **Provider account** | The billing or tenancy root at a provider | Anthropic org; OpenAI org; AWS payer/linked account; Azure subscription | A Peek org can have many |
| **Provider scope** | A container *inside* a provider account. **Kind** is one of `workspace`, `project`, `resource_group`, `resource`, `deployment`, `inference_profile`, `region`. Hierarchical (`parent_scope_id`). | Anthropic workspace "search"; OpenAI project "support-bot"; Azure deployment "gpt-prod-eus"; Bedrock application inference profile | **Application**: scopes are the provider's structure, applications are the customer's |
| **Workspace / Project / Deployment** | Kinds of provider scope, kept as kinds rather than separate tables, because each provider has 1–3 levels and they must be filtered and rolled up uniformly | — | — |
| **Application** | A customer software system that owns agents. It spans providers. | "Customer Support Platform" | Provider project |
| **Agent** | A logical, purpose-bearing AI worker registered in Peek, with an owner, a business function and outcome definitions | "Tier-1 Support Resolver" | A model, a key or a deployment |
| **Agent version** | An immutable revision of an agent's prompt, model or tool configuration (optional) | v14 | — |
| **Workflow** | A business process definition | "Ticket resolution", "Lead → opportunity" | — |
| **Workflow instance** | One business case, identified by a **business key** | `ticket:48213` | A trace, which is technical and short-lived |
| **Agent run** | One execution of one agent. It may contain many LLM calls, tools and retries, across providers and models, and may have a parent run (multi-agent). | run 7f3… | — |
| **Span** | A unit of work inside a run. Kind is `agent`, `llm`, `tool`, `retrieval` or `handoff`. | One `/v1/messages` call | — |
| **Model** | The canonical model (family, version), mapped from provider model IDs, with per-category prices in the **price book** | `claude-sonnet-4-5` via Anthropic and via Bedrock is one canonical model with two provider offerings | — |
| **Principal** | Anything that authenticates to a provider or to Peek. Kind is `user`, `api_key`, `service_account`, `workload_identity` (IAM role, Entra managed identity, WIF), `gateway_key` or `ingest_token`. | `apikey_01SEARCH…`; `arn:aws:iam::…:role/support-agent` | **Person**, a human who may own principals |
| **User / person** | A human in the customer org, matched by email or SSO | alice@acme.com | User principal (the provider's account for that human) |
| **API key** | A principal kind. Provider-issued. | — | Gateway key (Peek-issued) |
| **Service account** | A principal kind. A non-human provider account. | Anthropic service account | — |
| **Workload identity** | A principal kind. Cloud IAM identity. | AWS role, Entra MI | — |

**Bindings** connect principals to persons, applications and agents. See §7.1.

### 6.2 ER diagram

```mermaid
erDiagram
  ORGANIZATION ||--o{ PROVIDER_ACCOUNT : connects
  PROVIDER_ACCOUNT ||--o{ PROVIDER_SCOPE : contains
  PROVIDER_SCOPE ||--o{ PROVIDER_SCOPE : parent_of
  ORGANIZATION ||--o{ PRINCIPAL : has
  PROVIDER_ACCOUNT ||--o{ PRINCIPAL : issues
  ORGANIZATION ||--o{ PERSON : employs
  ORGANIZATION ||--o{ APPLICATION : owns
  APPLICATION ||--o{ AGENT : contains
  AGENT ||--o{ AGENT_VERSION : versions
  PRINCIPAL ||--o{ BINDING : "is bound by"
  BINDING }o--o| PERSON : to
  BINDING }o--o| AGENT : to
  BINDING }o--o| APPLICATION : to
  ORGANIZATION ||--o{ WORKFLOW : defines
  WORKFLOW ||--o{ WORKFLOW_INSTANCE : "business key"
  WORKFLOW_INSTANCE ||--o{ AGENT_RUN : involves
  AGENT ||--o{ AGENT_RUN : executes
  AGENT_RUN ||--o{ AGENT_RUN : parent_of
  AGENT_RUN ||--o{ SPAN : contains
  SPAN }o--|| MODEL : "llm spans use"
  SPAN }o--o| PRINCIPAL : "authenticated as"
  MODEL ||--o{ PROVIDER_MODEL : "offered as"
  PROVIDER_MODEL ||--o{ PRICE_ENTRY : priced_by
  PROVIDER_ACCOUNT ||--o{ USAGE_FACT : reports
  PROVIDER_ACCOUNT ||--o{ COST_FACT : reports
  USAGE_FACT }o--|| PROVIDER_SCOPE : in
  USAGE_FACT }o--o| PRINCIPAL : by
  COST_FACT }o--|| RECON_CELL : "keyed by"
  RECON_CELL ||--o{ ALLOCATION : "conserved into"
  ALLOCATION }o--o| AGENT : to
  ALLOCATION }o--o| AGENT_RUN : "to (run grain)"
  AGENT ||--o{ OUTCOME_DEFINITION : measures
  OUTCOME_DEFINITION ||--o{ OUTCOME_EVENT : types
  OUTCOME_EVENT }o--o| WORKFLOW_INSTANCE : "for"
  OUTCOME_EVENT }o--o| AGENT_RUN : "from"
  OUTCOME_DEFINITION ||--o{ EXPERIMENT : "evaluated by"
  OUTCOME_DEFINITION ||--o{ VALUE_CLAIM : yields
  VALUE_CLAIM }o--|| EVIDENCE : "backed by"
  DIMENSION_DEF ||--o{ DIMENSION_MAPPING : "mapped from"
```

**Where each lives:**
- **Postgres:** everything except `SPAN` and request-grain facts.
- **ClickHouse:** `SPAN`, `AGENT_RUN` (derived summary), `request_fact`, rollups.
- **Postgres dictionaries** (agent, binding, model, price) are mirrored into ClickHouse dictionaries for joins.

### 6.3 Facts (one table per grain; never summed across grains)

| Fact | Grain | Store | Evidence class of money |
|---|---|---|---|
| `usage_fact` (today's `consumption`) | Provider bucket (day/hour) × scope × principal × model × product | Postgres | — (quantities are *reported*) |
| `cost_fact` | Recon cell (day × finest provider grouping) × cost_type | Postgres | reported |
| `activity_fact` | Person × product × day | Postgres | — |
| `entitlement_fact` | Seat × period | Postgres | contract / invoiced |
| `span` | One span | ClickHouse | estimated (price book) → allocated after the cell closes |
| `allocation` (today's `cost_assignment`, extended) | Recon cell × target (agent / application / person / run-rollup / **unattributed**) | Postgres (+ run-grain mirror in ClickHouse) | allocated |
| `outcome_event` | One business event | Postgres (ClickHouse when > 10M/month per tenant) | declared / system-of-record |
| `value_claim` | Outcome definition × period × value component | Postgres | verified / estimated / declared |

### 6.4 Dimension registry (replaces the bare `attrs` bag)

`attrs` stays as **storage**, but nothing may be written into it unless it's a registered key. Unknown keys are counted and quarantined, not dropped silently.

```
dimension_def
  key              text   -- 'agent_id', 'anthropic.inference_geo', 'acme.cost_centre'
  version          int
  scope            text   -- 'standard' | 'provider:<name>' | 'org:<org_id>'
  data_type        text   -- string | int | decimal | bool | date | enum | id_ref
  enum_values      text[] -- for enum
  id_ref_entity    text   -- 'agent' | 'principal' | ... when data_type = id_ref
  cardinality      text   -- low (<1k) | medium | high (>100k): decides storage and if groupable
  pii_class        text   -- none | pseudonymous | personal → hash, drop, or keep per org policy
  roles            text[] -- filterable, groupable, partition_hint
  storage          text   -- 'column:<name>' (promoted) | 'attrs_str' | 'attrs_num'
  status           text   -- proposed | active | deprecated
  effective_from   date

dimension_mapping
  source_kind      text   -- 'anthropic.analytics_usage', 'otel.genai', 'gateway.kong', ...
  source_path      text   -- JSON path or OTel attribute: 'workspace_id', 'gen_ai.agent.id'
  dimension_key    text
  transform        text   -- identity | lower | regex(...) | lookup(table) | bind(principal→agent)
  mapping_version  int
  effective_from   date

measure_def
  key              text   -- input_uncached_tokens, cache_read_tokens, reported_cost, runs, outcome_value
  unit             text   -- tokens | requests | USD | INR | seconds | count
  additivity       text   -- additive | semi_additive (seats: sum across people, not time) | non_additive (rates, latency)
  aggregations     text[] -- sum | max | avg | p50/p95 (only where valid)
  valid_grains     text[] -- where the measure may be read
```

**Rules:**
- **Standard dimensions** (organization, provider, provider account, scope, application, agent, run, model, principal, person, team, environment, product, service tier, region) are promoted columns from day one.
- **Provider-specific dimensions** (`anthropic.inference_geo`, `bedrock.inference_profile_arn`, `azure.deployment_sku`) and **customer tags** live in typed maps: `attrs_str Map(String,String)` and `attrs_num Map(String,Float64)` in ClickHouse; `jsonb` in Postgres, validated by the registry.
- **Promotion:** a key used in more than N% of tenant queries, or needed for partition pruning, becomes a materialised column through a migration. The query compiler switches over transparently.
- **Provenance:** every fact row carries `source_kind`, `mapping_version`, `raw_id`. Changing a mapping bumps the version and triggers re-derivation from raw evidence for the affected window.
- **Aggregation safety:** the semantic layer refuses aggregations a measure doesn't allow, such as summing p95 latency, or summing seats across months.

### 6.5 Multi-provider and multi-agent execution

- A single **agent run** can contain LLM spans on Anthropic Sonnet, OpenAI and Bedrock, plus tool spans. Each span carries its own provider, model and principal, so it falls into its own reconciliation cell. The run's cost is the sum of its spans' allocated costs across cells (§8.5).
- **Multi-agent workflows:** a parent `invoke_agent` span creates child runs (`parent_run_id`). Asynchronous handoffs across hours or days are joined by the **workflow instance** business key, not by trace ID.
- **Adding OpenAI, Bedrock or Azure** means adding scope kinds, principal kinds, provider models and price entries, which are rows. Adapters and mappings are code plus registry rows. **No new core table.**

---

## 7. Event correlation and identity resolution

### 7.1 How agent identity is established (strongest first)

> **v3.1:** rank 2 requires an attested, unconflicted **exclusive** binding. See v3.1 §1.

| Rank | Signal | Confidence | Notes |
|---|---|---|---|
| 1 | Peek-issued credential bound to one agent: a gateway key or an agent-scoped ingest token | High | Can't be spoofed by payload content |
| 2 | Provider principal bound **1:1** to an agent (M0: a dedicated API key, workspace or IAM role) | High | Binding is time-bounded. If a key is later shared, its confidence drops. |
| 3 | OTel resource `service.name` + `gen_ai.agent.id` / `peek.agent.key` matched to a registered agent | Medium | Payload-asserted, so it's only trusted within the ingest token's org and environment |
| 4 | Provider principal shared by several agents, with telemetry weights | Medium (allocated) | Allocation, not identity |
| 5 | None | — | Lands as **Unattributed**, broken down by scope / key / service |

`binding(principal_id | ingest_token | otel_selector → agent_id | application_id | person_id, valid_from, valid_to, confidence, source: admin | suggested | auto)`.

**Suggested bindings:**
- Peek proposes bindings from new API keys, workspaces and service names; an admin confirms them.
- Nothing is attributed automatically above "medium" without confirmation.

### 7.2 Propagation of run and trace IDs

- **Within a process or service call chain:** W3C `traceparent` (standard OTel context propagation). The root `invoke_agent` span defines the run; `run_id` defaults to that span's ID unless `peek.run.id` is set.
- **Across async boundaries** (queues, schedulers, human handoffs): OTel **baggage** carries `peek.run.id` and `peek.workflow.key`. Where baggage can't propagate, the customer passes the workflow key explicitly.
- **To outcomes:** `POST /v1/outcomes` accepts `run_id` and/or `workflow_key`. Outcomes nearly always know the business key (ticket ID, lead ID, PR number), so **the business key is the primary join**, and `run_id` is a refinement.
- **Gateway mode:** headers `x-peek-run-id` and `x-peek-workflow-key`, or `traceparent` / `baggage` forwarded as-is.

### 7.3 Runs, retries, failures and tools

| Situation | Representation |
|---|---|
| Many LLM calls in one run | `llm` spans, children of the run's root span |
| Tool execution | `tool` span (`gen_ai.tool.name`, `gen_ai.tool.call.id`, duration, status). A **client-side** tool's cost is its compute (optional, from the customer), and its LLM cost is the follow-up call. **Provider server tools** (for example web search) are a separately priced `cost_type` and are attributed as their own line. |
| Retry | Each attempt is its own span with `peek.attempt = n`, linked to the first attempt. Tokens billed on failed attempts count toward the run, and are also reported as **retry waste**. |
| Failed call, nothing billed (rejected, overloaded) | Span with `error.type` and zero usage |
| Stream cut mid-response | Usage taken from the final usage event if received. Otherwise estimated from streamed output (`evidence = estimated`, 🧪 per provider). |
| Run failed overall | `agent_run.status = failed`. Cost is still attributed; the outcome link is absent. Feeds *cost per successful outcome*. |
| Duplicate events | Dedupe on `(org, trace_id, span_id)`, then on the provider response ID |

### 7.4 Normalising usage across providers

| Canonical measure | Anthropic (✅ Messages API `usage`) | OpenAI (📘) | Bedrock Converse (📘) |
|---|---|---|---|
| `input_uncached` | `input_tokens` | `prompt_tokens − cached_tokens` (**cached tokens are included in prompt tokens**: a normalisation trap) | `inputTokens` |
| `cache_read` | `cache_read_input_tokens` | `prompt_tokens_details.cached_tokens` | `cacheReadInputTokens` |
| `cache_write` (5 m / 1 h) | `cache_creation_input_tokens` (+ TTL breakdown) | n/a (automatic caching) | `cacheWriteInputTokens` |
| `output` | `output_tokens` | `completion_tokens` (includes reasoning tokens) | `outputTokens` |
| `reasoning` (informational, not added) | — | `completion_tokens_details.reasoning_tokens` | — |
| Server tools | `server_tool_use.web_search_requests` | per-tool usage items | — |
| Modifiers | `service_tier`, batch, geo | `service_tier`, batch | on-demand / provisioned, profile |

Each adapter has fixture tests asserting this table.

### 7.5 Missing or incomplete attribution: shown, never hidden

Every page shows **coverage**:

- **Cost coverage** = allocated-to-agent cost ÷ reported cost, by cell, with the gap listed as *Unattributed*, broken down by key / workspace / model
- **Telemetry completeness** = runtime-estimated cost ÷ platform-estimated cost per cell (§8.2)
- **Run linkage** = runs with a workflow key ÷ runs
- **Outcome linkage** = outcomes joined to a run or workflow instance ÷ outcomes

If coverage drops below a threshold (default 90%), the page shows a warning **naming the cause**: a new unbound key, a service with no agent, or a telemetry drop.

---

## 8. Cost attribution methodology

### 8.1 Cost classes (never mixed in one figure without labels)

| Class | Meaning | Source | Can be summed with |
|---|---|---|---|
| **Billed** | On an invoice | Invoice true-up | billed |
| **Reported** | Provider cost API figure | Platform plane | reported |
| **Allocated** | Reported (or billed) cost distributed by a documented rule | Allocation engine | allocated: and Σ allocated = the source reported/billed figure, exactly |
| **Estimated** | Quantity × price book (list or contract) | Runtime telemetry before the cell closes; seat cost from contract | estimated only |
| **Measured** | Applies to **quantities** (tokens, requests, latency) observed by Peek's runtime plane. Peek never "measures" money. | Runtime | — |

**Precedence for the headline "AI spend":** billed (if the month is reconciled) > reported > estimated. Allocated is a *breakdown* of a headline, never added to it.

### 8.2 Algorithm: pricing-aware, cell-conserving

> **v3.1 correction:** steps 2–6 below can give a negative residual when telemetry exceeds platform usage by up to 2%. They're replaced by `f = C_u / max(E_pl, Σw)`, which keeps U ≥ 0. Edge cases are covered in v3.1 §3.

**Reconciliation cell `c`:** the finest grain at which the provider reports money. For Anthropic: `(provider_account, day, workspace, api_key, model, product, service_tier, cost_type)`. Allocation never crosses cells.

For each cell, with token categories `k` ∈ {input_uncached, cache_read, cache_write_5m, cache_write_1h, output} and list price `p_k(model, tier, date)` from the versioned price book:

1. **Provider-side estimate:** `E_pl(c) = Σ_k Q_k(c) · p_k`, from **platform** usage quantities `Q_k`.
2. **Effective rate:** `ρ(c) = C(c) / E_pl(c)`, where `C(c)` is the reported cost. ρ captures discounts, credits and tier pricing *for that cell*. It's 1.0 at list price.
3. **Agent weight:** `w_a(c) = Σ_k q_{a,k}(c) · p_k`, from **runtime** quantities for agent `a` (or from the platform quantities directly when the cell's key is bound 1:1 to agent `a`, which is M0).
4. **Allocated cost:** `A_a(c) = ρ(c) · w_a(c)`.
5. **Unattributed residual:** `U(c) = C(c) − Σ_a A_a(c) = ρ(c) · (E_pl(c) − Σ_a w_a(c))`.
6. **Over-coverage guard:** if `Σ_a w_a(c) > E_pl(c) · (1 + τ)` (τ = 2%), the telemetry claims more usage than the provider reported. This is usually duplicate events, a day-boundary or time-zone mismatch, or a shared key carrying traffic from another org.
   - Set `A_a = C · w_a / Σ w`, `U = 0`.
   - Flag the cell `over_coverage`.
   - Raise a data-quality alert.
7. **Rounding:** compute in `numeric` and round to cents by **largest remainder**, with a deterministic tie-break (agent ID order, then unattributed). Σ equals `C(c)` exactly.
8. **Versioning:** each allocation row records `alloc_run_id`, `calc_version`, `price_book_version`, `cost_fact.revision`, `usage_fact.revision`, the telemetry watermark, `method` (`direct_1to1` | `priced_weight` | `unattributed`) and `confidence`.
   - When Anthropic revises a cost (about 7 days after month end), a new cost revision triggers re-allocation for that cell only.
   - Report snapshots keep the old run and show a "revised since issue" marker.

**Why ρ is multiplied by the agent's *priced* weight rather than divided by the gateway total:**
- Dividing by the gateway total would push the cost of uninstrumented traffic onto instrumented agents.
- Using `E_pl` as the denominator charges each agent at the cell's effective rate for what *it* consumed, and leaves the rest visible as Unattributed.

**When no agent-level runtime data exists:**
- **M0 bound keys** give `direct_1to1` (A = C).
- **Shared keys with no telemetry** go wholly to Unattributed at agent level. The cost is still attributed to its key, workspace or person, which are higher levels.
- Peek **never** spreads by headcount or evenly by default. A customer can opt in to a documented spread rule, such as by team share, and it's labelled `allocated (rule: …)`, confidence low.

**Coarser providers:**
- The same algorithm runs at the provider's grain. For example, Bedrock CUR at account × model × day (with application inference profile tags where present: 📘 / 🧪).
- Coarser cells mean larger Unattributed shares until telemetry fills in. That's the honest result.

**Seats** (Claude Enterprise, ChatGPT Enterprise):
- Seat cost is a separate cell (period × plan).
- It's allocated to **persons** by measured activity (the existing S3 `proportional` method), or kept per person if seat-assigned.
- An agent running on a seat, such as Claude Code under an Enterprise seat, can receive a share via M6 telemetry, labelled *allocated, low confidence*.

### 8.3 Worked example: two agents, three models, four token categories

**Illustrative list prices** (USD per million tokens; **not** the price book; the real price book is versioned per model and date):

| Model | input | output | cache read | cache write 5m |
|---|---|---|---|---|
| Sonnet | 3.00 | 15.00 | 0.30 | 3.75 |
| Opus | 5.00 | 25.00 | — | — |
| Haiku | 1.00 | 5.00 | — | — |

The ratios used (cache read = 0.1× input, 5-minute cache write = 1.25× input) follow Anthropic's published pricing structure (📘).

**Cell A:** 2026-11-10, workspace `prod`, key `K1`, Sonnet. Reported cost `C` = **$243.00**.

| Quantity (M tokens) | input | output | cache read | cache write | Total tokens | Priced weight |
|---|---|---|---|---|---|---|
| Platform (provider usage API) | 40 | 6 | 100 | 8 | 154 | 120 + 90 + 30 + 30 = **$270.00** |
| Support agent (telemetry) | 20 | 2 | 80 | 4 | 106 | 60 + 30 + 24 + 15 = **$129.00** |
| Coding agent (telemetry) | 10 | 3 | 10 | 3 | 26 | 30 + 45 + 3 + 11.25 = **$89.25** |
| Not in telemetry | 10 | 1 | 10 | 1 | 22 | **$51.75** |

ρ = 243 / 270 = **0.90**: an effective 10% discount.

| Target | Pricing-aware allocation | Naive token-share allocation (v2) | Difference |
|---|---|---|---|
| Support agent | 0.9 × 129.00 = **$116.10** | 243 × 106/154 = $167.26 | v2 overcharged by **$51.16 (44%)**: its tokens are mostly cheap cache reads |
| Coding agent | 0.9 × 89.25 = 80.325 → **$80.33** | 243 × 26/154 = $41.03 | v2 undercharged by **$39.30 (49%)**: output-heavy |
| Unattributed | 0.9 × 51.75 = 46.575 → **$46.57** | $34.71 | |
| **Total** | **$243.00** ✔ | $243.00 | |

(The rounding tie at 0.5¢ goes to the lower agent ID first, then to unattributed. The rule is deterministic and documented.)

Telemetry completeness in cell A = 218.25 / 270 = **80.8%**. The UI shows "19% of Sonnet cost on key K1 isn't covered by telemetry".

**Cell B:** same day, key `K2`, Opus. `C` = **$22.50**. Platform: 2.0M input, 0.5M output → `E_pl` = 10 + 12.5 = $22.50, so ρ = 1.00.

| Target | Telemetry | Weight | Allocated |
|---|---|---|---|
| Sales agent | 1.2M in / 0.3M out | 6.00 + 7.50 = 13.50 | **$13.50** |
| Coding agent | 0.8M in / 0.2M out | 4.00 + 5.00 = 9.00 | **$9.00** |
| Unattributed | — | 0 | $0.00 |

**Cell C:** key `K3`, Haiku, bound 1:1 to the "Triage agent" (M0, no telemetry). `C` = **$10.00**. Method `direct_1to1`: the Triage agent gets **$10.00**, confidence high.

**Cell D (over-coverage):** key `K4`, Haiku. `C` = $8.00, `E_pl` = $8.00, telemetry weights total $8.48 (106%).
- Allocation scales by telemetry instead: agent X has w = $5.30, so it gets 8.00 × 5.30/8.48 = $5.00. Agent Y gets $3.00. Unattributed is $0.
- Cell flagged; alert: "telemetry exceeds provider usage by 6%: check duplicate exporters or time zone".

**Day totals by agent:**

| Agent | Cells | Allocated | Evidence |
|---|---|---|---|
| Support | A | 116.10 | allocated · priced_weight · medium |
| Coding | A, B | 89.33 | allocated · priced_weight · medium |
| Sales | B | 13.50 | allocated · priced_weight · high (100% coverage) |
| Triage | C | 10.00 | allocated · direct_1to1 · high |
| X, Y | D | 8.00 | allocated · flagged |
| Unattributed | A | 46.57 | — |
| **Σ = reported** | | **283.50** ✔ | 243.00 + 22.50 + 10.00 + 8.00 |

### 8.4 Retries and waste (same example)

The Support agent's 2M output tokens in cell A include **0.4M from attempts that were retried** (a client timeout after streaming).
- Retry waste = 0.9 × 0.4 × 15 = **$5.40**. It's part of the agent's $116.10, and also shown as a separate *waste* metric.
- Failed attempts that billed nothing (for example, overloaded errors) add $0 and appear only as reliability metrics.

### 8.5 Run-level cost (consistent with day totals)

- During the day, each LLM span gets an **estimated** cost: `Σ_k q_k · p_k`.
- When the cell's cost is reported, each span's cost becomes `ρ(c) · estimated`. Because the same ρ applies, the spans of agent `a` in cell `c` sum exactly to `A_a(c)` (up to rounding, which is settled at the cell level).

**Example run** `run_7f3` (Coding agent), with one parent run on Sonnet and Opus:

| Span | Cell | Estimated | ρ | Allocated |
|---|---|---|---|---|
| llm: Sonnet plan (attempt 1, timed out after 2k output) | A | $0.030 | 0.90 | $0.027 (retry waste) |
| llm: Sonnet plan (attempt 2) | A | $0.810 | 0.90 | $0.729 |
| tool: `run_tests` (client tool) | — | compute n/a | — | $0.000 (+ customer infra, if supplied) |
| llm: Opus review | B | $0.300 | 1.00 | $0.300 |
| server tool: web search × 2 | A′ (cost_type web_search) | $0.020 (illustrative $10 per 1k) | ρ(A′) | $0.020 |
| **Run total** | | **$1.160** | | **$1.076 → $1.08** (labelled allocated; before the cell closes it shows **$1.16 estimated**) |

---

## 9. Business outcome and ROI methodology

### 9.1 Ten metrics, separated

| # | Metric | Definition | Typical evidence | Money? | In headline ROI? |
|---|---|---|---|---|---|
| 1 | **AI consumption cost** | Σ allocated provider cost (+ allocated seat share) for the agent | allocated | Yes | Cost side |
| 2 | **Agent operating cost** | (1) + non-model infra (hosting, vector DB, tool APIs) + human oversight time × rate + amortised build cost if chosen | allocated + declared | Yes | Cost side (declared parts labelled) |
| 3 | **Productivity improvement** | Change in throughput or time per unit vs baseline, in **units**, not money | measured / quasi-experimental | **No** | No |
| 4 | **Labour cost avoidance** | Cash labour cost that **did not occur** because of the agent: reduced overtime, contractor hours, avoided hires | Verified only with payroll / HRIS / AP evidence | Yes | Only if verified |
| 5 | **Vendor cost avoidance** | Reduced third-party spend (BPO, translation, data vendors) | Verified via AP / vendor invoices | Yes | Only if verified |
| 6 | **Revenue influenced** | Total revenue of deals or orders the agent touched | CRM | Context only | **Never** |
| 7 | **Revenue attributed** | The incremental share of revenue caused by the agent (experiment), or a rule-based share (estimated) | Experiment → verified; rule → estimated | Yes | Only experimental, at margin |
| 8 | **Verified business value** | Σ of components 4, 5, 7 (and quality penalties) with evidence ≥ V2 | — | Yes | **Numerator** |
| 9 | **Net business value** | (8) − (2) | — | Yes | Yes |
| 10 | **ROI and payback** | ROI = (9) ÷ (2). Payback = upfront investment ÷ monthly (9). | — | Ratio | **Headline** |

**Capacity value** (productivity converted to hours × rate) is reported as **estimated capacity value, not cash**. It sits in a separate "potential value" band, never in (8).

### 9.2 Evidence ladder

| Level | Name | Requirement | Can count in verified value? |
|---|---|---|---|
| **V3** | Experimental | Randomised holdout or A/B, with a pre-registered metric. Value uses the **lower bound of the 90% CI**. | Yes |
| **V2** | Quasi-experimental / system-verified | Difference-in-differences against a comparison group, or pre/post with seasonality adjustment, on system-of-record data. Or a direct cash record (vendor invoice drop, contractor hours, closed requisition in HRIS). | Yes |
| **E1** | Estimated | System counts × customer assumptions (minutes saved, loaded rate, attribution %) | No: "potential value" band only |
| **D0** | Declared | A statement by the business owner | No: shown, labelled, never in ROI |

**Rules:**
- **A figure's level is the lowest level of its inputs.** A V3 uplift × a declared deal value is E1, unless the deal value comes from the CRM.
- **Verification happens at cohort level, not per event.** A single ₹10 lakh deal is never "verified attributed revenue". Only a cohort-level incremental effect can be.
- **Multiple contributors:**
  - With an experiment, the measured uplift belongs to the **AI system under test** (all agents in the treatment arm). It's split between agents only by a further experiment (ablation), or by a declared rule, which demotes the split to E1.
  - Without an experiment, a rule-based split (position-based or time-decay) across all touchpoints, **humans included**, must sum to ≤ 100%, and is E1.
- **Quality penalties** (reopens, escalations, reverts, refunds) are subtracted at the same evidence level as the gain.
- **Revenue counts at contribution margin, not top line,** for value and ROI. Top line is shown as context.
- **Customer-declared vs system-verified:** each `outcome_event` carries `source` (`api` | `crm_connector` | `csv` | `manual`) and `asserted_by`. Manual and CSV are D0 unless reconciled to a system of record.

### 9.3 Baselines and control groups

| Method | When | Peek's role |
|---|---|---|
| Randomised holdout | Routing is controllable (lead routing, ticket routing). 5–20% holdout. | Experiment registry. The customer's router tags the arm (`peek.experiment.arm`). Peek computes uplift and CI, and the minimum detectable effect before launch. |
| Staggered rollout (difference-in-differences) | Teams adopt at different times (coding tools) | Comparison-group definition; parallel-trend check on the pre-period |
| Pre/post | No comparison group | Seasonality adjustment from history. Capped at V2 with "low" confidence. Flagged if the pre-period is < 8 weeks. |
| None | — | E1 / D0 only |

### 9.4 Example 1: customer support agent (USD, one month)

> **v3.1 correction:** the incremental-ticket figure must use the CI lower bound (3,365, not 3,500). Verified ROI stays 3.1×, and the potential band becomes 4.5×. See v3.1 §4.7.

| Input | Value | Source | Level |
|---|---|---|---|
| Tickets handled by the agent (treatment arm, 90%) | 10,000 | Ticketing system | V2 |
| Resolved without a human: treatment / holdout (10%) | 40% / 5% | Ticketing system + experiment | V3 |
| Incremental deflected tickets | (40% − 5%) × 10,000 = **3,500** | Computed | V3 |
| Human handle time per ticket | 12 min | Ticketing system (pre-period) | V2 |
| Capacity freed | 3,500 × 12 / 60 = **700 h** | | V3 × V2 = V2 |
| Contractor (BPO) hours actually reduced | 500 h × $30 = **$15,000** | BPO invoice vs prior 3 months | **V2 cash** |
| Remaining capacity | 200 h × $30 = $6,000 | Loaded rate declared | **E1** (not cash) |
| Quality penalty: reopen rate 4% vs 3% baseline | 1% × 4,000 × 15 min × $30/h = **−$300** | Ticketing system | V2 |
| AI consumption cost | $1,800 | Allocation engine | allocated |
| Other infra (vector DB, hosting) | $600 | Cloud bill / declared | declared |
| Human QA review | 40 h × $30 = $1,200 | Time tracking | V2 |
| **Agent operating cost** | **$3,600** | | |

| Result | Figure |
|---|---|
| Verified business value | 15,000 − 300 = **$14,700** |
| Net business value | 14,700 − 3,600 = **$11,100 / month** |
| **ROI (verified)** | 11,100 / 3,600 = **3.1×** |
| Payback (build cost $25,000) | 25,000 / 11,100 = **2.3 months** |
| Potential value (incl. E1 capacity) | 20,700 → net 17,100 → 4.75×, shown **separately, labelled estimated** |
| Cost per incremental deflected ticket | 3,600 / 3,500 = **$1.03** |

### 9.5 Example 2: coding agent (USD, one month, 40 engineers)

| Input | Value | Source | Level |
|---|---|---|---|
| AI consumption cost (Claude Code on the API) | $6,000 | Allocation (`api_key` / actor per engineer, M0) | allocated |
| Claude Code activity (lines accepted, PRs with Claude Code) | — | Claude Code Analytics API (✅ Console) | Activity, **not value** |
| Merged PRs / engineer / month: adopters, pre → post | 10.0 → 11.8 (+18%) | Git provider | V2 |
| Comparison team (25 engineers, not yet adopted) | 10.0 → 10.5 (+5%) | Git provider | V2 |
| **Productivity improvement (difference-in-differences)** | **+13% merged PRs** | Computed; parallel-trend check passed | **V2 (units)** |
| Change failure rate / revert rate | 4.0% → 4.1% (no significant change) | CI/CD | V2 guard |
| Capacity equivalent | 13% × 40 = 5.2 FTE × $12,000 = $62,400 | Loaded rate declared | **E1** |
| Avoided hires | "2 requisitions closed" | Finance statement | **D0** until the HRIS record is linked; then V2: **$24,000 / month** |

| Result | Before HRIS link | After HRIS link |
|---|---|---|
| Verified business value | **$0** | $24,000 |
| Net business value | −$6,000 | $18,000 |
| ROI (verified) | **Not stated**: "no verified cash value yet" | 3.0× |
| Shown alongside | +13% throughput (V2), $12.71 per merged PR (6,000 / 472), potential capacity value $62,400 (E1) | same |

This is deliberate. Peek reports a real productivity gain without converting it into fictional cash.

### 9.6 Example 3: sales qualification (INR), the ₹10 lakh deal

**Setup:**
- 10,000 inbound leads a month; 80% are routed through the AI system (research agent + SDR agent), and 20% form a randomised human-only holdout.
- An AE closes the deals. Average deal ₹10 lakh. Contribution margin 60%.

**One deal (₹10 lakh), touched by the research agent, the SDR agent, an AE and a marketing campaign:**

| Metric | Value | Level |
|---|---|---|
| Revenue influenced (each touching agent) | ₹10 lakh | Context only |
| Rule-based attribution (position-based: marketing 20%, SDR agent 20%, research agent 10%, AE 50%) | SDR agent ₹2 lakh, research agent ₹1 lakh | **E1**: never verified at deal level |

**Cohort (6 months, which is needed for statistical power):**

| Input | Value |
|---|---|
| Leads: AI arm / holdout | 48,000 / 12,000 |
| Lead → won conversion: AI / holdout | 1.50% / 1.20% |
| Uplift (point estimate) | 0.30 pp |
| 90% CI of uplift | **[0.11 pp, 0.49 pp]** (with only 1 month of data, the CI is [−0.16, +0.76]: not significant, so not verified) |
| Verified incremental deals / month (lower bound) | 0.11% × 8,000 ≈ **9 deals** |
| Revenue attributed (verified, V3, lower bound) | 9 × ₹10 lakh = **₹90 lakh / month** |
| Revenue attributed (point estimate) | 24 deals = ₹2.4 crore / month (E1 band) |
| Revenue influenced | 120 deals = ₹12 crore / month (context) |
| Verified business value (at 60% margin) | **₹54 lakh / month** |
| Agent operating cost (AI ₹4 lakh + data enrichment ₹1.5 lakh + human review ₹2.5 lakh) | **₹8 lakh / month** |
| Net business value | **₹46 lakh / month** |
| **ROI (verified)** | 46 / 8 = **5.75×** |
| Split between research and SDR agents | Not verified. Shown as an E1 split (declared 1 : 2) until an ablation test runs. |
| Lag | Deals close 30–90 days after qualification, so cohorts are by **lead month**, and value matures over time (shown as "maturing"). |

---

## 10. Enterprise security and scalability

### 10.1 Expected workloads (🔶 sizing assumptions to validate with pilots)

| Stream | Small tenant | Large tenant | 100 tenants (mixed) | Store |
|---|---|---|---|---|
| Platform usage/cost rows | 1k / day | 60k / day | ~1M / day | Postgres (fine for years) |
| LLM calls | 50k / day | 5M / day | ~70M / day | — |
| Spans (llm + tool + agent ≈ 3×) | 150k / day | 15M / day | ~200M / day ≈ 2.3k/s average, ~20k/s peak | ClickHouse |
| Span bytes (metadata only, ~1 KB) | 150 MB / day | 15 GB / day raw → ~1.5 GB compressed | ~200 GB / day raw | ClickHouse + object storage |
| Outcome events | 1k / day | 200k / day | ~3M / day | Postgres → ClickHouse past the threshold |

**Why not Postgres for spans:** one large tenant is about 450M span rows a month. Postgres can ingest that, but interactive group-bys across months, custom filters and per-tenant fairness degrade, and vacuum and index maintenance dominate. Migrating later means re-plumbing every runtime query. **So spans go to ClickHouse from the first day of Phase 2.** Platform facts and money stay in Postgres.

### 10.2 Runtime ingestion pipeline

```mermaid
flowchart LR
  C[Collectors · SDK · gateways] -->|OTLP/HTTP, gzip, batches| I[Ingest service<br/>stateless, autoscaled]
  I -->|auth ingest token, validate, redact, quota| B[(Object storage buffer<br/>NDJSON/Parquet, 5 s / 5 MB batches)]
  B -->|S3Queue / ClickPipes 🧪| CH[(ClickHouse<br/>ReplacingMergeTree)]
  B -->|lifecycle| AR[(Archive tier)]
  I -.429 + retry-after.-> C
```

| Concern | Design |
|---|---|
| **Buffering and backpressure** | Clients (OTel collector, SDK, gateway) keep bounded queues with disk spill (OTel collector `file_storage` 📘). Ingest returns **429 + retry-after** when a tenant exceeds its quota. Client-side drops are counted and reported, so they show up in coverage. |
| **Durable buffer** | **Object storage first**: cheap, durable, doubles as the archive, ~1 min end-to-end latency, which is fine for FinOps. **Move to Kafka / Redpanda** when we need sub-minute latency (budget enforcement), sustained throughput above ~50k events/s, or stream processing. |
| **Idempotency** | Event key `(org_id, trace_id, span_id)`. ClickHouse `ReplacingMergeTree` with version = ingest time; reads use `FINAL` or `argMax` on bounded ranges. Gateway and SDK also send the provider response ID for cross-mode dedupe. Outcome API requires an `Idempotency-Key` header. |
| **Horizontal scaling** | Ingest is stateless behind a load balancer. Workers are stateless and lease jobs. ClickHouse Cloud scales compute separately from storage, and shards by `org_id` hash when needed. |
| **Tenant fairness** | Per-tenant ingest quotas. ClickHouse settings profiles: `max_execution_time`, `max_rows_to_read`, memory and concurrency. The query service always injects `org_id`. Customers never send raw SQL. |
| **Retention** | Spans: 90 days hot. Hourly and daily rollups: 25 months. Raw batches: object storage, 13 months by default, configurable per contract. Money and value tables are kept for the contract term (+7 years for audit if the customer requests). Deletion by person (DSAR) works through pseudonymous IDs and a per-tenant salt. |

### 10.3 Multi-tenant isolation

- **Postgres:** RLS on every table, through `org_members` (S1, done and tested). Credential tables have no client grants.
- **ClickHouse:** `org_id` leads every sort key. Row policies per query role. One service account per cell. The query compiler can't build a query without `org_id` (fuzz-tested).
- **Ingest tokens** are scoped to org + environment (+ optionally agent). A token for org A that sends org B's `org_id` in a payload is rejected; the org comes from the token, never from the payload.
- **Dedicated options:** a dedicated ClickHouse database or service and a dedicated KMS key for large or BYOK tenants.

### 10.4 Data residency: regional cells

- A **cell** is a full data plane: Postgres, ClickHouse, object storage, KMS key, ingest endpoint, workers.
- Each org is pinned to one cell at signup: **US, EU, India** (🔶 which first is a founder decision; India matters for DPDP-sensitive customers).
- A thin global directory maps org → cell and holds no customer data.
- Provider APIs are called from the org's cell. The worker's static egress IP is per cell, so allowlists are per region.
- **This must be decided before the first enterprise customer's data lands.** Moving tenants between cells later is a migration project.

### 10.5 Metadata-only by default; customer-hosted components

- **Default collection:** IDs, models, token counts, latency, status, tool names, error types, tags.
- **Not collected by default:** prompts, completions, tool arguments or results.
- **Content capture** (for prompt or model optimisation later) is per agent, opt-in, redacted at the edge, with separate retention.
- **Redaction runs in the customer-hosted component when there is one,** so content never leaves the customer's network.
- **Customer-hosted (supported):**
  - self-hosted gateway (M4)
  - Peek OTel collector distribution, with redaction, sampling and buffering
  - optionally a "bring your own bucket" archive
- **Not supported (for now):** a fully self-hosted Peek. Dedicated single-tenant cells cover most of that need.

### 10.6 Gateway availability and failure handling (M3 / M4)

- Stateless, multi-AZ, health-checked, SLO target 99.95% (🔶).
- Telemetry is written asynchronously. The gateway **never waits** on Peek storage.
- **Fail-open requires a client fallback.** If the hosted gateway is down, the request fails unless the client has a secondary route.
  - The Peek SDK implements it: on gateway health failure, call the provider directly with the customer's key, and mark the spans `bypass`.
  - Plain base-URL users get no fallback. **This is why M3 isn't the default** and why M0/M1 come first.
- Streaming is passed through without buffering. Added latency target: p95 < 15 ms (🧪 benchmark).
- Provider keys used by the gateway are stored in the same credential vault (§4.2), and loaded into gateway memory with a short TTL.

### 10.7 Credential security and rotation (unchanged from v2, extended)

- The same envelope design, plus **per-cell KMS keys**. The ingest tokens and gateway keys Peek issues are stored only as hashes, with rotation and expiry.
- Anthropic Console admin keys can't be scope-limited (✅). Mitigations: short expiry, IP allowlist, an allowlisted-GET-only client, full decrypt audit.
- **Workload identity federation / OAuth** where providers offer it to third parties (🧪 for Anthropic) removes static keys entirely.

---

## 11. Roadmap and phase dependencies

### 11.1 What must be built early to avoid rework

| Foundation | Needed by | Cost if deferred | Build in |
|---|---|---|---|
| Canonical IDs: provider account, scope, principal (with kinds), model + price book with **token categories** | Phase 1 facts, Phase 2 allocation | Re-keying all historical facts | **Phase 1** |
| `evidence_class` on every money and value column | All phases | Re-labelling reports, and trust lost | **Phase 1** |
| Allocation engine (cells, ρ, unattributed, versioning). Seat→person allocation uses it in Phase 1. | Phase 2 agent cost | Two allocation engines | **Phase 1** |
| Dimension registry and mapping versions | Phase 2 tags, Phase 4 providers | Ad hoc `attrs` cleanup | **Phase 1** (minimal) |
| Regional cell decision | First enterprise customer | Tenant migrations | **Phase 1** |
| ClickHouse + runtime ingest + telemetry contract | Phase 2 runs | Moving spans out of Postgres | **Phase 2, before any span is stored** |
| Run / workflow-key conventions (`peek.run.id`, `peek.workflow.key`) | Phase 3 outcomes | Customers re-instrumenting agents | **Phase 2** (documented and emitted, even before outcomes exist) |
| Application / agent / binding registry | Phase 2 | — | Phase 2, **but** a principal → application mapping is useful in Phase 1 |

### 11.2 Phases

| Phase | Scope | Exit criteria |
|---|---|---|
| **1. AI FinOps** (≈ 6–8 weeks) | Connect-once credentials (KMS, worker, queue), Anthropic Console + Enterprise backfill / incremental / revision. Canonical IDs, price book, token categories, `cost_fact` split. Allocation engine v1 (seats → persons, keys → applications). Contract-terms form. Coverage and freshness UI. Cell decision. Invoice true-up kept as optional. | 2 pilot orgs stay fresh for 14 days with no user action. Reported totals match the Anthropic console by the cent. Seat allocation conserves. |
| **2. Agent FinOps** (≈ 8–10 weeks) | Agent / application registry and binding suggestions. **M0** key mapping. **M1** OTel ingest (contract v1). **M6** Claude Code OTel. ClickHouse span store + rollups. Pricing-aware allocation to agents and runs. Run explorer. **M2** SDK. Then **M3** hosted gateway (Anthropic-native first). | Agent cost conserves to reported cost per cell. Coverage shown. A run with 2 models and tools shows the correct allocated cost. Ingest sustains 5k spans/s per cell in a load test. |
| **3. AI Business Value** (≈ 8 weeks) | Outcome definitions + templates (support, coding, sales). Outcome API / webhook / CSV. Experiment registry and uplift / CI engine. Difference-in-differences and pre/post. Value components 1–10 with the evidence ladder. ROI and payback reports. First system-of-record connectors (ticketing, Git), chosen by pilot demand. | One pilot with ≥ 2 agents reports verified ROI with a V2/V3 basis. Declared values are never in headline ROI (enforced by tests). |
| **4. Multi-provider** | OpenAI Platform + ChatGPT Enterprise (✅ APIs verified in S0), then Bedrock (CUR 2.0 + invocation logging, 🧪 inference-profile tags), then Azure AI Foundry (Cost Management exports + Monitor, 🧪 APIM token metrics). | Each lands with no core-table migration. Golden reconciliation per provider. |

**Ordering note:**
- If an early customer is multi-provider, the **OpenAI Platform adapter** (usage and costs by project and key, both ✅) can be pulled into Phase 2 cheaply, because the canonical model is already provider-agnostic.
- Bedrock and Azure should stay in Phase 4 until a PoC confirms their attribution grain.

---

## 12. Impact on the existing v2 implementation

| Component (in repo) | Verdict | Change |
|---|---|---|
| `_shared/anthropic/client.ts`, `sync.ts`, `mock.ts` | **Keep** | Move into the worker package. `sync.ts` windows become tasks. |
| `_shared/anthropic/normalize.ts` | **Keep, extend** | Emit `cost_fact` rows separately. Keep token categories as distinct measures (already split). Add `service_tier`, `cost_type` cell keys. Stamp `mapping_version`. |
| `anthropic-sync` edge function | **Replace** | Becomes `credential-intake` (probe + store) and `sync-now` (enqueue). No inline sync. |
| `connector`, `sync_run`, `analytics_daily_summary` | **Keep** | Add `connector_credential`, `ingest_job`, `ingest_task`, `sync_cursor`. |
| `consumption` | **Keep, migrate** | Add `principal_id` (from `identity_id`), `scope_id`, `model_id`, `application_id`/`agent_id` (nullable), `evidence_class`, `mapping_version`. Move `reported_cost` to `cost_fact`, with a compatibility view for the pilot report. |
| `identity` (kinds `user`, `service_account`, `shared_key`) | **Generalise** | Becomes `principal` with kinds `user`, `api_key`, `service_account`, `workload_identity`, `gateway_key`, `ingest_token`. Person matching unchanged. Add the `binding` table. |
| `price_component`, `offering`, `contract`, `entitlement` (S3) | **Keep** | They become the contract layer. Add a global `price_entry` (list prices per model × token category × date) as the price book. |
| `cost_assignment` (S3; already has `method = unassigned` and `share`, conserving) | **Extend** | Becomes the allocation output. `target_type` adds `application`, `agent`, `scope`. Add `cell_key`, `rho`, `weight`, `price_book_version`, `source_revision`. Source becomes `cost_fact` or `charge`. |
| `charge`, `invoice` (S3) | **Keep, demote** | Optional true-up path only. |
| `report_snapshot`, `audit_events` | **Keep** | — |
| `v1-chat-completions` gateway + `requests` table (stores prompts and responses) | **Retire** | Rebuilt as the M3 gateway in Phase 2. `requests` dropped after export, because content storage contradicts metadata-only. |
| `outcomes` legacy table (`roi_score` High/Medium/Low) | **Retire** | Replaced by `outcome_definition`, `outcome_event`, `value_claim`, `experiment`. |
| `AnthropicConnectScreen` | **Rework** | Connect once → probe → live backfill progress → connector health. |
| UI refresh (PR #20) | **Keep** | Re-point Overview tiles to the semantic metrics with evidence labels. |
| `target-architecture-v2.md` | **Superseded** | Sections retained by reference: credentials, queue, invoice demotion. |

---

## 13. Decision records

### ADR-1: The gateway becomes one integration option among several

- **Change:** v2 made the hosted gateway the default. v3 makes it one of seven modes. The default path is **M0 key mapping + M1 OTel**.
- **Why:**
  - Enterprises with existing gateways, observability or "no third party in path" rules would otherwise refuse.
  - A third-party gateway adds an availability dependency for the customer's production traffic.
- **Alternatives:**
  - (a) Gateway-only, which is simplest for Peek but blocks many enterprises.
  - (b) An SDK only, which needs code changes everywhere.
  - (c) OTel only, which can't enforce, and its library quality varies.
- **Trade-offs:**
  - Without the gateway, budgets and policy can't be enforced inline.
  - The quality of OTel telemetry varies by library.
  - More modes means more testing.
- **Recommendation:** M0 + M1 + M6 first; M2 and M3 in Phase 2; M4 and M5 on demand. Every mode emits one contract.

### ADR-2: Pricing-aware, cell-conserving allocation with an explicit residual

- **Change:** v2's token-share split is replaced by priced weights × the cell's effective rate. Uninstrumented usage stays Unattributed.
- **Why:** token share mis-allocated by ±44–49% in the worked example (cache-heavy vs output-heavy agents), and it silently spread uninstrumented cost onto instrumented agents.
- **Alternatives:**
  - (a) Token share, which is wrong as shown.
  - (b) Gateway-computed cost only, which doesn't reconcile with the provider and ignores discounts and revisions.
  - (c) Divide by the gateway total (`C · w/Σw`), which leaves no residual and over-charges instrumented agents.
- **Trade-offs:**
  - Needs a maintained price book.
  - ρ assumes a discount applies uniformly within a cell (true per model × day × key for Anthropic; tiered or committed discounts at invoice level are handled in the true-up).
- **Recommendation:** adopt. Keep option (c) only as the over-coverage fallback.

### ADR-3: Separate value metrics and an evidence ladder; ROI only on verified value

- **Change:** one "value" becomes ten metrics. ROI uses V2/V3 only, at contribution margin, with CI lower bounds.
- **Why:** to stop over-statement (whole-deal revenue, time saved treated as cash) and to earn finance's trust.
- **Alternatives:**
  - (a) Show all value with labels, which is easy to misread.
  - (b) Require experiments, which blocks most customers.
- **Trade-offs:** early ROI figures will be smaller, or absent ("no verified cash value yet"). That's a sales conversation, but it's the defensible position.
- **Recommendation:** adopt, with an E1 "potential value" band visibly separate.

### ADR-4: A typed dimension registry over a free `attrs`

- **Change:** registry + mappings + measure definitions. `attrs` is storage only, for registered keys.
- **Why:**
  - Provider growth without migrations, but with type safety, PII handling, aggregation safety and provenance.
- **Alternatives:**
  - (a) Free JSON, which leads to chaos and unsafe aggregation.
  - (b) A column per dimension, which needs constant migrations.
  - (c) Entity-attribute-value tables, which are slow to query.
- **Trade-offs:** a small governance overhead for registering keys.
- **Recommendation:** adopt. Start minimal (standard set + Anthropic keys) in Phase 1.

### ADR-5: OTel GenAI as the telemetry contract

- **Change:** one contract for all runtime modes, based on the OTel GenAI semantic conventions plus `peek.*` extensions.
- **Why:**
  - It's vendor-neutral and already emitted by major frameworks and by Claude Code.
  - Customers with observability stacks can tee to Peek.
- **Alternatives:**
  - (a) A Peek-proprietary schema, which is lock-in that customers dislike.
  - (b) A per-mode schema, which is N mappings.
- **Trade-offs:** the semconv is still in *Development*, so attribute names may change. Mitigated by pinning versions and keeping mapping tables.
- **Recommendation:** adopt.

### ADR-6: Storage split, with ClickHouse for runtime from Phase 2 and object storage as the first buffer

- **Change:** v2 deferred ClickHouse until a size trigger. v3 puts spans in ClickHouse from day one of Phase 2. Postgres keeps money and day-grain facts.
- **Why:** span volume (§10.1) makes Postgres a migration certainty, and it's cheaper to start right.
- **Alternatives:**
  - (a) Postgres partitions, then migrate later.
  - (b) StarRocks, a viable alternative; the bake-off from PR #16 stays open.
  - (c) BigQuery / Snowflake, which have poor interactive multi-tenant latency and cost.
  - (d) Kafka from day one, which is operational weight before we need it.
- **Trade-offs:** two stores to run, plus dictionary sync. ClickHouse has no transactions, so money stays in Postgres.
- **Recommendation:** ClickHouse Cloud + an object-storage buffer now. Kafka when the §10.2 triggers hit.

### ADR-7: Regional cells for residency

- **Change:** a new concept: per-region data planes.
- **Why:** EU and India customers will ask, and retrofitting is a migration.
- **Alternatives:**
  - (a) A single region, which loses deals.
  - (b) Per-tenant stacks, which are too costly.
- **Trade-offs:** ops cost per cell.
- **Recommendation:** design cells now, launch one cell, add the second on the first contract that needs it.

### ADR-8: Customer-hosted means data-plane components only

- **Change:** a supported self-hosted gateway and collector. No self-hosted full platform.
- **Why:** these meet "no content leaves" and "no third party in path" at a sustainable support cost.
- **Alternatives:** full on-prem, which is a second product.
- **Trade-offs:** some regulated buyers will need a dedicated cell instead.
- **Recommendation:** adopt.

---

## 14. Open questions and founder decisions

### Decisions needed

1. **Cloud for KMS, workers and the first cell:** AWS or GCP? And which region launches first: US, EU or India?
2. **Integration priority:** confirm M0 + M1 + M6 first, with the hosted gateway (M3) later in Phase 2.
3. **ROI policy:** confirm that headline ROI uses only V2/V3 evidence, at contribution margin, with CI lower bounds. Estimated value is shown in a separate band.
4. **OLAP engine:** ClickHouse Cloud now, or complete the StarRocks bake-off first (adds ~2 weeks).
5. **Pull the OpenAI Platform adapter into Phase 2** if a pilot customer is multi-provider?
6. **Default retention** (90-day spans, 25-month rollups, 13-month raw) and whether to offer longer at a price.
7. **Loaded labour rates** are sensitive HR data. Customer-entered per role (recommended), or per team?

### Needs a PoC before we commit

| Item | Why it matters |
|---|---|
| Anthropic cost API split by token category | Would let ρ be computed per category (more precise). Not required. |
| OTel GenAI cache-token attributes in the pinned semconv version | Decides whether `peek.usage.cache_*` stays |
| Usage fidelity of popular OTel instrumentation libraries (OpenLLMetry, OpenInference) for Anthropic cache tokens | M1 accuracy |
| Claude Code OTel on Enterprise seats: mapping a session to a user or agent | M6 attribution on seat plans |
| Bedrock application inference profiles in CUR 2.0 cost allocation | Bedrock cell grain |
| Azure APIM token-metric policies and the Foundry cost export grain | Azure cell grain |
| ClickHouse S3Queue / ClickPipes throughput and latency from the buffer | Ingest design |
| Gateway added latency with streaming (p95 < 15 ms) | M3 viability |
| Billing of mid-stream cancelled requests | Retry-waste accuracy |

### Assumptions to validate with pilots

- Span volume and size per tenant (§10.1).
- That customers will run at least one holdout or staggered rollout per flagship agent.
- That one key per agent (M0) is acceptable to platform teams. It's the cheapest high-confidence attribution, so Peek should actively recommend it at onboarding.
