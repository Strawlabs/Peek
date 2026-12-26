import { describe, expect, it } from 'vitest';
import { adapterHealth, connectSteps, connectorHealth, daysUntil, type HealthConnector, type HealthRun } from '../../lib/connectorHealth';
import type { IngestAlertRow, IngestTaskRow } from '../../lib/ingestSchedule';

const NOW = new Date('2026-12-07T12:00:00Z');

const conn = (o: Partial<HealthConnector> = {}): HealthConnector => ({
  id: 'c1', status: 'connected',
  capabilities: [
    { adapter: 'analytics_usage', status: 'ok', http_status: 200, note: null },
    { adapter: 'analytics_cost', status: 'ok', http_status: 200, note: null },
  ],
  last_probe_at: '2026-12-01T00:00:00Z', last_sync_at: '2026-12-07T06:00:00Z', complete_through: '2026-12-06T00:00:00Z',
  credential_status: 'stored', credential_expires_at: '2027-02-01T23:59:59Z',
  schedule_state: 'active', schedule_paused_reason: null,
  ...o,
});

const run = (o: Partial<HealthRun> = {}): HealthRun => ({
  connector_id: 'c1', adapter: 'analytics_usage', status: 'ok', window_start: '2026-12-05', window_end: '2026-12-06',
  rows_read: 10, data_refreshed_at: '2026-12-07T05:00:00Z', created_at: '2026-12-07T06:00:00Z', error: null, ...o,
});

let n = 0;
const task = (o: Partial<IngestTaskRow> = {}): IngestTaskRow => ({
  id: `t${++n}`, connector_id: 'c1', kind: 'backfill', status: 'succeeded', window_start: '2026-01-01', window_end: '2026-01-31',
  attempts: 1, max_attempts: 5, run_after: '2026-12-01T00:00:00Z', finished_at: '2026-12-01T00:05:00Z', created_at: '2026-12-01T00:00:00Z',
  last_error: null, ...o,
});

const alert = (o: Partial<IngestAlertRow> = {}): IngestAlertRow => ({
  id: 'a1', connector_id: 'c1', kind: 'task_dead', severity: 'critical', message: 'A refresh gave up after 5 attempts.',
  created_at: '2026-12-06T00:00:00Z', resolved_at: null, ...o,
});

const healthyRuns = [run(), run({ adapter: 'analytics_cost' })];

describe('connectSteps', () => {
  const states = (s: ReturnType<typeof connectSteps>) => s.map((x) => x.state);

  it('starts on the key step', () => {
    expect(states(connectSteps({ hasSecret: false, probe: 'none', stored: null, history: null })))
      .toEqual(['current', 'todo', 'todo', 'todo', 'todo']);
  });

  it('moves to test once a key is typed, and to keep connected once Anthropic accepts it', () => {
    expect(states(connectSteps({ hasSecret: true, probe: 'none', stored: null, history: null })))
      .toEqual(['done', 'current', 'todo', 'todo', 'todo']);
    expect(states(connectSteps({ hasSecret: true, probe: 'ok', stored: null, history: null })))
      .toEqual(['done', 'done', 'current', 'todo', 'todo']);
  });

  it('marks a rejected key on the test step', () => {
    const s = connectSteps({ hasSecret: true, probe: 'failed', stored: null, history: null });
    expect(s[1]).toMatchObject({ state: 'failed', detail: 'Anthropic did not accept the key' });
    expect(s[2].state).toBe('todo');
  });

  it('follows history once stored, waiting until the first window is planned', () => {
    const s = connectSteps({ hasSecret: false, probe: 'none', stored: conn(), history: null });
    expect(states(s)).toEqual(['done', 'done', 'done', 'current', 'todo']);
    expect(s[3].detail).toBe('Waiting for the first window to be planned');
    const s2 = connectSteps({ hasSecret: false, probe: 'none', stored: conn(), history: { done: 3, failed: 0, open: 8, waiting: 0, total: 11 } });
    expect(s2[3]).toMatchObject({ state: 'current', detail: '3 of 11 periods' });
  });

  it('ends healthy when every history window loaded', () => {
    const s = connectSteps({ hasSecret: false, probe: 'none', stored: conn(), history: { done: 11, failed: 0, open: 0, waiting: 0, total: 11 } });
    expect(states(s)).toEqual(['done', 'done', 'done', 'done', 'done']);
  });

  it('fails the history and healthy steps when a window could not load', () => {
    const s = connectSteps({ hasSecret: false, probe: 'none', stored: conn(), history: { done: 10, failed: 1, open: 0, waiting: 0, total: 11 } });
    expect(states(s).slice(3)).toEqual(['failed', 'failed']);
    expect(s[3].detail).toBe('10 of 11 periods, 1 could not load');
  });

  it('does not treat a destroyed key as stored', () => {
    expect(states(connectSteps({ hasSecret: false, probe: 'none', stored: conn({ credential_status: 'revoked' }), history: null })))
      .toEqual(['current', 'todo', 'todo', 'todo', 'todo']);
  });

  it('flags a paused connection once history is done', () => {
    const s = connectSteps({ hasSecret: false, probe: 'none', stored: conn({ schedule_state: 'paused', schedule_paused_reason: 'by_user' }),
      history: { done: 2, failed: 0, open: 0, waiting: 0, total: 2 } });
    expect(s[4]).toMatchObject({ state: 'failed', detail: 'Refresh is paused' });
  });
});

describe('adapterHealth', () => {
  it('reports each probed adapter with its last run and data_refreshed_at', () => {
    const rows = adapterHealth(conn(), healthyRuns, NOW);
    expect(rows.map((r) => [r.adapter, r.state, r.dataRefreshedAt])).toEqual([
      ['analytics_usage', 'ok', '2026-12-07T05:00:00Z'],
      ['analytics_cost', 'ok', '2026-12-07T05:00:00Z'],
    ]);
  });

  it('uses the latest run, keeps the last good one, and ignores skipped runs and other connectors', () => {
    const rows = adapterHealth(conn(), [
      run({ created_at: '2026-12-05T06:00:00Z', data_refreshed_at: '2026-12-05T05:00:00Z' }),
      run({ status: 'failed', created_at: '2026-12-07T06:00:00Z', data_refreshed_at: null, error: { kind: 'rate_limited' } }),
      run({ status: 'skipped', created_at: '2026-12-07T07:00:00Z' }),
      run({ connector_id: 'other', created_at: '2026-12-07T08:00:00Z' }),
    ], NOW);
    expect(rows[0]).toMatchObject({ state: 'failing', dataRefreshedAt: '2026-12-05T05:00:00Z' });
    expect(rows[0].lastRun?.status).toBe('failed');
    expect(rows[1].state).toBe('never_run');
  });

  it('counts an unchanged run as success', () => {
    expect(adapterHealth(conn(), [run({ status: 'unchanged' })], NOW)[0].state).toBe('ok');
  });

  it('marks an old successful run as behind', () => {
    expect(adapterHealth(conn(), [run({ created_at: '2026-12-03T06:00:00Z' })], NOW)[0].state).toBe('stale');
  });

  it('takes the probe over runs for access, and adds adapters that only have runs', () => {
    const c = conn({ capabilities: [
      { adapter: 'analytics_usage', status: 'forbidden', http_status: 403, note: 'needs read:analytics' },
      { adapter: 'analytics_cost', status: 'hipaa_unsupported', http_status: 400, note: null },
    ] });
    const rows = adapterHealth(c, [...healthyRuns, run({ adapter: 'actor_usage' })], NOW);
    expect(rows.map((r) => [r.adapter, r.state])).toEqual([
      ['analytics_usage', 'no_access'], ['analytics_cost', 'not_offered'], ['actor_usage', 'ok'],
    ]);
  });

  it('handles a connector that was never probed', () => {
    expect(adapterHealth(conn({ capabilities: null }), [], NOW)).toEqual([]);
  });
});

describe('connectorHealth', () => {
  it('is healthy when everything refreshed and history loaded', () => {
    expect(connectorHealth(conn(), [task()], [], healthyRuns, NOW)).toEqual({ label: 'Healthy', tone: 'positive', reasons: [] });
  });

  it('warns 14 days ahead of key expiry, and counts days', () => {
    const v = connectorHealth(conn({ credential_expires_at: '2026-12-14T23:59:59Z' }), [task()], [], healthyRuns, NOW);
    expect(v.label).toBe('Healthy, with warnings');
    expect(v.reasons).toEqual(['The stored key expires in 7 days. Replace it before then to keep refreshing.']);
    expect(daysUntil('2026-12-08T13:00:00Z', NOW)).toBe(1);
    expect(connectorHealth(conn({ credential_expires_at: '2026-12-07T23:00:00Z' }), [task()], [], healthyRuns, NOW).reasons[0])
      .toBe('The stored key expires today. Replace it now to keep refreshing.');
  });

  it('needs a new key when it has expired or was rejected, without repeating the reason', () => {
    const expired = connectorHealth(conn({ credential_expires_at: '2026-12-01T00:00:00Z', schedule_state: 'paused', schedule_paused_reason: 'key_expired' }),
      [task()], [], healthyRuns, NOW);
    expect(expired).toEqual({ label: 'Needs a new key', tone: 'negative',
      reasons: ['The stored key has expired. Create a new key in Anthropic and replace it here.'] });
    const rejected = connectorHealth(conn({ schedule_state: 'paused', schedule_paused_reason: 'key_rejected' }), [task()], [], healthyRuns, NOW);
    expect(rejected.label).toBe('Needs a new key');
    expect(rejected.reasons).toEqual(['Anthropic rejected the stored key, so refresh stopped.']);
  });

  it('is paused when a person paused it, and negative when failures paused it', () => {
    expect(connectorHealth(conn({ schedule_state: 'paused', schedule_paused_reason: 'by_user' }), [task()], [], healthyRuns, NOW))
      .toMatchObject({ label: 'Paused', tone: 'neutral' });
    expect(connectorHealth(conn({ schedule_state: 'paused', schedule_paused_reason: 'failing' }), [task()], [], healthyRuns, NOW))
      .toMatchObject({ label: 'Paused', tone: 'negative', reasons: ['Refresh stopped after 5 failures in a row.'] });
  });

  it('needs attention for an open critical alert or a failing adapter, using adapter labels', () => {
    expect(connectorHealth(conn(), [task()], [alert()], healthyRuns, NOW))
      .toMatchObject({ label: 'Needs attention', reasons: ['A refresh gave up after 5 attempts.'] });
    expect(connectorHealth(conn(), [task()], [alert({ resolved_at: '2026-12-06T01:00:00Z' })], healthyRuns, NOW).label).toBe('Healthy');
    expect(connectorHealth(conn(), [task()], [alert({ connector_id: 'other' })], healthyRuns, NOW).label).toBe('Healthy');
    const failing = connectorHealth(conn(), [task()], [], [run(), run({ adapter: 'analytics_cost', status: 'failed', error: { kind: 'server_error' } })],
      NOW, (a) => (a === 'analytics_cost' ? 'Cost' : a));
    expect(failing).toMatchObject({ label: 'Needs attention', reasons: ['Cost: the last sync failed (server_error).'] });
  });

  it('is loading history while windows are open', () => {
    expect(connectorHealth(conn(), [task(), task({ status: 'queued', window_start: '2026-02-01', window_end: '2026-03-03' })], [], healthyRuns, NOW))
      .toMatchObject({ label: 'Loading history', tone: 'accent' });
  });

  it('lists limited access and lost history windows as warnings', () => {
    const c = conn({ capabilities: [...conn().capabilities!, { adapter: 'actor_usage', status: 'forbidden', http_status: 403, note: null }] });
    const v = connectorHealth(c, [task(), task({ status: 'dead', window_start: '2026-02-01', window_end: '2026-03-03' })], [], healthyRuns, NOW);
    expect(v.label).toBe('Healthy, with warnings');
    expect(v.reasons).toEqual(['actor_usage: the key has no access.', '1 history period could not load.']);
  });

  it('describes a per-session connection and does not call it behind', () => {
    const v = connectorHealth(conn({ credential_status: 'none', credential_expires_at: null }), [], [],
      [run({ created_at: '2026-11-01T00:00:00Z' })], NOW);
    expect(v.label).toBe('Not kept connected');
    expect(v.reasons).toHaveLength(1);
  });

  it('is disconnected once the key is destroyed', () => {
    expect(connectorHealth(conn({ credential_status: 'revoked' }), [], [alert()], [], NOW)).toMatchObject({ label: 'Disconnected', tone: 'neutral' });
  });
});
