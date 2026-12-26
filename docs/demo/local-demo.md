# Local demo: S3 file-first pilot

This runs the whole pilot on your machine: local Supabase (Docker via OrbStack), the `pilot-import` edge function, and the web app. Every file is made up (`src/test/fixtures/pilot/`).

## 1. Start Supabase
Needs the Supabase CLI and a running Docker engine (OrbStack is fine).

```bash
supabase start
```

```bash
supabase db reset
```

`db reset` applies every migration and then `supabase/seed.sql`, which creates:
- the demo sign-in below
- the org **Acme (pilot demo)**, with the demo user as owner
- the seven-person people list
- no invoices or usage: the October 2026 pilot period starts empty

## 2. Serve the edge functions
Create `supabase/functions/.env` (git-ignored). It points `anthropic-sync` at the local Anthropic stand-in:

```
ANTHROPIC_API_BASE=http://kong:8000/functions/v1/anthropic-mock
PEEK_ANTHROPIC_MOCK=1
```

Never set these in a deployed project.

To try **Keep connected** (stored, encrypted keys), create a local key-encryption key first. It adds three lines to that file and writes the private half to `services/ingestion-worker/.env.local`; both are git-ignored:

```bash
node scripts/dev-kek.mjs
```

In a second terminal:

```bash
supabase functions serve --env-file supabase/functions/.env
```

Recent CLIs serve every function and don't take a function name.

## 3. Point the app at local Supabase
`supabase status` prints the local API URL and anon key. Put them in `.env.local` (git-ignored):

```
NEXT_PUBLIC_SUPABASE_URL=http://127.0.0.1:54321
NEXT_PUBLIC_SUPABASE_ANON_KEY=<anon key from supabase status>
```

```bash
npm run dev
```

## 4. Sign in
Use the app's own login form:

| | |
|---|---|
| Email | `demo.owner@acme.test` |
| Password | `peek-demo-pilot` |

This account exists only in the local seed. Never create it on a hosted project.

There is no public sign-up: add anyone else by inviting them under Users & Permissions. Local emails (confirmations, invitations, resets) go to the test mailbox at http://127.0.0.1:54324, not to real inboxes. If sign-in behaves differently from `supabase/config.toml`, run `supabase stop` and `supabase start` once: settings load only at start, and the data is kept.

## 5. Upload the fixtures, invoices first
Open **Data sources → Upload files**, pick each source type and upload, in this order (the page preselects the next missing one):

1. **Invoices:** `invoices_2026-10.csv`. Two invoices, Anthropic 1,290.00 and OpenAI 100.00.
2. **Subscription seats** (optional in general; the demo uses them): `seat_inventory_2026-10.csv`. Nine seats. The `.xlsx` version only has two rows, and shows that spreadsheets load too.
3. **Claude Team spend:** `claude_team_spend_2026-10.csv`. One user (`contractor@other.test`) is not in the people list and shows up under *Unmatched identities*.
4. **ChatGPT workspace:** `chatgpt_workspace_users_2026-10.csv`.

Things worth trying:
- Upload a usage file before the invoices: it is refused ("load … invoices first").
- Upload the same file twice: it comes back as `duplicate`.
- Upload a file under the wrong source type: you get the header and schema errors.

## 5b. Connect Anthropic (simulated)
Open **Data sources → Anthropic**. The period defaults to the loaded invoices' period, 2026-10-01 to 2026-10-31. These keys only work against the local mock:

| Key | What it simulates |
|---|---|
| `sk-ant-admin01-demo-console` | A Claude Console org: the Platform team's "search" key spends $1,000.00 in October (list $1,250.00), matching the invoice's API line. Bob also uses Claude Code through the API. |
| `sk-ant-api01-demo-enterprise` | A Claude Enterprise org: seat usage by Alice, Bob, Dave and the contractor, plus daily activity and seat summaries. |
| `sk-ant-admin01-demo-noscope` | A key without analytics access. **Test connection** explains which scope is missing and saves nothing. |

For a realistic size, two keys answer for **Meridian**, an invented company with 120 people, 11 API keys and usage from September 2026 on (`supabase/functions/_shared/anthropic/mockLarge.ts` lists the patterns planted in it):

| Key | What it simulates |
|---|---|
| `sk-ant-admin01-demo-console-xl` | Its Claude Console org: about $18,000 to $20,000 a month |
| `sk-ant-api01-demo-enterprise-xl` | Its Claude Enterprise org: 120 seats, 17 of them never used |

Load it in a workspace of its own (**Admin → Organizations**), with the files in `src/test/fixtures/large/`: both invoice files, the seat list, then ChatGPT usage. The invoices agree with what the mock reports. Syncing three months of the Enterprise org by hand takes about two minutes. After changing the generator, rebuild the files with `node scripts/make-large-demo-files.ts`.

Steps:
1. Click **Test connection**, then **Sync usage and cost**.
2. Sync the same period again: it reports **unchanged**.
3. If you loaded the Claude Team spend export first, the Enterprise sync supersedes those rows for the same day and person, so tokens aren't counted twice.

The Enterprise sync takes about 40 seconds, because it stays under Anthropic's 60 requests a minute.

## 5b-2. Background refresh with the worker (optional)

After **Keep connected**, the key is stored and its history is queued. The local database plans refreshes every 5 minutes (`pg_cron`); the worker runs them. Start it once and leave it running (needs Docker and `node scripts/dev-kek.mjs` from step 2):

```bash
scripts/dev-worker.sh up
```

It restarts with Docker until you stop it. Follow it, check the queue, or stop it with:

```bash
scripts/dev-worker.sh logs
```

```bash
scripts/dev-worker.sh status
```

```bash
scripts/dev-worker.sh down
```

On the Anthropic screen you'll see:
- the history loading;
- **Sync now** finishing within about 15 seconds;
- the scheduled refresh running at each slot (Console every 6 hours, 00/06/12/18 UTC).

Evidence lands in `services/ingestion-worker/.evidence/` (git-ignored). The worker's password `peek-local-worker` exists only in the local seed.

**With a real Anthropic key.** By default the worker and the edge functions call the local Anthropic mock. To use a real Admin key instead:
1. Comment out `ANTHROPIC_API_BASE` in `supabase/functions/.env` and restart `supabase functions serve`.
2. Run `scripts/dev-worker.sh up --real`.
3. Store the key with **Keep connected**.

The key is still sealed with the local key-encryption key, not Cloud KMS, so this is for trying the flow only.

## 5c. Spend overview before the invoice (optional)
To see early figures, start from a fresh `supabase db reset` and change the order:
1. **Anthropic:** sync `sk-ant-admin01-demo-console` for 2026-10-01 to 2026-10-31.
2. **Upload files → Subscription seats:** the seat file loads without an invoice.
3. **Verify → Spend overview**, month October 2026:
   - **Provisional** usage of $1,000.00, from the cost API.
   - **Estimated** seats, not priced yet.
4. **Add price:** for example $30 for Anthropic `claude_app` Enterprise, basis *contract*, with a source note. The seats become **Estimated** and the snapshot list keeps both versions.
5. **Upload files → Invoices:** the overview now shows billed lines only ($1,290.00 for Anthropic), and *Early view against the invoice* records the difference for each category.

See [early-spend-view.md](../architecture/early-spend-view.md) for the rules.

## 6. Build the report
Open **Verify → Spend verification**, enter the business outcome ("tickets resolved", 400) and click **Run verification**. The period defaults to the invoices' period, 2026-10-01 to 2026-10-31, and a blank team means the whole org. You should see:
- **Totals:** invoice total 1,390.00, and charges 1,390.00, which match to the cent.
- **Unassigned:** 12.2%, made of 140.00 of tax plus the unmatched contractor's share of the Claude seats.
- **Conservation checks:** all three pass.
- **Breakdowns:** by vendor, by model maker, by team (Platform 1,000, Engineering 170, Sales 50) and by tool.
- **Idle seats:** Carol on both tools, Erin on Claude, and Gina on ChatGPT (an explicit zero). Dave isn't listed, because his usage row has no token counts, which means unknown rather than zero.
- **Unit metric:** marginal 2.50 per ticket, fully loaded 3.475 per ticket.

Each run stores a new immutable snapshot. Pick an older one from the dropdown at the top right. Members who aren't owners or admins can view snapshots but can't run them.

## Start again

```bash
supabase db reset
```
