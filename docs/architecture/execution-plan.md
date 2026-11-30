# Peek execution plan: prove first, then build

**Status:** draft, 2026-11-30.

**Goal:** raise confidence in the spec, one gated step at a time, before investing in the full platform.

**Rule:** each step has an exit gate. If a gate fails, change the plan; don't push on. Nothing in a later step starts until the steps it depends on have passed their gates.

**Assumptions (correct these if wrong):**
- Team: founder plus two engineers.
- One pilot customer, using Claude or ChatGPT on a Team or Enterprise plan plus some API usage.
- Start date: Mon 2026-12-07.

Weeks are relative to that start.

```
Week:          1   2   3   4   5   6   7   8   9   10
S0 Verify      ███
S1 Security    ███████████
S2 Pilot recr. ███████████
S3 P1 pilot            ███████████████
S4 Rating gold                 ███████████
S5 Store test                          ███████
S6 Sec review                              ███████
S7 API onboard                                 ████████ ...
```

---

## Decisions needed before week 1
| # | Decision | Recommended default | Blocks |
|---|---|---|---|
| D1 | Pilot customer and the data they'll share | One customer with Claude or ChatGPT Team/Enterprise plus API, willing to sign NDA and DPA | S2, S3 |
| D2 | Cloud for KMS and worker | The cloud the founder already has credits and an account on | S6, S7 |
| D3 | Budget for OLAP trials | ClickHouse Cloud trial + CelerData (StarRocks) trial, both free tiers or credits | S5 |
| D4 | Who does the outside security review | Independent consultant or firm, about 3–5 days | S6 |
| D5 | Pilot price | Paid pilot at a fixed fee (the PRD's 2 paid pilots in 90 days) | S2 gate |

---

## S0: Verify every ⚠ provider fact (week 1, 1 engineer, about 3 days)
**Why:** about half the provider details in the plan are unverified, and the adapters depend on them.

**Tasks:**
1. Check each ⚠ item against official docs:
   - ChatGPT Enterprise: Daily Usage path and fields, Compliance Logs endpoints, the "unified Cost API" for credits
   - ChatGPT Business: what exports exist
   - OpenAI Platform: admin key scope names, whether a read-only key is possible, whether the IP allowlist covers admin endpoints
   - Anthropic: whether OAuth `org:admin` is open to third parties, and the beta analytics rate limit
   - Cursor and Copilot admin and billing API coverage: per user? per model? priced or only counted?
2. Where docs are thin, open a free or sandbox account and call the endpoint for real.
3. Record the results in `docs/architecture/provider-capability-registry.md` as one row per plan × adapter, with: endpoint, scopes, grain, lookback, exclusions, source link, date verified.

**Exit gate:** no ⚠ is left on any adapter planned for S3 or S7. Every unresolved item is either dropped from scope or marked "file only".

**Result (2026-11-30): the gate passed with three items still to confirm.** See `provider-capability-registry.md`. Changes it makes to later steps:
- **S7 adapter order:**
  1. Anthropic analytics (WIF for Console orgs)
  2. OpenAI Platform usage and costs
  3. **ChatGPT Enterprise Daily Usage (now verified)**
  4. **Cursor billing items + usage events (upgraded from file-only)**
  5. Claude Code analytics
  6. Anthropic Enterprise engagement
- **ChatGPT Business** stays invoice + seats only, because it has no API or export.
- **GitHub Copilot** = REST summary for money + monthly AI-usage CSV for per-user and per-model detail.
- **S6 scope grows:** Peek needs its own OIDC issuer (KMS-held keys, JWKS) for Anthropic WIF.
- **Still to confirm during the pilot:**
  - OpenAI admin permission labels and whether the IP allowlist applies to admin keys (checked by the probe)
  - Cursor `read:*` coverage beyond billing items
  - GitHub minimum token scopes

---

## S1: Security foundation, P0 (weeks 1–3, 1 engineer)
**Why:** tenant isolation is broken today, so no customer data can come in until this is fixed.

**Tasks:**
1. A migration that:
   - drops the `allow_authenticated` policies from `init_schema.sql`
   - revokes the `anon` grants
   - adds `org_members(org_id, user_id, role)`
   - rewrites `get_my_org_id()` to read `org_members` (never `user_metadata`)
   - adds foreign keys from `org_id` to `organizations`
2. Fix `budgets`, whose primary key is `team` alone; change it to `(org_id, team)`.
3. Server-side role checks. `invite-user` checks that the caller is an owner or admin of the target org.
4. Virtual keys:
   - generate them server-side with a cryptographic random generator
   - store `sha256` plus the prefix
   - use one prefix rule shared by the UI and the proxy
   - stop defaulting key-less requests to `org-default`
5. Remove:
   - the plaintext credentials in `localStorage` (`StateContext.tsx:540-565`)
   - the masked-key fake save (`StateContext.tsx:1395-1428`)
   - the false "envelope encryption / HSM" text in the UI
6. Drop the plaintext `requests.prompt` and `requests.response`, or stop writing them.
7. Add pgTAP tests and a `supabase db reset && supabase test db` step in CI.

**Exit gate:**
- A cross-tenant read or write test fails for every table, as it should.
- A user who edits `user_metadata.org_id` gains nothing.
- CI is green.

---

## S2: Recruit the pilot and collect data (weeks 1–3, founder)
**Tasks:**
1. Sign the NDA, DPA and pilot agreement, with a paid fee (D5).
2. Send the **minimum data request**:
   - Invoices for the last 3 months: every AI vendor, including expense claims for individual plans.
   - Order forms or contracts: seat counts, seat types, pools, credits, commitments.
   - Provider exports:
     - Claude Team spend CSV
     - ChatGPT workspace CSV
     - Anthropic and OpenAI console cost exports
     - cloud FOCUS export, if they use Bedrock, Azure or Vertex
   - A people list: email, team, cost centre.
   - **One business denominator** for one workflow, such as tickets resolved or PRs merged.
3. Agree which decision the report should inform: model choice, seat right-sizing, budget, or a tool to consolidate.

**Exit gate:** a signed paid pilot, plus at least the invoices, one provider export and the people list received. **If there's no pilot by week 4, stop building S3 and spend the time on sales.**

---

## S3: P1 file-first pilot (weeks 3–6, 2 engineers + founder)
**Why:** prove the model on one real customer's data at the smallest scope.

**Build only this subset, all in Postgres:**
- `raw_manifest` + Supabase Storage (private bucket)
- `party`, `billing_account`, `contract`, `offering`, `price_component` (only the types this customer has), `entitlement`
- `charge` (FOCUS columns), `invoice`
- `consumption` (daily grain)
- `person`, `identity`
- `cost_assignment`, `report_snapshot`, `audit_events`

**Tasks:**
1. Parse files server-side with a real CSV/XLSX parser, and check headers against a versioned schema. This replaces `parseCSVImport`.
2. Analyst mapping: a simple screen, or SQL plus a notebook for the first pass.
3. Load invoices into `charge` first. **The invoice is the authority.**
4. Load provider exports into `consumption`. Match identities by email, and keep a list of unmatched identities.
5. Assignment v0:
   - `direct` where the source names the owner
   - `proportional` by usage for seat fees
   - `unassigned` for the rest
6. Write a PDF report showing:
   - spend by vendor and by model maker
   - spend by team and by tool
   - idle seats
   - unassigned share and data coverage
   - one unit metric (cost per business unit, marginal and fully loaded)

**Exit gate:**
- Report totals match the invoices to the cent.
- Unassigned share is ≤ 20%.
- Delivered within 5 working days of the data arriving.
- **The customer names at least one decision the report changes.**

**Measure and record:**
- hours of analyst effort per step
- which files were messy
- which questions the customer asked that we couldn't answer

---

## S4: Rating engine golden tests (weeks 5–7, 1 engineer)
**Why:** rating is the least proven part of the spec, roughly 40% confidence.

**Tasks:**
1. Choose **3 real invoices** that cover different mechanisms: one seat plus pool (Claude Team or Cursor), one prepaid credit lot, one metered API.
2. Encode each customer's `price_component`s from their order form.
3. Rating v1: pool drawdown, then credit lots (earliest expiry first), then overage. Deterministic, with a version number.
4. Golden tests:
   - predicted vs billed per cycle
   - all five conservation invariants
   - a correction line
   - a mid-cycle seat change
5. A variance report listing each unexplained gap with its likely cause.

**Exit gate:** rated cost is within ±5% of billed per vendor per cycle, and every gap over 1% has a written cause.

**If the gap is over 5% after two rounds:** keep **invoice-split only** for that vendor (assign billed cost by usage share) and drop prediction for it.

---

## S5: Store load test and engine choice (weeks 7–8, 1 engineer)
**Why:** the speed targets have never been measured. This step may run later; it isn't needed for the P1 pilot.

**Tasks:**
1. Synthetic data generator:
   - 200 tenants, one 20× larger than the rest
   - 1B request events and 50M bucket rows
   - realistic `attrs` cardinality
2. Workload:
   - 50 dashboard queries over `cost_assignment_wide`, with up to 8 custom filters
   - 10 live-join reconciliation queries
   - a revision storm (re-ingest one month with 5% of rows changed)
3. Run it on ClickHouse Cloud and on CelerData (StarRocks), both at their smallest production tier.
4. Record: p95 at 50 concurrent tenants, how much the big tenant slows the others, cost per month at 1B and 10B rows, and how hard each is to run.

**Exit gate:** a written decision in `docs/architecture/adr-olap-engine.md` using the agreed rule (StarRocks only if live joins are needed **and** it is more than 2× faster). Also confirm whether the P2.5 trigger is near enough to justify the second store at all.

---

## S6: Outside security review (weeks 8–9, reviewer + 1 engineer)
**Why:** the credential path must be checked independently before the first live customer key.

**Tasks:**
1. Write a threat model document covering assets, trust boundaries, attackers, and the mitigations in plan §2.
2. Build the credential path in staging:
   - KMS key (D2)
   - `SecretStore` interface
   - HPKE intake, using a vetted library, because browsers don't support it natively
   - worker-only database role
   - log redaction
   - crypto-shred on disconnect
3. External review and penetration test of the intake, worker, RLS and audit chain.
4. Fix every high and critical finding.

**Exit gate:** no open high or critical findings, and a signed-off review report.

---

## S7: Encrypted API onboarding, P2 (weeks 9–12+, 2 engineers)
**Starts only when** S1, S3 and S6 have passed, and S0 has verified the adapters below.

**Order of work:**
1. Worker service with a static egress IP, a queue (`pgmq`), a scheduler (`pg_cron`), retries and backoff, and `data_watermark`.
2. Probing and capability discovery (`connector_capabilities`).
3. Adapters in this order:
   1. Anthropic analytics usage and cost
   2. OpenAI Platform usage and costs
   3. Anthropic Claude Code analytics
   4. ChatGPT Enterprise Daily Usage, **only if S0 verified it**
   5. Anthropic Enterprise engagement
4. Key expiry and rotation alerts, and the disconnect runbook.
5. Add the request hooks from `data-model-extensibility.md` §7 to the proxy now, even though the signals layer comes later.

**Exit gate:**
- One Enterprise customer connects in under 30 minutes using read-only scopes.
- The backfill completes, and totals match S3's invoice-based figures.

---

## Deliberately deferred
- **ClickHouse or StarRocks in production:** waits until S5 decides and the P2.5 trigger is hit.
- **The whole signals layer** (budgets, anomalies, unit economics, AI ops): only the capture hooks go in during S7.
- **Cursor, Copilot, Bedrock and Azure adapters:** wait until a pilot needs them; file or FOCUS import covers them before that.
- **BYOK, compliance or content adapters, prompt samples:** wait until an Enterprise customer asks.
- **Rebuilding the self-service onboarding UI.**

## Weekly tracking (founder review every Friday)
- Gate status per step (on track / at risk / failed)
- S3: reconciliation gap, unassigned %, analyst hours, customer questions we couldn't answer
- S4: rating variance per vendor
- Open ⚠ count
- Open security findings
- Pilot pipeline: conversations → data received → paid

## Stop and change-course rules
| Signal | Action |
|---|---|
| No paid pilot by week 4 | Pause S3; founder focuses on sales; engineers finish S1 and S0 only |
| S3 report changes no customer decision | Revisit the value proposition before S7 |
| Rating variance over 5% after 2 rounds | Use invoice-split only for that vendor |
| S6 finds a high issue in the intake design | Fix it before any live key, even if S7 slips |
| Provider APIs for the pilot's plans can't be verified | Keep that plan on file import only |
