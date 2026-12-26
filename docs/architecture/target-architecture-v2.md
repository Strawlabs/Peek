# Peek target architecture v2: platform ingestion, gateway and ROI

**Status:** superseded by `target-architecture-v3.md` (2026-12-06). It replaced the invoice-first pilot flow (S3) as the product spine. The tenancy model (S1) and the Anthropic client and normalizer stay as they are.

**What changed and why:** the build so far answers *"what did we spend, and does it match the bill?"* The product has to answer *"what did each agent cost, and what did it earn?"* That needs four things the current design lacks:

- credentials kept between syncs
- background ingestion
- an agent as a first-class entity
- outcomes and their value

---

## 0. Challenging the current design

| # | Current assumption | Problem | Revision |
|---|---|---|---|
| 1 | The key is pasted for every sync and kept only in the page's memory (`anthropic-sync`) | Nothing can run on a schedule. Admins won't paste a key weekly. Freshness depends on someone remembering to sync. | Collect the key **once**, encrypt it with a key that only the worker can decrypt, and schedule syncs (§2). |
| 2 | Sync runs inside an edge function, triggered by a user | Edge functions have a wall-clock limit. Enterprise per-user activity costs one call per day at 60 requests/min, so a 365-day backfill takes 6+ minutes before pagination. The browser must stay open. | A job queue plus a worker. The UI only *watches* progress (§3). |
| 3 | The invoice is the authority for money, and the pilot report starts from an invoice upload | Customers don't have the invoice handy on day 1, so onboarding gets slower. For API spend, the provider cost API already equals the bill before tax, credits and discounts. | Make the invoice an **optional true-up**, not a gate (§5). |
| 4 | `consumption` rows are keyed by person or API key | There is no agent, run or workflow, so ROI can't be computed per agent. | Add `agent`, `agent_run` and `outcome` entities, and add `agent_id`/`run_id` dimensions on facts (§4, §7). |
| 5 | The gateway (`v1-chat-completions`) is OpenAI-compatible only, and stores **full prompt and response** in `requests` | Claude customers use the Anthropic SDK (`/v1/messages`). Storing content is a security-review blocker for every enterprise. | An Anthropic-native gateway plus an OpenAI-compatible one. **Metadata only** by default. Fail-open (§6). |
| 6 | `outcomes` is a static table (`roi_score: High/Medium/Low`) | ROI is declared, not measured. Finance won't trust it. | An outcome event stream tied to agent runs, with an evidence class on every number (§7). |
| 7 | The schema is Anthropic-shaped (product names, `claude_app` mapping) | Bedrock and Azure have no per-user dimension. They attribute by account, tag, inference profile or deployment. | A **canonical principal** model that covers users, keys, workloads and agents (§4). |

**What stays:**
- tenancy and RLS (S1)
- `raw_manifest` evidence and the append-only audit log
- revisioned facts and source precedence
- the Anthropic `client.ts` / `normalize.ts` / `sync.ts` modules, which move into the worker unchanged
- the CSV path, which stays as the fallback for Claude Team and ChatGPT Business, since those plans have no API

---

## 1. The product flow (what the customer experiences)

```mermaid
flowchart LR
  A[1. Connect provider<br/>key once, ~10 min] --> B[2. Baseline<br/>spend, tokens, people, keys<br/>backfill runs in background]
  B --> C[3. Route agents via gateway<br/>change base_url + key]
  C --> D[4. Register agents<br/>purpose, owner, outcome metric]
  D --> E[5. Send outcomes<br/>API / webhook / CSV]
  E --> F[ROI per agent<br/>cost → activity → outcome → value]
  B -. optional .-> G[Invoice / contract true-up]
  G -.-> F
```

| Step | Customer effort | What they get immediately |
|---|---|---|
| 1. Connect Anthropic | Create one read-only key and paste it once | Probe results: what Peek can see, and what's missing |
| 2. Baseline | None; the backfill runs in the background and an email arrives when it's done | Spend by model, product, workspace, key and person for up to 12 months; seat utilisation (Enterprise) |
| 3. Gateway | Change `base_url` and the key in each agent (two lines of config) | Per-agent tokens, cost, latency and errors, from the first request |
| 4. Agent registry | A form per agent (about 5 minutes), or auto-suggested from gateway traffic | Agent cost per run and per day |
| 5. Outcomes | One API call per business event, or a CSV | ROI, cost per outcome and payback |

**Value arrives at step 2.** Steps 3–5 deepen it. Each step is useful alone, so a customer who stops at step 2 still has a FinOps product.

---

## 2. Credential onboarding and storage (collect once, reuse)

### 2.1 Flow

```mermaid
sequenceDiagram
  participant B as Browser (owner/admin)
  participant E as credential-intake (edge)
  participant DB as Postgres
  participant Q as Job queue
  participant W as Ingestion worker
  participant K as KMS
  participant P as Anthropic API
  B->>E: key over TLS + JWT (+ recent re-auth)
  E->>DB: check org role (org_members)
  E->>E: encrypt with worker's PUBLIC key (envelope)
  E->>DB: insert connector_credential (ciphertext only)
  E->>Q: enqueue probe job
  W->>Q: lease probe job
  W->>K: unwrap data key (only worker role may)
  W->>P: probe endpoints
  W->>DB: capabilities, status=connected, enqueue backfill
```

### 2.2 Design decisions

- **Encrypt-only at the edge.**
  - The edge function holds only the worker's **public** key (an asymmetric KMS key or an X25519 key pair).
  - It seals a random data key, which then encrypts the secret with AES-256-GCM.
  - So the edge layer, and anyone with the Supabase service-role key, **cannot decrypt**.
  - Only the worker's cloud role can call KMS `Decrypt`.
- **AAD binds the ciphertext to its row:** `org_id | connector_id | credential_id | version`. Copying ciphertext into another tenant's row fails to decrypt.
- **`connector_credential` table:**
  - no grants to `anon` or `authenticated`, and RLS with no policies
  - columns: `ciphertext`, `wrapped_dek`, `nonce`, `key_ref`, `fingerprint` (`sk-ant-admin01-…1234`), `sha256_hmac`, `expires_at`, `status`, `rotated_from`
- **Never returned.** After intake the UI only sees the fingerprint, expiry, status and capabilities.
- **Rotation.**
  - Paste a new key. The worker probes it, then switches over.
  - The old ciphertext is crypto-shredded after 24 hours.
  - Peek alerts at 14, 7 and 1 days before `expires_at`. Console admin keys expire within 90 days.
- **Disconnect:** delete the ciphertext and wrapped data key, then write an audit event. Provider-side revocation is always available to the customer too.
- **Every decrypt is audited** with the job ID, and appears in the hash-chained `audit_events`.
- **Static egress IP from the worker,** so customers can allowlist Peek in Anthropic's IP allowlist. Edge functions can't offer that.
- **Phasing.**
  - Local and dev: the same interface backed by Supabase Vault.
  - Pilot: AWS KMS (or GCP KMS) with a single worker role.
  - Enterprise option: BYOK, where the customer's KMS key is granted to Peek. Revoking that grant is a kill switch the customer controls.

### 2.3 What each Anthropic org type needs

| | Claude Console / API platform | Claude Enterprise |
|---|---|---|
| Who creates the key | Org admin, in Console → Admin keys | Primary owner. They first enable the Analytics API, then create a key in claude.ai |
| Key | `sk-ant-admin01-…`, expiry ≤ 90 days, **not scope-limited** | API key with `read:analytics` (and optionally `read:members`), read-only |
| Risk | High: an admin key can manage the org | Low: read-only scope |
| Mitigations | Short expiry, IP allowlist, a Peek-side rule that only GET is allowed in the client (already enforced), audit | Scope check during probe |
| Better option to pursue | Workload identity federation / OAuth `org:admin` when it's offered to third parties, so no static key exists | — |

---

## 3. Asynchronous ingestion framework

### 3.1 Components

| Component | Technology | Role |
|---|---|---|
| Scheduler | `pg_cron` | Every 15 minutes, enqueues due `(connector, adapter)` jobs based on `next_run_at` |
| Queue | `pgmq` (Postgres) | Durable jobs, visibility timeout, dead-letter after N attempts. No new infrastructure. |
| Worker | Deno/TypeScript container (Fly.io or Cloud Run), static egress IP | Leases jobs, decrypts the credential, calls the provider, writes evidence and facts. Scales horizontally. |
| Job state | `ingest_job`, `ingest_task`, `sync_cursor` | Progress the UI can show; resumable checkpoints |
| Progress to UI | Supabase Realtime on `ingest_job` | Live progress bar; the page can be closed |
| Notification | Email or Slack on completion, failure or expiry | "Your 12-month Anthropic baseline is ready" |

### 3.2 Work decomposition

One **job** = one user-visible operation (for example "Backfill Claude Enterprise, 2026-01-01 → today"). Each job splits into many small **tasks**, each idempotent and finishing in under 60 seconds:

| Adapter | Task unit | Why |
|---|---|---|
| `anthropic.analytics_usage` / `_cost` | 1 window of ≤ 31 days × its pages | API window limit; a 410 restarts only that task |
| `anthropic.enterprise_users` | 1 day | The endpoint is per-date; paced at 1.1 s by a **per-org token bucket shared across workers** |
| `anthropic.enterprise_summaries` | 1 window | |
| `anthropic.claude_code` (Console) | 1 day | Per-day endpoint |
| future `openai.*`, `bedrock.*`, `azure.*` | Provider-specific | Same contract |

Tasks write **evidence first** (the raw page to storage plus `raw_manifest`), then normalise and load in a transaction. A retry repeats only the failed task, and loading is idempotent through the existing `dedupe_key` + `content_hash` + `revision`.

### 3.3 Schedules

| Mode | When | Window |
|---|---|---|
| Backfill on connect | Once | As far as the source allows: from 2026-01-01, at most 365 days |
| Incremental | Hourly (usage, cost), daily at 14:00 UTC (Enterprise activity) | From the last `complete_through`, minus a 3-day overlap |
| Late revision sweep | Day 8 of each month | The whole previous month, because Anthropic revises figures for about 7 days |
| On demand | "Sync now" button | Enqueues an incremental job; it never runs inline |

### 3.4 Failure handling

- **429 and 5xx:** backoff with jitter and honour `retry-after`. The token bucket is per provider org.
- **401 or 403 on a scheduled run:** pause the connector (`status = needs_attention`), notify the owner, stop retrying. This avoids lock-outs and alert spam.
- **Circuit breaker per connector:** after 5 consecutive failed tasks, pause the connector and alert.
- **Dead-letter queue** with the redacted error. An operator can replay it.
- **Freshness:** every dashboard shows `complete_through`, `data_refreshed_at` and coverage per adapter.

---

## 4. Canonical data model (provider-agnostic)

### 4.1 Three tiers

1. **Raw (per source, immutable).** The provider payload stored exactly as received, plus `raw_manifest(source_kind, schema_version, sha256, source_ref)`. Never queried by product features. It's the evidence and lets Peek re-normalise later.
2. **Canonical (shared by all providers).** The entities and facts below. Adapters map *into* this tier, and nothing downstream knows which provider a row came from except through dimensions.
3. **Semantic (metrics).** Named, versioned metric definitions (`actual_spend`, `tokens`, `cost_per_outcome`, `roi`) with a declared grain. Dashboards, the filter API and LLM explanations read only from here.

### 4.2 Canonical entities

```mermaid
erDiagram
  ORGANIZATION ||--o{ PROVIDER_ACCOUNT : has
  PROVIDER_ACCOUNT ||--o{ SCOPE : contains
  ORGANIZATION ||--o{ PRINCIPAL : has
  PRINCIPAL }o--o| PERSON : "resolves to"
  ORGANIZATION ||--o{ AGENT : registers
  AGENT ||--o{ PRINCIPAL : "runs as (gateway key / API key / role)"
  AGENT ||--o{ AGENT_RUN : executes
  AGENT_RUN ||--o{ REQUEST_EVENT : makes
  AGENT_RUN ||--o{ OUTCOME_EVENT : produces
  AGENT ||--o{ OUTCOME_DEFINITION : measures
  OUTCOME_DEFINITION ||--o{ OUTCOME_EVENT : types
  PROVIDER_ACCOUNT ||--o{ USAGE_FACT : reports
  PROVIDER_ACCOUNT ||--o{ COST_FACT : reports
  PROVIDER_ACCOUNT ||--o{ ACTIVITY_FACT : reports
  PRINCIPAL ||--o{ USAGE_FACT : "actor of"
  SCOPE ||--o{ USAGE_FACT : "within"
```

| Entity | Meaning | Anthropic Console | Claude Enterprise | OpenAI / ChatGPT | AWS Bedrock | Azure AI Foundry |
|---|---|---|---|---|---|---|
| `provider_account` | The billing or tenancy root at the provider | Organization | Organization | Organization / ChatGPT workspace | AWS account (payer + linked) | Subscription |
| `scope` (hierarchical) | Where usage happens | Workspace | Workspace / product | Project | Region, application inference profile | Resource group → AI resource → deployment |
| `principal` (kind) | Who or what made the call | user, api_key, service_account | user | user, project API key, service account | IAM role/user ARN, inference profile | Entra principal, deployment key, APIM subscription |
| `person` | A human in the customer org, matched by email | via user | via user | via user | via IAM Identity Center (if mapped) | via Entra |
| `agent` | A Peek-registered workload with a business purpose | Mapped from a gateway key, API key or workspace | Not observable except via OTel or gateway | Gateway key / project | Gateway key / inference profile / role | Gateway key / deployment |

`principal.kind` is an open enum (`user | api_key | service_account | workload_role | deployment | gateway_key | agent`). This is the key that makes Bedrock and Azure fit: they rarely have a "user", but always have a role, profile or deployment.

### 4.3 Facts: one table per grain (never summed across grains)

Shared envelope:
- `org_id`, `provider`, `provider_account_id`, `scope_path`, `principal_id`, `agent_id?`, `run_id?`
- `model`, `product`, `service_tier`, `region?`
- `period_start`, `period_end`, `grain`, `source_kind`, `evidence_class` (measured | reported | estimated | allocated | declared)
- `dedupe_key`, `revision`, `raw_id`, `attrs jsonb`

| Fact | Grain | Platform sources | Gateway sources | Measures |
|---|---|---|---|---|
| `usage_fact` (today `consumption`) | Day (or hour) × dimensions | Anthropic usage, OpenAI usage, Bedrock CloudWatch metrics, Azure Monitor | Rolled up from `request_event` | input, output, cache read/write tokens; requests; `consumed_quantity` + unit |
| `cost_fact` | Day × dimensions | Anthropic cost, OpenAI costs, AWS CUR 2.0, Azure Cost Management export | Computed from the price book (estimated) | `amount`, `currency`, `list_amount`, `cost_type` |
| `activity_fact` | User × product × day | Enterprise `/analytics/users`, ChatGPT analytics, Claude Code analytics | — | messages, sessions, lines accepted, PRs |
| `entitlement_fact` | Period × plan | Enterprise summaries (seats), contract config | — | seats assigned/active, seat price |
| `request_event` | One request | — | Gateway, OTel `gen_ai.*` | tokens, latency, status, model, `agent_id`, `run_id`, `trace_id` |
| `outcome_event` | One business event | — | Customer API / webhook / CSV / connector | `outcome_type`, quantity, value, currency, `run_id?`, `evidence_class` |

The existing `consumption` table already has almost all of this. The change is additive: `agent_id`, `run_id`, `principal_id` (generalising `identity_id`), `scope_path`, `evidence_class`. **Cost moves out of `consumption.reported_cost` into `cost_fact`**, because cost and usage arrive at different grains for Bedrock and Azure (CUR has no tokens, CloudWatch has no dollars).

### 4.4 Adding a provider (the extensibility test)

A new provider is **one adapter module** implementing:

```ts
interface ProviderAdapter {
  source_kind: string;                          // 'bedrock.cur2', 'openai.costs', ...
  probe(cred): Capabilities;                    // what this credential can read
  plan(range, cursor): Task[];                  // windows and pages
  fetch(task, cred): RawPage;                   // stored as evidence verbatim
  normalize(page): CanonicalRows;               // into usage/cost/activity/entitlement facts
  principals(page): PrincipalUpsert[];          // keys, roles, deployments, users
}
```

Plus rows in `source_precedence` and the price book. **No core migration**, and new dimensions land in `attrs` until the dimension registry promotes them. What a provider adds and where it fits:

| Provider | Credential | Usage | Cost | Per-person | Agent signal |
|---|---|---|---|---|---|
| Anthropic Console | Admin key / WIF | ✅ usage API | ✅ cost API | ✅ actor | API key or workspace → agent |
| Claude Enterprise | `read:analytics` key | ✅ | ✅ usage credits only, **no seat fee** | ✅ | None natively (OTel for Claude Code) |
| OpenAI Platform | Admin key | ✅ usage endpoints | ✅ costs | ✅ user_id (partial) | Project or key → agent |
| ChatGPT Enterprise | Admin key, analytics scope | ✅ daily per user | Credits | ✅ | Custom GPTs as weak signal |
| AWS Bedrock | Cross-account IAM role (read CUR S3 + CloudWatch) | CloudWatch invocation metrics / logs | CUR 2.0 | Only via IAM role mapping | Application inference profile + cost-allocation tags |
| Azure AI Foundry | Entra app (Reader + Cost Mgmt Reader) | Azure Monitor metrics per deployment | Cost Management export | Rare | Deployment name / tags / APIM |

Bedrock and Azure are the reason the gateway (or tags) matters so much: the cloud bill alone **cannot** tell you which agent spent the money.

---

## 5. Why invoices? A straight answer

**Why it was introduced:** provider-reported cost differs from what the customer actually pays in five ways:

1. **Seat fees.** Claude Enterprise and ChatGPT Enterprise seat fees appear in **no** API. On seat-based plans the cost API covers usage credits only.
2. Committed-spend discounts and enterprise pricing.
3. Credits and promotions.
4. Tax.
5. Bedrock and Azure: enterprise discount programs apply on the cloud bill.

A CFO who sees "AI spend $1.2M" and an invoice for $1.5M stops trusting the product.

**Is it needed for the workflow you described? Not as a starting point.** The recommendation:

| Need | Source | Invoice required? |
|---|---|---|
| API spend (Console, OpenAI Platform) | Provider cost API, which already matches the bill pre-tax | No |
| Seat cost (Enterprise plans) | **Contract terms entered once at onboarding** (seat price × assigned seats from summaries) | No, it's labelled *estimated from contract* |
| Discounts and commits | Contract terms (discount %, commit amount) | No |
| Finance-grade monthly close, audit, chargeback | Invoice upload or AP integration, reconciled against the above | **Yes, optional** |

So the invoice moves from **"authority and onboarding gate"** to **"optional true-up"**:
- Without it, money is `reported` (API) or `estimated` (contract).
- With it, the month is `reconciled`, and differences are shown as a variance line, never silently spread.

This keeps the conservation and evidence design from S3, and removes it from the critical onboarding path.

---

## 6. Gateway integration model (runtime ingestion)

### 6.1 Integration options, offered together

| Mode | How the customer integrates | Captures | When to use |
|---|---|---|---|
| **A. Hosted gateway** (default) | `base_url = https://<org>.gw.peek.ai/anthropic` (or `/openai`) and `api_key = pk_live_…` (a Peek agent key) | Every request: tokens, model, latency, status, agent, run | Fastest start; most customers |
| **B. Self-hosted gateway** | The same gateway container in their VPC. It ships **metadata only** to Peek. | Same as A | Regulated customers, or "no third party in the request path" policies |
| **C. SDK / OTel, no proxy** | Peek SDK wrapper or OTel `gen_ai.*` exporter, plus Claude Code `OTEL_*` settings | Same metadata, asynchronously | Agents built on frameworks with OTel (LangGraph, Agents SDK); Claude Code on seats |

**Non-negotiables for A and B:**
- **Anthropic-native endpoint** (`/v1/messages`, streaming, tools, prompt caching passthrough), not just an OpenAI-compatible shim. Claude customers just change `base_url` in the official SDK.
- **Metadata only by default.** Prompt and response are not stored. Content capture is a separate per-agent opt-in with its own retention. (The current `requests.prompt` and `requests.response` columns must go.)
- **Fail-open.**
  - If Peek's metering pipeline is down, traffic still flows and events buffer locally.
  - Telemetry is written asynchronously, off the request path.
  - The added latency target is < 15 ms p95.
- **Provider key handling.**
  - The customer's provider key is stored once in the same credential vault (§2).
  - Agents get Peek keys (`pk_…`) per agent, hashed at rest.
  - Rotating a provider key doesn't touch any agent.

### 6.2 Attribution headers (all optional except the key)

| Header | Meaning |
|---|---|
| `Authorization: Bearer pk_…` | Identifies **org + agent** (one key per agent) |
| `x-peek-run-id` | Groups requests into one agent run (task, ticket, conversation) |
| `x-peek-workflow`, `x-peek-step` | Sub-structure within an agent |
| `x-peek-customer`, `x-peek-tags` | The customer's own dimensions (for example `tenant=acme`), land in `attrs` |

The run ID is the bridge to outcomes: the outcome API accepts the same `run_id`.

### 6.3 Correlating gateway and platform streams

The two streams stay **separate in ingestion** and meet only in the canonical model:

```mermaid
flowchart TB
  subgraph Platform ingestion
    P1[Anthropic usage/cost API] --> U[usage_fact / cost_fact<br/>by workspace, api_key, model, day]
  end
  subgraph Gateway ingestion
    G1[Gateway / OTel] --> R[request_event<br/>by agent, run, model, ts]
  end
  U --> C{Correlate on<br/>provider_account + api_key/workspace + model + day}
  R --> C
  C --> A[agent_cost_daily<br/>platform $ split by gateway token share]
  C --> V[coverage: % of platform spend explained by gateway]
```

- **Recommended setup:** route all gateway traffic through **one dedicated provider workspace and API key**, for example an Anthropic workspace named `peek-gateway`. Anthropic's usage and cost APIs group by `workspace_id` and `api_key_id`, so platform cost for that key per model per day is authoritative.
- **Agent cost** = platform cost(key, model, day) × agent tokens ÷ all gateway tokens (key, model, day). Cost is `allocated`, and the parts add up to the platform figure exactly.
- **Coverage metric** = gateway tokens ÷ platform tokens for that key. A value below 98% means traffic is bypassing the gateway, or a key is shared. This is shown as a warning.
- **Platform spend not covered** by the gateway (people on Claude.ai, other keys) stays attributed to people, keys and workspaces. It is not invented into agents.
- **Before platform data lands** (it lags by hours), gateway cost is `estimated` from the price book, then replaced by `allocated` once the platform day closes.

---

## 7. Business attribution model (agent → outcome → value)

### 7.1 Entities

| Entity | Key fields | Captured by |
|---|---|---|
| `agent` | name, owner team, business function, problem statement, status, linked principals (gateway key, API key, workspace, role) | Registry form; suggested automatically from unseen gateway keys or API keys |
| `outcome_definition` | agent, `outcome_type` (ticket_resolved, lead_qualified, invoice_processed…), unit, **value method**, baseline | Registry form, guided by templates per function |
| `agent_run` | `run_id`, agent, started/ended, status | Derived from gateway `x-peek-run-id`, or OTel trace |
| `outcome_event` | `outcome_type`, `run_id?`, agent, occurred_at, quantity, value, currency, `evidence_class`, `source` | `POST /v1/outcomes`, webhook, CSV, later Zendesk/Salesforce/Jira connectors |

### 7.2 Value methods (choose one per outcome definition)

| Method | Formula | Evidence class | Example |
|---|---|---|---|
| Revenue attributed | event value × attribution % | measured (if value comes from CRM) | Deal closed after AI qualification, × 20% |
| Cost avoided (labour) | outcomes × baseline minutes ÷ 60 × loaded hourly rate | estimated | Tickets resolved × 12 min × $45/h |
| Cost avoided (vendor) | outcomes × replaced unit price | estimated | Documents processed vs BPO price |
| Throughput / quality only | count and rate, no money | measured | PRs merged, error rate |
| Declared | a fixed monthly value the owner states | declared | "Saves one FTE" |

**Every ROI figure carries the lowest evidence class of its inputs.** "ROI 4.2×, *estimated*" and "ROI 1.8×, *measured*" are shown differently. That honesty is the difference from a spreadsheet.

### 7.3 Metrics (semantic layer)

- `agent_cost` = allocated platform cost + share of seat cost (if the agent runs on seats) + optional infrastructure cost entered by the customer
- `cost_per_run`, `cost_per_outcome` = agent_cost ÷ count
- `value` = Σ outcome value by method
- `roi` = (value − agent_cost) ÷ agent_cost; `payback_days`; `success_rate` = runs with an outcome ÷ runs
- Each is per agent, per team and per function, for any period, with an evidence class

### 7.4 Credibility challenges and answers

| Challenge | Answer |
|---|---|
| "Value numbers are made up" | Prefer outcomes tied to a `run_id` from a system of record (CRM, ticketing). Show the evidence class. Declared values are allowed, but labelled. |
| "Would the outcome have happened anyway?" | Baseline per outcome definition (pre-AI rate or a control group). Show both gross and baseline-adjusted value. A holdout comparison comes later. |
| "Multiple agents touch one deal" | An attribution % on the definition, plus a check that it can't exceed 100% across agents for the same event. |
| "Engineers won't add headers" | The agent key alone gives per-agent cost. Run IDs and outcomes are incremental. |

---

## 8. Three perspectives

### Solution architect

- **Scales:**
  - Platform APIs return aggregates (about 60k rows a day for a 5,000-seat org), which Postgres handles comfortably.
  - Gateway events are the volume driver: 1M–50M per day for a large tenant. They land in `request_event`, partitioned by month in Postgres for the pilot, and move to ClickHouse or StarRocks once any tenant passes about 50M rows or p95 filtering exceeds 1.5 s. The canonical schema is identical in both, so the move is a backfill.
- **Feasibility risks:**
  - Anthropic's analytics API is **beta**: field and header changes are likely. Mitigated by versioned `schema_version`, recorded-fixture tests and raw evidence for re-normalising.
  - Running the gateway adds an availability dependency. Mitigated by fail-open behaviour, the self-hosted mode and multi-region later.
  - Rate limits: 60 requests/min per Enterprise org means a token bucket shared across workers.
- **New infrastructure:** one worker service with a static IP, and KMS. Everything else is Postgres (`pg_cron`, `pgmq`, Realtime).

### Product architect

- The order (baseline → gateway → outcomes) matches how trust is earned: show them something true about money first, then ask for runtime integration, then ask for business data.
- **The registry is the product moat.** Usage APIs are commodity; the agent → outcome → value graph is not.
- **Packaging:**
  - FinOps baseline (platform only)
  - Agent cost (adds gateway)
  - ROI (adds outcomes)
  - Each step is an upsell with visible value.
- Claude Team and ChatGPT Business (no API) stay on the CSV path; it's a smaller market and not the spine.

### End customer

- **Time to first value:** about 10 minutes to connect and see the probe, and the same day for a 12-month baseline. No invoice hunt.
- **Security review answers:** read-only scopes, encrypted key the edge can't decrypt, no prompt storage, self-host option, audit log, one-click disconnect.
- **Engineering effort:** two config lines per agent. A run-ID header and an outcome call are optional and incremental.
- **What they can't get:** per-agent cost for work done inside claude.ai chat apps (only per-person), unless Claude Code OTel is enabled. Say this up front.

---

## 9. Gaps in the current build, and the revised phases

| Phase | Scope | Exit criterion |
|---|---|---|
| **R1 Platform ingestion, done properly** | `connector_credential` + encrypt-only intake; `pgmq` + `pg_cron` + worker with static IP; move `_shared/anthropic` into the worker; backfill/incremental/revision jobs; progress via Realtime; expiry and failure alerts; contract-terms form (seat price, discount) | An Enterprise org and a Console org connect once and stay fresh for 7 days with no user action |
| **R2 Gateway v2** | Anthropic-native `/v1/messages` + OpenAI-compatible; per-agent `pk_` keys; metadata-only `request_event`; fail-open buffering; dedicated-workspace correlation and coverage metric; drop `requests.prompt` and `requests.response` | Gateway cost per agent reconciles to the platform key cost by the cent; added p95 latency < 15 ms |
| **R3 Agents and outcomes** | `agent`, `outcome_definition`, `agent_run`, `outcome_event`; `POST /v1/outcomes` + CSV; value methods; ROI metrics with evidence class; agent auto-suggestion | One pilot customer has 3 agents with measured outcomes and a monthly ROI report |
| **R4 More providers** | OpenAI Platform + ChatGPT Enterprise adapters; then Bedrock (CUR 2.0 + CloudWatch, cross-account role); then Azure (Cost export + Monitor, Entra app) | Each lands with no core migration |
| **Any time** | Invoice / AP upload as optional true-up (existing S3 code, demoted from gate) | Variance shown per month |

**What changes in the existing code:**

- `anthropic-sync` becomes `credential-intake` + a `sync-now` enqueuer. Inline sync is removed.
- `AnthropicConnectScreen` becomes: connect once → probe → live backfill progress → connector health. The key field appears only on first connect and on rotation.
- `consumption`: additive columns (`agent_id`, `run_id`, `principal_id`, `scope_path`, `evidence_class`); `reported_cost` moves to `cost_fact`.
- `requests` and `outcomes` (legacy demo tables) are replaced by `request_event` and `outcome_event`.
- The pilot report leads with the baseline, and the invoice section appears only when an invoice exists.

## 10. Decisions needed from you

1. **KMS and worker host:** AWS (KMS + Fly/ECS) or GCP (KMS + Cloud Run). Either works; pick the cloud the first enterprise customers use.
2. **Gateway hosting stance:** offer the hosted gateway first (fastest), or lead with self-hosted for regulated pilots.
3. **Confirm the invoice demotion** (§5): contract terms at onboarding, invoice optional.
4. **R1 → R3 order:** recommended as written. R2 and R3 could run in parallel if a pilot customer already has agents in production.
