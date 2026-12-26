# CLAUDE.md — Peek

Guidance for Claude Code when working in this repository. Read this before making changes. Also read [AGENT.md](AGENT.md) (cohort-wide AI agent rules) and [DESIGN.md](DESIGN.md) (Straw Labs Genesis engineering/design standards) — this file covers what's specific to Peek.

## What Peek is

Peek is an **AI Gateway & Governance platform** for enterprises that call multiple LLM providers (OpenAI, Anthropic, Gemini, Azure OpenAI, AWS Bedrock, local inference). It sits in front of those providers and gives a company:

- **Spend visibility** — cost/token/latency telemetry per team, project, department, workflow, and customer.
- **Governance** — policies that block or flag requests (PII leakage, model restrictions, data residency), enforced both client-side (simulated) and in a real edge function.
- **Budgets** — per-team spend limits with alerting when exceeded.
- **Cost intelligence** — auto-generated recommendations ("move workflow X to a cheaper model") and outcome/ROI scoring per workflow.
- **Access control** — virtual API keys (`pk_live_...`) scoped to a team, used to authenticate calls into Peek's own gateway function.
- **Reporting** — CSV/PDF-style report generation and scheduled email delivery.
- **Integrations** — Slack/Teams alert channels, and stubs for Datadog/Jira/Snowflake/PagerDuty.
- **Ask Peek** — a chat drawer that answers questions about spend/policy/savings.

It's a Straw Labs Genesis Cohort 01 project; see AGENT.md for the cohort's active project list and shared conventions.

## Tech stack

- **Frontend**: React 19 + TypeScript, Vite 8, Tailwind CSS 4 (via `@tailwindcss/vite`), `lucide-react` icons + Material Symbols font.
- **Backend**: Supabase — Postgres (tables in `public` schema), Supabase Auth, Realtime, and Edge Functions (Deno).
- **No server framework** — this is a pure SPA talking directly to Supabase from the browser using the anon key. There is no Next.js here despite DESIGN.md listing it as the cohort default.

## Architecture

```
src/
  main.tsx                  — entry point
  App.tsx                   — auth gate, screen router (simple string-based switch, no react-router), invite/recovery hash handling
  context/StateContext.tsx  — THE app's data layer: all Supabase reads/writes, realtime subscriptions, optimistic updates, seeding
  lib/supabase.ts           — Supabase client (env: VITE_/NEXT_PUBLIC_ SUPABASE_URL / SUPABASE_ANON_KEY)
  components/               — one file per screen + shared chrome (Header, Sidebar, AskPeekDrawer)
supabase/
  functions/
    v1-chat-completions/    — real OpenAI-compatible gateway endpoint (auths virtual keys, runs policy checks, forwards to OpenAI, logs telemetry)
    invite-user/            — admin-privileged user invite/reset flow (uses service role key)
    send-report-email/      — Resend-based HTML email sender for scheduled reports
  migrations/                — ⚠️ see "Known gaps" below, currently NOT the source of truth
supabase_schema.sql          — ✅ actual source of truth for the DB schema (run this by hand against Supabase)
```

### Screens (registered in `App.tsx` / `Sidebar.tsx`)

`overview` · `spend` · `governance` · `intelligence` · `tba` (Token Benefit Analysis) · `reports` · `integrations` · `sandbox` (Proxy Playground) · `users` · `settings`

### State model (`StateContext.tsx`)

Single context provider wraps the whole app. On mount it:
1. Fetches all core tables in parallel (`providers`, `requests`, `policies`, `budgets`, `recommendations`, `outcomes`, `users`, `api_keys`).
2. **Auto-seeds any empty table** with hardcoded demo data (`SEED_PROVIDERS`, `SEED_POLICIES`, etc.) and, if `requests` is empty, generates ~900 fake historical telemetry rows via `generateSeedRequests()`. This means a fresh Supabase project self-populates with a demo org on first load — useful for demos, but means "empty" and "broken" look identical until you check `error`.
3. Opens one Supabase Realtime channel per table for live updates across clients.
4. Listens to `supabase.auth.onAuthStateChange` and auto-creates/promotes `public.users` rows to match the authenticated identity.

All mutations follow the same pattern: **optimistic local state update → Supabase write → rollback on error**. Follow this pattern for any new mutation you add; don't introduce a different one.

Everything is single-tenant in practice even though the schema has `org_id` — the app never filters queries by `org_id`, it just relies on `'org-default'` being the only org. Keep this in mind before adding multi-org UI.

### Gateway request flow

Two parallel implementations of the same policy logic exist and must be kept in sync when policy behavior changes:
- `StateContext.routeGatewayRequest()` — used by the in-app **Proxy Playground** (`ProxyPlaygroundScreen.tsx`), fully client-side/simulated.
- `supabase/functions/v1-chat-completions/index.ts` — the real HTTP endpoint external systems would call with a virtual key; it re-implements the same PII/model-restriction checks server-side and optionally forwards to the real OpenAI API if `OPENAI_API_KEY` is set as a function secret.

Both: regex-check for PII (email/card/SSN) → check model-restriction policy → compute cost from `PROVIDER_PRICING` → insert a `requests` row → update the team's `budgets.spent`.

### "Ask Peek" copilot

`AskPeekDrawer.tsx` is **keyword-matched canned responses over live local state**, not a real LLM call — despite the UI saying "Model: Claude 3.5 Sonnet (Enterprise Analyst)". Don't assume it calls out to Anthropic; if asked to make it "real," that means wiring it to an actual model (see Opportunities below).

## Environment variables

No `.env.example` exists yet. Based on `lib/supabase.ts` and the edge functions, a working setup needs:

```
VITE_SUPABASE_URL / NEXT_PUBLIC_SUPABASE_URL
VITE_SUPABASE_ANON_KEY / NEXT_PUBLIC_SUPABASE_ANON_KEY
```
(Vite is configured with `envPrefix: ['VITE_', 'NEXT_PUBLIC_']` in `vite.config.ts` — either prefix works client-side.)

Supabase Edge Function secrets (set via `supabase secrets set`, not in the repo):
```
SUPABASE_URL, SUPABASE_SERVICE_ROLE_KEY   — all three functions
SITE_URL / PUBLIC_SITE_URL                — invite-user, send-report-email (redirect links)
OPENAI_API_KEY                            — v1-chat-completions (optional upstream forwarding)
RESEND_API_KEY                            — send-report-email (required, function 500s without it)
```

## Commands

```bash
npm run dev       # vite dev server
npm run build     # tsc -b && vite build
npm run lint      # eslint .
npm run preview   # preview production build
```
There is no test runner configured (`test` at repo root is a stray file, not a suite — see Known gaps).

## Known gaps / things to be careful about

1. **`supabase/migrations/20240626180000_init_schema.sql` does not match reality.** It defines a completely different, UUID-keyed schema (`providers.id uuid`, a `profiles`/`projects`/`tasks`/`connections` structure) that has nothing to do with the app. The actual schema the app reads/writes is `supabase_schema.sql` at the repo root (text-keyed ids, `org_id` columns, the tables listed above). If you're setting up a new environment, run `supabase_schema.sql` directly — don't trust `supabase db push` against the migrations folder. This should be reconciled (delete/replace the stale migration) before anyone else relies on migrations.
2. **RLS is effectively disabled.** Every table has `for all using (true) with check (true)` — any holder of the anon key can read or write any row in any table, including `api_keys.key_hash`. There's no per-user or per-org authorization at the database layer; access control today is purely a client-side `currentUserRole` check (`Super Admin` / `Governance Manager` / `Viewer`) that a user can bypass by calling Supabase directly. Fine for an internal MVP demo, not fine to expose publicly or to real customer data.
3. **Hardcoded admin promotion.** `StateContext.tsx` (`isSuperAdminEmail` / `handleStatusTransition`) grants **Super Admin** to any email containing `"ammu"` or ending in `@peek.ai`, and to `authSession === null` (logged-out) by default. This is almost certainly leftover from development — worth confirming with the team before anyone else's `ammu*@...` email signs in, and before treating `currentUserRole` as trustworthy for anything sensitive.
4. **`test` at repo root** is a 5-byte stray file, not a test suite. There is no automated test coverage anywhere in the project.
5. **No `.env.example`.** New contributors have to reverse-engineer required env vars from `lib/supabase.ts` and the edge functions (now documented above — consider committing an `.env.example`).
6. **Client holds the anon key and does direct writes for everything**, including budget spend and telemetry rows normally seeded by the gateway. That's intentional for the demo/sandbox screens but means the "real" gateway (`v1-chat-completions`) and the client simulation can drift — see "Gateway request flow" above.
7. **README.md is still the stock Vite template.** It has no Peek-specific setup instructions.

## Opportunities (in rough priority order)

1. **Fix migrations vs. schema drift** (#1 above) — low effort, prevents a future contributor from bootstrapping a broken database.
2. **Turn on real RLS**, scoped by `org_id` and Supabase Auth `uid()`, especially for `api_keys` (key hashes shouldn't be client-readable at all) and `users`/`budgets` (writes should require Governance Manager/Super Admin). Pair with moving privileged mutations (role changes, budget limits) into edge functions using the service role key instead of direct client writes.
3. **Remove or gate the hardcoded admin-email logic** (#3 above) behind an explicit allowlist config, not a substring match on email.
4. **Make "Ask Peek" a real LLM call** — pipe the same live `requests`/`recommendations`/`policies` context into an actual model call (e.g. via a new edge function) instead of keyword matching. This is the most visible "fake it" surface in the product.
5. **Unify the two gateway implementations.** Extract the shared policy-check + pricing logic (PII regexes, model restriction, `PROVIDER_PRICING`) into one module consumed by both `StateContext.routeGatewayRequest` and `v1-chat-completions`, so policy changes don't need to be made twice.
6. **Add automated tests.** Nothing currently verifies the policy engine, cost calculations, or budget rollover — these are exactly the kind of pure functions (`generateSeedRequests`, the PII/model-restriction checks, `PROVIDER_PRICING` math) that are cheap to unit test and easy to silently break.
7. **Real multi-tenancy** if this is meant to serve more than one organization — right now `org_id` exists in every table but is never read from context/auth, only ever written as `'org-default'`.
8. **Commit `.env.example`** and a short "Getting Started" section in README.md (Supabase project setup, running `supabase_schema.sql`, required secrets for edge functions).
9. **Expand provider coverage in the real gateway** — `v1-chat-completions` only forwards to OpenAI; Anthropic/Gemini/Azure/Bedrock requests are logged but never actually proxied upstream.

## Conventions to follow when editing

- Match `AGENT.md`: smallest effective change, no giant rewrites, keep docs in sync with behavior.
- Any new state mutation goes in `StateContext.tsx` following the existing optimistic-update-then-rollback pattern.
- New screens go in `src/components/`, get registered in `Sidebar.tsx`'s nav array and `App.tsx`'s `renderScreen()` switch.
- Styling uses Tailwind utility classes plus CSS custom properties defined in `src/index.css` (Material 3–style token names: `--color-primary`, `--color-surface-container`, etc.) — reuse these tokens instead of introducing new hex colors.
- Icons: Material Symbols (`<span className="material-symbols-outlined">name</span>`) for most UI, `lucide-react` where already used.
