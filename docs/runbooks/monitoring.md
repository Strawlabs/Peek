# Runbook: monitoring

Customers see alerts about their own data inside Peek. This is about **Peek itself**. The planner and the worker raise those in-app alerts, so if either one stops, only an outside check can tell.

## The check
`GET https://<project-ref>.supabase.co/functions/v1/ops-health` with the header `Authorization: Bearer <PEEK_HEALTH_TOKEN>`.

| Answer | Meaning |
|---|---|
| 200 | Healthy |
| 503 | The scheduler, the worker or the database stopped |
| 503 with `?level=attention` | Any of the above, **or** a customer's data needs a person |
| 401 | Wrong token |

The answer holds counts and times, never a customer's name.

## Setting it up
1. Set a random token: `openssl rand -hex 32`, then `supabase secrets set --project-ref <project-ref> PEEK_HEALTH_TOKEN=…`. Without it the endpoint always answers 503.
2. In an uptime monitor that can send a header, add **two** monitors, because one long-running customer problem must not hide an outage:
   - **Outage:** the address above, every 5 minutes. Notify immediately.
   - **Attention:** the same with `?level=attention`, every hour. Notify by email.
3. Test it: stop the worker with a task waiting, and check that the notification arrives.

**Not decided:** which monitor, and who is notified. It must not run on Supabase, or both would go down together.

## What each check means

| Check | Level | Fails when | Do |
|---|---|---|---|
| `scheduler` | down | No successful plan for 15 minutes (it runs every 5) | See `cron.job_run_details` for the error. Is `peek-ingest-plan` active? |
| `worker` | down | A task has waited 30 minutes and the worker did nothing meanwhile | Cloud Run logs of `peek-ingestion-worker`. Restart it: unfinished tasks run again safely |
| `nightly_checks` | attention | The 02:30 UTC key-ownership checks failed, or have not run for 26 hours | See `cron.job_run_details`. On a new project this clears after the first night |
| `paused_connections` | attention | A key was rejected or expired, or refreshes kept failing | The customer has to replace the key. Contact them |
| `stale_connections` | attention | Two refreshes in a row brought nothing (13 hours for Console, 49 for Enterprise) | Look at the task's `last_error` |
| `failed_tasks_24h` | attention | A task failed or gave up in the last 24 hours | Look at its `last_error`. Clears itself after a day |

## Finding who is affected
Run as `postgres` in the SQL editor:

```sql
-- Paused by Peek
SELECT o.name, c.name, c.schedule_paused_reason, c.consecutive_failures
FROM connector c JOIN organizations o ON o.id = c.org_id
WHERE c.credential_status = 'stored' AND c.schedule_state = 'paused' AND c.schedule_paused_reason <> 'by_user';

-- Active connections, oldest refresh first
SELECT o.name, c.name, c.family, max(t.finished_at) AS last_refresh
FROM connector c JOIN organizations o ON o.id = c.org_id
LEFT JOIN ingest_task t ON t.org_id = c.org_id AND t.connector_id = c.id
  AND t.kind IN ('incremental', 'manual') AND t.status = 'succeeded'
WHERE c.credential_status = 'stored' AND c.schedule_state = 'active'
GROUP BY o.name, c.id, c.name, c.family ORDER BY last_refresh NULLS FIRST;

-- Failed in the last day
SELECT o.name, t.kind, t.status, t.finished_at, t.last_error
FROM ingest_task t JOIN organizations o ON o.id = t.org_id
WHERE t.status IN ('failed', 'dead') AND t.finished_at > now() - interval '24 hours';

-- Scheduler history
SELECT j.jobname, d.status, d.return_message, d.start_time
FROM cron.job_run_details d JOIN cron.job j USING (jobid) ORDER BY d.runid DESC LIMIT 20;
```

## Not covered
- **An idle worker that dies** shows only once a task has waited 30 minutes. Tasks are planned at least every 6 hours for a Console connection, and daily for the others.
- **Errors in the app or in edge functions.** Edge function errors are in the Supabase logs; browser errors are not collected.
- **Backups, PITR and KMS use.** They belong to the hosting setup (`cell-setup.md`).
