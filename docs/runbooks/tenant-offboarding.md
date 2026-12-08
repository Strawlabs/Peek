# Runbook: offboard a tenant

Irreversible. Off unless `PEEK_OFFBOARDING_ENABLED=1`. See `docs/architecture/tenant-offboarding.md`.

1. Get the written request from the customer and confirm the requester is an **owner** of the organization in Peek.
2. Agree an export first, if the customer wants one. Peek keeps nothing afterwards.
3. The owner, or support acting with the owner's session, runs:

```bash
curl -s -X POST "$SUPABASE_URL/functions/v1/tenant-offboard" \
  -H "Authorization: Bearer $OWNER_ACCESS_TOKEN" -H "apikey: $ANON_KEY" -H 'Content-Type: application/json' \
  --data '{"org_id":"<org>","confirm_name":"<exact organization name>"}'
```

4. Send the returned **deletion certificate** to the customer.

| Failure | Meaning | Action |
|---|---|---|
| 422 name | `confirm_name` is not the exact name | Retry with the exact name |
| 500 `ledger` | The tombstone was not written | Nothing was deleted. Retry. |
| 500 `files` / `database` | The tombstone is recorded; deletion stopped | Fix the cause named in the message and rerun. The function is safe to rerun. |
| Certificate lists accounts not deleted | The auth admin API refused | Delete those accounts by hand. |

Backups expire by `backups_expire_by`. Until then, any restore must pass the restore gate (`docs/runbooks/restore-drill.md`).
