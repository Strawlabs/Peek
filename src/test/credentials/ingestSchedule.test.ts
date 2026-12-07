import { describe, expect, it } from 'vitest';
import { alertBadge, keyExpired, hasOpenTasks, historyLabel, historyProgress, scheduleSummary, syncNowWindow, type IngestTaskRow, type ScheduledConnector } from '../../lib/ingestSchedule';

const task = (p: Partial<IngestTaskRow>): IngestTaskRow => ({
  id: Math.random().toString(36), connector_id: 'c1', kind: 'backfill', status: 'queued', window_start: '2026-01-01',
  window_end: '2026-01-31', attempts: 0, max_attempts: 5, run_after: '2026-12-07T00:00:00Z', finished_at: null,
  created_at: '2026-12-07T00:00:00Z', last_error: null, ...p,
});
const conn = (p: Partial<ScheduledConnector>): ScheduledConnector => ({
  id: 'c1', credential_status: 'stored', schedule_state: 'active', schedule_paused_reason: null, next_run_at: '2026-12-07T18:00:00Z', ...p,
});
const fmt = (iso: string) => `@${iso.slice(11, 16)}`;

describe('scheduled refresh view', () => {
  it('counts history per window, whatever happened to its tasks', () => {
    const w = (n: number) => ({ window_start: `2026-0${n}-01`, window_end: `2026-0${n}-28` });
    const tasks = [
      task({ ...w(1), status: 'succeeded' }),
      task({ ...w(2), status: 'cancelled' }), task({ ...w(2), status: 'succeeded' }),   // paused, resumed, loaded
      task({ ...w(3), status: 'dead' }),
      task({ ...w(4), status: 'cancelled' }), task({ ...w(4), status: 'leased' }),      // resumed, running
      task({ ...w(5), status: 'cancelled' }),                                          // paused
      task({ ...w(6), kind: 'incremental', status: 'succeeded' }), task({ ...w(7), connector_id: 'c2', status: 'succeeded' }),
    ];
    expect(historyProgress(tasks, 'c1')).toEqual({ done: 2, failed: 1, open: 1, waiting: 1, total: 5 });
    expect(historyProgress(tasks, 'c3')).toBeNull();
  });

  it('says whether history is loading, waiting or loaded', () => {
    expect(historyLabel({ done: 2, failed: 0, open: 3, waiting: 0, total: 5 })).toBe('Loading history: 2 of 5 periods of up to 31 days');
    expect(historyLabel({ done: 1, failed: 0, open: 0, waiting: 10, total: 11 })).toBe('History waiting (paused): 1 of 11 periods of up to 31 days');
    expect(historyLabel({ done: 10, failed: 1, open: 0, waiting: 0, total: 11 })).toBe('History loaded: 10 of 11 periods of up to 31 days · 1 could not load');
  });

  it('describes the schedule and which control applies', () => {
    expect(scheduleSummary(conn({}), fmt)).toMatchObject({ label: 'Refreshing automatically', detail: 'Next refresh @18:00', canPause: true, canResume: false });
    expect(scheduleSummary(conn({ schedule_state: 'paused', schedule_paused_reason: 'by_user' }), fmt))
      .toMatchObject({ label: 'Paused', tone: 'neutral', canResume: true, canPause: false });
    expect(scheduleSummary(conn({ schedule_state: 'paused', schedule_paused_reason: 'failing' }), fmt)).toMatchObject({ tone: 'negative', canResume: true });
    for (const r of ['key_rejected', 'key_expired'] as const) {
      const s = scheduleSummary(conn({ schedule_state: 'paused', schedule_paused_reason: r }), fmt);
      expect(s).toMatchObject({ canResume: false, canPause: false });
      expect(s?.detail).toMatch(/Replace the key/);
    }
    expect(scheduleSummary(conn({ credential_status: 'none' }), fmt)).toBeNull();
    expect(scheduleSummary(conn({ credential_status: 'revoked' }), fmt)).toBeNull();
  });

  it('polls only while something is queued or running', () => {
    expect(hasOpenTasks([task({ status: 'succeeded' }), task({ status: 'cancelled' })])).toBe(false);
    expect(hasOpenTasks([task({ status: 'leased' })])).toBe(true);
  });

  it('ends Sync now no later than today', () => {
    expect(syncNowWindow('2026-12-01', '2026-12-31', '2026-12-07')).toEqual({ start: '2026-12-01', end: '2026-12-07' });
    expect(syncNowWindow('2026-11-01', '2026-11-30', '2026-12-07')).toEqual({ start: '2026-11-01', end: '2026-11-30' });
    expect(syncNowWindow('2026-12-09', '2026-12-31', '2026-12-07')).toBeNull();
  });

  it('marks an alert whose cause was dealt with as resolved', () => {
    expect(alertBadge({ severity: 'critical', resolved_at: null })).toEqual({ tone: 'negative', label: 'Action needed' });
    expect(alertBadge({ severity: 'warning', resolved_at: null })).toEqual({ tone: 'warning', label: 'Warning' });
    expect(alertBadge({ severity: 'critical', resolved_at: '2026-12-07T05:00:00Z' })).toEqual({ tone: 'neutral', label: 'Resolved' });
    expect(alertBadge({ severity: 'info', resolved_at: '2026-12-07T05:00:00Z' })).toEqual({ tone: 'accent', label: 'Info' });
  });

  it('knows when a stored key has expired', () => {
    const now = new Date('2026-12-07T05:00:00Z');
    expect(keyExpired(null, now)).toBe(false);
    expect(keyExpired('2026-12-07T04:59:59Z', now)).toBe(true);
    expect(keyExpired('2026-12-07T05:00:01Z', now)).toBe(false);
  });
});
