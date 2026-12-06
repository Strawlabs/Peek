# Provider capability registry (S0 output)

**Verified:** 2026-11-30, against official docs unless a row says otherwise.

**Status values:**
- ✅ confirmed in official docs
- 🟡 confirmed only partly, or from a secondary source
- ❌ not available

Re-verify every row before building its adapter, because these APIs change monthly.

## 1. What changed from the plan's ⚠ list

| ⚠ item | Result | Effect on the plan |
|---|---|---|
| ChatGPT Enterprise Daily Usage API | ✅ `GET https://api.chatgpt.com/v1/analytics/workspaces/{workspace_id}/usage`, workspace Admin key with **Custom → Enterprise analytics API: Read** (`enterprise.analytics.usage.read`). Per-user or `group=workspace` rows, UTC days, `limit` up to 30,000, cursor `page`/`next_page`. | Adapter `openai.chatgpt_daily_usage` is unblocked. |
| Codex endpoint retirement | ✅ `/v1/analytics/codex/workspaces/{id}/usage` retires **2026-12-15**. Confirmed in OpenAI's own OpenAPI spec and migration guide. | Never build on it. |
| ChatGPT "unified Cost API" | 🟡 The announcement says credit use by user, product and model is "available through the unified Cost API", but no endpoint is named. The Daily Usage rows already carry `credits`, `cost_usd` and `estimated_cost_usd`. | Use Daily Usage for consumption. Use **invoices** for money. Don't wait on the Cost API. |
| ChatGPT Compliance Logs | ✅ `GET /v1/compliance/{workspaces\|organizations}/{id}/logs?event_type=&limit=&after=`, then `GET …/logs/{log_file_id}` (JSONL). Kept 30 days; the stateful route was removed. | Stays opt-in only. It's content, not needed for cost. |
| ChatGPT Business exports or API | ❌ No API. Every analytics and export help article says "Enterprise and Edu". | Business = **invoice + seat count only** (L1 financial). Ask the pilot to screenshot their Business admin console to confirm. |
| OpenAI Platform admin key scopes | 🟡 Only org Owners create them, and permissions are chosen at creation. The API can set `expires_in_seconds` ≤ 31,536,000 but can't set permissions. Integration guides from Vantage, CloudZero and Finout use **Restricted: Usage API Read + Organization Administration Read**, or **Read only**. Official scope strings aren't published. | Onboarding text: "Read only" preset, or Restricted with those two. Validate with the probe. |
| OpenAI IP allowlist covers admin endpoints | 🟡 The allowlist "applies to API requests" at org or project level (max 50 entries). Admin endpoints aren't mentioned. | Recommend it, but have the probe test it from a non-allowed IP before claiming it as a control. |
| OpenAI spend limits | ✅ New find: `POST/GET /v1/organization/spend_limit` (monthly hard limit; requests get 429 when it's hit) and project spend alerts via the Admin API. | Supports `budget.mode = mirror` for OpenAI API. |
| Anthropic OAuth `org:admin` for third parties | ✅ Better than expected. A Console org can grant `org:admin` through **Workload Identity Federation**: the customer registers Peek's OIDC issuer and creates a rule targeting a service account with `organization_role=admin`. Tokens last 60 s–24 h (default 1 h). **No stored secret.** Limit: `org:admin` is full Admin API access, with no finer or read-only scopes. | New preferred path for Console orgs (§3). |
| Anthropic analytics rate limit | 🟡 No number published. Docs say "polling once per minute for sustained use"; short bursts for pagination are fine. | Pull at most once a minute per org and cache results. Enterprise engagement stays at 60/min per org. |
| Cursor admin and billing API | ✅ Rich. See §2. | **Upgrade:** Cursor becomes an API adapter, not file-only. |
| GitHub Copilot billing API | 🟡 REST `/usage` gives **summarised** billing only (date, SKU, org, repo, cost centre; gross, discount and net). The **per-user × per-model AI usage report** (tokens, credits, amounts) is **web export only, 31 days**. The Copilot usage metrics API gives per-user `ai_credits_used`, which is a metric, not a billed amount. | Copilot = REST summary (money) + monthly CSV (per user and model) + metrics API (activity). |

## 2. Registry

### Anthropic
| Plan | Adapter | Endpoint | Credential | Grain / lookback | Excludes | Status |
|---|---|---|---|---|---|---|
| Console API | analytics_usage / analytics_cost | `/v1/organizations/analytics/{usage,cost}` + beta header `analytics-usage-cost-2026-08-24` | WIF `org:admin` token (preferred) or Console Admin key | 1m/1h/1d buckets, 31-day window, ≥ 2026-01-01, ≤ 365 days back | HIPAA-ready orgs (400) | ✅ |
| Console API | claude_code_analytics | `/v1/organizations/usage_report/claude_code` | same | 1 day per call | Subscription logins, Bedrock and Vertex | ✅ |
| Console API | admin_identity | `/v1/organizations/{users,workspaces,api_keys}` | same | — | — | ✅ |
| Enterprise | analytics_usage / analytics_cost | same analytics endpoints | Enterprise key with `read:analytics` | same | **Seat fees** and seat-covered usage | ✅ |
| Enterprise | enterprise_engagement | `/v1/organizations/analytics/{summaries,users,…}` | `read:analytics` | daily, about 1-day lag, 60/min per org | Claude Code via Bedrock | ✅ (sub-paths 🟡) |
| Enterprise | members | members, groups | `read:members`, `read:rbac_groups` | — | — | ✅ |
| Team | file.claude_team_spend_csv | Settings → Analytics → Export spend report | owner exports it | user × model, ≤ 90 days, 1-day lag | — | ✅ |
| Team | otel.claude_code | Claude Code OTel export | customer configures it | per event | — | ✅ |

### OpenAI
| Plan | Adapter | Endpoint | Credential | Grain / lookback | Notes | Status |
|---|---|---|---|---|---|---|
| Platform API | platform_usage | `/v1/organization/usage/{type}` | Admin key, Read only or Restricted (Usage + Org Admin read), `expires_in_seconds` ≤ 90 days | 1m/1h/1d | `group_by` project, user, key, model | ✅ |
| Platform API | platform_costs | `/v1/organization/costs` | same | 1d, `limit` ≤ 180 | `user_id` + project may 400 | ✅ |
| Platform API | platform_identity | users, projects, project keys | same | — | — | ✅ |
| Platform API | spend_limit (mirror) | `/v1/organization/spend_limit`, project spend alerts | same | monthly | read only from Peek | ✅ |
| ChatGPT Enterprise | chatgpt_daily_usage | `api.chatgpt.com/v1/analytics/workspaces/{id}/usage` | workspace Admin key, `enterprise.analytics.usage.read`, Custom preset, expiry ≤ 90 days | UTC day, per user or workspace | `credits` and `cost_usd` kept separate; `estimated_cost_usd` is an estimate; missing token field means unavailable, not 0; re-fetch recent days | ✅ |
| ChatGPT Enterprise | file.chatgpt_workspace_csv | Admin Console → Usage → Export | analytics viewer / admin | ≤ 12 months | messages, not money | ✅ |
| ChatGPT Enterprise | chatgpt_compliance (opt-in) | `api.chatgpt.com/v1/compliance/…/logs` | Compliance key | JSONL files, 30-day retention | content | ✅ |
| ChatGPT Business | file.invoice + seat_inventory | — | — | monthly | no usage API or export | ❌ API |

### Cursor (Teams / Enterprise)
| Adapter | Endpoint | Credential | Grain / lookback | Notes | Status |
|---|---|---|---|---|---|
| cursor.billing_items | `GET /v2/teams/billing-items` | Team API key `read:*` (or `admin:*`), Basic auth | per event, credit or adjustment; ≤ 31-day window; 60/min | `chargeCategory` usage / credit / adjustment, `usageType` included / on_demand / credits / free, `principal`, `model`, `pricing.contracted`. **Non-Enterprise teams get `contracted = 0` for included usage**, so the pool cost must be allocated from the seat fee. Already close to FOCUS. | ✅ |
| cursor.usage_events | `POST /teams/filtered-usage-events` | Admin key `admin:*` | hourly aggregates; 60/min; poll ≤ hourly | `tokenUsage` (input, output, cache write/read), `totalCents`, `chargedCents` (includes the Cursor Token Rate), `product`, `kind` | ✅ |
| cursor.daily_usage | `/teams/daily-usage-data` | `admin:*` | daily, ≤ 30-day range | activity | ✅ |
| cursor.spend | `POST /teams/spend` | `admin:*` | current cycle | on-demand spend per user | ✅ |
| cursor.members | `/teams/members` | `admin:*` | — | identity | ✅ |
| cursor.spend_limit (mirror) | set and read per-user limits | `admin:*` | — | Peek reads only | ✅ |

### GitHub Copilot
| Adapter | Endpoint | Credential | Grain / lookback | Notes | Status |
|---|---|---|---|---|---|
| github.billing_usage | REST billing `/usage` (summarised) | enterprise or org admin token | daily, SKU, org, repo, cost centre; gross, discount, net | money, no user or model | 🟡 exact path to confirm per account type |
| file.github_ai_usage_csv | Billing → AI usage → export | admin | date × model × username, tokens + credits + amounts, ≤ 31 days | **web only** | ✅ |
| github.copilot_metrics | `GET /orgs/{org}/copilot/metrics/reports/users-28-day` (API version 2026-03-10) | org owner / enterprise admin | per user, `ai_credits_used` | metric, not billed | 🟡 |

## 3. Credential strategy after S0
| Provider | Preferred | Fallback | Why |
|---|---|---|---|
| Anthropic Console | **WIF**: the customer trusts Peek's OIDC issuer; a rule maps a JWT subject bound to that customer to an admin service account; tokens ≤ 1 h | Console Admin key, expiry ≤ 90 days | Nothing stored at Peek. The customer revokes by deleting the rule. Downside: `org:admin` is full admin, so the JWT `sub` must be unique per customer and the rule must match on it exactly. |
| Anthropic Enterprise | Enterprise key with only `read:analytics`, `read:members`, `read:rbac_groups` | — | Truly read-only scopes exist. |
| OpenAI Platform | Admin key, Read only, 90-day expiry | — | No federation option found. |
| ChatGPT Enterprise | Workspace Admin key, Custom: Enterprise analytics API Read only, 90-day expiry | — | Narrowest available. |
| Cursor | Team key with `read:*` for billing items | `admin:*` for usage events, spend and members | Ask Cursor whether `read:*` covers the other endpoints; until then two keys or one `admin:*`. |
| GitHub | Fine-grained token or GitHub App, billing read + Copilot metrics read | Classic token | 🟡 confirm the minimum scopes per endpoint. |

Keys that are stored still use the KMS envelope design. With WIF, Peek has to run its own **OIDC issuer**: keys rotated in KMS, a JWKS endpoint, and short-lived JWTs whose `sub` is `peek:customer:{org_id}`.

## Sources
- [ChatGPT analytics API migration guide](https://learn.chatgpt.com/docs/enterprise/analytics-api-migration) · [Analytics API](https://learn.chatgpt.com/docs/enterprise/analytics-api) · [ChatGPT Enterprise spend controls](https://openai.com/index/chatgpt-enterprise-spend-controls)
- [Compliance Logs Platform quickstart](https://developers.openai.com/cookbook/examples/chatgpt/compliance_api/logs_platform) · [Workspace analytics (Enterprise and Edu)](https://help.openai.com/en/articles/10875114-workspace-analytics-for-chatgpt-enterprise-and-edu)
- [OpenAI Admin APIs guide](https://developers.openai.com/api/docs/guides/admin-apis) · [Admin API keys reference](https://developers.openai.com/api/reference/resources/admin/subresources/organization/subresources/admin_api_keys) · [Admin and Audit Logs API help](https://help.openai.com/en/articles/9687866) · [IP allowlist](https://developers.openai.com/api/docs/guides/ip-allowlist) · [Vantage OpenAI setup](https://docs.vantage.sh/connecting_open_ai) · [CloudZero OpenAI setup](https://docs.cloudzero.com/docs/connecting-to-openai)
- [Anthropic Admin API keys and tokens](https://platform.claude.com/docs/en/manage-claude/admin-api-keys) · [WIF reference](https://platform.claude.com/docs/en/manage-claude/wif-reference) · [Usage and Cost API](https://platform.claude.com/docs/en/manage-claude/usage-cost-api)
- [Cursor Admin API](https://cursor.com/docs/account/teams/admin-api) · [Cursor API overview](https://cursor.com/docs/api)
- [GitHub billing reports reference](https://docs.github.com/en/billing/reference/billing-reports) · [Copilot per-user AI credits changelog](https://github.blog/changelog/2026-06-19-ai-credits-consumed-per-user-now-in-the-copilot-usage-metrics-api/)
