# Peek target architecture v3.2.1: implementation consistency pass

**Status:** amendment to `target-architecture-v3.2.md`, 2026-12-06.
- **Precedence:** v3.2.1 > v3.2 > v3.1 > v3.
- **Scope:** five corrections from the v3.2 review. No new components; no phase changes. Every v3.2 decision not listed here stands.

Labels: ✅ verified · 📘 published, not re-checked · 🧪 PoC · 🔶 assumption · **[DECISION]** founder/legal choice.

## Change log

| # | Severity | v3.2 problem | v3.2.1 correction |
|---|---|---|---|
| 1a | P0 | `direct_agent_for_cell` hard-coded `target_type = 'agent'`, so Phase 1 application attribution couldn't work | `direct_target_for_cell(…, p_target_type)`: application (Phase 1) or agent (Phase 2), never mixed |
| 1b | P0 | Coverage was checked only for the cell's own principal, and skipped when the principal was null (workspace-level totals). Other uncovered keys used that day didn't block it. | A **scope/day coverage pass** inside the allocation transaction. A scope binding is usable only if **every** principal used in the scope that day is covered. Rows with no principal mean `unknown`, so attribution **fails closed**. |
| 2a | P0 | `NOT IN dedupe_suppression` ignored later unmerges | Dedupe actions are an append-only history. The **effective state** is resolved as of `dedupe_watermark`. |
| 2b | P1 | "Overlap ratio" was measured against the smaller source only. Ambiguous duplicates were said to only "shift shares". | Two-directional overlap ratios. **Duplicate uncertainty** is tracked in money per target and per run, and lowers confidence. |
| 3 | P1 | `person_id` in snapshots and tombstones contradicted v3.2's own definition of pseudonymised data | Immutable snapshots hold **no per-person references**. Person detail is a separate table that erasure can re-key. Tombstones hold only keyed hashes, classified as **pseudonymised personal data**, with a defined retention. |
| 4 | P1 | The Phase 1 sample claimed 100% application coverage after binding $1,900 | Coverage is reported **per dimension**, plus an **overall (union)** figure. Corrected: 65% → 84% application, 81% → 100% overall. A rule prevents double-counting. |
| 5 | P1 | The sales ROI didn't state the period of the cost | ROI formula and period stated. All examples are **monthly, same scope**. |

---

## 1. Attribution eligibility, generalised and closed

### 1.1 Order inside an allocation run (same transaction, `REPEATABLE READ`)

1. `alloc_run_id` is assigned, and the facts snapshot is fixed.
2. `prepare_scope_day_coverage(org, run, from, to, target_type)` runs **once per target type** (application, then agent from Phase 2 onward).
3. For each cell and target type: `direct_target_for_cell(org, run, day, chain, chain_type, target_type)`. If it returns NULL, fall back to `priced_weight` or Unattributed, as in v3.1.
4. Allocation rows record `binding_id` and, for scope bindings, the coverage row they relied on.
5. B2b (nightly) now only **reads** `scope_day_coverage` to mark bindings `suspect` and notify owners. **Correctness no longer depends on when it runs.**

**Invariant:** cells and `principal_day_usage` are read from the same fact snapshot. So a cell with no principal implies a null-principal usage row for that scope and day, which makes the coverage row `unknown`, and direct attribution is refused.

### 1.2 SQL (replaces v3.2 `direct_agent_for_cell`)

`principal_day_usage(org_id, day, scope_id, principal_id)` is a view: every principal (or NULL for provider rows that have no principal) with non-zero usage **or** non-zero usage cost in a scope on a day. `scope_ancestor(org_id, scope_id, ancestor_id)` is the scope closure, including each scope itself, so nested scopes (Azure resource group → deployment) are covered.

```sql
-- ===== v3.2.1 C1: scope/day coverage + generalised eligibility =====
CREATE TABLE public.scope_day_coverage (
  org_id               text    NOT NULL,
  alloc_run_id         uuid    NOT NULL,
  binding_id           uuid    NOT NULL,
  day                  date    NOT NULL,
  status               text    NOT NULL CHECK (status IN ('covered','uncovered','unknown')),
  used_principals      integer NOT NULL,
  uncovered_principals uuid[]  NOT NULL DEFAULT '{}',
  aggregate_rows       boolean NOT NULL,          -- provider rows in the scope with no principal
  PRIMARY KEY (org_id, alloc_run_id, binding_id, day)
);

-- Runs inside the allocation transaction (REPEATABLE READ), before any direct_target_for_cell call.
CREATE OR REPLACE FUNCTION public.prepare_scope_day_coverage(
  p_org text, p_alloc_run uuid, p_from date, p_to date, p_target_type text
) RETURNS integer LANGUAGE sql AS $$
  WITH b AS (
    SELECT * FROM public.principal_binding
    WHERE org_id = p_org AND subject_type = 'scope' AND mode = 'exclusive'
      AND target_type = p_target_type AND state IN ('active','suspect')
      AND valid_days && daterange(p_from, p_to + 1)
  ), u AS (
    SELECT b.id AS binding_id, pu.day, pu.principal_id,
           pu.principal_id IS NOT NULL AND (
             EXISTS (SELECT 1 FROM public.principal_binding_coverage cv
                     WHERE cv.org_id = p_org AND cv.binding_id = b.id AND cv.principal_id = pu.principal_id)
          OR EXISTS (SELECT 1 FROM public.principal_binding ob
                     WHERE ob.org_id = p_org AND ob.subject_type = 'principal' AND ob.subject_id = pu.principal_id
                       AND ob.target_type = b.target_type AND ob.target_id = b.target_id
                       AND ob.mode = 'exclusive' AND ob.state = 'active' AND ob.valid_days @> pu.day)
           ) AS covered
    FROM b
    JOIN public.scope_ancestor sa      ON sa.org_id = p_org AND sa.ancestor_id = b.subject_id   -- the scope and all its descendants
    JOIN public.principal_day_usage pu ON pu.org_id = p_org AND pu.scope_id = sa.scope_id
                                      AND pu.day BETWEEN p_from AND p_to AND b.valid_days @> pu.day
  ), ins AS (
    INSERT INTO public.scope_day_coverage
      (org_id, alloc_run_id, binding_id, day, status, used_principals, uncovered_principals, aggregate_rows)
    SELECT p_org, p_alloc_run, binding_id, day,
           CASE WHEN bool_or(principal_id IS NULL) THEN 'unknown'
                WHEN bool_and(covered)             THEN 'covered'
                ELSE 'uncovered' END,
           count(DISTINCT principal_id),
           coalesce(array_agg(DISTINCT principal_id) FILTER (WHERE principal_id IS NOT NULL AND NOT covered), '{}'),
           bool_or(principal_id IS NULL)
    FROM u GROUP BY binding_id, day
    RETURNING 1
  )
  SELECT count(*)::int FROM ins;
$$;

-- Replaces direct_agent_for_cell (v3.2).
CREATE OR REPLACE FUNCTION public.direct_target_for_cell(
  p_org text, p_alloc_run uuid, p_day date,
  p_chain uuid[], p_chain_type text[],      -- [principal or NULL, innermost scope, …, outermost]
  p_target_type text                         -- 'application' (Phase 1) | 'agent' (Phase 2)
) RETURNS uuid LANGUAGE plpgsql STABLE AS $$
DECLARE
  b_star  record;
BEGIN
  IF p_target_type NOT IN ('application','agent') THEN
    RAISE EXCEPTION 'unsupported target type %', p_target_type USING ERRCODE = '22023';
  END IF;

  -- most specific live exclusive binding of THIS target type on the chain
  SELECT b.*, x.ix INTO b_star
  FROM unnest(p_chain, p_chain_type) WITH ORDINALITY AS x(subject_id, subject_type, ix)
  JOIN public.principal_binding b
    ON b.org_id = p_org AND b.subject_id = x.subject_id AND b.subject_type = x.subject_type
   AND b.target_type = p_target_type AND b.mode = 'exclusive'
   AND b.state IN ('active','suspect') AND b.valid_days @> p_day
  WHERE x.subject_id IS NOT NULL
  ORDER BY x.ix LIMIT 1;
  IF NOT FOUND OR b_star.state <> 'active' THEN RETURN NULL; END IF;                         -- rule 1
  IF EXISTS (SELECT 1 FROM public.binding_conflict bc
             WHERE bc.org_id = p_org AND bc.binding_id = b_star.id AND bc.day = p_day) THEN RETURN NULL; END IF;

  IF EXISTS (                                                                                -- rules 2 and 3
    SELECT 1
    FROM unnest(p_chain, p_chain_type) WITH ORDINALITY AS x(subject_id, subject_type, ix)
    JOIN public.principal_binding b
      ON b.org_id = p_org AND b.subject_id = x.subject_id AND b.subject_type = x.subject_type
     AND b.target_type = p_target_type AND b.state IN ('active','suspect') AND b.valid_days @> p_day
    WHERE b.target_id <> b_star.target_id
      AND (b.mode = 'exclusive' OR x.ix < b_star.ix)) THEN RETURN NULL; END IF;

  -- rule 4 (v3.2.1): a scope binding is usable only if this allocation run found every principal
  -- used in the scope that day covered. Applies with or without a principal on the cell.
  -- No row, 'uncovered' or 'unknown' → fail closed.
  IF b_star.subject_type = 'scope' AND NOT EXISTS (
       SELECT 1 FROM public.scope_day_coverage s
       WHERE s.org_id = p_org AND s.alloc_run_id = p_alloc_run AND s.binding_id = b_star.id
         AND s.day = p_day AND s.status = 'covered') THEN
    RETURN NULL;
  END IF;
  RETURN b_star.target_id;
END $$;
```

### 1.3 Behaviour (all cases run against local Postgres, see Tests)

Setup:
- Workspace W is exclusive to **application A**, with coverage {K1, K2}.
- Key K1 is also exclusive to **agent X**.
- Usage: 11-10 {K1, K2}; 11-20 {K1, K9}; 11-21 {K1, a provider row with no key}.

| Case | Target type | Coverage row | Result |
|---|---|---|---|
| 11-10, cell K1 | application | covered | **A** |
| 11-10, scope-total cell (no key) | application | covered (the row is computed from the same facts; see the invariant) | **A** |
| 11-20, cell K1 (K1 itself is covered) | application | **uncovered** (K9) | **NULL**: the whole scope is ineligible that day (conservative policy, unchanged from v3.2) |
| 11-20, scope-total cell | application | uncovered | **NULL**: the v3.2 bypass is closed |
| 11-21, cell K1 | application | **unknown** (row without a key) | **NULL**: fail closed |
| 11-25, no usage | application | none | NULL (no cells exist anyway) |
| 11-20, cell K1 | agent | n/a (key-level binding) | **X**: the target types are independent, and K1 has its own exclusive agent binding |
| 11-10, cell K2 | agent | n/a | NULL: no agent binding |

**Policy note:**
- A key with its own exclusive binding keeps direct attribution even on a day when its scope is uncovered. Its binding is independent evidence.
- Only cells that rely on the **scope** binding lose direct attribution.

---

## 2. Reversible deduplication

### 2.1 Append-only history and effective state (replaces `dedupe_suppression` and its `NOT IN`)

```sql
-- ClickHouse
CREATE TABLE dedupe_action (
  org_id        String,
  cell_day      Date,
  event_id      String,
  action        Enum8('suppress' = 1, 'unmerge' = 2),
  kept_event_id Nullable(String),
  rule          LowCardinality(String),      -- rank2_response_id | rank3_source_id | rank4_fingerprint | manual
  confidence    LowCardinality(String),
  action_seq    UInt64,                      -- monotonic per org (from Postgres sequence); breaks same-timestamp ties
  created_at    DateTime64(3)
) ENGINE = MergeTree ORDER BY (org_id, cell_day, event_id, action_seq);

-- Effective suppression set as of a watermark (used inside the C3 run-cost query)
AND s.event_id NOT IN (
  SELECT event_id
  FROM dedupe_action
  WHERE org_id = {org} AND cell_day BETWEEN {d0} AND {d1} AND created_at <= {dwm}
  GROUP BY event_id
  HAVING argMax(action, (created_at, action_seq)) = 'suppress'
)
```

- Every merge, unmerge and re-merge is a new row. The latest action at or before the watermark decides.
- **Consistency with factors:** a dedupe change alters runtime weights W, so it marks the affected cells for the next allocation epoch. Epoch *e* stores the `dedupe_watermark` it used for W. Snapshots use the same watermark, so the run costs and `cell_factor` of an epoch always describe the same event set.

### 2.2 Test scenario (required)

| Step | Effect | Snapshot at epoch 41 (dwm₄₁) | Snapshot at epoch 57 (dwm₅₇) |
|---|---|---|---|
| t = 100: suppress E2 (rank 4) | | E2 **suppressed** | — |
| t = 300: unmerge E2 (`created_at` > dwm₄₁, ≤ dwm₅₇) | Cells of E2 are re-allocated in epoch 57 | E2 still **suppressed** (unchanged) | E2 **restored** |
| Re-run the epoch-41 snapshot after epoch 57 | — | Identical to the original | — |

### 2.3 Overlap: both directions

For sources A and B over the trailing 7 days, with M = rank-1/2 matches:

```
r_A = M / |A|        r_B = M / |B|
full overlap      : r_A ≥ 0.99 and r_B ≥ 0.99     (each source sees the other's traffic)
containment (A⊂B) : r_A ≥ 0.99 and r_B < 0.99     (every A event has a twin in B; B has extra traffic)
partial           : otherwise
```

| Relation | Rank-4 matching allowed | Why it's count-correct |
|---|---|---|
| Full overlap | Ordered one-to-one within a bucket | Both sides contain the same events |
| Containment A ⊂ B | Ordered one-to-one, **suppressing only events of A** (the contained source), **unless A carries richer attribution**, in which case the kept event takes A's identifiers | Each A event has a twin in B. B's extra events are never suppressed by A. |
| Partial | Mutual-unique candidates only; otherwise ambiguous (kept) | — |

v3.2's "overlap ratio ≥ 0.99 against the smaller source" is **containment**, not full overlap. The algorithm now distinguishes the two.

**Keep-richer rule** (all modes): of a merged pair, keep the event with more non-null attribution fields (`agent_id`, `run_id`, `workflow_key`, `experiment arm`). Equal → keep the gateway, then the SDK, then OTel, then the log drain (v3 precedence). Discriminators include an attribution field only when **both** events carry it.

### 2.4 Ambiguous duplicates: effect on attribution (corrects v3.2's "only shifts shares")

- **What stays correct:** **cell totals** stay exact, because conservation holds.
- **What can be wrong:**
  - agent, run and workflow costs, and cost-per-outcome
  - when the kept events in an ambiguous group carry different or missing `agent_id` / `run_id` / `workflow_key`, the duplicated weight can land on the wrong target
- **How it's tracked:** for each ambiguous group *g* with *m* events from one source and *n* from the other, the possible duplicate count is `min(m, n)`. Each event in the group has the same priced weight `w_g` (equal discriminators).

```
dup_weight_t(c)      = Σ_g  (possible-duplicate events of g attributed to target t) · w_g
dup_uncertainty_t(c) = f(c) · dup_weight_t(c)          upper bound on t's overstatement in cell c
```

- **Stored:** `allocation.dup_uncertainty` per (cell, target), and `run_dup_uncertainty` per run (ClickHouse, query-time, epoch-pinned like run cost).
- **Effects:**
  - **Confidence:** if `dup_uncertainty_t > max(1% · A_t, $1)` for the period, the target's allocated cost is **provisional** (**[DECISION]** thresholds).
  - **Runs and workflows** containing an ambiguous event are flagged *possible duplicate*.
  - **ROI:** a provisional allocated cost puts the denominator in **K3**, so ROI shows as *Provisional ROI* (v3.1 §4.6), never *Verified*.
- **Example:**
  - Cell A (f = 0.90): an ambiguous group puts $2.40 of possible-duplicate weight on the Support agent.
  - dup_uncertainty = 0.9 × 2.40 = **$2.16**, which is 1.86% of its $116.10.
  - Support's cell-A cost shows *$116.10 (provisional, up to $2.16 possible duplicates)*. The cell total of $243.00 is unaffected.

---

## 3. Privacy classification

### 3.1 Classification table (replaces the "no identifiers" statements in v3.2 C5)

| Data | Classification | Retention | Legal basis (**[DECISION: legal review]**) |
|---|---|---|---|
| Email, name, provider user ID | Personal data (direct identifiers) | Until erasure, offboarding or the retention limit | Processing on the customer's (controller's) instructions under the DPA |
| `person_id`, principal IDs, HMAC key fingerprints | **Pseudonymised personal data** | Same as above | Same |
| `erased_person` bucket (org × dimensions, no per-person key) | **Anonymised aggregate** | With the financial records | — |
| Tombstone `subject_hmacs` (keyed with `k_tomb[org]` in KMS) | **Pseudonymised personal data** (Peek can test a known identifier against them) | While the erasure or suppression instruction stands. Removed at tenant offboarding, and **destroying `k_tomb` then makes any residual copies unlinkable.** | Needed to honour the erasure across restores and re-ingestion. To be confirmed by legal review. |

**v3.2 statements withdrawn:**
- "The ledger holds no identifiers."
- "Snapshots store only `person_id` references" (as a privacy guarantee).

### 3.2 Tombstone: minimised

The tombstone **drops `person_id` and `principal_ids`**. Replay doesn't need them:
- The restored database still contains the person's identifiers (email, provider user ID).
- Replay computes `HMAC(k_tomb, identifier)` for every person and user-principal identifier in the restored tables, finds the matches, and erases or re-keys them **using the restored database's own IDs**.

```
{ tombstone_id, org_id, subject_hmacs: [ HMAC(k_tomb, "email:" || e), HMAC(k_tomb, "anthropic_user:" || id), … ],
  requested_at, completed_at, scope: "person", controller_ref }
```

**Requirement:** every person and every user-kind principal has at least one HMAC-able identifier (email or provider user ID). Ingestion enforces this, and rejects or quarantines user principals with no identifier.

**Storage:** write-once, in-region, **outside the database backup domain** (as in v3.2), with a retention lock ≥ backup retention + 10 days (35 + 10 = 45 days). After the lock period entries stay but can be deleted: on offboarding, or when the customer withdraws the instruction.

### 3.3 Snapshot strategy: aggregate, no per-person references in immutable data

`report_snapshot` is split:

| Part | Content | Mutability | Hash |
|---|---|---|---|
| **Financial core** (immutable) | Totals by non-person dimensions (provider, model, product, workspace, key, application, agent, team) **plus one aggregate `persons_total` line** per dimension combination | Never changes | Hash-chained (v3) |
| **Person detail** (`report_snapshot_person_line`) | Person-level lines keyed by `person_id` | Changes **only** through erasure: the person's lines are merged into an `erased_person` line in the same table, and a `snapshot_erasure` event records it | Its own hash, re-computed on erasure; the core hash is unaffected |

**Invariants:**
- Σ person-detail lines (including `erased_person`) = the core's `persons_total`, before and after any erasure.
- An erased person can't be reconstructed from any snapshot, because the core never had per-person data.
- **Re-running a historical snapshot after an erasure** reproduces the financial core exactly. Person detail reproduces with the erased person aggregated. This is intended and recorded.

---

## 4. Phase 1 attribution reporting

### 4.1 Rule: one allocation set per dimension, never summed across dimensions

- Allocation is computed **per target type** (application, person, and agent from Phase 2). Each set conserves the cell cost on its own, with its **own** Unattributed row.
- Conservation is enforced per `(alloc_run_id, cell_key, target_type)`. This **replaces** the v3.1 trigger key `(alloc_run_id, cell_key)`.

```sql
-- deferred conservation check, per dimension
SELECT cell_key, target_type
FROM public.allocation
WHERE org_id = $1 AND alloc_run_id = $2
GROUP BY cell_key, target_type
HAVING sum(assigned_cost) <> (SELECT c.cost_usage FROM public.cell c WHERE c.org_id = $1 AND c.cell_key = allocation.cell_key);
-- must return no rows
```

- A cell can be attributed in several dimensions at once (for example, an application *and* a person). Financial totals are therefore shown **one dimension at a time**. A dimension's view always adds up to total spend.

**Coverage metrics:**

```
coverage_dim     = Σ cost attributed to a target of that dimension / reported spend
coverage_overall = Σ_cells C_u · [cell attributed in ≥ 1 dimension] / reported spend     (union by cell, not a sum)
explained spend  = coverage_overall × reported spend
```

### 4.2 Corrected sample (Claude Console, November 2026)

**Assumption:** the $6,500 on bound keys are service keys with no person actor, and the $1,600 of Claude Code usage is per person on keys not yet bound to an application. So no cell is attributed in both dimensions.

| Metric | Now | After binding keys `…A1` and `…C7` ($1,900) to applications |
|---|---|---|
| Application coverage | $6,500 / $10,000 = **65%** | $8,400 = **84%** |
| Person coverage | $1,600 = **16%** | 16% |
| **Overall coverage (explained spend)** | $8,100 = **81%** | $10,000 = **100%** |
| Unexplained spend | **$1,900 (19%)** | $0 |

**Report headline (new):** *"Peek can explain $8,100 (81%) of your $10,000 November AI spend. $1,900 (19%) is on 2 shared keys with no owner."*

**Corrected next step:**
> "Bind keys `…A1` and `…C7` ($1,900): explained spend 81% → 100%, application coverage 65% → 84%. The remaining $1,600 is Claude Code usage attributed to people. It shows by person and by team, and becomes application-attributed only if those keys are bound to an application."

If the same cells were attributed in both dimensions, application and person coverage could add up to more than 100%. That's why the UI never adds them, and the headline uses the union.

---

## 5. ROI period alignment

**One definition, used in every example:**

```
ROI = (Verified value − Operating cost) / Operating cost
```

Value and cost cover the **same period** and the **same scope** (the system under test). Payback = one-off investment ÷ monthly net value.

| Example | Period | Value (V) | Cost (C) | Scope of C | ROI |
|---|---|---|---|---|---|
| Support (v3.1 §4.7) | 1 month | $14,700 | $3,600 / month | Support agent: AI + infra + QA review | (14,700 − 3,600) / 3,600 = **3.08×** |
| Coding (v3 §9.5, after HRIS link) | 1 month | $24,000 | $6,000 / month | Claude Code for the 40 adopting engineers | **3.0×** |
| Sales (v3.2 C6) | **1 month, the average month of the 6-month measurement window** | ₹54 lakh / month (9 incremental deals × ₹10 lakh × 60%) | **₹8 lakh / month** (the same months' average operating cost, K2) | Treatment arm only: research agent + SDR agent + enrichment + human review, processing the 8,000 AI-arm leads a month | (54 − 8) / 8 = **5.75×** |

- **Sales cross-check:** over the full 6 months, V = ₹324 lakh and C = ₹48 lakh, so ROI = (324 − 48) / 48 = **5.75×**, the same as the monthly figure.
- **What would be invalid:** dividing a monthly value by a 6-month cost, or the reverse. The value engine rejects a `value_claim` whose cost period ≠ value period (a test).

---

## Tests (new)

| # | Test | Type |
|---|---|---|
| T1 | The eight cases in §1.3 (application/agent, covered/uncovered/unknown, scope-total cell, no coverage row). **Already run** against the local Supabase Postgres in a rolled-back transaction: all return the expected values. | pgTAP (to add) |
| T2 | `p_target_type` outside {application, agent} raises 22023. Bindings of another target type never affect the result. | pgTAP |
| T3 | The allocation run calls `prepare_scope_day_coverage` before eligibility. Deleting B2b's nightly output changes no allocation. | Integration |
| T4 | Effective dedupe state: the §2.2 scenario at both watermarks; re-merge after unmerge; same-timestamp tie broken by `action_seq` | ClickHouse integration |
| T5 | Containment vs full overlap: in A ⊂ B with B's extra events, B's extras are never suppressed. Partial overlap → no ordered matching. | Unit |
| T6 | `dup_uncertainty` computed per target and run; > threshold → provisional; provisional cost → ROI label not *Verified* | Unit + integration |
| T7 | Erasure: the financial core hash is unchanged; person-detail Σ = `persons_total`; no `person_id` of the erased person remains anywhere; **restore drill** using HMAC-only tombstones finds and erases the person in a restored database | Integration + quarterly drill |
| T8 | Ingestion rejects or quarantines a user principal with no HMAC-able identifier | Unit |
| T9 | Conservation per `(run, cell, target_type)`. A UI/API endpoint that sums across target types fails a contract test. | pgTAP + API contract |
| T10 | Phase 1 report: coverage per dimension + overall (union) on a fixture where cells are attributed in both dimensions; overall ≤ 100% | Integration |
| T11 | A `value_claim` with mismatched value and cost periods is rejected | Unit |
| T12 | `validate_examples.py` (now 28 checks, all passing) runs in CI | CI |

## Implementation dependencies (changes only)

| Item | Before | Phase |
|---|---|---|
| `scope_ancestor`, `principal_day_usage`, `scope_day_coverage`, `prepare_scope_day_coverage`, `direct_target_for_cell` | The first application binding is used in allocation | 1 |
| Per-target-type conservation key | The first allocation run | 1 |
| Split snapshot (core + person detail) | The first report snapshot containing person data | 1 |
| HMAC-only tombstone + identifier requirement on user principals | The first enterprise tenant | 1 |
| `dedupe_action` + effective-state query + two-way overlap ratios + `dup_uncertainty` | A second runtime source for the same traffic | 2 |
| Period check in the value engine | The first ROI report | 3 |

## PoC items (new)

| Item | Why |
|---|---|
| How often Anthropic usage within a workspace has **no `api_key_id`** (for example Console Workbench or Claude Code via OAuth) (🧪) | Each such row makes the scope `unknown` and stops scope-level direct attribution. If common, customers should bind keys rather than workspaces. That changes onboarding guidance, not architecture. |
| Whether every Anthropic user principal carries an email or a stable user ID (✅ the Enterprise users endpoint returns email; 🧪 Console actors) | T8 / tombstone replay |

## Remaining decisions

**New:**
1. Thresholds for the duplicate-uncertainty provisional label: **max(1%, $1)** per target per period.
2. Split snapshot design (immutable financial core + person detail changeable only by erasure).
3. Tombstone retention: lock = backup retention + 10 days, then held while the instruction stands. **Legal basis needs a legal review.**
4. Confirm fail-closed for scopes with rows that have no principal (recommended), with onboarding guidance to bind keys rather than workspaces where it applies.

**Carried, unchanged:** v3.2 (7, including three legal items), v3.1 §9 (12), v3 §14 (6).
