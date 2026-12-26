# Anthropic ingestion: Claude Console and Claude Enterprise

**Status:** built 2026-12-06 on top of S3 (file-first pilot). **API docs checked:** 2026-12-06; users, summaries and workspaces again 2026-12-26.

## What it pulls

| Org type | Credential the customer creates | Data Peek reads |
|---|---|---|
| **Claude Console** (API) | Admin API key (`sk-ant-admin01-…`), expiry ≤ 90 days. An OAuth token with `org:admin` also works. | Daily token usage and reported cost by model, product, workspace, API key and service tier, by cost component; actor-level usage as supplementary attribution |
| **Claude Enterprise** | A key with `read:analytics` only (optionally `read:members`). The primary owner turns on the Analytics API in claude.ai first. | The same usage and cost, plus daily per-user activity and daily seat/active-user summaries |

**Endpoints (all GET):**

| Endpoint | Used for | Notes |
|---|---|---|
| `/v1/organizations/analytics/usage` | Tokens and requests | Beta header `analytics-usage-cost-2026-08-24` |
| `/v1/organizations/analytics/cost` | Reported cost | Same beta header. Amounts are cent strings with 6 dp: `"41280.000000"` is $412.80 |
| `/v1/organizations/analytics/users` | Enterprise per-user activity | One day per call, about a 1-day lag. Messages are chat + Cowork + both parts of `chat_cowork_unified_metrics` (`chat` and `sessions`) |
| `/v1/organizations/analytics/summaries` | Enterprise seats and active users | Its presence is how Peek tells Enterprise from Console. `ending_date` is exclusive and at most today, so today itself is skipped |
| `/v1/organizations/me` | Organization name | Console only |

Every request sends `anthropic-version: 2026-10-21`.

**Request shape (mapping version 3).** `group_by` allows at most 5 values, not counting `cost_type` and `token_type`. So one pull cannot carry both the person and every pricing dimension. **Decision (2026-12-06): financial accuracy comes first.** Five pulls per window, all with `time_bucket_width = 1d`:

| Pull | Endpoint | `group_by[]` | Role |
|---|---|---|---|
| `analytics_usage` | usage | model, product, workspace_id, api_key_id, service_tier | **Primary usage** |
| `analytics_cost` | cost | the same + cost_type | **Primary cost**, loaded only if it reconciles |
| `analytics_cost_combined` | cost | model, product, workspace_id, api_key_id, service_tier | Check only: the combined total per group |
| `actor_usage` | usage | actor, model, product, workspace_id, api_key_id | Supplementary attribution |
| `actor_cost` | cost | actor, model, product, workspace_id, api_key_id | Supplementary attribution, check only |

Windows are at most 31 days. Ranges start no earlier than 2026-01-01 and no more than 365 days back. One sync covers up to 93 days.

## How it lands in the ledger

- **Primary financial cells keep every pricing dimension** (PR 1.5, mapping version 3).
  - A cost cell is (account, day, workspace, API key, model, product, **service tier**, **cost type**), in the currency reported. Batch, priority and standard usage never share a cell.
  - The primary pull has no person. A usage row's principal is its API key; usage with no API key (signed-in use) has no principal in the ledger.
- **Two checks run on every sync**, and their results are stored in `reconciliation_check` (append-only), with up to 50 example mismatches:
  - `cost_type_vs_combined`: the cost components of each primary group add up, **exactly** (integer micro-cents, no floating point), to the combined cost of that group, for both `amount` and `list_amount`. The API reference does not say they do. **If any group differs, that window's cost is not loaded**: the `analytics_cost` run is marked failed (`reconciliation_mismatch`) and the sync shows a warning. If the combined pull fails, the cost is not loaded either (`unverified`).
  - `actor_vs_primary`: the actor pull adds up to the primary pull on the dimensions both have (day, model, product, workspace, API key), for 7 usage measures and the combined amount. A mismatch is a warning only. Actor rows are never money either way.
- **Actor attribution is stored apart** in `actor_attribution`: who used which model and product, with the tokens and the amount the actor-grouped pull reported. It is never summed into spend and never a reconciliation cell. Its rows are revised like facts. Rows of one group that nothing tells apart (no actor, or a federated workload with no subject) are added up into one.
- **Seat fees are split by the actor pull** (assignment `assign-v0.2`). Since the primary pull has no actor, a Claude Enterprise seat fee is split by each person's input + output tokens from `actor_attribution` (`seat_usage_basis()`). For any provider account and day the actor pull covered, the primary rows are left out of the basis so tokens are not counted twice. Days it did not cover keep the primary tokens, which have no person and stay unassigned. Spend exports and ChatGPT usage still come from `consumption`. The attribution only weights the split; the money is still the invoice line.
- **Moving from mapping version 2.** Version 2 rows were keyed by actor, version 3 rows by tier, so their keys never match. When a version 3 pull loads usage or cost for an account and day, the current version 2 rows of that day are superseded, so the day is never counted twice. A day whose pull failed, or whose cost was withheld, keeps its version 2 rows.
- A batch in the version 2 shape (cost inside `consumption` rows) is refused.

- **Usage and cost are stored apart** (Phase 1 W1, PR 1.3; mapping version 2).
  - Tokens from `/usage` land in `consumption` (read through the `usage_fact` view). Cost from `/cost` lands in `cost_fact`. API usage rows never carry money.
  - Every row is keyed to its provider account, scope (the workspace, or the organization when none is reported), principal and model ID (`provider_model`, left unmapped until someone maps it).
  - `cost_fact.amount` is Anthropic's `amount`, which the API documents as post-discount and pre-credit (`reported_basis = contracted`). `list_amount` is the list-price figure. Neither is the bill: **the invoice stays the authority**. On seat-based Enterprise plans, cost covers usage credits only, and Priority Tier commitment fees are not in the data.
  - Each cost fact carries a `cell_key`: provider, account, day, the grouping it was reported at, and the group's values, service tier and cost type included.
  - Usage and cost are revised independently. A cost reported without usage creates a cost fact only. A negative amount is stored with `is_usage = false`, so it never enters a reconciliation cell.
- **Token fields.**
  - `consumed_quantity` = uncached input + output tokens. This is the same basis as the Claude Team spend export, so seat fees split on one unit.
  - Cache reads are kept separately, and cache writes by lifetime (`cache_write_5m_tokens`, `cache_write_1h_tokens`), because they are priced differently. Their total is filled in only when both are reported.
  - A measure that wasn't reported stays `null`, never `0`.
  - The first sync after the PR 1.3 migration records one usage revision per re-pulled row, because the rows now carry the split. Costs are compared as numbers and stay unchanged.
- **Dimension registry** (PR 1.4). Every field the normaliser reads and every attrs key it writes is registered: `dimension_def` / `measure_def` say what it is, `*_storage` says where it lives in `usage_fact` or `cost_fact`, and `*_mapping` records the API field it comes from (mapping versions 2 and 3; version 3 adds `service_tier`, `cost_type` and the `anthropic_actor_attribution` source, and drops the actor from the primary pull). A Vitest check fails if the normaliser writes an unregistered key. The `attrs_unregistered` view counts keys nobody registered (today, the file pilot's) instead of dropping them.
- **Tool mapping.**
  - `messages_api`, batches, managed agents and console map to `api`.
  - chat, cowork, office, chrome, design and Slack map to `claude_app`.
  - `claude_code` maps to `api` on Console (it's billed through the API) and to `claude_app` on Enterprise (it runs on seats).
- **Identities.**
  - Users match people by email.
  - API keys are `api_key`, service accounts `service_account` and federated workloads `workload_identity` principals (the `principal` table; `identity` is a compatibility view). They keep their case and aren't listed as unmatched people.
- **Source precedence.** An Enterprise activity row supersedes a Claude Team spend-export row for the same vendor, tool, day and person, so a person's tokens are never counted twice. (Before version 3 the analytics row did this; it no longer carries the person.)
- **Revisions.** Anthropic revises figures for about 7 days after month end.
  - A changed row gets a new revision, and the old one is superseded.
  - **A re-pull replaces the days it covers.** Since 2026-12-22 a recent Enterprise row can arrive with no product, model or context window and get one in a later refresh ([release notes](https://platform.claude.com/docs/en/release-notes/overview)). The row then has another key, so a stored usage, cost or attribution row that a successful pull no longer returns gets a zero revision marked `not_in_latest_pull`. The old figure stays as history.
    - Covered means the pull succeeded and the day began before its `data_refreshed_at`. A failed pull, withheld cost, or a window with no export retires nothing. Enterprise activity is keyed by person and is not retired.
    - An earlier export that comes back is applied again; a sync is `unchanged` only when it changes nothing.
    - The sync result counts these rows as `no_longer_reported`.
    - Data from 2026-11-01 synced before this fix can be double counted. Syncing November and December again corrects it, and picks up the higher totals Anthropic now reports for those months.
  - Re-syncing identical data reports **unchanged**.
  - Rows newer than `data_refreshed_at` are flagged `partial`.
- **Evidence.**
  - The raw API rows are stored as JSON in the private `pilot-files` bucket under `<org>/api/anthropic/…`, and listed in `raw_manifest` with a SHA-256.
  - Each adapter run is logged in the append-only `sync_run`.
  - Every probe, sync and failure writes a hash-chained audit event.

## Enterprise directory and Compliance Activity Feed (metadata only)

**Decision (2026-12-07):** Peek reads Compliance **metadata only**, plus Enterprise members and RBAC groups. It never requests `read:compliance_user_data`, never stores chat messages, files or session transcripts, and never calls a Compliance `DELETE` endpoint. Docs checked 2026-12-07.

**Two keys per Enterprise organization.** Anthropic does not let one key hold all of these scopes: a key for *all organizations* "can hold only Compliance API, group, and audit scopes", and `read:rbac_groups` needs such a key.

| Key | Scopes | Peek reads |
|---|---|---|
| Usage and cost (`claude_enterprise`) | `read:analytics`, optionally `read:members` | Usage, cost, activity, seats; **members** (`GET /v1/organizations/users`) |
| Compliance (`claude_compliance`) | `read:compliance_activities`, `read:rbac_groups`, `read:compliance_org_data` | **Groups** and **group members** (`/v1/organizations/rbac_groups…`), the **Activity Feed** (`/v1/compliance/activities`), the organization list |

The Compliance API's own user and group-member lists need `read:compliance_user_data`, which also opens content, so Peek uses the Admin API equivalents instead.

**Where it lands** (`connector_ingest_directory`; the financial `connector_ingest` is untouched):

- `provider_member`, `provider_group`: the last complete listing. A member or group missing from a **complete** listing is marked `removed_at`, never deleted; an incomplete or failed pull removes no one.
- `provider_group_membership`: who was in which group, with `valid_from` / `valid_to`. History is **observed**: the first observation may start at the API's added date; leaving and rejoining are dated to the sync that saw them.
- `compliance_activity`: one row per Activity Feed record, append-only, deduplicated by activity ID. **Owners and admins only** can read it.
- Members, group members and user actors resolve to people by email, like every other source.

**The metadata allowlist** (`activityMetadata`, applied before anything leaves the sync):

- Kept: `id`, `created_at`, `type`, the organization ID, the actor's type, ID and email, and **ID-valued** fields (keys ending `_id`, `_ids`, `_uuid`; values that look like provider IDs).
- Dropped: everything else, such as chat titles, file names, setting values, IP addresses and user agents. Only the **names** of dropped fields are stored, in `dropped_fields`, so a new field can be reviewed without its value ever being kept. The sync also warns which field names it dropped.
- The database enforces the same rule on `refs` (`refs_are_ids`), and the evidence file holds the filtered records only.

**Activity Feed window.** Each sync reads from 7 days before the newest stored record (or 30 days back on the first sync) to now, because some events appear hours or days late. Overlap is harmless: records are deduplicated by ID.

**Not verified on a real organization.** As with usage and cost, these endpoints have been exercised only against the mock. Specifically unconfirmed:

- the pagination of `/rbac_groups/{id}/members` (the client accepts both `next_page` and `after_id`/`last_id`)
- the full Activity record schema (670 activity types; the reference page could not be read in full), which is why unknown fields are dropped by default, not kept
- that `after_id` pages forward through the newest-first feed, as it does on the Admin lists

**Known limits.**

- Membership history starts when Peek first syncs; earlier changes are not reconstructed.
- The two connectors are separate provider accounts until linked by hand (the Enterprise analytics key cannot read the organization ID).
- **One Claude Enterprise organization per workspace.** Nothing in the documentation says how an analytics key can name its organization, so a second Enterprise key is refused (`connector_register`, `PK409`) before anything is pulled, and the app offers to replace the existing connection's key. Usage rows are keyed by day, model and product, so two Enterprise organizations in one workspace would collide. When neither key names its organization, Peek cannot tell that a replacement belongs to a different one; the person replacing it confirms that. Replacing always stores the key.
- Activity records are not used for cost or attribution yet. They are stored for audit and adoption reporting.

## Security

- **Keys are never stored.** The key is sent over TLS for each action and kept only in the page's memory.
  - The database stores a display fingerprint (`sk-ant-admin01-…1234`) and a SHA-256, to recognise the same connection again.
  - Encrypted storage and scheduled syncs come with S6/S7.
- **Only owners and admins can act.** The edge function checks the caller's org role before any call to Anthropic, so it can't be used as an open proxy. The RPCs check it again.
- **The base URL comes from the environment, never from the request:** `ANTHROPIC_API_BASE`, defaulting to `https://api.anthropic.com`.
- **Errors are redacted** (`sk-ant-[redacted]`). A key that can read neither usage nor cost is diagnosed but not saved.
- **Requests are paced.**
  - Enterprise requests are spaced 1.1 s apart, because the Enterprise Analytics API allows 60 requests a minute per org.
  - 429 and 5xx responses are retried with `retry-after` or exponential backoff.
  - An expired cursor (HTTP 410) restarts pagination from page one.

## Real-organization validation

The two checks are assumptions until they hold on real data. To run them against a real organization (read-only GETs, nothing is written to Peek):

```bash
ANTHROPIC_ADMIN_KEY=<key> node scripts/validate-anthropic-org.ts --from 2026-11-01 --to 2026-11-30
```

It probes the organization, makes the five pulls, and prints:

1. whether `cost_type` totals reconcile with the combined total, per window;
2. whether the actor pull reconciles with the primary pull;
3. totals by currency, tier and cost component; how much keyless usage the actor pull puts on a named user;
4. every place the data departs from the documented behaviour (undocumented tier, cost type or actor type, negative or unreadable amounts, a currency other than USD, missing list amounts or workspaces), each with its impact.

The JSON report holds aggregates and provider IDs (workspace, API key, model); no email addresses and never the key. Exit code 0 means both validations passed.

**Status: not yet run on a real organization.** Until it has passed on at least one Console and one Enterprise organization, the normaliser is not final.

## Limitations of actor-level attribution

- **Supplementary, not financial.** Actor rows are never added to spend or compared with an invoice. Their amount is kept only to measure overlap with the primary pull.
- **No tier or cost component.** The actor pull has no room for `service_tier` or `cost_type` (5 `group_by` values). A person's cost cannot be split into batch and standard, or tokens and web search, from this data.
- **Signed-in use has no API key.** Console and Claude Code sign-in usage arrives with `api_key_id` null. In the primary pull it has no principal; only the actor pull says whose it is. How much of it the actor pull names is measured by the validation command, not assumed.
- **Reconciliation is on shared dimensions only.** Day, model, product, workspace and API key. If the totals agree, the actor split is consistent; it does not prove each person's share is right.
- **Deleted users and other actor types.** Deleted users keep their ID with `actor_deleted`. Service accounts and workload identities are principals of their own kind, not people.
- **Five pulls per window.** Each sync makes 5 analytics calls per 31-day window (plus pagination), up from 2. The analytics API's rate limit is not documented.

## Known gaps

- **Priority Tier commitments** contribute zero to `amount` and `list_amount`; the commitment fee comes from the invoice.
- **No scheduler yet.** Syncs are manual and need the key each time, until encrypted credential storage lands (S6/S7).
- **Edge-function time limit.** Enterprise activity costs one call per day (about 35 s for a month at the rate limit). Long backfills should move to the ingestion worker.
- **Not read yet:**
  - the Claude Code Analytics API (per-user productivity on Console)
  - the Enterprise projects, skills, connectors and plugins endpoints
  - Compliance content (chats, files, session transcripts): excluded by decision, not by gap
- **Elsewhere or not available:**
  - Claude Team has no API: use the spend export.
  - Bedrock and Vertex usage is billed by the cloud, so it comes from FOCUS exports.
  - HIPAA-ready orgs get a 400 from the analytics endpoints; this shows as "Unavailable (HIPAA org)".

## Local demo

`anthropic-mock` is a deterministic stand-in for these endpoints. It only answers when `PEEK_ANTHROPIC_MOCK=1`. See `docs/demo/local-demo.md`.
