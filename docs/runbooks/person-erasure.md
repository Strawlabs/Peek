# Runbook: erase a person (DSAR)

**Status: not for production.** The steps below must stay disabled until all of these are true:

- legal review is done
- the KMS tombstone key and the write-once ledger exist (W5.1)
- re-ingestion suppression is in place

See `docs/architecture/person-erasure.md`.

## Before

1. Receive the instruction from the controller (the customer) and record its reference. It becomes `controller_ref`.
2. Find the person's id. Look up the email under Key ownership → People, or use the `person_directory` view.
3. Confirm the requester is an **owner** of the organization. Only an owner can call the function.

## Run

```bash
curl -s -X POST "$SUPABASE_URL/functions/v1/person-erasure" \
  -H "Authorization: Bearer $OWNER_ACCESS_TOKEN" -H "apikey: $ANON_KEY" -H 'Content-Type: application/json' \
  --data '{"org_id":"<org>","person_id":"<uuid>","controller_ref":"<reference>"}'
```

The response is the **deletion certificate**. Send it to the controller and file it with the request.

## If it fails

| Response | Meaning | Action |
|---|---|---|
| 503 not enabled | The deployment has erasure off | Expected in production until the gates above are met |
| 403 / 404 | Not an owner, or no such person | Check the org and the person id |
| 422 `no_identifiers` | The person has no email or provider id to hash | Add the identifier, or escalate: a restore could not find this person again |
| 500 `ledger` | The tombstone could not be written | Nothing was erased; retry later |
| 500 `erase` with `erasure incomplete: identifiers remain in …` | The self-check found the identifier in a column the procedure does not clean (often free text) | Nothing was erased in the database, but **the tombstone is in the ledger**. Remove the identifier from the named table and column, then rerun. Any restore replay will also complete it. |

## After

- `erasure_request` holds the counts (owners and admins can read it). The audit trail holds `person.erased`.
- `audit_events_with_identifier > 0` means older audit entries still contain the identifier. They are hash-chained and are kept, pending legal review.
- Database backups hold the person until `backups_expire_by`. Every restore must pass the restore gate (`docs/runbooks/restore-drill.md`) before it serves traffic.
