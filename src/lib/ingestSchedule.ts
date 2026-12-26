// Scheduled refresh as shown on the Anthropic screen (Phase 1 W2.6): what a
// connector's schedule is doing, how far its history has loaded, and what
// each task and alert means. Pure, so it is unit-tested.
import type { Tone } from '../components/ui';

export type ScheduleState = 'active' | 'paused';
export type PausedReason = 'by_user' | 'key_rejected' | 'key_expired' | 'failing';
export type TaskKind = 'backfill' | 'incremental' | 'revision' | 'manual';
export type TaskStatus = 'queued' | 'leased' | 'succeeded' | 'failed' | 'dead' | 'cancelled';

export interface ScheduledConnector {
  id: string;
  credential_status: 'none' | 'stored' | 'revoked';
  schedule_state: ScheduleState;
  schedule_paused_reason: PausedReason | null;
  next_run_at: string | null;
}
export interface IngestTaskRow {
  id: string; connector_id: string; kind: TaskKind; status: TaskStatus;
  window_start: string | null; window_end: string | null;
  attempts: number; max_attempts: number; run_after: string; finished_at: string | null; created_at: string;
  last_error: { kind?: string } | null;
}
export interface IngestAlertRow {
  id: string; connector_id: string | null; kind: string; severity: 'info' | 'warning' | 'critical';
  message: string; created_at: string; resolved_at: string | null;
}

export const PAUSED_REASON: Record<PausedReason, string> = {
  by_user: 'Paused by an owner or admin.',
  key_rejected: 'Paused: Anthropic rejected the stored key. Replace the key to resume.',
  key_expired: 'Paused: the stored key has expired. Replace the key to resume.',
  failing: 'Paused after 5 failed refreshes in a row. Resume once the cause is fixed.',
};

export const TASK_KIND: Record<TaskKind, string> = {
  backfill: 'History', incremental: 'Scheduled refresh', revision: 'Month close', manual: 'Sync now',
};

export const TASK_STATUS: Record<TaskStatus, { text: string; tone: Tone }> = {
  queued: { text: 'Queued', tone: 'neutral' },
  leased: { text: 'Running', tone: 'accent' },
  succeeded: { text: 'Done', tone: 'positive' },
  failed: { text: 'Failed', tone: 'negative' },
  dead: { text: 'Gave up', tone: 'negative' },
  cancelled: { text: 'Cancelled', tone: 'neutral' },
};

export const ALERT_TONE: Record<IngestAlertRow['severity'], Tone> = { info: 'accent', warning: 'warning', critical: 'negative' };

/** Whether a stored key's expiry has passed. */
export function keyExpired(expiresAt: string | null | undefined, now: Date = new Date()): boolean {
  return !!expiresAt && Date.parse(expiresAt) <= now.getTime();
}

/** The badge for an alert: a resolved one no longer asks for anything. */
export function alertBadge(a: Pick<IngestAlertRow, 'severity' | 'resolved_at'>): { tone: Tone; label: string } {
  if (a.resolved_at && a.severity !== 'info') return { tone: 'neutral', label: 'Resolved' };
  return { tone: ALERT_TONE[a.severity], label: a.severity === 'critical' ? 'Action needed' : a.severity === 'warning' ? 'Warning' : 'Info' };
}

export interface HistoryProgress { done: number; failed: number; open: number; waiting: number; total: number }

/**
 * History (backfill) progress for one connector, per window: a window may
 * have several tasks (retried, or cancelled by a pause and queued again).
 *   done     any attempt succeeded
 *   open     queued or running
 *   failed   failed or gave up, nothing open
 *   waiting  only cancelled (paused, key rejected or revoked): queued again on resume or a new key
 */
export function historyProgress(tasks: IngestTaskRow[], connectorId: string): HistoryProgress | null {
  const windows = new Map<string, TaskStatus[]>();
  for (const t of tasks) {
    if (t.connector_id !== connectorId || t.kind !== 'backfill') continue;
    const k = `${t.window_start}|${t.window_end}`;
    windows.set(k, [...(windows.get(k) ?? []), t.status]);
  }
  if (windows.size === 0) return null;
  const p: HistoryProgress = { done: 0, failed: 0, open: 0, waiting: 0, total: windows.size };
  for (const st of windows.values()) {
    if (st.includes('succeeded')) p.done++;
    else if (st.includes('queued') || st.includes('leased')) p.open++;
    else if (st.includes('failed') || st.includes('dead')) p.failed++;
    else p.waiting++;
  }
  return p;
}

/** The progress line, e.g. "Loading history: 3 of 11 periods". */
export function historyLabel(h: HistoryProgress): string {
  const head = h.open > 0 ? 'Loading history' : h.waiting > 0 ? 'History waiting (paused)' : 'History loaded';
  return `${head}: ${h.done} of ${h.total} periods of up to 31 days${h.failed > 0 ? ` · ${h.failed} could not load` : ''}`;
}

export interface ScheduleSummary { label: string; tone: Tone; detail: string | null; canPause: boolean; canResume: boolean }

/** One line for a connector's schedule. `formatTime` renders next_run_at. */
export function scheduleSummary(c: ScheduledConnector, formatTime: (iso: string) => string): ScheduleSummary | null {
  if (c.credential_status !== 'stored') return null;
  if (c.schedule_state === 'paused') {
    const reason = c.schedule_paused_reason ?? 'by_user';
    return {
      label: 'Paused', tone: reason === 'by_user' ? 'neutral' : 'negative', detail: PAUSED_REASON[reason],
      canPause: false,
      // A rejected or expired key needs a new key, not a resume (the database refuses an expired one too).
      canResume: reason === 'by_user' || reason === 'failing',
    };
  }
  return {
    label: 'Refreshing automatically', tone: 'positive',
    detail: c.next_run_at ? `Next refresh ${formatTime(c.next_run_at)}` : 'Next refresh being planned',
    canPause: true, canResume: false,
  };
}

/** Whether anything is waiting or running, so the page keeps polling. */
export const hasOpenTasks = (tasks: IngestTaskRow[]) => tasks.some((t) => t.status === 'queued' || t.status === 'leased');

/** The Sync now window: the chosen dates, ending no later than today (UTC). */
export function syncNowWindow(start: string, end: string, todayIso: string): { start: string; end: string } | null {
  const e = end > todayIso ? todayIso : end;
  if (!start || !e || start > e) return null;
  return { start, end: e };
}
