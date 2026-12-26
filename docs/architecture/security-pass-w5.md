# W5.5 security pass (2026-12-08)

The Phase 1 plan's W5.5 scope:
- RLS pgTAP for every new table
- secret-scan patterns
- redaction tests
- a security review of the ingestion worker and the credential intake function

This document records what was checked, what was found and fixed, and what is still open.

## 1. Database: a baseline over the whole schema

`supabase/tests/database/security_baseline.test.sql` checks structural rules over **every** table, view and function in `public`. A new migration that misses one fails CI. The per-feature test files cover tenant-by-tenant behaviour.

| Rule | Status before W5.5 |
|---|---|
| RLS on every table | Met |
| No anon privilege on any table or view | Met |
| No TRUNCATE, REFERENCES or TRIGGER for client roles | **Failed: 28 tables.** Fixed in `20270114000000_security_hardening.sql`. |
| A table with no policy grants nothing to `authenticated` (`connector_credential`, `erasure_suppression`, `tenant_deletion`) | Met |
| Every policy is for `authenticated`, and on an org table it checks `is_org_member` or `has_org_role` of the row's `org_id` | Met |
| An allow-all policy only *reads* a global reference table (one with no `org_id`) | Met: models, prices, dimensions, FX, cadence |
| Every view is `security_invoker` | Met |
| Every SECURITY DEFINER function pins `search_path` | Met |
| No SECURITY DEFINER function is executable by anon | **Failed: 6 trigger functions.** Fixed. |
| The service-only W5 functions are closed to `authenticated` | Met |
| Every storage bucket is private | Met |

About the TRUNCATE finding:
- TRUNCATE ignores RLS.
- PostgREST cannot issue TRUNCATE, so it was not reachable through the API. It was still a grant that no client needs.
- All 1,085 DB tests pass after the revoke.

## 2. `send-report-email`: fixed

Before this change, anyone with the public anon key could make Peek's email account send any of the following:
- any title, unescaped HTML
- any figures
- a link to any site

to **any address**. The anon key is accepted by the gateway's `verify_jwt`. That made it an open relay and a phishing vector, and it broke v3.1 §6.3 (notifications are links only).

Now:
- The caller must be signed in and an owner or admin of `org_id`. The database checks this through `report_share_candidates`.
- The recipient must be a member of that organization.
- The email holds the organization's name, a **fixed** title chosen by `report_id`, and `PEEK_APP_URL`.
  - Nothing else from the request reaches it.
  - The name is HTML-escaped and kept on one line.
- Provider errors are not echoed back, and each send is audited (`report.notice_emailed`, with the recipient's user id).

Code: `_shared/scheduledNotice.ts` (pure, tested) and `send-report-email/index.ts`. The Reports screen sends only `{org_id, report_id, to}`.

Live check on the local stack:

| Request | Response |
|---|---|
| Anon key | 401 |
| Non-member recipient | 422 |
| Unknown report | 400 |
| An org the caller doesn't belong to | 403 |
| Member recipient | 503 "no email provider configured" (no provider is chosen yet) |

The app shows the server's message.

## 3. Secrets: one redactor, one scan

`_shared/redact.ts` holds one list of credential shapes:
- Anthropic, OpenAI, Cursor, Peek virtual keys
- Resend, Supabase secret keys
- AWS, GitHub and Google keys
- PEM private keys

It is used in two places:
- **`redactSecrets`**: the Anthropic client's error text and every log line and stored error from the worker. Before, the client and the worker each had their own narrower regexes. On top of the key shapes it masks bearer tokens, api-key, authorization and password fields, and JWTs.
- **Repository scan** (`src/test/security/redaction.test.ts`): it reads every tracked file and fails if any holds a real-key shape. It runs in the existing CI test job. The older grep step in `ci.yml` only covered `src/` and `supabase/`, so it stays as a second check.

The tests also cover:
- every shape is masked, and the masking is idempotent
- JSON log lines stay parseable
- ids and hashes are left alone
- short fixtures and masked fingerprints are not flagged

## 4. Review: credential intake (`credential-intake`)

| Area | Finding |
|---|---|
| AuthN | JWT verified with `getUser` before anything else. Re-authentication within 5 minutes (amr) is checked here and again in the database. |
| AuthZ | Owner or admin role is read from `org_members`, never from token metadata. The `credential_store` and `credential_revoke` RPCs check it again. |
| Secret handling | Sealed with the public key-encryption key only; this function cannot decrypt. The value is never logged or returned. The length and whitespace checks stop header injection. |
| Errors | Anthropic error text is replaced by fixed hints. Unexpected errors log a fixed string. |
| KEK | A local KEK is refused unless `PEEK_ALLOW_LOCAL_KEK=1`. |
| **Fixed** | The Anthropic base URL (`ANTHROPIC_API_BASE`) was used as given, so a misconfiguration could send a customer's key over plain http. `checkedBaseUrl` now requires https, or http only to a local development host. It also rejects credentials, a query or a fragment in the base. The worker uses the same client. |
| Open (low) | No rate limit. An owner or admin could use the probe to test whether arbitrary Anthropic keys are valid. Suggest a per-org limit when the worker host is chosen. |

## 5. Review: ingestion worker (`services/ingestion-worker`)

| Area | Finding |
|---|---|
| Database role | `peek_ingest_worker` has no table privileges. Every write runs inside `worker_begin(task)`, which binds the transaction to the leased task's org. RPC names and argument names come from an allowlist, and values are bound parameters. |
| Secret handling | The key is decrypted per task, kept in that task's scope, and never logged. A JS string cannot be zeroed; that is accepted and documented. |
| Logs | Every line goes through `scrub`, which is now the shared redactor. Fields are ids and counts. |
| Evidence | The path is validated (`checkPath`). Writes are write-once (`ifGenerationMatch=0`, `createNew`). |
| Health endpoint | Only `/healthz`, which says ok or stale. |
| Open (low) | The Docker `CMD` grants Deno `--allow-net`, `--allow-read` and `--allow-env` without a scope. Narrow them once the hosts are known: the Anthropic API, Cloud Storage, KMS, the metadata server, and the database host from the cloud decision. They can't be fixed now without guessing hosts. |
| Open (low) | Database error messages stored on a failed task can include values from the failing row. Keys are scrubbed; other values are not. |

## 6. Regression found during the pass (W4.5)

FinOps snapshots share `report_snapshot` with pilot reports (`kind`). Three readers did not filter by kind:
- the Overview
- the Pilot report screen
- the setup progress check

Once a FinOps snapshot was the newest, the Overview crashed and rendered blank.

`build_pilot_report` had the same problem: it chose `supersedes_id` from either kind.

Fixed:
- The readers now filter `kind = 'pilot'`.
- `20270115000000_pilot_snapshot_lineage.sql` adds the same filter to `build_pilot_report`.
- A pgTAP case in `pilot_ledger.test.sql` covers it.

## Still open (not W5.5 code)
- **Edge function logs:** `invite-user` and `v1-chat-completions` log raw database error messages, which can contain emails. Redaction covers keys, not personal data. Adopt a structured logger per function when they are next touched.
- **`/security-review`:** the formal skill run is left to the reviewer on these PRs. This document is the manual review.
- **Infrastructure blockers:** KMS, the write-once ledger and the cell (see `docs/runbooks/cell-setup.md`).
