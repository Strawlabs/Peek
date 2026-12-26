# Upgrading the hosted database

Merging to `main` runs the migrations on the hosted Supabase project. Every deployment since 2026-08-15 has failed there. This is how to upgrade it without losing a row.

**Status, 2026-12-26: rehearsed on a reconstruction, not on the hosted project.** Nobody working on this has had access to it yet.

## What is wrong

| Blocker | Stops at | Fixed by |
|---|---|---|
| `organizations.id` is uuid; the migrations use text | `20260730000001` | `20260729000000_hosted_legacy_ids.sql` |
| Old tables reference `users`, whose primary key is replaced | `20261201000000` | the same migration |
| Seven unused tables keep client permissions that row security refuses | nothing; a rule in our tests | `20270123000000_legacy_table_grants.sql` |

Both migrations do nothing on a database built from the current files.

## How sure we are of the structure

The reconstruction is the June 26 schema (`502e6f2:supabase_schema.sql`, run by hand) followed by the August 5, 11 and 15 deployments. Replaying them gives the same three errors, at the same statements, that Supabase reported on GitHub. Anything changed by hand that did not affect those errors would not show, so step 2 below is required.

## Rehearse

```bash
scripts/rehearse-hosted-upgrade.sh
```

About a minute, on a separate throwaway database. It checks that every legacy row is unchanged and runs all database tests on the result. `--keep` leaves the database on port 55322.

## Upgrade

1. **Back up.** Confirm a recent backup exists, and take a separate dump ([restore-drill.md](restore-drill.md)). Uploaded files are not in it.
2. **Check the real structure**, read-only: `psql "$HOSTED_DB_URL" -f scripts/hosted-precheck.sql`. Keep the output and the connection string out of the repository.
   - Compare parts 1 to 5 with the reconstruction. If anything differs, change the rehearsal to match and run it again before going on.
   - **Part 6 lists who gets access, and as what.** `20261201000000` turns rows of the old `users` table into memberships, and "Super Admin" becomes owner. Correct or remove every row that nobody can vouch for before upgrading, and check again right before the merge.
3. **Rehearse on a copy of the real data** if the plan allows restoring to a new project. Scheduled jobs start at once in such a copy: read [restore-drill.md](restore-drill.md) first.
4. **Agree a time** and stop people using the app. From the first migration until the last, access is refused.
5. **Set the hosted sign-in settings** ([hosted-sign-in.md](hosted-sign-in.md)).
6. **Merge**, with approval. Watch the Supabase check on the merge commit.
7. **Afterwards:** row counts match part 3; `SELECT * FROM public.restore_setup()` says `ok`; memberships match what was agreed; sign in and open the app.

Each migration is its own transaction. If one fails, it is undone, the earlier ones stay and access remains refused. Fix it and deploy again, or restore the backup.

## What changes for existing data

- Every row stays. Legacy rows have no organization, so they go into one called `org-default`; rename it.
- `requests` rows are kept, including their stored prompts and responses.
- Old virtual keys are switched off if their stored hash is not a real one. They never worked.
- The links from `organizations.owner_id`, `profiles`, `connections` and `notifications` to `users` are no longer enforced. The values stay.
- An existing organization gets no members, so nobody can open it until someone is added. The rehearsal lists these.
- The seven unused tables stay, without client access. Rows in them are not covered by erasure, and a project that has tasks blocks deleting its organization. If the pre-check shows they are empty, drop them.
