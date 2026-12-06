# Phase 1 (AI FinOps) implementation plan

**Status:** plan for approval, 2026-12-06. It implements architecture v3 as amended by v3.1, v3.2 and v3.2.1 (later amendments win).

**Goal:** a customer connects Claude Console and/or Claude Enterprise **once**, and without deploying a gateway, SDK or collector receives an AI FinOps report that:
- reproduces Anthropic's reported spend to the cent
- shows explained vs unexplained spend
- shows pricing and reconciliation status
- tells them what to do next

**Exit criteria (v3 §11.2, unchanged):**
1. Two pilot orgs stay fresh for **14 days with no user action**.
2. Reported totals match the Anthropic Console **to the cent** for every closed day.
3. Seat allocation and every other allocation **conserve** (Σ allocations per cell and target type = cell cost).
4. The Phase 1 report renders from real data with coverage per dimension, explained spend and next steps.

**Estimate:** 10 weeks with two engineers (one platform/backend, one full-stack), plus founder and legal input on the decisions below. v3's 6–8 weeks predates the v3.1–v3.2.1 additions (bindings, adjustments, epochs, privacy).

---

## 0. Before week 1: decisions, access and repository state

### 0.1 Decisions that block work (from v3 §14 / v3.1 §9 / v3.2 / v3.2.1)

| Decision | Blocks | Needed by | Planned default if not decided |
|---|---|---|---|
| **Cloud for KMS + worker + first cell** (AWS / GCP) | W2 production path | End of week 2 | None: W2 builds against the `SecretStore` interface with a local adapter until decided |
| **First cell region** (US / EU / India) | Staging and production setup, backup pairing | End of week 4 | — |
| DR targets (RPO 5 min / RTO 4 h) | Cell setup | Week 6 | v3.1 recommendation |
| Credits gross by default, tax excluded, variance tolerance max(0.5%, $25), refund restatement | W3 adjustment rules | Week 5 | v3.1 recommendations (configurable per org) |
| Binding defaults: 180-day validity, 31-day backdating, grandfathering, whole-scope suspect, fail-closed on keyless rows | W3 bindings | Week 3 | v3.2 / v3.2.1 recommendations |
| Retention defaults | Lifecycle rules | Week 8 | v3 recommendation |
| **Legal review:** tombstone basis and retention, re-ingestion suppression, evidence redaction | W5 erasure **in production** | Before the first pilot holds real personal data | Build it; enable in production only after review |

Not needed in Phase 1: integration priority, ClickHouse vs StarRocks, OpenAI timing, the ROI policies, and labour rates (Phase 2–4).

### 0.2 Access needed

- **A real Claude Console org with an Admin API key** (a sandbox org with a little traffic is fine). It's needed for the PoCs and the golden reconciliation.
- **A Claude Enterprise org** (a pilot customer, or ours if we have one), with a `read:analytics` key from the primary owner.
- One or two **pilot customers** who agree to connect by week 8.

### 0.3 Repository state

- Phase 1 builds on the draft stack #17 (S1) → #18 (S3) → #19 (Anthropic ingestion) → #20 (UI refresh). All of them have green checks.
- **Recommendation:** review and merge #17–#20 into `main` in order before week 1, and start Phase 1 from `main`. Stacking ten more PRs on four drafts multiplies the rebase work.
- The architecture documents (v2–v3.2.1, this plan) are committed locally on `claude/peek-anthropic-ingestion` and not pushed. They should go in a separate docs PR, not inside #19.

---

## 1. Week 1: PoCs against real Anthropic orgs

Each PoC produces a short note plus a sanitised fixture for the adapter tests.

| # | PoC | Decides | Pass/fail outcome |
|---|---|---|---|
| P1 | Does the cost API report **list or contracted** amounts? Compare it with an invoice. | `reported_basis`; whether `discount` adjustments are `allocate_with_usage` or `in_reported` | Either answer is fine. It sets a per-connector default. |
| P2 | **Usage rows with no `api_key_id`** inside workspaces (Workbench, Claude Code via OAuth): how common, and what share of spend? | Onboarding guidance: bind keys vs workspaces | If > 5% of spend, onboarding recommends key bindings |
| P3 | Admin API: **list keys per workspace** (for the coverage list), and `partial_key_hint` | Binding attestation UI | Must be able to list keys per workspace. Otherwise scope bindings are disabled in Phase 1 and only key bindings are allowed. |
| P4 | **Actor identifiers:** do Console user actors carry an email or stable user ID? (The Enterprise users endpoint does ✅.) | Person matching; tombstone replay (v3.2.1 T8) | Quarantine rule for actors with no identifier |
| P5 | Can `group_by` with 5 dimensions × 31-day windows **reproduce the Console's spend** to the cent? | Recon-cell definition; golden test | **Must pass.** If it fails, the cell key or window strategy changes before W3. |
| P6 | Rate limits and latency in practice (Console, and Enterprise at 60 requests/min) | Worker concurrency and token buckets | Sizing |
| P7 | Write-once object storage + KMS in the chosen region; for India, whether Supabase and ClickHouse support the Mumbai ↔ Hyderabad pair | Cell setup | Only once the region is chosen |

---

## 2. Workstreams

### W1: Canonical schema (weeks 1–3, backend)

| PR | Content | Reuses / changes |
|---|---|---|
| 1.1 | `provider_account`, `provider_scope` (kinds; parent), `scope_ancestor` closure, `model`, `provider_model`, `price_entry` (per model × token category × tier × effective date, versioned) | New. `price_component` (S3) stays as the contract layer. |
| 1.2 | `principal` generalising `identity` (kinds user, api_key, service_account, workload_identity, gateway_key, ingest_token), plus a compatibility view `identity` | Migrates S3 and Anthropic identities. `person` unchanged. |
| 1.3 | `usage_fact` (from `consumption`, additive columns: `principal_id`, `scope_id`, `model_id`, `evidence_class`, `mapping_version`, token categories as separate measures). New `cost_fact` (signed rows; `is_usage`, `cost_type`, `reported_basis`, cell key). Compatibility view for the S3 pilot report. | `consumption` is kept and extended, not replaced |
| 1.4 | `dimension_def`, `dimension_mapping`, `measure_def`, with the standard set plus Anthropic keys only; `fx_rate` | New, minimal |
| 1.5 | Normaliser v2: emit `usage_fact` + `cost_fact` separately; cell keys; `mapping_version`; principals and scopes upserted from Admin API listings | `_shared/anthropic/normalize.ts` extended, with its tests |

**Gate:** every existing test passes (171 pgTAP + 103 Vitest at the last count), and S3/Anthropic data migrate with **identical totals** (a migration test).

### W2: Connect-once credentials and the ingestion runtime (weeks 2–7, platform)

| PR | Content |
|---|---|
| 2.1 | `SecretStore` interface with two adapters: **local** (Supabase Vault, dev/CI only) and **cloud KMS** (envelope encryption, AES-256-GCM, AAD = org / connector / credential / version). Unit tests for tamper, swapped AAD and wrong context. |
| 2.2 | `connector_credential` (no client grants, RLS with no policies). `credential-intake` edge function: JWT + DB role check + recent re-auth, encrypt-only (public key), fingerprint, audit. It **replaces** the per-request key in `anthropic-sync`. |
| 2.3 | `pgmq` queues + `pg_cron` scheduler. `ingest_job`, `ingest_task`, `sync_cursor`. Job planner: backfill (from 2026-01-01, ≤ 365 days), hourly/daily incremental with a 3-day overlap, revision sweep on day 8. |
| 2.4 | **Worker service** (Deno container, `services/ingestion-worker/`): leases tasks, decrypts just in time, runs the existing `client.ts` / `sync.ts` per task (≤ 31-day window, or one Enterprise day), writes evidence, then loads through `connector_ingest` v2 in one transaction. Per-org token bucket in Postgres. Circuit breaker. Pause on 401/403. Dead-letter queue. |
| 2.5 | Deployment: the chosen cloud, **static egress IP**, worker DB role (only it can read `connector_credential`), secrets, health checks, logs with the redactor |
| 2.6 | Progress and alerts: Realtime on `ingest_job`; emails for backfill done, failure, and key expiry at 14/7/1 days; connector health (`complete_through`, `data_refreshed_at`, per-adapter status) |

**Gate (week 6):** a real Console org connected once stays fresh for 7 days in staging, and a backfill resumes after the worker is killed mid-run.

### W3: Bindings, allocation, adjustments (weeks 3–7, backend)

| PR | Content |
|---|---|
| 3.1 | `principal_binding` exactly as v3.2 C2 (constraints, guard trigger, org settings), `principal_binding_coverage`, `binding_conflict`, `binding_attest` / `binding_revoke` RPCs with the coverage-list confirmation step, audit |
| 3.2 | `scope_day_coverage`, `prepare_scope_day_coverage`, `direct_target_for_cell` (v3.2.1 §1.2, already tested locally), `principal_day_usage` view |
| 3.3 | `alloc_run`, `alloc_epoch`, `cell_factor` (Postgres, insert-only, per-category `g_k`). `allocation` (extends `cost_assignment`: target types application/person/unattributed/unapplied_credit; `cell_key`, `factor`, `method`, `flag`, `binding_id`, `price_book_version`, `source_revision`). **Deferred conservation check per `(alloc_run, cell, target_type)`.** |
| 3.4 | Allocation engine v1 (TypeScript in the worker, called after each load): `f = C_u / max(E_pl, W)` (in Phase 1, W comes only from 1:1 bindings, so allocation is mainly `direct_1to1` or Unattributed); largest-remainder rounding; zero-price, price-missing and negative-row rules; seat → person proportional allocation (S3 method). **Property tests** (U ≥ 0, Σ = C_u, no negative target). |
| 3.5 | `financial_adjustment` + reconciler: invoice lines (existing S3 `invoice` / `charge` parser) → proposed adjustments → confirmation → computed variance row; the reconciliation equation; operational vs financial views |
| 3.6 | Contract-terms form backend: seat price, discount %, commitment, into the existing `contract` / `offering` / `price_component`; estimated seat cost labelled *estimated from contract* |

**Gate (week 7):** the golden reconciliation (PoC P5 data) matches to the cent. Every validation-script example is reproduced by the engine, not just by the script.

### W4: Product (weeks 4–9, full-stack)

| PR | Content | Builds on |
|---|---|---|
| 4.1 | **Connect flow:** key entered once → probe results → live backfill progress → connector health page; rotation and disconnect | `AnthropicConnectScreen` (reworked), PR #20 shell |
| 4.2 | **Bindings UI:** suggested keys and workspaces (from the Admin API), attest with confirmation of the coverage list, conflict and suspect banners, expiry reminders | New screen |
| 4.3 | Contract-terms form; invoice upload + reconciliation review (confirm proposed adjustments, variance owner) | `PilotImportScreen` (invoice path) |
| 4.4 | **AI FinOps report**: spend summary; trends + run-rate (labelled projection); breakdown by provider, model, product, tier, workspace, key, person, application; token categories; model mix and effective rate vs list; **coverage per dimension + explained-spend headline**; pricing and reconciliation status; freshness and limits; next-step rules (v3.2 P1 + v3.2.1 §4) | `PilotReportScreen` / `OverviewScreen` from #20 |
| 4.5 | `report_snapshot` split (immutable financial core + `report_snapshot_person_line`); pins `alloc_epoch`; PDF; emailed **link only** | Existing `report_snapshot`, `send-report-email` |

**Gate (week 9):** a pilot user completes the journey on their own in under 30 minutes of active time.

### W5: Security, privacy, operations (weeks 5–9, platform)

| PR | Content |
|---|---|
| 5.1 | Cell setup in the chosen region: Supabase project, object storage (versioned, in-jurisdiction replication), KMS keys, PITR, backup schedule, monitoring. Documented RPO/RTO. |
| 5.2 | **Erasure:** a write-once ledger outside the DB backups; `k_tomb` per tenant in KMS; HMAC-only tombstones; DSAR flow (re-key to `erased_person`, redact evidence objects, delete versions, person-detail snapshot merge); re-ingestion suppression; quarantine of identifier-less user principals. **Enabled in production only after legal review.** |
| 5.3 | **Restore drill runbook + automated gate:** restore to staging → ledger replay → zero identifier matches → parity check. First drill in week 9. |
| 5.4 | Tenant offboarding (crypto-shred + tenant tombstone); deletion certificate |
| 5.5 | Security pass: RLS pgTAP for every new table, secret-scan patterns, redaction tests, `/security-review` on the worker and the intake function |

### W6: Quality and CI (continuous)

- **pgTAP** for every new table and RPC: the v3.2 / v3.2.1 cases T1–T3, T9, plus the C2 constraint cases, **including a two-connection concurrency test**.
- **Vitest:** normaliser v2 fixtures (from the PoCs); allocation property tests; reconciliation equation; next-step rules; coverage union.
- **Worker:** Deno tests with the mock (`anthropic-mock`) and recorded fixtures (410 restart, 429, 403 scopes, HIPAA 400, revisions).
- `validate_examples.py` runs in CI. Engine-level golden tests reproduce the same numbers.
- **Golden reconciliation:** the real-org fixture from P5, run nightly in staging against the live connector.

---

## 3. Timeline and critical path

```mermaid
gantt
  dateFormat  YYYY-MM-DD
  axisFormat  W%W
  section Prep
  Decisions, access, merge #17-#20   :p0, 2026-12-07, 5d
  PoCs P1-P6                         :p1, 2026-12-07, 7d
  section W1 schema
  Canonical schema + normaliser v2   :w1, 2026-12-09, 15d
  section W2 runtime
  SecretStore + intake               :w2a, 2026-12-14, 8d
  Queue + worker + deploy            :w2b, after w2a, 17d
  Progress, alerts                   :w2c, after w2b, 5d
  section W3 allocation
  Bindings + coverage                :w3a, after w1, 6d
  Epochs + engine + conservation     :w3b, after w3a, 9d
  Adjustments + contract             :w3c, after w3b, 6d
  section W4 product
  Connect flow                       :w4a, 2026-12-28, 8d
  Bindings, contract, invoice UI     :w4b, after w4a, 10d
  Report + snapshots                 :w4c, after w3b, 14d
  section W5 ops
  Cell + backups                     :w5a, 2027-01-04, 8d
  Erasure + restore drill            :w5b, after w5a, 12d
  section Pilot
  Pilot onboarding                   :pl, 2027-02-01, 5d
  14-day freshness window            :pf, after pl, 14d
```

- **Critical path:** cloud decision → W2 deploy → 7-day staging freshness → pilot onboarding (week 8) → 14-day window (to week 10).
- **Second path:** W1 schema → W3 engine → W4 report.
- The **cloud decision by the end of week 2** is the main schedule risk.

| Milestone | Week | Evidence |
|---|---|---|
| M1 Schema migrated, totals identical | 3 | Migration test green; PoC notes |
| M2 Connect-once + scheduled sync in staging | 6 | 7 days fresh with no user action; resume-after-kill test |
| M3 Allocation and reconciliation on real data | 7 | Golden test to the cent; conservation tests |
| M4 Report end to end | 9 | Snapshot of the real org; restore drill passed |
| **M5 Phase 1 exit** | **10** | 2 pilots fresh for 14 days; every exit criterion met |

---

## 4. Risks

| Risk | Impact | Mitigation |
|---|---|---|
| The Anthropic analytics API is **beta** and changes | Normaliser breaks | `mapping_version`; raw evidence kept for re-derivation; fixture tests; nightly golden check alerts within a day |
| P5 fails (API totals ≠ Console) | Exit criterion 2 at risk | Found in week 1, before W3. The cell definition or window strategy adapts. |
| Cloud decision slips | Critical path | W2 develops on the local `SecretStore`. Only PR 2.5 waits. |
| Pilots unavailable by week 8 | Exit slips | Recruit in weeks 1–4. Our own Console org serves as pilot #1 if needed. |
| Legal review slow | Erasure can't be enabled in production | Pilots sign a DPA that covers manual erasure by Peek ops until it's enabled |
| Scope creep from Phase 2 | Timeline | Agent bindings, runtime telemetry and ClickHouse are **out of scope**. Only the `target_type = 'agent'` paths already in the SQL exist. |

---

## 5. Explicitly out of scope for Phase 1

- Agent registry, telemetry modes M0–M6 for agents, ClickHouse, spans, run cost, deduplication (Phase 2)
- Outcomes, experiments, ROI (Phase 3). **Exception:** the experiment pre-registration schema is planned early in Phase 2, not here.
- OpenAI, Bedrock, Azure (Phase 4)
- The legacy gateway (`v1-chat-completions`) and the `requests` / `outcomes` tables stay untouched until Phase 2 retires them.
