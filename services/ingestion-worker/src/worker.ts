// The ingestion worker's task loop (Phase 1 W2.4), free of runtime specifics
// so it runs on Deno in production and under Vitest in tests.
//
// One task at a time:
//   lease  -> worker_lease returns the task, connector and sealed key
//   open   -> unwrap the data key (Cloud KMS, or the local KEK) and decrypt
//   run    -> the same probe/sync code as the edge function, through a port
//             whose every write runs inside worker_begin(task) so the
//             database accepts it for this task's org only
//   finish -> worker_finish with succeeded | retry | failed | auth_failed
//
// An `allocate` task (queued when a binding changes) has no connector and no
// key: the worker only runs the allocation over its window.
//
// The decrypted key is held only in this task's scope and is never logged.

import { AnthropicApiError, type Credential } from '../../../supabase/functions/_shared/anthropic/client.ts';
import { SyncInputError } from '../../../supabase/functions/_shared/anthropic/sync.ts';
import { RunFailure, runAnalyticsSync, runComplianceSync, type IngestPort } from '../../../supabase/functions/_shared/anthropic/run.ts';
import type { OrgFamily } from '../../../supabase/functions/_shared/anthropic/normalize.ts';
import type { AllocationSummary } from './allocation/run.ts';
import { redactSecrets } from '../../../supabase/functions/_shared/redact.ts';
import { EnvelopeError, openSecret, type DekUnwrapper, type Envelope } from '../../../supabase/functions/_shared/crypto/envelope.ts';

export interface Lease {
  task: {
    id: string; org_id: string; connector_id: string | null; kind: 'backfill' | 'incremental' | 'revision' | 'manual' | 'allocate';
    window_start: string | null; window_end: string | null; attempts: number; max_attempts: number;
  };
  /** Null for an allocate task, which reads no provider. */
  connector: {
    family: OrgFamily | 'claude_compliance'; name: string; external_org_id: string | null;
    auth_type: 'api_key' | 'oauth_token'; capabilities: Array<{ adapter: string; status: string }>;
  } | null;
  /** Null for an allocate task: no key is handed out. */
  credential: { id: string; version: number; envelope: Envelope } | null;
  context: { compliance_newest_at?: string | null };
}

export type Outcome = 'succeeded' | 'retry' | 'failed' | 'auth_failed';

/** What the loop needs from the database (the worker's own Postgres role). */
export interface WorkerDb {
  lease(workerId: string, leaseSeconds: number): Promise<Lease | null>;
  heartbeat(taskId: string, leaseSeconds: number): Promise<boolean>;
  finish(taskId: string, outcome: Outcome, result: unknown, error: unknown): Promise<string>;
  /** An IngestPort whose writes run inside worker_begin(taskId). */
  port(taskId: string): IngestPort;
  /**
   * One allocation run over the task org's usage cost for [from, to]
   * (inclusive days), in its own REPEATABLE READ transaction bound to the
   * task. Optional so a database without the allocation engine still syncs.
   */
  allocate?(taskId: string, from: string, to: string): Promise<AllocationSummary>;
}

export interface WorkerDeps {
  db: WorkerDb;
  unwrapper: DekUnwrapper;
  workerId: string;
  leaseSeconds?: number;
  anthropicBaseUrl?: string;
  fetchImpl?: typeof fetch;
  /** Wait between Anthropic HTTP retries; injectable for tests. */
  sleep?: (ms: number) => Promise<void>;
  now?: () => Date;
  log?: (level: 'info' | 'warn' | 'error', message: string, fields?: Record<string, unknown>) => void;
  /** Heartbeat timer; injectable for tests. */
  setInterval?: (fn: () => void, ms: number) => unknown;
  clearInterval?: (h: unknown) => void;
}

/** Anthropic reports usage from 2026-01-01 and keeps 365 days. */
const EARLIEST = '2026-01-01';
const LOOKBACK_DAYS = 364;
const addDays = (d: string, n: number) => new Date(Date.parse(`${d}T00:00:00Z`) + n * 86_400_000).toISOString().slice(0, 10);

/** Redacts anything that looks like a credential before it reaches a log line or the database. */
export function scrub(text: string): string {
  return redactSecrets(text);
}

/** Decides what a failure means for the task. */
export function classify(e: unknown): { outcome: Outcome; error: Record<string, unknown> } {
  if (e instanceof AnthropicApiError) {
    const error = { kind: e.kind, status: e.status || null, message: scrub(e.message).slice(0, 300) };
    if (e.kind === 'unauthorized' || e.kind === 'forbidden') return { outcome: 'auth_failed', error };
    if (e.kind === 'rate_limited' || e.kind === 'server_error' || e.kind === 'network' || e.kind === 'cursor_expired') {
      return { outcome: 'retry', error };
    }
    return { outcome: 'failed', error };
  }
  if (e instanceof SyncInputError) return { outcome: 'failed', error: { kind: 'input', message: e.message } };
  if (e instanceof RunFailure) {
    return { outcome: e.status >= 500 ? 'retry' : 'failed', error: { kind: 'load', status: e.status, message: String(e.body.error ?? '') } };
  }
  if (e instanceof EnvelopeError) {
    // KMS or metadata-server trouble is transient; a key that does not open is not.
    const transient = /returned (429|5\d\d)|Metadata server/.test(e.message);
    return { outcome: transient ? 'retry' : 'failed', error: { kind: 'credential', message: e.message } };
  }
  const message = e instanceof Error ? scrub(e.message).slice(0, 300) : 'unknown error';
  return { outcome: 'retry', error: { kind: 'internal', message } };
}

/**
 * Decides what a failed allocate task means. Allocation is database work: a
 * stale snapshot, a taken epoch, a lost connection or a busy server is worth
 * retrying; a refused row (a broken guarantee) is not.
 */
export function classifyAllocation(e: unknown): { outcome: Outcome; error: Record<string, unknown> } {
  const err = e as { code?: string; constraint_name?: string; message?: string };
  const code = typeof err?.code === 'string' ? err.code : null;
  const error = { kind: 'allocation', code, message: scrub(String(err?.message ?? e)).slice(0, 300) };
  const transient = code === null || /^(08|40|53|57P)/.test(code) || code === '55P03'
    || (code === '23505' && err.constraint_name === 'alloc_run_org_id_epoch_key');
  return { outcome: transient ? 'retry' : 'failed', error };
}

const TRANSIENT_KINDS = new Set(['rate_limited', 'server_error', 'network', 'cursor_expired']);

/** The first source run that failed for a reason worth retrying, or null. */
export function transientRunFailure(runs: unknown): Record<string, unknown> | null {
  if (!Array.isArray(runs)) return null;
  for (const r of runs as Array<{ adapter?: string; status?: string; error?: { kind?: string; status?: number | null; message?: string } | null }>) {
    if (r?.status === 'failed' && r.error?.kind && TRANSIENT_KINDS.has(r.error.kind)) {
      return { kind: r.error.kind, status: r.error.status ?? null, adapter: r.adapter ?? null,
               message: scrub(String(r.error.message ?? '')).slice(0, 300) };
    }
  }
  return null;
}

/**
 * The window to sync for a task, clamped to what Anthropic still serves
 * (a backfill window queued days ago may have aged out at its start).
 * Returns null when nothing in the window is still available.
 */
export function effectiveWindow(start: string, end: string, today: string): { start: string; end: string } | null {
  const floor = [EARLIEST, addDays(today, -LOOKBACK_DAYS)].sort().at(-1)!;
  const s = start < floor ? floor : start;
  const e = end > today ? today : end;
  return s > e ? null : { start: s, end: e };
}

/**
 * Leases and runs one task. Returns false when there was nothing to do.
 * Never throws for a task's own failure: that is reported to the database.
 */
export async function runOnce(deps: WorkerDeps): Promise<boolean> {
  const log = deps.log ?? (() => {});
  const leaseSeconds = deps.leaseSeconds ?? 900;
  const lease = await deps.db.lease(deps.workerId, leaseSeconds);
  if (!lease) return false;
  const { task, connector } = lease;
  const fields = { task_id: task.id, org_id: task.org_id, connector_id: task.connector_id, kind: task.kind, attempt: task.attempts };
  log('info', 'task leased', fields);

  const setI = deps.setInterval ?? ((fn: () => void, ms: number) => setInterval(fn, ms));
  const clearI = deps.clearInterval ?? ((h: unknown) => clearInterval(h as ReturnType<typeof setInterval>));
  const beat = setI(() => {
    deps.db.heartbeat(task.id, leaseSeconds).catch(() => log('warn', 'heartbeat failed', fields));
  }, Math.max(30, Math.floor(leaseSeconds / 3)) * 1000);

  try {
    if (task.kind === 'allocate') {
      await runAllocateTask(deps, lease, fields, log);
      return true;
    }
    if (!connector || !lease.credential || !task.connector_id) throw new Error('the lease has no connector or key');
    const value = await openSecret(lease.credential.envelope,
      { orgId: task.org_id, connectorId: task.connector_id, credentialId: lease.credential.id, provider: 'anthropic' },
      deps.unwrapper);
    const credential: Credential = { type: connector.auth_type, value };
    const today = (deps.now?.() ?? new Date()).toISOString().slice(0, 10);
    const port = deps.db.port(task.id);
    const base = { orgId: task.org_id, connectorId: task.connector_id, credential, today,
                   baseUrl: deps.anthropicBaseUrl, fetchImpl: deps.fetchImpl, sleep: deps.sleep };

    let result: Record<string, unknown>;
    let allocWindow: { start: string; end: string } | null = null;
    if (connector.family === 'claude_compliance') {
      const newest = lease.context.compliance_newest_at ?? null;
      result = await runComplianceSync({ ...port, newestComplianceAt: async () => newest }, { ...base, startingDate: null });
    } else {
      const w = effectiveWindow(task.window_start!, task.window_end!, today);
      if (!w) {
        await deps.db.finish(task.id, 'succeeded', { skipped: 'window no longer available from Anthropic' }, null);
        log('info', 'task skipped: window aged out', fields);
        return true;
      }
      result = await runAnalyticsSync(port, { ...base, family: connector.family, capabilities: connector.capabilities,
                                               start: w.start, end: w.end });
      allocWindow = w;
    }
    // Keep the task record small: counts and status, not rows.
    const summary = Object.fromEntries(Object.entries(result).filter(([k]) =>
      ['status', 'rows', 'window_start', 'window_end', 'complete_through', 'warnings', 'activity_window', 'directory', 'listing'].includes(k)));
    // Members, keys and workspaces load after the usage and never fail the
    // sync, so a refused load must be visible here: on the task and in the log.
    for (const part of ['directory', 'listing'] as const) {
      const p = result[part] as { error?: string; code?: string | null } | null | undefined;
      if (p?.error) log('error', 'part of the sync was not loaded', { ...fields, part, error: p.error, code: p.code ?? null });
    }
    // The sync records a source that failed inside its result rather than
    // throwing. A transient failure (Anthropic down or rate limiting) means the
    // window is incomplete, so the task is retried; whatever did load is kept
    // and the re-run replaces it. Other failures (a missing scope, a check that
    // did not reconcile) are permanent for this window: they are already on the
    // connector's run history and in the warnings, so the task succeeds.
    const transient = transientRunFailure(result.runs);
    if (transient) {
      const status = await deps.db.finish(task.id, 'retry', null, transient);
      log('warn', 'task incomplete: a source failed', { ...fields, outcome: 'retry', status, error: transient });
      return true;
    }
    // Allocate the window's cost now that it is loaded (W3.4). Allocation is
    // derived data: a failure is recorded on the task and logged, and the next
    // successful sync over these days allocates them again, so the sync itself
    // never fails or retries because of it.
    if (allocWindow && deps.db.allocate) {
      try {
        summary.allocation = await deps.db.allocate(task.id, allocWindow.start, allocWindow.end);
      } catch (e) {
        const err = e as { code?: string; message?: string };
        summary.allocation_error = { code: err.code ?? null, message: scrub(String(err.message ?? e)).slice(0, 300) };
        log('error', 'allocation failed', { ...fields, error: summary.allocation_error });
      }
    }
    const status = await deps.db.finish(task.id, 'succeeded', summary, null);
    log('info', 'task finished', { ...fields, status });
  } catch (e) {
    const { outcome, error } = classify(e);
    const status = await deps.db.finish(task.id, outcome, null, error).catch(() => 'unreported');
    log(outcome === 'retry' ? 'warn' : 'error', 'task failed', { ...fields, outcome, status, error });
  } finally {
    clearI(beat);
  }
  return true;
}

/**
 * An allocate task: one allocation run over the task's window. No connector,
 * no key, no provider call. Reports its own outcome; never throws.
 */
async function runAllocateTask(deps: WorkerDeps, lease: Lease, fields: Record<string, unknown>,
                               log: NonNullable<WorkerDeps['log']>): Promise<void> {
  const { task } = lease;
  if (!deps.db.allocate || !task.window_start || !task.window_end) {
    const status = await deps.db.finish(task.id, 'failed', null,
      { kind: 'allocation', message: deps.db.allocate ? 'the task has no window' : 'this worker cannot allocate' }).catch(() => 'unreported');
    log('error', 'allocate task failed', { ...fields, status });
    return;
  }
  try {
    const allocation = await deps.db.allocate(task.id, task.window_start, task.window_end);
    const status = await deps.db.finish(task.id, 'succeeded',
      { window_start: task.window_start, window_end: task.window_end, allocation }, null);
    log('info', 'task finished', { ...fields, status });
  } catch (e) {
    const { outcome, error } = classifyAllocation(e);
    const status = await deps.db.finish(task.id, outcome, null, error).catch(() => 'unreported');
    log(outcome === 'retry' ? 'warn' : 'error', 'allocate task failed', { ...fields, outcome, status, error });
  }
}
