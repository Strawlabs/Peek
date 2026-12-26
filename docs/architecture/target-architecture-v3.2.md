# Peek target architecture v3.2: final correctness pass

**Status:** amendment to `target-architecture-v3.1.md`, for final technical sign-off, 2026-12-06.

> **Amended by `target-architecture-v3.2.1.md`:** C1 eligibility (generalised to applications; scope/day coverage), C4 suppression (effective state, two-way overlap, duplicate uncertainty), C5 privacy classification and snapshots, P1 coverage figures, and ROI period alignment. Where they disagree, v3.2.1 wins.
- **Precedence:** v3.2 > v3.1 > v3.
- **Scope:** targeted corrections only. No new architecture components; phase order unchanged.
- **Kept from v3.1:** every decision not listed in the change log stays as written.

Labels as before: ✅ verified · 📘 published, not re-checked · 🧪 needs a PoC · 🔶 assumption. **[DECISION]** marks a business or legal choice that this document doesn't make for you.

## Change log

| # | v3.1 issue | v3.2 correction | Replaces |
|---|---|---|---|
| C1 | §1.1 rule 4 let **unbound** keys in a scope get scope-level direct attribution, while B2 flagged the same keys as conflicts | A key is covered by a scope binding only if it was **listed at attestation** (`principal_binding_coverage`). **Any key used in the scope that isn't covered → that scope gets no direct attribution, and its binding is marked suspect.** An exact eligibility function decides it at allocation time. | v3.1 §1.1, §1.3 B2 |
| C2 | The 180/365-day limits were documented but not enforced. The shared-vs-exclusive check was a trigger (not concurrency-safe). | Hard CHECKs (≤ 365 days, bounded ranges), an org-setting trigger (default 180), and **two declarative exclusion constraints** (concurrency-safe) instead of the trigger. State machine enforced. | v3.1 §1.2 |
| C3 | The ClickHouse `cell_factor` lookup was keyed by cell only, so it couldn't reproduce history | **Allocation epochs.** Factor rows are insert-only, keyed `(cell, epoch_from)`, and hold **per-category multipliers** `g_k = f·p_k`. Snapshots pin an epoch and a **telemetry watermark**. Spans are never rewritten. | v3.1 §5.1 |
| C4 | Fingerprint matching across sources could merge different requests | Merging only between sources **proven to overlap**, using learned time tolerances, matching events one-to-one, and never when IDs conflict. Ambiguous candidates are kept, not merged. Reversible suppression records. | v3.1 §5.2 rank 4 |
| C5 | A person-erasure (DSAR) replay needed the person's identity. Pseudonymous IDs were wrongly called "anonymous". | Definitions; **tombstones in a write-once store outside the database backups**; a per-tenant keyed HMAC for matching; erased persons' facts re-keyed to an org-level bucket (totals preserved); snapshots hold no identifiers. | v3.1 §6.2 |
| C6 | Sales example: "0.11 pp × 8,000 ≈ 9" doesn't multiply out (0.11% × 8,000 = 8.8). Sample-size totals were off by one. Deal-size assumption unstated. | Exact CI, and deals rounded down to whole deals. Sample size corrected (42,728 / 53,410). Revenue verification metric defined. **All examples re-validated by script.** | v3 §9.6, v3.1 §4.2 |
| P1 | Phase 1 customer journey implicit | Explicit journey and report spec using only Phase 1 components | v3 §3 (refines; same sequence) |

---

## C1. Scope-to-agent attribution: exact rule

### Definitions

- **Chain of a cell** `c`: `[π, s_n, …, s_1]`. Here `π` is the cell's principal (for example an Anthropic `api_key_id`; null if the provider doesn't report one), `s_n` is the innermost scope (workspace), and `s_1` is the outermost.
- **Live binding:** `state IN ('active','suspect')`, and `valid_days @> day(c)`, with `target_type = 'agent'`.
- **b\*** = the **most specific** live *exclusive* binding on the chain.

### `direct_1to1(c) = A` if and only if all of these hold

1. b\* exists, `b*.state = 'active'`, and no `binding_conflict` row exists for b\* on day(c).
2. No live **exclusive** binding anywhere on the chain points to a target ≠ A.
3. No live binding of **any** mode that is **more specific** than b\* points to a target ≠ A.
4. If b\* is on a scope and `π` is not null: `π ∈ coverage(b*)`, **or** `π` has its own active exclusive binding to A.
5. Shared bindings **less specific** than b\* are allowed. For example, a workspace shared by agents A and B, with key K bound exclusively to A, gives K's cells to A. This is the recommended M0 pattern.

**Otherwise:** `priced_weight` if runtime weights exist, else Unattributed at agent level (v3.1 §1.1 fallback unchanged).

### Eligibility function (evaluated at allocation time, so correctness doesn't depend on when the nightly checks run)

```sql
CREATE OR REPLACE FUNCTION public.direct_agent_for_cell(
  p_org text, p_day date, p_chain uuid[], p_chain_type text[]  -- [principal, innermost scope, …, outermost]; types 'principal'|'scope'
) RETURNS uuid LANGUAGE plpgsql STABLE AS $$
DECLARE
  b_star  record;
  star_ix int;
BEGIN
  -- most specific live exclusive binding on the chain
  SELECT b.*, x.ix INTO b_star
  FROM unnest(p_chain, p_chain_type) WITH ORDINALITY AS x(subject_id, subject_type, ix)
  JOIN public.principal_binding b
    ON b.org_id = p_org AND b.subject_id = x.subject_id AND b.subject_type = x.subject_type
   AND b.target_type = 'agent' AND b.mode = 'exclusive'
   AND b.state IN ('active','suspect') AND b.valid_days @> p_day
  ORDER BY x.ix LIMIT 1;
  IF NOT FOUND OR b_star.state <> 'active' THEN RETURN NULL; END IF;                       -- rule 1
  star_ix := b_star.ix;
  IF EXISTS (SELECT 1 FROM public.binding_conflict bc
             WHERE bc.org_id = p_org AND bc.binding_id = b_star.id AND bc.day = p_day) THEN RETURN NULL; END IF;

  IF EXISTS (                                                                              -- rules 2 and 3
    SELECT 1
    FROM unnest(p_chain, p_chain_type) WITH ORDINALITY AS x(subject_id, subject_type, ix)
    JOIN public.principal_binding b
      ON b.org_id = p_org AND b.subject_id = x.subject_id AND b.subject_type = x.subject_type
     AND b.target_type = 'agent' AND b.state IN ('active','suspect') AND b.valid_days @> p_day
    WHERE b.target_id <> b_star.target_id
      AND (b.mode = 'exclusive' OR x.ix < star_ix)) THEN RETURN NULL; END IF;

  IF b_star.subject_type = 'scope' AND p_chain[1] IS NOT NULL AND p_chain_type[1] = 'principal' THEN   -- rule 4
    IF NOT EXISTS (SELECT 1 FROM public.principal_binding_coverage cv
                   WHERE cv.org_id = p_org AND cv.binding_id = b_star.id AND cv.principal_id = p_chain[1])
       AND NOT EXISTS (SELECT 1 FROM public.principal_binding b
                       WHERE b.org_id = p_org AND b.subject_type = 'principal' AND b.subject_id = p_chain[1]
                         AND b.target_type = 'agent' AND b.target_id = b_star.target_id
                         AND b.mode = 'exclusive' AND b.state = 'active' AND b.valid_days @> p_day)
    THEN RETURN NULL; END IF;
  END IF;
  RETURN b_star.target_id;
END $$;
```

### Coverage, and B2 redefined (replaces v3.1 B2)

```sql
CREATE TABLE public.principal_binding_coverage (           -- written once by binding_attest(); never updated
  org_id       text NOT NULL,
  binding_id   uuid NOT NULL,
  principal_id uuid NOT NULL,
  PRIMARY KEY (org_id, binding_id, principal_id),
  FOREIGN KEY (org_id, binding_id)   REFERENCES public.principal_binding (org_id, id) ON DELETE CASCADE,
  FOREIGN KEY (org_id, principal_id) REFERENCES public.principal (org_id, id)
);
```

`binding_attest()` for a scope binding lists the scope's current principals from the provider (Anthropic Admin API, ✅ api_keys filtered by workspace) and shows them to the admin. **The admin confirms the list.** Only the confirmed principals are written to coverage.

| Check | Condition | Effect |
|---|---|---|
| **B2a Chain conflict** | Two live exclusive bindings on one chain point to different agents | Both `suspect` from that day |
| **B2b Uncovered principal** | Platform usage > 0 that day for a principal inside a scope that has an active exclusive binding, where the principal is neither in coverage nor exclusively bound to the same agent | The scope binding becomes `suspect` from that day (**conservative: affects all the scope's cells**). Fixed by re-attesting the scope with the new key listed (a new binding row). |
| **B2c Specific override** | A binding of any mode, more specific than an exclusive scope binding, points to a different agent | The scope binding becomes `suspect` |

**Contradiction resolved:** "unbound" principals are never accepted under a scope binding. A principal is either listed in coverage, or bound to the same agent in its own right.

**Example:**
- Workspace `prod-support` is exclusive to the Support agent, with coverage {K1, K2}.
- On 2026-11-20 a new key K9 appears in the workspace and has $4 of usage.
- B2b marks the scope binding suspect from 2026-11-20. From that day, cells for K1, K2 and K9 fall back to `priced_weight` (or Unattributed).
- The admin re-attests with {K1, K2, K9}. That creates a new binding from 2026-11-21. The old one is revoked with its end date at 2026-11-21.
- Re-allocation for 11-20 stays conservative unless the admin backdates the new binding (C2 allows backdating up to `binding_backdate_days`).

---

## C2. Binding constraints (replaces v3.1 §1.2 DDL)

```sql
CREATE EXTENSION IF NOT EXISTS btree_gist;

ALTER TABLE public.organizations
  ADD COLUMN binding_max_days      integer NOT NULL DEFAULT 180 CHECK (binding_max_days BETWEEN 1 AND 365),
  ADD COLUMN binding_backdate_days integer NOT NULL DEFAULT 31  CHECK (binding_backdate_days BETWEEN 0 AND 90);  -- [DECISION] default 31

CREATE TABLE public.principal_binding (
  org_id         text        NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
  id             uuid        NOT NULL DEFAULT gen_random_uuid(),
  subject_type   text        NOT NULL CHECK (subject_type IN ('principal','scope','ingest_token','otel_selector')),
  subject_id     uuid        NOT NULL,
  target_type    text        NOT NULL CHECK (target_type IN ('agent','application','person')),
  target_id      uuid        NOT NULL,
  mode           text        NOT NULL CHECK (mode IN ('exclusive','shared')),
  state          text        NOT NULL CHECK (state IN ('proposed','active','suspect','expired','revoked')),
  valid_days     daterange   NOT NULL,          -- canonical [) form; UTC days
  attested_by    uuid,
  attested_on    date,                          -- UTC date of attestation, set by binding_attest()
  evidence       jsonb       NOT NULL DEFAULT '{}',
  suspect_since  date,
  suspect_reason text,
  ended_reason   text,
  created_at     timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (org_id, id),

  -- range validity (all modes)
  CONSTRAINT binding_range_valid  CHECK (NOT isempty(valid_days) AND NOT lower_inf(valid_days)),
  -- live or attested bindings must be attested
  CONSTRAINT binding_attested     CHECK (state = 'proposed' OR (attested_by IS NOT NULL AND attested_on IS NOT NULL)),
  -- exclusive: bounded, at most 365 days forward from attestation, at most 90 days backdated (hard limits)
  CONSTRAINT binding_excl_bounded CHECK (mode <> 'exclusive' OR (
        NOT upper_inf(valid_days)
    AND (attested_on IS NULL OR upper(valid_days) <= attested_on + 365)
    AND (attested_on IS NULL OR lower(valid_days) >= attested_on - 90))),
  CONSTRAINT binding_suspect_has_date CHECK ((state = 'suspect') = (suspect_since IS NOT NULL)),

  -- concurrency-safe overlap prevention (exclusion constraints are enforced under concurrent inserts)
  -- (a) exclusive vs shared on the same subject and target type
  CONSTRAINT binding_no_mixed_overlap EXCLUDE USING gist (
    org_id WITH =, subject_type WITH =, subject_id WITH =, target_type WITH =, valid_days WITH &&, mode WITH <>)
    WHERE (state IN ('active','suspect')),
  -- (b) exclusive vs exclusive
  CONSTRAINT binding_no_exclusive_overlap EXCLUDE USING gist (
    org_id WITH =, subject_type WITH =, subject_id WITH =, target_type WITH =, valid_days WITH &&)
    WHERE (mode = 'exclusive' AND state IN ('active','suspect'))
);

-- Org-specific limits and the state machine (row-local, so a trigger is safe here)
CREATE OR REPLACE FUNCTION public.principal_binding_guard() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE o record; range_changed boolean;
BEGIN
  SELECT binding_max_days, binding_backdate_days INTO o FROM public.organizations WHERE id = NEW.org_id;
  IF TG_OP = 'INSERT' THEN
    range_changed := true;
  ELSE
    range_changed := OLD.valid_days IS DISTINCT FROM NEW.valid_days OR OLD.attested_on IS DISTINCT FROM NEW.attested_on
                     OR OLD.state IS DISTINCT FROM NEW.state;   -- proposed → active is checked too
  END IF;
  IF NEW.mode = 'exclusive' AND NEW.state IN ('active','suspect') AND range_changed THEN
    IF upper(NEW.valid_days) > NEW.attested_on + o.binding_max_days THEN
      RAISE EXCEPTION 'exclusive binding exceeds org maximum of % days', o.binding_max_days USING ERRCODE = '23514';
    END IF;
    IF lower(NEW.valid_days) < NEW.attested_on - o.binding_backdate_days THEN
      RAISE EXCEPTION 'exclusive binding backdated beyond % days', o.binding_backdate_days USING ERRCODE = '23514';
    END IF;
  END IF;
  IF TG_OP = 'UPDATE' THEN
    IF (OLD.subject_type, OLD.subject_id, OLD.target_type, OLD.target_id, OLD.mode)
       IS DISTINCT FROM (NEW.subject_type, NEW.subject_id, NEW.target_type, NEW.target_id, NEW.mode) THEN
      RAISE EXCEPTION 'binding identity is immutable; create a new binding' USING ERRCODE = '42501';
    END IF;
    IF OLD.state IN ('expired','revoked') THEN
      RAISE EXCEPTION 'binding is terminal' USING ERRCODE = '42501';
    END IF;
    IF NEW.state = 'active' AND OLD.state = 'suspect' THEN
      RAISE EXCEPTION 'suspect bindings are re-attested as a new binding' USING ERRCODE = '42501';
    END IF;
    IF NEW.valid_days IS DISTINCT FROM OLD.valid_days
       AND NOT (lower(NEW.valid_days) = lower(OLD.valid_days) AND upper(NEW.valid_days) <= upper(OLD.valid_days)) THEN
      RAISE EXCEPTION 'a binding range may only be shortened' USING ERRCODE = '42501';
    END IF;
  END IF;
  RETURN NEW;
END $$;
CREATE TRIGGER principal_binding_guard BEFORE INSERT OR UPDATE ON public.principal_binding
  FOR EACH ROW EXECUTE FUNCTION public.principal_binding_guard();
```

**Rules:**

- **Defaults:** `binding_attest(p_valid_from, p_valid_to)` defaults `p_valid_from = attested_on` and `p_valid_to = attested_on + org.binding_max_days`. Writes go only through RPCs. RLS: members read, nobody writes directly. Audit events as before.
- **Lowering the org maximum later** doesn't change existing bindings (they keep their attested range) **[DECISION: grandfather, or clip on the next nightly run]**.
- **Hierarchy conflicts** span different subjects, so a constraint can't enforce them. They're enforced at **read time** by `direct_agent_for_cell` (C1), and are additionally surfaced by B2a–c.
- **Concurrency:** both overlap rules are exclusion constraints, so two concurrent attestations of overlapping exclusive (or exclusive + shared) bindings can't both commit. The v3.1 trigger is removed.
- **Allocation runs** use `REPEATABLE READ`, and record the `binding_id` behind each `direct_1to1` row.

---

## C3. Allocation versioning in ClickHouse

### Model

- **`alloc_epoch`** (Postgres; one sequence per org): each committed allocation run gets the next epoch. It stores `telemetry_watermark` (the max span `ingested_at` it used) and `dedupe_watermark`.
- **`cell_factor`** (Postgres is authoritative; replicated insert-only to a ClickHouse table): one row per `(org_id, cell_key, epoch_from)`, written **only when a cell's factors change**. It holds **per-category multipliers**:

```
g_k(c, e) = f(c, e) · p_k(c, e)          for fine categories k
g_G(c, e) = f(c, e) · p̄_G(c, e)          for coarse groups G (v3.1 §3.3)
g_unit(c, e) = f(c, e) · p_unit           for non-token cost types (server tools)
```

- **Open cells** (provider cost not yet reported) get a `status = 'provisional'` row with `f = 1` (list prices) when first seen. Closing the cell writes a new row at a later epoch.
- **Run cost = Σ_k q_k · g_k.** Spans store only quantities by category, `cell_key` and `ingested_at`, so a revision (new cost, new price book, new weights) never touches spans. Because the multipliers carry the price, price-book corrections are also reproducible.

### Lookup (replaces the v3.1 `dictGet('cell_factor', f, cell_key)`)

```sql
-- ClickHouse. Parameters: {org:String}, {d0:Date}, {d1:Date}, {epoch:UInt64}, {wm:DateTime64(3)}, {dwm:DateTime64(3)}
-- For a snapshot, epoch/wm/dwm come from report_snapshot; for "current", from the latest alloc_epoch.
WITH f AS (
  SELECT cell_key,
         argMax(g_input_uncached, epoch_from) AS g_iu,
         argMax(g_cache_read,      epoch_from) AS g_cr,
         argMax(g_cache_write_5m,  epoch_from) AS g_cw5,
         argMax(g_cache_write_1h,  epoch_from) AS g_cw1,
         argMax(g_output,          epoch_from) AS g_out,
         argMax(g_input_total,     epoch_from) AS g_it,     -- coarse spans only
         argMax(g_unit,            epoch_from) AS g_u,
         argMax(status,            epoch_from) AS fstatus
  FROM cell_factor
  WHERE org_id = {org} AND cell_day BETWEEN {d0} AND {d1} AND epoch_from <= {epoch}
  GROUP BY cell_key
)
SELECT s.run_id,
       sum( (s.q_input_uncached * f.g_iu + s.q_cache_read * f.g_cr + s.q_cache_write_5m * f.g_cw5
           + s.q_cache_write_1h * f.g_cw1 + s.q_output * f.g_out + s.q_input_total * f.g_it) / 1e6
           + s.q_units * f.g_u ) AS allocated_cost,           -- Decimal(38,10) in the real schema
       max(f.fstatus = 'provisional')                         AS has_provisional
FROM span AS s
INNER JOIN f ON f.cell_key = s.cell_key
WHERE s.org_id = {org} AND s.cell_day BETWEEN {d0} AND {d1}
  AND s.ingested_at <= {wm}
  AND s.event_id NOT IN (SELECT event_id FROM dedupe_suppression
                         WHERE org_id = {org} AND cell_day BETWEEN {d0} AND {d1} AND created_at <= {dwm})
GROUP BY s.run_id;
```

- The factor subquery returns at most one row per cell for the date range: thousands of rows, not millions.
- An optional `complex_key_hashed` dictionary holding **only the current epoch** may serve dashboards. Snapshots always use the query above (🧪 performance at scale, see PoCs).
- **Late spans:** a span for a closed cell that arrives after epoch *e* isn't in *e*'s weights. The watermark filter excludes it from *e*'s reproduction, and the next allocation run includes it. Without the watermark, Σ run cost could exceed `A_a(c)`.
- **Invariant tested nightly:** for each `(cell, epoch)`, Σ over agent `a`'s spans (watermark-filtered) of `Σ_k q_k·g_k` = unrounded `A_a(c,e)`.

### Worked example: a provider revision reproduced exactly

- **Run `run_7f3`** (Coding agent):
  - Sonnet attempt 1: 2k output tokens.
  - Sonnet attempt 2: 120k uncached input and 30k output.
  - Opus: 30k input and 6k output.
  - Web search: 2 uses.
- **Cell A** (Sonnet, key K1, 2026-11-10): reported $243.00 closed at **epoch 41**. Anthropic then revises it to **$237.60**, ingested at **epoch 57**.

| `cell_factor` row | f | g_input (per M) | g_output (per M) |
|---|---|---|---|
| A, epoch_from 12 (provisional) | 1.00 | 3.00 | 15.00 |
| A, epoch_from 41 | 243.00/270 = 0.90 | 2.70 | 13.50 |
| A, epoch_from 57 | 237.60/270 = 0.88 | 2.64 | 13.20 |
| B (Opus), epoch_from 41 | 1.00 | 5.00 | 25.00 |
| A′ (web search), epoch_from 41 | 1.00 | g_unit = $0.01 | — |

| Run cost | Sonnet: 0.12M in, 0.032M out | Opus | Search | **Total** |
|---|---|---|---|---|
| Epoch 40, before the cell closed (provisional) | 0.36 + 0.48 = 0.840 | 0.300 | 0.020 | **$1.1600 (provisional)** |
| Epoch 41: **November report v1** | 0.324 + 0.432 = 0.756 | 0.300 | 0.020 | **$1.0760** |
| Epoch 57: current / restated | 0.3168 + 0.4224 = 0.7392 | 0.300 | 0.020 | **$1.0592** |
| Re-running November report v1 after the revision (epoch 41 pinned) | | | | **$1.0760**, identical ✔ |

- Cell A's allocations at epoch 57: Support 0.88 × 129 = **113.52**, Coding 0.88 × 89.25 = **78.54**, Unattributed 0.88 × 51.75 = **45.54**. Σ = **237.60** ✔.
- At epoch 41 they were 116.10 / 80.33 / 46.57 (Σ 243.00). Both versions remain in Postgres `allocation`, keyed by `alloc_run_id`.
- No span was rewritten. Two `cell_factor` rows were added.

---

## C4. Deduplication correctness (replaces v3.1 §5.2 rank 4)

Ranks 1–3 are unchanged:
1. trace + span ID
2. provider response ID
3. source event ID, within one source

A **rank-2 conflict blocks every later rank**: if both events carry provider response IDs and the IDs differ, they're different requests.

**Rank 4 (fingerprint) may merge events E_A from source A and E_B from source B only if all of the following hold:**

1. **The sources are proven to overlap.**
   - `source_overlap(A, B)` is established when ≥ 50 rank-1/2 matches occurred between A and B in the trailing 7 days, or the customer declared it.
   - It records the **overlap ratio** (matched ÷ events in the smaller source) and the **time tolerance** Δ = p99 of |t_A − t_B| over those matches, capped at 2 s. A declared overlap with no matches uses 500 ms.
2. **The discriminators are exactly equal:**
   - org, principal fingerprint, provider, model, service tier, status, and every token category
   - plus `agent_id`, `run_id` and `workflow_key` **where both events carry them** (a conflict on any carried field means no merge)
3. **The events are within the time tolerance:** |t_A − t_B| ≤ Δ.
4. **Matching is one-to-one.** Within each fingerprint bucket (A events × B events inside a Δ window), pairs are matched in timestamp order, so each event merges at most once. Two real identical requests seen by both sources stay **two** events.
5. **Ambiguity rule.**
   - If the overlap ratio ≥ 0.99 (full overlap), ordered one-to-one matching is safe: all discriminators are equal, so pairing order changes no metric.
   - If overlap is partial, merge **only mutual-unique candidates**: exactly one candidate on each side within Δ.
   - Otherwise keep all events, assign a `possible_duplicate_group`, and count them in data quality.
   - **Over-counting is preferred to wrong merges.** Money stays conserved anyway: duplicated weight only shifts shares within a cell, and the over-coverage flag fires (v3.1 §3.1).
6. **Never within one source.** Identical requests from one source are always distinct.

**Storage:**
- Merges write `dedupe_suppression(org_id, cell_day, event_id, kept_event_id, rule, confidence, created_at)` (insert-only). The suppressed raw event is kept.
- An unmerge is a new row with `rule = 'unmerge'`.
- Queries apply the suppression set as of `dedupe_watermark` (C3), so snapshots also reproduce dedupe decisions.

**Example:**
- Sources: gateway G and OTel O, full overlap 99.6%, Δ = 400 ms.
- The Support agent sends two identical 1.2k-in / 300-out Haiku calls at 10:00:00.100 and 10:00:00.380.
- G reports them at .105 and .385. O reports them at .190 and .470.
- Bucket: 2 × 2, full overlap → ordered matching (.105↔.190, .385↔.470) → **2 events kept** (not 1, not 4).
- If the overlap were 0.60 (partial): each G event has two O candidates within 400 ms, which isn't mutual-unique. All four are kept in one `possible_duplicate_group`. Cell weight is inflated by the duplicates; if that exceeds the tolerance, the over-coverage flag shows it.

---

## C5. Privacy deletion and backup restoration (replaces v3.1 §6.2 person rows)

### Terms

| Term | Meaning in Peek | Still personal data? |
|---|---|---|
| **Identifier** | Email, name, provider user ID, IP | Yes |
| **Pseudonymised** | Replaced by a stable token (`person_id` UUID, an HMAC fingerprint), where re-identification is possible with additional information Peek or the customer holds, **or** where the stable token allows singling out | **Yes** (GDPR Art. 4(5), Recital 26 📘) |
| **Anonymised** | No identifier, no stable per-person token, and no re-linking possible by reasonable means. For Peek this means **aggregated into an org-level bucket** with no per-person key. | No |

v3.1's statement that facts with a pseudonymous principal ID become "anonymous" was **wrong**. They stay pseudonymous unless the per-person key is removed.

### Erasure procedure (person-level DSAR)

1. **Identify:** `person_id`, its principals, and the identifier set (normalised email, provider user IDs).
2. **Tombstone first.** Append to the **erasure ledger**, which is:
   - in the cell's region
   - **write-once object storage with retention lock** (📘 S3 Object Lock or equivalent)
   - **outside the database backup domain**, so a database restore can't roll it back

   ```
   { tombstone_id, org_id, person_id, principal_ids[],
     subject_hmacs: [ HMAC-SHA256(k_tomb[org], "email:"   || normalised_email),
                      HMAC-SHA256(k_tomb[org], "anthropic_user:" || user_id), … ],
     requested_at, scope: "person", controller_ref }
   ```

   - `k_tomb[org]` is a per-tenant key held in the cell's KMS (never in the database or backups).
   - The ledger holds **no identifiers**, only random UUIDs and keyed hashes. Without KMS access those hashes can't be reversed or tested against guesses.
   - **[DECISION + legal review]** whether a keyed-hash suppression entry is acceptable to retain for honouring the erasure. It is common practice for suppression lists, but it's a legal call.
3. **Erase live data (≤ 30 days):**
   - Delete `person`, its identity/principal **identifiers**, `consumption.actor_subject` and the `attrs` identifiers.
   - **Re-key** the person's fact rows (usage, activity, allocation) to the org's **`erased_person` bucket**: a per-org target with no per-person key. Money and quantity totals stay conserved.
   - ClickHouse: a lightweight delete / mutation on spans and rollups where `principal_fp` matches.
   - **Raw evidence objects** containing the identifiers are rewritten with those fields redacted. All prior object versions and replicas are permanently deleted. `raw_manifest` keeps the original SHA-256 plus the redacted SHA-256 and the tombstone ID, so the evidence chain records *that* a redaction happened. **[DECISION: redact evidence vs keep it under a legal-hold exception]**
4. **Snapshots:** report snapshots store **only** `person_id` references, never names or emails (a **new requirement**, enforced by a test). After erasure they render "Erased person". Totals and hashes are unchanged.
5. **Backups:** Postgres PITR and snapshots (35 days) still hold the person until they expire. On **any restore**, the runbook **must replay the erasure ledger before the restored database serves traffic**:
   - delete or re-key by `person_id` and `principal_ids`
   - then scan identifiers by computing `HMAC(k_tomb, identifier)` for every identifier in the restored person/identity tables and erasing matches (this catches rows recreated under new IDs)

   Restores are gated by an automated check: "ledger replayed through the latest tombstone".
6. **Re-ingestion:** the provider may still report the person (they're still a user at Anthropic). During normalisation, each incoming identifier is HMAC'd and checked against the org's tombstones, giving two options:
   - **(a) suppress:** map it to `erased_person`
   - **(b) re-ingest as a new person**

   **[DECISION + legal review: the controller (customer) instructs. Default (a) until the customer withdraws the request.]**
7. **Proof:** a deletion certificate (tombstone ID, timestamps, systems covered, backup expiry date).

**Tenant offboarding** is unchanged (v3.1): crypto-shred the tenant key, plus a tenant tombstone in the same write-once ledger, replayed on restore.

---

## C6. ROI example corrections

### Sales (v3 §9.6, v3.1 §4.2)

**Assumption made explicit:**
- Every won deal is exactly ₹10 lakh, and both arms have the same deal size, so the conversion CI maps exactly onto revenue.
- **In production**, the verification metric is **contribution per lead** (Welch / bootstrap CI). That captures deal-size differences between arms; conversion uplift is a supporting metric.
- Cohorts are counted only after **90 days of maturity** (deal lag).
- **Rounding:** incremental deals are rounded **down** to whole deals (conservative), the same as support tickets.

| Quantity | v3 / v3.1 stated | **v3.2 (validated)** |
|---|---|---|
| 6-month arms (AI / holdout) | 48,000 / 12,000 | 48,000 / 12,000 |
| Conversion AI / holdout | 1.50% / 1.20% | 1.50% / 1.20% |
| SE of the difference | — | 0.1138 pp |
| 90% CI of uplift | [0.11, 0.49] pp | **[0.1128, 0.4872] pp** |
| 1-month CI | [−0.16, +0.76] pp | [−0.159, +0.759] pp ✔ |
| Incremental deals / month at the lower bound | "0.11% × 8,000 ≈ 9" (0.11% × 8,000 is 8.8) | 0.1128% × 8,000 = **9.02 → 9 deals** |
| Revenue attributed, verified (V3) | ₹90 lakh | **₹90 lakh / month** (9 × ₹10 lakh) |
| Contribution (60%) = verified value | ₹54 lakh | **₹54 lakh** |
| Operating cost (both AI agents + enrichment + review: all in the experiment's treatment) | ₹8 lakh | ₹8 lakh (K2) |
| Net business value | ₹46 lakh | **₹46 lakh** |
| **Verified ROI** | 5.75× | **5.75×** (5.77× without rounding down to whole deals) |
| Point estimate (E1 band) | 24 deals, ₹2.4 crore | 0.30% × 8,000 = 24 deals, ₹2.4 crore ✔ |
| Revenue influenced (context) | 120 deals, ₹12 crore | 1.5% × 8,000 = 120, ₹12 crore ✔ |
| Required holdout / AI arm / total leads | 10,682 / **42,729** / **53,411** | 10,682 / **42,728** / **53,410** (n0 rounded up, n1 = 4·n0), ≈ 5.3 months |

### Validation of every worked example

All examples in v3, v3.1 and v3.2 were recomputed by [`validate_examples.py`](validate_examples.py) (run: `python3 docs/architecture/validate_examples.py`; to be wired into CI, see Tests). The C1/C2 SQL was also run against local Postgres: the 181-day, unbounded, mixed-overlap and exclusive-overlap cases were rejected, and the eligibility function returned the expected agent or null in four chain cases.

| Example | Result |
|---|---|
| v3 cell A pricing-aware 116.10 / 80.33 / 46.57; token-share 167.26 / 41.03 / 34.71 | ✔ |
| v3 cells B, C, D; day total 283.50; retry waste 5.40 | ✔ |
| v3 run 1.076; v3.2 epoch 57 run 1.0592; cell A revised 113.52 / 78.54 / 45.54 | ✔ |
| v3.1 within-tolerance 30.00 / 20.00; coarse 116.10 / 65.68 / 61.22, under-statement 14.65 | ✔ |
| v3.1 invoice 10,823.40; GST 1,656.00; AI spend excl. tax 9,167.40 | ✔ |
| v3.1 support: lower-bound tickets 3,365, 673 h, verified ROI 3.08×, potential 4.5×, $1.07/ticket | ✔ |
| v3 coding: 472 PRs, $12.71/PR, $62,400 capacity, 3.0× after HRIS link | ✔ |
| v3.2 sales: as above | ✔ (corrected) |
| P1 sample report (below): sums and +12.4% month on month | ✔ |

---

## P1. Phase 1 customer journey and AI FinOps report

Phase 1 components only: connect-once credentials, worker/queue ingestion, the canonical facts, the price book, the allocation engine (to applications and persons), the contract form, the optional invoice adjustment model, `report_snapshot`, and the existing `send-report-email`. **No gateway, SDK or collector.** Phase order unchanged.

### Journey

| Step | Customer action | Time | Result |
|---|---|---|---|
| 1 | Connect Claude Console (Admin key) and/or Claude Enterprise (`read:analytics` key). Claude Team: upload the spend CSV. | ~10 min | Probe: what's visible, what's missing, and why |
| 2 | None | Background (12-month backfill; email on completion) | Baseline |
| 3 | (Optional) Contract terms: seat price, discount %, commitment | 5 min | Seat cost and effective rate *estimated from contract* |
| 4 | (Optional) Bind keys/workspaces to **applications** (exclusive or shared, per C1/C2) | 10–20 min | Application-level attribution |
| 5 | (Optional) Upload the invoice | Monthly | Reconciled month (v3.1 §2) |
| 6 | Read the report (in-app, PDF, emailed link) | — | AI FinOps report |

### Report contents

| Section | Content | Source | Available for |
|---|---|---|---|
| **Spend summary** | Reported spend for the period. Billed spend if reconciled. Estimated seat cost (if contract terms exist), labelled. | `cost_fact`, adjustments, contract | Console, Enterprise, Team (CSV) |
| **Trends** | Daily / weekly / monthly spend and tokens; month on month; run-rate for the current month (labelled *projection*, not a forecast) | `cost_fact`, `usage_fact` | All |
| **Breakdown by dimension** | Provider, model, product, service tier, workspace, API key, person (Enterprise users, Console actors), application (if bound). Token categories (input, output, cache read, cache write). | `usage_fact`, `cost_fact` | Per dimension availability (✅ Anthropic `group_by`) |
| **Model mix and efficiency** | Spend per model, cache-read share, output share, effective rate vs list (`f` per model) | Price book + cells | API usage |
| **Attribution coverage** | % of reported cost attributed to an **application** (direct exclusive binding) or a **person**; **Unattributed spend** with its top unbound keys and workspaces | `allocation` | All |
| **Pricing and reconciliation status** | Price-book coverage (every model priced?); `reported_basis` (list / contracted / unknown 🧪); per-month status: *not reconciled* / *reconciled* / *reconciled with variance* (amount, owner) | Price book, `financial_adjustment` | All |
| **Data freshness and limits** | `complete_through`, `data_refreshed_at`, adapter coverage; known gaps (for example "seat fees not in API", HIPAA orgs) | `connector`, `sync_run` | All |
| **Next steps** | Rule-generated recommendations, each with the $ it would explain (below) | Coverage gaps | All |

### Next-step rules (no new components; computed from coverage)

| Condition | Recommendation shown |
|---|---|
| An unbound key/workspace carries > 2% of spend | "Bind key `…A1` ($1,200, 12%) to an application" |
| A shared key carries spend from several applications | "Split traffic: one key per application or agent. Agent-level cost from keys becomes available with Agent FinOps." |
| Enterprise org without contract terms | "Add seat price to include seat cost (not available from Anthropic's API)" |
| Month closed without an invoice | "Upload the invoice to reconcile" |
| Claude Code usage present | "Prepare Claude Code telemetry (`OTEL_*` settings) for per-session visibility in Agent FinOps" |
| Always (until Phase 2 is enabled) | "For agent and run-level visibility: issue one provider key per production agent now. Peek attributes them as soon as Agent FinOps is enabled." |

### Sample (illustrative, Claude Console, November 2026)

| Item | Value |
|---|---|
| Reported spend | $10,000.00 (October $8,900.00, **+12.4%**) |
| By model | Sonnet $6,200 · Opus $2,500 · Haiku $1,300 |
| By product | Messages API $8,400 · Claude Code $1,600 |
| Coverage | Applications (bound keys) $6,500 (65%) · Persons (Claude Code actors) $1,600 (16%) · **Unattributed $1,900 (19%)**, from 2 unbound shared keys |
| Reconciliation | Reconciled with variance $17.40 (within tolerance); recoverable GST excluded |
| Top next step | "Bind keys `…A1` and `…C7` ($1,900): coverage → 100% at application level" |

---

## Implementation dependencies (updates to v3.1 §8)

| Item | Must exist before | Phase |
|---|---|---|
| C2 DDL (constraints, guard trigger, org settings) + `principal_binding_coverage` + `binding_attest` listing step | The first binding (application bindings, Phase 1) | 1 |
| `direct_agent_for_cell` (generalised for `target_type`, so Phase 1 uses it for applications) | The first `direct_1to1` allocation | 1 |
| `alloc_epoch` + insert-only `cell_factor` with per-category `g_k` (Postgres) | The first allocation run (also gives Phase 1 snapshots their epoch) | 1 |
| ClickHouse `cell_factor` replica + the epoch-pinned lookup + watermarks | Run-level cost in the UI | 2 |
| `source_overlap`, `dedupe_suppression`, rank-4 rules | A second runtime source for the same traffic | 2 |
| Erasure ledger (write-once, in-region), `k_tomb` per tenant, restore-gate runbook, snapshot no-identifier rule | The first enterprise tenant in a cell | 1 |
| Phase 1 report spec + next-step rules | Phase 1 exit | 1 |

## Test requirements (added)

| Area | Test | Type |
|---|---|---|
| C1 | Table-driven `direct_agent_for_cell`: key-only; scope with coverage; scope + uncovered key (→ null); shared scope + exclusive key (→ A); chain conflict (→ null); suspect (→ null); conflict row (→ null) | pgTAP |
| C2 | Hard limits (366-day exclusive rejected; unbounded exclusive rejected; empty range rejected); org limit 180 enforced, 181 rejected; backdate > org limit rejected; mixed and exclusive overlaps rejected; shared-shared overlap allowed; terminal states immutable; range only shortens | pgTAP |
| C2 | **Concurrency:** two connections attest overlapping exclusive bindings at the same time → exactly one commits | Integration (two-session Deno test against local Supabase) |
| Allocation | Property test (random cells, prices, weights, credits, zero prices): U ≥ 0, Σ = C_u to the cent, no negative agent cost | Vitest property test |
| C3 | Revision reproduction (the example above): snapshot at epoch 41 returns $1.0760 after epoch 57 exists; late span excluded by watermark; Σ runs = cell allocation per epoch | ClickHouse integration |
| C4 | Identical same-source requests kept; full-overlap 2×2 → 2; partial-overlap ambiguity → no merge; rank-2 conflict blocks merge; unmerge restores | Unit + integration |
| C5 | Erase → no identifiers in Postgres, ClickHouse, evidence or snapshots; totals unchanged; **restore drill**: restore pre-erasure backup to staging → gate blocks until ledger replay → zero identifier matches; re-ingestion of the erased email → `erased_person` | Integration + quarterly drill |
| Examples | `validate_examples.py` assertions run in CI. Any doc example change must update the golden test. | CI |
| P1 | Report snapshot renders with no runtime data; coverage and next steps computed; no identifiers in the snapshot JSON | Integration |

## New PoC items

| Item | Why |
|---|---|
| Anthropic Admin API: list keys per workspace at attestation time (coverage), and `partial_key_hint` (📘) for matching runtime key fingerprints to `api_key_id` | C1 coverage; **assigning runtime spans to cells** (a gap present since v3, now explicit) |
| ClickHouse performance of the epoch-pinned factor subquery + join at 1B spans, against a current-epoch dictionary | C3 latency |
| Write-once object storage (Object Lock or equivalent) available in each planned region, including India | C5 ledger |
| Learned time tolerance Δ between gateway and OTel sources in practice | C4 merge rates |

## Founder decisions

**New in v3.2:**

1. **Backdating allowance** for exclusive bindings: default 31 days (hard maximum 90).
2. **Lowering the org binding maximum:** grandfather existing bindings, or clip them nightly.
3. **Uncovered key in a bound scope:** the whole scope becomes suspect (the conservative recommendation), versus only the new key's cells.
4. **Ambiguous dedupe:** keep all events and flag them (the recommendation; may over-count shares, never totals).
5. **Revenue verification metric:** contribution per lead with a 90-day maturity window (recommended).
6. **Erased persons:** re-key to an org-level `erased_person` bucket (recommended; preserves financial totals).
7. **Legal review needed:**
   - (a) keeping keyed-hash tombstones
   - (b) suppressing re-ingestion by default
   - (c) redacting raw evidence versus a legal-hold exception

**Still open from v3.1 §9 (12) and v3 §14 (6):** unchanged and not reopened here.
