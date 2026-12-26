# Bindings: keys and workspaces to applications and people (Phase 1 W3.1–3.2)

A **binding** is an owner's or admin's statement that an API key (a *principal*) or a workspace (a *scope*) belongs to an application or a person, for a bounded period. The allocation engine (W3.3–3.4) reads bindings to attribute cost directly. Spend with no usable binding stays **Unattributed**; Peek never guesses.

Migration `20261231000000_principal_binding.sql`. Spec: target architecture v3.2 C2 (table, constraints, guard), C1 (coverage, the listing step), v3.1 §7 (`binding_conflict`), amended by v3.2.1 (coverage is checked per scope and day inside the allocation run, which is W3.2).

## Tables

| Table | Holds |
|---|---|
| `application` | The applications an org binds to. Name unique per org (ignoring case and surrounding spaces) among those not archived. |
| `principal_binding` | One binding: subject (key or workspace), target (application or person), mode, state, `valid_days` (UTC days, `[)`), who attested it and when, evidence. |
| `principal_binding_coverage` | For an exclusive workspace binding: the keys the admin confirmed it covers. Written once. |
| `binding_conflict` | One row per binding, check and day where a binding cannot be trusted (B2a chain conflict, B2b uncovered key, B2c more specific override). Written by W3.2; a row blocks direct attribution through that binding on that day. |

Org settings on `organizations`: `binding_max_days` (default 180, at most 365) and `binding_backdate_days` (default 31, at most 90).

## Rules

- **Modes.** *Exclusive*: everything on the subject belongs to the target. *Shared*: the subject serves several targets; it gives no direct attribution on its own (allocation splits by weight, or leaves it Unattributed).
- **No overlaps, even under concurrency.** Two exclusion constraints, enforced by Postgres for concurrent transactions too: no two live exclusive bindings of one subject to one target type may overlap in time, and an exclusive binding may not overlap a shared one. Shared bindings may overlap each other. Bindings to different target types (application vs person) are independent.
- **Bounded.** An exclusive binding must end. It may run at most `binding_max_days` from the day it was attested, and start at most `binding_backdate_days` before it (hard limits 365 and 90).
- **Grandfathered.** The org limits apply when a binding is created. Lowering them later does not change existing bindings, and they can still be ended or marked suspect.
- **Immutable identity.** Subject, target and mode never change; a range can only be shortened; the attestation date never moves; a suspect binding is replaced by a new attestation, never made active again; revoked is final; bindings and coverage are never deleted.
- **Writes only through the RPCs below** (owner or admin). Members read; nobody writes the tables directly. Each write is audited.

## The confirmation step for workspaces

An exclusive workspace binding covers only the keys the admin confirmed:

1. `binding_coverage_candidates(org, scope)` lists the keys used in the workspace (and any workspace under it), with last-seen day and spend over 90 days, and a **list token** over that exact list.
2. The admin picks which keys the binding covers.
3. `binding_attest(…, p_coverage, p_list_token)` re-computes the list. If it changed since it was shown (a new key was used), attestation is refused and the admin reviews again. Covered keys must come from the list.

The list comes from two sources:

- the keys Peek has seen used, from its usage and cost facts;
- for a Claude Console org, the **active or inactive keys Anthropic lists** in that workspace, even if they have no usage yet (W4.2, below).

A key that is not on the confirmed list makes the workspace binding stop attributing (fail-closed, v3.2.1) from the day it is used, until the workspace is attested again with the key listed.

## RPCs

| RPC | Does |
|---|---|
| `application_create(org, name, description)` | Adds an application. |
| `application_archive(org, id)` | Archives it: no new bindings; existing ones run their course. |
| `binding_coverage_candidates(org, scope)` | The listing step above. |
| `binding_attest(org, subject_type, subject_id, target_type, target_id, mode, valid_from, valid_to, coverage, list_token, evidence)` | Creates an active binding. Defaults: from today (UTC) for the org maximum. `valid_to` is the first day it no longer applies. |
| `binding_revoke(org, id, reason, end)` | With `end`: the binding stops applying from that day and keeps the days before (a key moved to another application). Without: the binding is void for every day (it was wrong). A reason is required. |

Phase 1 accepts keys and workspaces as subjects, and applications and people as targets. The table already allows agents, ingest tokens and OTel selectors, so Phase 2 needs no table change.

## When a binding can be trusted on a day (W3.2)

Migration `20270101000000_scope_day_coverage.sql`. Spec: v3.2.1 §1 (scope/day coverage, `direct_target_for_cell`), v3.2 C1 (B2a–c), v3.1 §1.3 (when the checks run, and what suspect means).

| Object | Does |
|---|---|
| `principal_day_usage` (view, internal) | Every (day, scope, key) with usage or usage cost. A provider row with no key (Workbench, Claude Code via OAuth, workspace totals) appears with a NULL key. |
| `scope_day_coverage` | Per run, exclusive scope binding and day with usage: `covered` (every key used in the scope, or any scope under it, is in the coverage list or bound exclusively to the same target in its own right), `uncovered` (names the keys), or `unknown` (a row with no key). |
| `prepare_scope_day_coverage(org, run, from, to, target_type)` | Fills it. Runs inside the allocation transaction under REPEATABLE READ, once per target type, before any eligibility call, so coverage and cells come from one snapshot. Refuses to run otherwise. |
| `direct_target_for_cell(org, run, day, chain, chain_types, target_type)` | The one target a cell may be attributed to directly, or NULL (fall back to weights or Unattributed). The chain is the cell's key (or NULL), then its scope and each scope above it. |
| `binding_checks_run(org, from, to)` | The B2 checks below. Logged in `binding_check_run`. |

**Eligibility.** For a cell on day *d*, take the most specific live exclusive binding of that target type on the chain (b\*). It attributes only if:

1. b\* is usable on *d* (active, or suspect on a day before it became suspect), and has no conflict row on *d*;
2. no live exclusive binding anywhere on the chain points elsewhere;
3. no live binding of any mode more specific than b\* points elsewhere (a shared workspace with an exclusive key is fine: the key's cells go to its target);
4. if b\* is a scope binding: this run's coverage row for b\* on *d* is `covered`. No row, `uncovered` or `unknown` means NULL (fail closed). This applies to cells with and without a key, so a workspace-total cell can't bypass coverage.

Target types are independent and never mixed: a key's own binding keeps attributing in its dimension on a day its workspace is uncovered.

**The checks** run nightly at 02:30 UTC over the last 45 days for every org with a live binding, and after each successful sync window over that window. They write `binding_conflict` and mark bindings suspect from the first conflicting day:

| Check | When | Marks suspect |
|---|---|---|
| B2a chain conflict | Two live exclusive bindings on one chain (key and workspace, or nested workspaces) point to different targets | Both |
| B2b uncovered key | A key is used in an exclusive workspace binding's scope that day and is not covered | The workspace binding |
| B2c specific override | A binding of any mode, more specific than an exclusive workspace binding, points to a different target | The workspace binding |

A chain is one (day, scope, key) with usage, so conflicts are only raised on days that have cost. Correctness doesn't depend on when the checks run: eligibility recomputes coverage inside each allocation run. The checks exist to mark bindings suspect, audit it (`binding.suspect`), and show owners what to fix (screens: W4.2).

A suspect binding is fixed by ending it and attesting a new one (with the new key listed, or the conflict resolved); it is never made active again. Ending it keeps the days before it became suspect.

### Decisions (W3.2)

- **People as a target type.** v3.2.1 names application and agent; W3.1 binds to people as well, and v3.2.1 §4.1 allocates per target type including people. Eligibility therefore accepts application, person and agent, and refuses anything else (22023).
- **Suspect is per day.** v3.1 and v3.2 say a binding is suspect "from the first conflicting day", but the v3.2.1 SQL refused every day once the state was suspect. Here a suspect binding keeps attributing the days before `suspect_since`. If an earlier conflict shows up later (a backfill), `suspect_since` moves earlier, never later.
- **`unknown` is not a conflict.** Rows with no key make the day fail closed, but don't make the binding suspect: re-attesting can't fix them. The coverage row shows why. If this is common for a customer, onboarding should recommend binding keys rather than workspaces (v3.2.1 open decision 4).
- **Check runs before allocation runs exist.** Until W3.3 adds `alloc_run`, the checks compute coverage under their own run id. Only the latest check run's coverage is kept per org; allocation-run rows are never touched. `scope_day_coverage.alloc_run_id` gets its foreign key in W3.3, and the allocation engine gets EXECUTE on `prepare_scope_day_coverage` and `direct_target_for_cell` then. Nobody else can run them.
- **Conflicts are kept** when facts are later revised: they record what was seen.
- **The checks never fail a sync.** After a sync, an error is logged as a warning and the nightly run covers the window again.

## Key ownership screen and the Anthropic key list (W4.2)

Migration: `20270107000000_admin_key_listing.sql`. Screen: `src/components/BindingsScreen.tsx` (**Data sources → Key ownership**, owners and admins). Rules: `src/lib/bindings.ts`.

### The Anthropic key list

For Claude Console organizations, the probe now also tests two Admin API lists: `admin_api_keys` (`GET /v1/organizations/api_keys`) and `admin_workspaces` (`GET /v1/organizations/workspaces`). The field list was checked against the API reference on 2026-12-07; see `supabase/functions/_shared/anthropic/admin.ts`.

When a list is readable, each analytics sync loads it through `connector_ingest_admin_listing`. The background worker may only call the functions named in `RPC_ARGS` (`services/ingestion-worker/src/db.ts`), so a new load must be added there too. If the load is refused, the usage sync still succeeds; the refusal is recorded on the task (`result.listing`) and logged as an error.

What it loads:

- **Workspaces** become scopes, and get their names and `archived_at`. This works even for a workspace with no usage.
- **Keys** go into `provider_key_listing` with these fields:
  - name
  - `partial_key_hint`
  - status: active, inactive, archived or expired
  - workspace
  - `expires_at`
  - created at, and created-by type

  Each key gets an `api_key` principal, so it can be bound before it is first used. A key that disappears from the list is kept with `listed = false`.
- **Runs** are recorded in `sync_run`, so they show on the connection health page.
- **Failure handling:** a list that can't be read is sent as null and left unchanged. A listing failure never fails the sync.

Nothing in the key list attributes cost. Members can read it; only the RPC writes it. Every load is audited as `connector.listing_loaded`.

### Suggestions (`binding_suggestions`)

`binding_suggestions` returns one row per key and per workspace Peek knows about. Each row has:

- spend over the last 90 days, and the last day seen
- for keys, the status and expiry Anthropic reports
- the live bindings on the key or workspace
- for keys, `covered_by`: the live exclusive workspace bindings whose confirmed list includes the key

The screen sorts keys by spend and labels each as:

- **Suggested:** spend and no binding, or an active key listed by Anthropic
- **Bound**
- **Covered by workspace**
- **Suspect**
- **No recent spend**

### Banners and reminders

- **Suspect.** A banner lists every suspect binding with the reasons, taken from `binding_conflict` over the last 45 days, and how many days were affected. Each has two actions:
  - **End it:** stops the binding from `suspect_since`. A binding that became suspect on its first day is revoked instead.
  - **Bind again:** opens the form for the same key or workspace.
- **Reminders** cover anything due within 14 days:
  - a live binding that is about to end;
  - a bound or covered key that Anthropic says is about to expire;
  - a bound or covered key that is already archived, expired or inactive at Anthropic.

  For a covered key, the reminder says the replacement must be added to the workspace's confirmed list.

### The form

The form takes:

- the owner: an application or a person (an application can be added inline)
- the mode
- the first and last day, defaulting to today and the org maximum
- an optional note, stored as evidence

For an exclusive workspace binding, the form also lists the candidate keys with their names and hints. The admin ticks the covered keys and confirms them. If a key was used since the list was shown, the database refuses the attestation (40001) and the form reloads the list.

**Ending a binding:** you can end it from a day on (the days before keep their attribution), or revoke it for every day. Both need a reason.

### Limits

- Reminders are shown on the screen only. They are not emailed or raised as `ingest_alert`.
- A key at the provider is never marked suspect automatically. "Archived or expired at Anthropic" is a reminder, not the B5 lifecycle.
- Key and workspace lists exist for Claude Console only. Claude Enterprise keys and workspaces come from usage alone.
- Existing connections pick up the two listings after their next **Test connection**, because the probe records what a key can read.

## Not yet

- B5 lifecycle: marking a binding suspect when its key is revoked at the provider.
- Emailed reminders.

## Tests

- `supabase/tests/database/principal_binding.test.sql` (58): privileges and RLS, defaults, applications, the listing step and its token, overlap rules, org limits and grandfathering, Phase 1 limits, end and revoke, the guard under direct writes, isolation between orgs, and audit.
- `supabase/tests/database/principal_binding_concurrency.test.sql` (6): two real connections attest overlapping bindings at once. For exclusive vs exclusive and exclusive vs shared, the second waits for the first and is refused; two shared bindings both commit. It commits a small fixture and deletes it again.
- `supabase/tests/database/scope_day_coverage.test.sql` (63, run under REPEATABLE READ):
  - the usage view;
  - coverage rows (covered, uncovered with the keys named, unknown);
  - the eight cases of v3.2.1 §1.3 (T1) and T2;
  - a run without coverage failing closed;
  - the person dimension;
  - rules 2 and 3;
  - B2a, B2b and B2c with what each marks suspect;
  - grandfathered limits;
  - suspect per day, and conflict rows blocking their day;
  - idempotence and cleanup;
  - `suspect_since` moving earlier;
  - a key bound in its own right counting as covered;
  - the after-sync and nightly runs;
  - access.
- `supabase/tests/database/scope_day_coverage_isolation.test.sql` (1): coverage refuses to be prepared outside REPEATABLE READ.
