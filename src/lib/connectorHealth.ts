// The connect flow and the connection health page on the Anthropic screen
// (Phase 1 W4.1). Pure, so it is unit-tested: the screen only renders what
// these functions decide.
//
//   connectSteps     where the user is in: key → test → keep connected → history → healthy
//   adapterHealth    one row per adapter: what the last probe found and what the last sync did
//   connectorHealth  one verdict per connection, with the reasons behind it
import type { Tone } from '../components/ui';
import { historyProgress, keyExpired, type HistoryProgress, type IngestAlertRow, type IngestTaskRow, type PausedReason, type ScheduleState } from './ingestSchedule';

export type CapabilityStatus = 'ok' | 'forbidden' | 'not_available' | 'unauthorized' | 'hipaa_unsupported' | 'error';
export interface Capability { adapter: string; status: CapabilityStatus; http_status: number | null; note: string | null }

export interface HealthConnector {
  id: string;
  status: string;
  capabilities: Capability[] | null;
  last_probe_at: string | null;
  last_sync_at: string | null;
  complete_through: string | null;
  credential_status: 'none' | 'stored' | 'revoked';
  credential_expires_at: string | null;
  schedule_state: ScheduleState;
  schedule_paused_reason: PausedReason | null;
}
export interface HealthRun {
  connector_id: string; adapter: string; status: string; window_start: string; window_end: string;
  rows_read: number; data_refreshed_at: string | null; created_at: string;
  error: { kind?: string; message?: string } | null;
}

/** Reminders start this many days before a stored key expires (the worker alerts at 14, 7 and 1). */
export const EXPIRY_WARN_DAYS = 14;
const DAY_MS = 86_400_000;

// ---------------------------------------------------------------------------
// Connect steps
// ---------------------------------------------------------------------------

export type StepState = 'done' | 'current' | 'todo' | 'failed';
export interface ConnectStep { key: 'key' | 'test' | 'store' | 'history' | 'healthy'; label: string; state: StepState; detail: string | null }

export interface ConnectInput {
  /** A key is typed in this page (it is never kept anywhere else). */
  hasSecret: boolean;
  /** The last Test connection on this page: ok when Anthropic accepted the key. */
  probe: 'none' | 'ok' | 'failed';
  /** The connection the flow is following once a key is stored (or the one being replaced). */
  stored: HealthConnector | null;
  /** History windows of that connection. */
  history: HistoryProgress | null;
}

/**
 * The five steps. A key entered once runs the whole way: test it, keep it,
 * watch history load, land on a healthy connection. Storing without testing
 * first is allowed (storing probes the key too), so a stored key marks the
 * test step done.
 */
export function connectSteps(i: ConnectInput): ConnectStep[] {
  const stored = i.stored?.credential_status === 'stored' ? i.stored : null;
  const h = stored ? i.history : null;
  const historyDone = !!h && h.open === 0 && h.waiting === 0 && h.done + h.failed === h.total;
  const historyFailed = historyDone && h!.failed > 0;
  const paused = stored?.schedule_state === 'paused';

  const steps: ConnectStep[] = [
    { key: 'key', label: 'Enter the key', state: stored || i.hasSecret ? 'done' : 'current', detail: null },
    {
      key: 'test', label: 'Test access',
      state: stored || i.probe === 'ok' ? 'done' : i.probe === 'failed' ? 'failed' : i.hasSecret ? 'current' : 'todo',
      detail: i.probe === 'failed' && !stored ? 'Anthropic did not accept the key' : null,
    },
    {
      key: 'store', label: 'Keep connected',
      state: stored ? 'done' : i.probe === 'ok' ? 'current' : 'todo',
      detail: null,
    },
    {
      key: 'history', label: 'Load history',
      state: !stored ? 'todo' : historyFailed ? 'failed' : historyDone ? 'done' : 'current',
      detail: !stored ? null
        : !h ? (paused ? 'Paused before history was planned' : 'Waiting for the first window to be planned')
          : `${h.done} of ${h.total} periods${h.failed ? `, ${h.failed} could not load` : ''}`,
    },
    {
      key: 'healthy', label: 'Healthy',
      state: !stored || !historyDone ? 'todo' : paused || historyFailed ? 'failed' : 'done',
      detail: stored && historyDone && paused ? 'Refresh is paused' : null,
    },
  ];
  return steps;
}

// ---------------------------------------------------------------------------
// Per-adapter health
// ---------------------------------------------------------------------------

export type AdapterState = 'ok' | 'stale' | 'failing' | 'no_access' | 'not_offered' | 'never_run';
export interface AdapterHealth {
  adapter: string;
  probe: CapabilityStatus | null;
  probeNote: string | null;
  lastRun: HealthRun | null;
  lastOk: HealthRun | null;
  /** Anthropic's data_refreshed_at from the last successful run, when it reports one. */
  dataRefreshedAt: string | null;
  state: AdapterState;
}

export const ADAPTER_STATE: Record<AdapterState, { text: string; tone: Tone }> = {
  ok: { text: 'Up to date', tone: 'positive' },
  stale: { text: 'Behind', tone: 'warning' },
  failing: { text: 'Failing', tone: 'negative' },
  no_access: { text: 'No access', tone: 'negative' },
  not_offered: { text: 'Not offered', tone: 'neutral' },
  never_run: { text: 'Not synced yet', tone: 'neutral' },
};

/** A run that read data: 'unchanged' means Anthropic returned what Peek already had. */
const succeeded = (r: HealthRun) => r.status === 'ok' || r.status === 'unchanged';

/**
 * One row per adapter the last probe reported, plus any adapter that has runs
 * but no probe entry. `staleAfterDays`: a successful run older than this is
 * "Behind" (the schedule refreshes daily at the slowest).
 */
export function adapterHealth(c: HealthConnector, runs: HealthRun[], now: Date = new Date(), staleAfterDays = 3): AdapterHealth[] {
  const mine = runs.filter((r) => r.connector_id === c.id).sort((a, b) => b.created_at.localeCompare(a.created_at));
  const adapters = new Map<string, Capability | null>();
  for (const cap of c.capabilities ?? []) adapters.set(cap.adapter, cap);
  for (const r of mine) if (!adapters.has(r.adapter)) adapters.set(r.adapter, null);

  const out: AdapterHealth[] = [];
  for (const [adapter, cap] of adapters) {
    const own = mine.filter((r) => r.adapter === adapter && r.status !== 'skipped');
    const lastRun = own[0] ?? null;
    const lastOk = own.find(succeeded) ?? null;
    let state: AdapterState;
    if (cap && (cap.status === 'not_available' || cap.status === 'hipaa_unsupported')) state = 'not_offered';
    else if (cap && (cap.status === 'forbidden' || cap.status === 'unauthorized')) state = 'no_access';
    else if (!lastRun) state = 'never_run';
    else if (!succeeded(lastRun)) state = 'failing';
    else if (now.getTime() - Date.parse(lastRun.created_at) > staleAfterDays * DAY_MS) state = 'stale';
    else state = 'ok';
    out.push({
      adapter, probe: cap?.status ?? null, probeNote: cap?.note ?? null, lastRun, lastOk,
      dataRefreshedAt: lastOk?.data_refreshed_at ?? null, state,
    });
  }
  return out;
}

// ---------------------------------------------------------------------------
// Connection verdict
// ---------------------------------------------------------------------------

export interface HealthVerdict { label: string; tone: Tone; reasons: string[] }

/** Whole days from now until `iso` (negative once passed). */
export function daysUntil(iso: string, now: Date = new Date()): number {
  return Math.floor((Date.parse(iso) - now.getTime()) / DAY_MS);
}

/**
 * One verdict per connection, worst first, with every reason that applies so
 * the health page can list them. Order of verdicts:
 *   Disconnected  the stored key was destroyed
 *   Needs a new key   rejected or expired
 *   Paused        by a person, or after repeated failures
 *   Needs attention   open critical alert, or an adapter failing
 *   Loading history
 *   Healthy (with warnings for an expiring key, limited access, a slow adapter)
 * A connection used per session (no stored key) is "Not kept connected".
 */
export function connectorHealth(
  c: HealthConnector, tasks: IngestTaskRow[], alerts: IngestAlertRow[], runs: HealthRun[], now: Date = new Date(),
  labelOf: (adapter: string) => string = (a) => a,
): HealthVerdict {
  const reasons: string[] = [];
  if (c.credential_status === 'revoked') {
    return { label: 'Disconnected', tone: 'neutral', reasons: ['The stored key was destroyed. Data already loaded stays; nothing refreshes.'] };
  }
  const adapters = adapterHealth(c, runs, now);
  const expired = keyExpired(c.credential_expires_at, now);
  const expiresIn = c.credential_expires_at ? daysUntil(c.credential_expires_at, now) : null;
  const openCritical = alerts.filter((a) => a.connector_id === c.id && !a.resolved_at && a.severity === 'critical');
  const failing = adapters.filter((a) => a.state === 'failing');
  const noAccess = adapters.filter((a) => a.state === 'no_access');
  // Only a kept connection refreshes, so only it can fall behind.
  const stale = c.credential_status === 'stored' ? adapters.filter((a) => a.state === 'stale') : [];
  const h = historyProgress(tasks, c.id);

  if (c.credential_status === 'stored' && expired) reasons.push('The stored key has expired. Create a new key in Anthropic and replace it here.');
  else if (c.credential_status === 'stored' && expiresIn !== null && expiresIn < EXPIRY_WARN_DAYS) {
    reasons.push(expiresIn <= 0 ? 'The stored key expires today. Replace it now to keep refreshing.'
      : `The stored key expires in ${expiresIn} day${expiresIn === 1 ? '' : 's'}. Replace it before then to keep refreshing.`);
  }
  if (c.schedule_state === 'paused' && c.credential_status === 'stored') {
    const why: Record<PausedReason, string> = {
      by_user: 'Refresh is paused by an owner or admin.',
      key_rejected: 'Anthropic rejected the stored key, so refresh stopped.',
      key_expired: 'The stored key expired, so refresh stopped.',
      failing: 'Refresh stopped after 5 failures in a row.',
    };
    // An expired key already has its own reason above.
    if (!(expired && c.schedule_paused_reason === 'key_expired')) reasons.push(why[c.schedule_paused_reason ?? 'by_user']);
  }
  for (const a of openCritical) reasons.push(a.message);
  for (const a of failing) reasons.push(`${labelOf(a.adapter)}: the last sync failed${a.lastRun?.error?.kind ? ` (${a.lastRun.error.kind})` : ''}.`);
  for (const a of noAccess) reasons.push(`${labelOf(a.adapter)}: the key has no access${a.probeNote ? ` (${a.probeNote})` : ''}.`);
  for (const a of stale) reasons.push(`${labelOf(a.adapter)}: no successful sync in the last 3 days.`);
  if (h && h.failed > 0) reasons.push(`${h.failed} history period${h.failed === 1 ? '' : 's'} could not load.`);

  if (c.credential_status !== 'stored') {
    return { label: 'Not kept connected', tone: 'neutral', reasons: ['The key is used per session only, so nothing refreshes on a schedule. Keep connected to refresh automatically.', ...reasons] };
  }
  const keyPause = c.schedule_state === 'paused' && (c.schedule_paused_reason === 'key_rejected' || c.schedule_paused_reason === 'key_expired');
  if (expired || keyPause) {
    return { label: 'Needs a new key', tone: 'negative', reasons };
  }
  if (c.schedule_state === 'paused') return { label: 'Paused', tone: c.schedule_paused_reason === 'by_user' ? 'neutral' : 'negative', reasons };
  if (openCritical.length > 0 || failing.length > 0) return { label: 'Needs attention', tone: 'negative', reasons };
  if (h && (h.open > 0 || h.waiting > 0)) return { label: 'Loading history', tone: 'accent', reasons };
  if (reasons.length > 0) return { label: 'Healthy, with warnings', tone: 'warning', reasons };
  return { label: 'Healthy', tone: 'positive', reasons: [] };
}
