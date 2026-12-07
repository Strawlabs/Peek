# Bindings: keys and workspaces to applications and people (Phase 1 W3.1)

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

The list comes from the keys Peek has seen used (its usage and cost facts), not from a live listing of the workspace's keys at Anthropic; Peek does not pull Anthropic's API-key list yet. A key that has never been used has no cost to attribute. Once it is used, it is not covered, and from that day the workspace binding stops attributing (fail-closed, v3.2.1) until the workspace is attested again with the key listed.

## RPCs

| RPC | Does |
|---|---|
| `application_create(org, name, description)` | Adds an application. |
| `application_archive(org, id)` | Archives it: no new bindings; existing ones run their course. |
| `binding_coverage_candidates(org, scope)` | The listing step above. |
| `binding_attest(org, subject_type, subject_id, target_type, target_id, mode, valid_from, valid_to, coverage, list_token, evidence)` | Creates an active binding. Defaults: from today (UTC) for the org maximum. `valid_to` is the first day it no longer applies. |
| `binding_revoke(org, id, reason, end)` | With `end`: the binding stops applying from that day and keeps the days before (a key moved to another application). Without: the binding is void for every day (it was wrong). A reason is required. |

Phase 1 accepts keys and workspaces as subjects, and applications and people as targets. The table already allows agents, ingest tokens and OTel selectors, so Phase 2 needs no table change.

## Not in W3.1

- The checks that write `binding_conflict` and mark bindings suspect, and the per-scope, per-day coverage pass (W3.2).
- Using bindings in allocation (W3.3–3.4).
- Screens to manage applications and bindings (W4).

## Tests

- `supabase/tests/database/principal_binding.test.sql` (58): privileges and RLS, defaults, applications, the listing step and its token, overlap rules, org limits and grandfathering, Phase 1 limits, end and revoke, the guard under direct writes, isolation between orgs, and audit.
- `supabase/tests/database/principal_binding_concurrency.test.sql` (6): two real connections attest overlapping bindings at once. For exclusive vs exclusive and exclusive vs shared, the second waits for the first and is refused; two shared bindings both commit. It commits a small fixture and deletes it again.
