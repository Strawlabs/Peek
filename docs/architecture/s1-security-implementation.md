# S1 implementation plan: security foundation

**Goal:** no customer data or credential enters Peek until tenants are truly isolated and roles are enforced by the database, not the browser.

**Exit gate (from the execution plan):** for every table, cross-tenant reads and writes fail; editing `user_metadata.org_id` changes nothing; CI is green.

## What the code does today (verified 2026-11-30)

| # | Finding | Where |
|---|---|---|
| F1 | The `allow_authenticated` policies (`auth.uid() IS NOT NULL`) were never dropped. Postgres ORs permissive policies together, so **any logged-in user can read and write every tenant's rows**. | `20240626180000_init_schema.sql:116-124` |
| F2 | `anon` has full CRUD grants, and `get_my_org_id()` falls back to `'org-default'`, so **people who aren't logged in can read and write `org-default` data**. | `init_schema.sql:127`, `org_rls_fix.sql:103-113`, `ai_usage_intelligence.sql:41` |
| F3 | `get_my_org_id()` trusts `user_metadata.org_id`, which users can change themselves through `auth.updateUser`. | `org_rls_fix.sql:109` |
| F4 | The browser decides org and role:<br>• `currentOrgId` comes from `localStorage`<br>• orgs are created with `Math.random` IDs<br>• new users give themselves **Super Admin**<br>• emails containing `ammu` or ending `@peek.ai` are forced to Super Admin<br>• a logged-out user (empty email) is treated as Super Admin | `StateContext.tsx:440-489, 904-981` |
| F5 | Virtual keys:<br>• made in the browser with `Math.random`<br>• the stored "hash" is 8 characters of the secret itself<br>• the proxy checks `sha256` + an 11-character prefix, so UI keys never authenticate<br>• keys are cached in `localStorage` | `StateContext.tsx:1121-1165`, `v1-chat-completions/index.ts:39-85` |
| F6 | The proxy treats a missing or non-`pk_live_` key as tenant `org-default`. | `v1-chat-completions/index.ts:62-65` |
| F7 | `invite-user` uses the service role, trusts `org_id` from the request body, never checks who is calling, and returns stack traces. | `invite-user/index.ts` |
| F8 | Third-party secrets (Datadog, Jira, Snowflake, PagerDuty, Slack and Teams webhooks) are saved in plaintext in `localStorage`. (The forms were removed on 2026-12-26: they were simulated. Old browser copies are deleted on load.) | `StateContext.tsx:504-566` |
| F9 | The UI claims "envelope encryption", an "HSM" and an "encrypted vault", but no encryption exists. | `ProviderConnectionWizard.tsx`, `IntegrationsScreen.tsx` |
| F10 | Prompt and response text are stored in plaintext. The reports screen puts `r.prompt` into HTML without escaping it (XSS). | `v1-chat-completions`, `ReportsScreen.tsx:446` |
| F11 | `budgets` uses `team` alone as its primary key, so two orgs can't both have a team named "Engineering". Budget spend is a read-modify-write race. | schema, `v1-chat-completions/index.ts:226-236` |
| F12 | CI never runs the migrations or any database test. | `.github/workflows/ci.yml` |

## Design

**Membership is the source of truth.** A new `org_members(org_id, user_id, role)` table. Every RLS policy goes through two `SECURITY DEFINER` helpers:
- `is_org_member(org_id)`
- `has_org_role(org_id, roles[])`

The helpers read `org_members` for `auth.uid()`. They never read JWT metadata, and never fall back to a default org. A user can belong to several orgs, and the browser can only show orgs where a membership row exists.

**Roles:**

| Role | UI label | Can do |
|---|---|---|
| `owner` | Super Admin | everything, including membership |
| `admin` | Super Admin | everything except removing owners |
| `analyst` | Governance Manager | read; act on recommendations; send simulated requests |
| `viewer` | Viewer | read only |

**Writes that must not be done directly go through RPCs**, all `SECURITY DEFINER`, each checking the caller's role and doing its own inserts:
- `create_organization(name)`: makes the caller owner of a new org.
- `create_virtual_key(org, team, name)`: generates a cryptographically random key with `pgcrypto`, stores only `sha256`, and returns the key once.
- `claim_my_profile()`: when an invited user logs in, marks their pending `users` row active.
- `increment_budget_spent(org, team, amount)`: atomic; service role only.

**Who may do what:**
- `anon` has **no** table privileges.
- `authenticated` keeps table privileges, but RLS decides each row.
- `org_members` can be read by members of the same org and can't be written directly.

## Work items

### A. Migration `supabase/migrations/20261201000000_tenant_isolation.sql`
1. Ensure `pgcrypto` exists in the `extensions` schema.
2. Backfill `organizations` with every `org_id` the data tables use. Make `org_id` `NOT NULL`, drop the `'org-default'` default, and add foreign keys to `organizations(id) ON DELETE CASCADE`.
3. Create `org_members`. Backfill it from `public.users` rows whose `id` is a real `auth.users` id. Role mapping: Super Admin → owner, Admin → admin, Viewer → viewer, anything else → analyst.
4. Add the helper functions. Redefine `get_my_org_id()` as the caller's earliest membership (no metadata, no default), kept for compatibility.
5. Drop **every** existing policy on `public` tables in a loop, then create policies per table from the role matrix.
6. `REVOKE ALL` from `anon` on tables, sequences and functions in `public`, and change default privileges the same way.
7. `budgets` primary key becomes `(org_id, team)`.
8. `api_keys.key_hash` gets a unique index. There's no direct insert policy, so keys can only be created through the RPC.
9. `requests.prompt` and `requests.response` become nullable.
10. Add the RPCs listed above.

### B. Edge functions
- **`v1-chat-completions`:**
  - require a valid `pk_live_` key, otherwise 401 (no `org-default`)
  - look up the key by `key_hash` only
  - stop storing prompt and response text; store `null` and keep the PII and policy status
  - use `increment_budget_spent` for budget spend
- **`invite-user`:**
  - require the caller's JWT and check `owner`/`admin` on the target org
  - require `org_id`
  - write the invitee's `org_members` row
  - return no stack traces

### C. Client (`src/`)
- Load organizations and the caller's role from `org_members` joined to `organizations`. `localStorage` only remembers which org was last selected, and only if a membership for it exists.
- Remove the email-based Super Admin rules. The default role is `Viewer`, and when logged out there is no role.
- First login with no membership calls `create_organization`. An invited user calls `claim_my_profile`.
- Virtual keys use the RPC, with no `localStorage` copy. The raw key is shown once.
- Strip secret fields (API keys, tokens, passwords, routing keys, webhook URLs) before writing anything to `localStorage`.
- Remove the false encryption claims from the UI. Say plainly that provider keys aren't stored yet.
- Escape values in the report HTML, and handle `null` prompts.
- Scope budget updates with `.eq('org_id', currentOrgId)`.

### D. Tests
- **pgTAP** `supabase/tests/database/tenant_isolation.test.sql`:
  - two orgs and four users
  - cross-tenant select, insert, update and delete on every table
  - `anon` has no privileges
  - a spoofed `user_metadata.org_id` has no effect
  - a viewer can't write
  - an outsider can't call `create_virtual_key`
  - the stored hash equals `sha256(returned key)`
  - a user can't add themselves to `org_members`
- **Vitest:** role mapping and secret-stripping helpers.

### E. CI
- New job `supabase-db-tests`: `supabase db start`, then `supabase test db`. These need Docker, so they run on GitHub runners only.

## Rollout (production)
This migration **changes who can see what**. Users without a membership row lose access until they're backfilled or invited. Order:
1. Back up the database.
2. Apply the migration to staging and run the pgTAP suite there.
3. In staging, sign in as each real user and confirm their org and role.
4. Apply to production. Deploy `v1-chat-completions` and `invite-user` at the same time, then deploy the web app.
5. **Re-issue all virtual keys.** Old keys can't be verified, because their stored hash was never a hash.

## Not in S1
- KMS, HPKE intake and the ingestion worker (S6/S7).
- The new billing tables (S3).
- Removing seed and demo data generation (it stays, but only admins can write the seeds).
