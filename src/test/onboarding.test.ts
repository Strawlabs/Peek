import { describe, expect, it } from 'vitest';
import { landingScreen, onboardingSteps, totalHistory, usageState } from '../lib/onboarding';
import type { IngestTaskRow, ScheduledConnector, TaskStatus } from '../lib/ingestSchedule';
import type { SetupStep } from '../lib/useSetupProgress';
import { getNavGroups, findNavItem } from '../lib/navigation';

const task = (connector_id: string, window_start: string, status: TaskStatus, kind: IngestTaskRow['kind'] = 'backfill'): IngestTaskRow => ({
  id: `${connector_id}-${window_start}-${status}`, connector_id, kind, status,
  window_start, window_end: window_start, attempts: 0, max_attempts: 5,
  run_after: '2026-12-01T00:00:00Z', finished_at: null, created_at: '2026-12-01T00:00:00Z', last_error: null,
});
const conn = (id: string, over: Partial<ScheduledConnector> = {}): ScheduledConnector => ({
  id, credential_status: 'stored', schedule_state: 'active', schedule_paused_reason: null, next_run_at: null, ...over,
});
const steps = (done: Partial<Record<SetupStep['id'], boolean>> = {}): SetupStep[] =>
  (['usage', 'invoices', 'seats', 'verify'] as const).map((id) => ({ id, label: id, hint: '', screen: 'x', done: !!done[id], optional: id === 'seats' }));

describe('landingScreen', () => {
  it('opens a workspace with no usage on onboarding, otherwise the Overview', () => {
    expect(landingScreen(false)).toBe('onboarding');
    expect(landingScreen(true)).toBe('overview');
  });
  it('opens a linked report first, whatever the state', () => {
    expect(landingScreen(false, true)).toBe('finops-report');
    expect(landingScreen(true, true)).toBe('finops-report');
  });
});

describe('totalHistory', () => {
  it('is null when no connector has history tasks', () => {
    expect(totalHistory([], ['a'])).toBeNull();
    expect(totalHistory([task('b', '2026-01-01', 'queued')], ['a'])).toBeNull();
  });
  it('sums windows across connectors and ignores other connectors and kinds', () => {
    const tasks = [
      task('a', '2026-01-01', 'succeeded'), task('a', '2026-02-01', 'queued'),
      task('b', '2026-01-01', 'failed'), task('b', '2026-02-01', 'leased'), task('b', '2026-03-01', 'cancelled'),
      task('c', '2026-01-01', 'queued'), task('a', '2026-12-01', 'queued', 'incremental'),
    ];
    expect(totalHistory(tasks, ['a', 'b'])).toEqual({ done: 1, failed: 1, open: 2, waiting: 1, total: 5 });
  });
});

describe('usageState', () => {
  it('is todo with no usage and no connection', () => {
    expect(usageState(false, [], [])).toEqual({ kind: 'todo' });
  });
  it('shows history loading while windows are open, even before any usage lands', () => {
    const s = usageState(false, [conn('a')], [task('a', '2026-01-01', 'succeeded'), task('a', '2026-02-01', 'queued')]);
    expect(s).toEqual({ kind: 'loading', progress: { done: 1, failed: 0, open: 1, waiting: 0, total: 2 } });
  });
  it('is done once usage is loaded and nothing is open; keeps the progress for the bar', () => {
    expect(usageState(true, [conn('a')], [task('a', '2026-01-01', 'succeeded')]))
      .toEqual({ kind: 'done', progress: { done: 1, failed: 0, open: 0, waiting: 0, total: 1 } });
    expect(usageState(true, [], [])).toEqual({ kind: 'done', progress: null });
  });
  it('asks for a new key when a stored key was rejected or expired, ahead of everything else', () => {
    const tasks = [task('a', '2026-01-01', 'queued')];
    expect(usageState(true, [conn('a', { schedule_state: 'paused', schedule_paused_reason: 'key_rejected' })], tasks))
      .toEqual({ kind: 'attention', reason: 'key_rejected' });
    expect(usageState(false, [conn('a', { schedule_state: 'paused', schedule_paused_reason: 'key_expired' })], []))
      .toEqual({ kind: 'attention', reason: 'key_expired' });
  });
  it('does not treat a pause by a user or a revoked connector as needing a key', () => {
    expect(usageState(false, [conn('a', { schedule_state: 'paused', schedule_paused_reason: 'by_user' })], [])).toEqual({ kind: 'todo' });
    expect(usageState(false, [conn('a', { credential_status: 'revoked', schedule_state: 'paused', schedule_paused_reason: 'key_rejected' })], []))
      .toEqual({ kind: 'todo' });
  });
  it('ignores history of connectors without a stored key', () => {
    expect(usageState(false, [conn('a', { credential_status: 'revoked' })], [task('a', '2026-01-01', 'queued')])).toEqual({ kind: 'todo' });
  });
});

describe('onboardingSteps', () => {
  it('keeps the checklist steps, order and done state, and adds effort and outcome', () => {
    const out = onboardingSteps(steps({ usage: true }));
    expect(out.map((s) => [s.id, s.done, !!s.optional])).toEqual([
      ['usage', true, false], ['invoices', false, false], ['seats', false, true], ['verify', false, false],
    ]);
    for (const s of out) {
      expect(s.effort).not.toBe('');
      expect(s.outcome).not.toBe('');
    }
  });
});

describe('navigation', () => {
  it('offers Get started to every member', () => {
    expect(findNavItem(getNavGroups('Viewer', 'viewer'), 'onboarding')?.item.name).toBe('Get started');
    expect(findNavItem(getNavGroups('Admin', 'owner'), 'onboarding')?.group.id).toBe('home');
  });
});
