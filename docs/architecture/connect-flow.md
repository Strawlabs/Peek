# Connect flow and connection health (Phase 1 W4.1)

The Anthropic screen (`src/components/AnthropicConnectScreen.tsx`) takes an owner or admin from a pasted key to a healthy, scheduled connection. The decisions sit in `src/lib/connectorHealth.ts`, a set of pure functions covered by `src/test/credentials/connectorHealth.test.ts`. The screen only renders their output.

## Steps (`connectSteps`)

| Step | Done when | Notes |
|---|---|---|
| Enter the key | A key is typed, or the connection is stored | The key lives only in the page's memory. |
| Test access | **Test connection** succeeded, or the key was stored | Storing probes the key too, so storing straight away also completes this step. If Anthropic rejects the key, the step shows as failed. |
| Keep connected | `credential-intake` stored the key | After a successful test, the result panel offers **Keep connected**, which reuses the key already in memory. The key is entered once. |
| Load history | Every backfill window has succeeded or failed (none open or waiting) | The page polls every 15 s while tasks are open. Until the planner queues the first window, the step reads "Waiting for the first window to be planned". |
| Healthy | History is done, refresh isn't paused, and no window failed | |

The steps show while there's no connection, while a key is typed, or after a key was just stored. Typing a new key restarts the steps. Changing the key clears an earlier test result.

## Connection health (`connectorHealth`, `adapterHealth`)

Pick a connection in **Connections** to open its health panel. The panel has:

- **A verdict, with every reason that applies.** Verdicts, worst first:
  - *Disconnected*
  - *Needs a new key*: expired, or rejected by Anthropic
  - *Paused*: by a person (neutral), or after 5 failures (negative)
  - *Needs attention*: an open critical alert, or an adapter whose last sync failed
  - *Loading history*
  - *Healthy, with warnings*: the key expires within 14 days, an adapter has no access, a scheduled adapter has had no success in 3 days, or a history window failed
  - *Healthy*

  A connection whose key was never stored reads *Not kept connected*. Such a connection is never called "behind", because nothing refreshes it.
- **Schedule:** sync now, pause or resume, and history progress. This block is the W2.6 schedule block, moved here.
- **Key:** stored version, expiry with a 14-day warning, **Rotate key** and **Disconnect**.
  - **Rotate key** uses the `credential-intake` replace path. The new key must belong to the same Anthropic organization. The old version is kept for 24 hours, then shredded.
  - **Disconnect** asks for confirmation, then crypto-shreds every stored version.
- **One row per adapter:**
  - access, from the last probe stored on `connector.capabilities`
  - last sync
  - *Anthropic data as of*: the `data_refreshed_at` of the last successful run
  - a status: up to date, behind, failing, no access, not offered, or not synced yet

  An `unchanged` run counts as a success. `skipped` runs are ignored.

## Limits

- The 3-day "behind" threshold is a fixed constant. The daily Enterprise adapters refresh once a day, so one missed day doesn't trigger it.
- The health panel reads the latest 500 `sync_run` rows of the org. A connection with no run among them shows "Not synced yet" for its adapters.
- There's no server-side health endpoint. The same rules would need to move into SQL if alerts or emails should use them. Today the worker raises its own alerts (`ingest_alert`).
