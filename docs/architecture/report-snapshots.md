# FinOps report snapshots, PDF and emailed link (Phase 1 W4.5)

Spec: target architecture v3.2.1 §3.3 (split snapshot) and §4 (report), plan W4.5.
Code: `supabase/migrations/20270110000000_report_snapshots.sql`,
`supabase/functions/report-link-email/`, `supabase/functions/_shared/reportLink.ts`,
`src/lib/finopsPdf.ts`, the snapshot parts of `src/components/FinopsReportScreen.tsx`.
Tests: `supabase/tests/database/report_snapshots.test.sql` (29), `src/test/reportSnapshots.test.ts` (13).

## What a snapshot is

An owner or admin saves the report they are looking at (**Save snapshot** on the AI
FinOps report). `finops_snapshot_create(org, from, to)` builds `finops_report` once
more and stores it in two parts:

| Part | Table | Holds | Changes |
|---|---|---|---|
| Core | `report_snapshot` (`kind = 'finops'`) | the report JSON, `alloc_epoch`, `currency`, `persons_total`, `content_hash = sha256(report::text)` | never (`reject_mutation` trigger) |
| Person detail | `report_snapshot_person_line`, `report_snapshot_person_detail` | one line per person (`person_id`, amount), its own hash, an erasure count | only under `peek.erasure = 'on'` (W5.2) |

The core has **no person data**:

- The person breakdown is reduced to two lines, `People` (= `persons_total`) and `Unattributed`.
- Each invoice's `variance_owner` (often an email) becomes `has_variance_owner`. The owner is read live from `invoice_reconciliation` at that revision.

So erasing a person never touches the core or its hash. The person lines are merged into one `erased_person` line, the detail hash is recomputed, and the lines still add up to `persons_total`. Labels are resolved when read, so an erased person reads "Erased person".

API key labels can contain a name chosen by the customer (for example "pat-laptop"). The spec allows this: they are key labels, not person records.

### Epoch and supersession

- The snapshot records the allocation epoch it was built at, along with the frozen JSON. That is what "pinned" means here.
- A later allocation run or a fact revision changes the live report but not the snapshot.
- Saving again for the same period creates a new snapshot that `supersedes_id` the previous one. The old one is kept and is marked superseded in the list and when opened.
- Re-running a report *as of* an older epoch is Phase 2. It needs fact revisions to be read as of a date.

### Reading

`finops_snapshot(org, id)` (any member) returns:

- the core
- `core_hash_ok`, `person_hash_ok` and `persons_total_ok`
- the labelled person lines
- the live variance owners
- `superseded_by`

The screen shows "Figures verified against their fingerprint" or a warning that says which part failed. `finops_snapshots(org)` lists the snapshots.

## PDF

- **Download PDF** builds the file in the browser from the snapshot as read. It uses `pdf-lib` (MIT, new dependency), loaded only on click.
- The PDF carries the snapshot id and the core fingerprint, so a printed copy can be matched to the saved snapshot.
- `pdfModel` (tested) lays out the content; `renderPdf` draws A4 pages with the standard Helvetica fonts.
- **Limit:** the standard fonts cover Windows-1252 only, so other characters (for example CJK names) print as `?`. Embedding a Unicode font is a follow-up if a pilot needs it.

## Emailed link

**Email link** (owner or admin) picks recipients from `report_share_candidates(org)`, which lists members only. It then calls the `report-link-email` function:

1. `report_share(org, snapshot, recipients)` runs **as the caller**. It checks the role, that the snapshot belongs to the org, and that there are 1–50 recipients who are all members (otherwise 22023). It queues one `report_delivery` each, audits `report.link_shared`, and returns the addresses.
2. Each email holds only the org name, the period and the link `PEEK_APP_URL/?report=<id>`. It contains **no figures**. Opening the link needs sign-in as a member, so a forwarded email shows nothing.
3. The function records each outcome with `report_delivery_mark`, which only the service role can call.

| Setting | Effect |
|---|---|
| `PEEK_APP_URL` | Base of the link. Taken only from the server's settings, never from the request, and must be https (or http on localhost). If missing, deliveries are `not_sent: app URL not configured`. |
| `RESEND_API_KEY` + `REPORT_EMAIL_FROM` | If both are set, emails are sent through Resend. If either is missing, deliveries are `not_sent: no email provider configured` and the screen offers the link to copy. |

The email provider has not been chosen yet. Resend is wired in only because the repo already used it, and replacing it means changing `resendSender`.

**Copy link** copies the same `?report=` address. The app opens the snapshot from it after sign-in. If the snapshot belongs to another of the user's organizations, the screen asks them to switch to that organization first.

## Gaps

- Live sending has not been exercised: no provider key is configured locally.
- The older `send-report-email` function (Reports screen) was made links-only, members-only and owner/admin-only in the W5.5 security pass (`docs/architecture/security-pass-w5.md`).
- Older pilot snapshots (`kind = 'pilot'`) still hold emails in `idle_seats`. Erasure handles them in W5.2.
- Opening a link for another organization does not switch organizations automatically.
