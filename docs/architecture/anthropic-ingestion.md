# Anthropic ingestion: Claude Console and Claude Enterprise

**Status:** built 2026-12-06 on top of S3 (file-first pilot). **API docs checked:** 2026-12-06.

## What it pulls

| Org type | Credential the customer creates | Data Peek reads |
|---|---|---|
| **Claude Console** (API) | Admin API key (`sk-ant-admin01-…`), expiry ≤ 90 days. An OAuth token with `org:admin` also works. | Daily token usage and reported cost by actor, model, product, workspace and API key |
| **Claude Enterprise** | A key with `read:analytics` only (optionally `read:members`). The primary owner turns on the Analytics API in claude.ai first. | The same usage and cost, plus daily per-user activity and daily seat/active-user summaries |

**Endpoints (all GET):**

| Endpoint | Used for | Notes |
|---|---|---|
| `/v1/organizations/analytics/usage` | Tokens and requests | Beta header `analytics-usage-cost-2026-08-24` |
| `/v1/organizations/analytics/cost` | Reported cost | Same beta header. Amounts are cent strings with 6 dp: `"41280.000000"` is $412.80 |
| `/v1/organizations/analytics/users` | Enterprise per-user activity | One day per call, about a 1-day lag |
| `/v1/organizations/analytics/summaries` | Enterprise seats and active users | Its presence is how Peek tells Enterprise from Console |
| `/v1/organizations/me` | Organization name | Console only |

Every request sends `anthropic-version: 2026-10-21`.

**Request shape:** `group_by[] = actor, model, product, workspace_id, api_key_id` (5 is the maximum), with `time_bucket_width = 1d`, in windows of at most 31 days. Ranges start no earlier than 2026-01-01 and no more than 365 days back. One sync covers up to 93 days.

## How it lands in the ledger

- **Usage and cost are stored apart** (Phase 1 W1, PR 1.3; mapping version 2).
  - Tokens from `/usage` land in `consumption` (read through the `usage_fact` view). Cost from `/cost` lands in `cost_fact`. API usage rows never carry money.
  - Every row is keyed to its provider account, scope (the workspace, or the organization when none is reported), principal and model ID (`provider_model`, left unmapped until someone maps it).
  - `cost_fact.amount` is Anthropic's `amount`, which the API documents as post-discount and pre-credit (`reported_basis = contracted`). `list_amount` is the list-price figure. Neither is the bill: **the invoice stays the authority**. On seat-based Enterprise plans, cost covers usage credits only, and Priority Tier commitment fees are not in the data.
  - Each cost fact carries a `cell_key`: provider, account, day, the grouping it was reported at, and the group's values. `service_tier` and `cost_type` are not requested yet, so they are empty (the API's combined total).
  - Usage and cost are revised independently. A cost reported without usage creates a cost fact only. A negative amount is stored with `is_usage = false`, so it never enters a reconciliation cell.
- **Token fields.**
  - `consumed_quantity` = uncached input + output tokens. This is the same basis as the Claude Team spend export, so seat fees split on one unit.
  - Cache reads are kept separately, and cache writes by lifetime (`cache_write_5m_tokens`, `cache_write_1h_tokens`), because they are priced differently. Their total is filled in only when both are reported.
  - A measure that wasn't reported stays `null`, never `0`.
  - The first sync after the PR 1.3 migration records one usage revision per re-pulled row, because the rows now carry the split. Costs are compared as numbers and stay unchanged.
- **Dimension registry** (PR 1.4). Every field the normaliser reads and every attrs key it writes is registered: `dimension_def` / `measure_def` say what it is, `*_storage` says where it lives in `usage_fact` or `cost_fact`, and `*_mapping` records the API field it comes from (mapping version 2). A Vitest check fails if the normaliser writes an unregistered key. The `attrs_unregistered` view counts keys nobody registered (today, the file pilot's) instead of dropping them.
- **Tool mapping.**
  - `messages_api`, batches, managed agents and console map to `api`.
  - chat, cowork, office, chrome, design and Slack map to `claude_app`.
  - `claude_code` maps to `api` on Console (it's billed through the API) and to `claude_app` on Enterprise (it runs on seats).
- **Identities.**
  - Users match people by email.
  - API keys are `api_key`, service accounts `service_account` and federated workloads `workload_identity` principals (the `principal` table; `identity` is a compatibility view). They keep their case and aren't listed as unmatched people.
- **Source precedence.** An API row supersedes a Claude Team spend-export row for the same vendor, tool, day and person, so tokens are never counted twice.
- **Revisions.** Anthropic revises figures for about 7 days after month end.
  - A changed row gets a new revision, and the old one is superseded.
  - Re-syncing identical data reports **unchanged**.
  - Rows newer than `data_refreshed_at` are flagged `partial`.
- **Evidence.**
  - The raw API rows are stored as JSON in the private `pilot-files` bucket under `<org>/api/anthropic/…`, and listed in `raw_manifest` with a SHA-256.
  - Each adapter run is logged in the append-only `sync_run`.
  - Every probe, sync and failure writes a hash-chained audit event.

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

## Known gaps

- **No scheduler yet.** Syncs are manual and need the key each time, until encrypted credential storage lands (S6/S7).
- **Edge-function time limit.** Enterprise activity costs one call per day (about 35 s for a month at the rate limit). Long backfills should move to the ingestion worker.
- **Not read yet:**
  - the Claude Code Analytics API (per-user productivity on Console)
  - the Enterprise projects, skills, connectors and plugins endpoints
  - the Compliance API
- **Elsewhere or not available:**
  - Claude Team has no API: use the spend export.
  - Bedrock and Vertex usage is billed by the cloud, so it comes from FOCUS exports.
  - HIPAA-ready orgs get a 400 from the analytics endpoints; this shows as "Unavailable (HIPAA org)".

## Local demo

`anthropic-mock` is a deterministic stand-in for these endpoints. It only answers when `PEEK_ANTHROPIC_MOCK=1`. See `docs/demo/local-demo.md`.
