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
  message: string; created_at: string;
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

export interface HistoryProgress { done: number; failed: number; open: number; total: number }

/** History (backfill) progress for one connector; cancelled windows are not counted. */
export function historyProgress(tasks: IngestTaskRow[], connectorId: string): HistoryProgress | null {
  const h = tasks.filter((t) => t.connector_id === connectorId && t.kind === 'backfill' && t.status !== 'cancelled');
  if (h.length === 0) return null;
  const done = h.filter((t) => t.status === 'succeeded').length;
  const failed = h.filter((t) => t.status === 'failed' || t.status === 'dead').length;
  return { done, failed, open: h.length - done - failed, total: h.length };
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
