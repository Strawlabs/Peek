import { describe, expect, it } from 'vitest';
import {
  defaultRange, lastDay, parseRange, reminders, suggestionState, suspectNotices,
  type BindingRow, type ConflictRow, type KeySuggestion,
} from '../lib/bindings';

const TODAY = '2026-12-07';
const label = (t: string, id: string) => `${t}:${id}`;
const binding = (o: Partial<BindingRow> = {}): BindingRow => ({
  id: 'b1', subject_type: 'principal', subject_id: 'k1', target_type: 'application', target_id: 'app1', mode: 'exclusive',
  state: 'active', valid_days: '[2026-12-01,2027-05-30)', attested_on: '2026-12-01', suspect_since: null, suspect_reason: null,
  ended_reason: null, ...o,
});
const key = (o: Partial<KeySuggestion> = {}): KeySuggestion => ({
  principal_id: 'k1', external_id: 'apikey_1', name: 'prod', partial_key_hint: null, provider_status: 'active', expires_at: null,
  listed: true, scope_id: null, last_seen: null, cost_90d: 0, bindings: [], ...o,
});
const live = { id: 'b1', target_type: 'application', target_id: 'app1', mode: 'exclusive' as const, state: 'active' as const, valid_from: '2026-12-01', valid_to: '2027-05-30' };

describe('ranges', () => {
  it('parses Postgres dateranges, open or closed', () => {
    expect(parseRange('[2026-12-01,2027-05-30)')).toEqual({ from: '2026-12-01', to: '2027-05-30' });
    expect(parseRange('[2026-12-01,)')).toEqual({ from: '2026-12-01', to: null });
    expect(() => parseRange('nonsense')).toThrow(/Unreadable/);
  });
  it('shows the last day a binding applies', () => {
    expect(lastDay('2027-01-01')).toBe('2026-12-31');
    expect(lastDay(null)).toBeNull();
  });
  it('defaults a new binding to today for the org maximum', () => {
    expect(defaultRange(TODAY, 180)).toEqual({ from: TODAY, to: '2027-06-05' });
  });
});

describe('suggestionState', () => {
  it('suggests what has spend or is an active listed key, and nothing archived or expired', () => {
    expect(suggestionState(key({ cost_90d: '4.00' }))).toBe('suggested');
    expect(suggestionState(key())).toBe('suggested');
    expect(suggestionState(key({ provider_status: 'expired' }))).toBe('idle');
    expect(suggestionState({ bindings: [], cost_90d: 0, archived_at: '2026-06-30' })).toBe('idle');
    expect(suggestionState({ bindings: [], cost_90d: 12, archived_at: '2026-06-30' })).toBe('suggested');
    expect(suggestionState({ bindings: [], cost_90d: 0 })).toBe('idle');
  });
  it('shows a key covered by a workspace binding, unless it has its own binding', () => {
    const cov = { ...live, id: 'w1', scope_id: 's1' };
    expect(suggestionState(key({ covered_by: [cov] }))).toBe('covered');
    expect(suggestionState(key({ covered_by: [{ ...cov, state: 'suspect' }] }))).toBe('suspect');
    expect(suggestionState(key({ bindings: [live], covered_by: [{ ...cov, state: 'suspect' }] }))).toBe('bound');
  });
  it('shows bound and suspect', () => {
    expect(suggestionState(key({ bindings: [live] }))).toBe('bound');
    expect(suggestionState(key({ bindings: [live, { ...live, id: 'b2', state: 'suspect' }] }))).toBe('suspect');
  });
});

describe('reminders', () => {
  it('reminds 14 days before an exclusive binding ends, soonest first', () => {
    const r = reminders([
      binding({ id: 'b1', valid_days: '[2026-12-01,2026-12-20)' }),
      binding({ id: 'b2', valid_days: '[2026-12-01,2026-12-08)' }),
      binding({ id: 'b3', valid_days: '[2026-12-01,2027-01-30)' }),
      binding({ id: 'b4', valid_days: '[2026-12-01,2026-12-10)', state: 'revoked' }),
      binding({ id: 'b5', valid_days: '[2026-11-01,2026-12-07)' }),
    ], [], TODAY, label);
    expect(r.map((x) => [x.bindingId, x.days])).toEqual([['b2', 1], ['b1', 13]]);
    expect(r[0].text).toBe('principal:k1 → application:app1 ends after today (last day 2026-12-07). Attest again to keep attributing.');
    expect(r[1].text).toContain('ends in 13 days (last day 2026-12-19)');
  });
  it('reminds when a bound key expires at Anthropic, or is no longer usable there', () => {
    const r = reminders([], [
      key({ principal_id: 'k1', bindings: [live], expires_at: '2026-12-17T12:00:00Z' }),
      key({ principal_id: 'k2', bindings: [live], expires_at: '2027-03-01T00:00:00Z' }),
      key({ principal_id: 'k3', bindings: [], expires_at: '2026-12-08T00:00:00Z' }),
      key({ principal_id: 'k4', bindings: [live], provider_status: 'archived' }),
      key({ principal_id: 'k5', bindings: [live], expires_at: '2026-12-07T23:00:00Z' }),
    ], TODAY, label);
    expect(r.map((x) => [x.kind, x.principalId, x.days])).toEqual([
      ['key_unusable', 'k4', null], ['key_expiring', 'k5', 0], ['key_expiring', 'k1', 10],
    ]);
    expect(r[1].text).toBe('principal:k5 expires at Anthropic today. Its replacement needs its own binding.');
    expect(r[0].text).toContain('is archived at Anthropic');
  });
  it('reminds for a key covered by a workspace binding, with the workspace step', () => {
    const r = reminders([], [key({ principal_id: 'k6', covered_by: [{ ...live, id: 'w1', scope_id: 's1' }], expires_at: '2026-12-10T00:00:00Z' })], TODAY, label);
    expect(r).toHaveLength(1);
    expect(r[0].text).toBe('principal:k6 expires at Anthropic in 3 days. Add its replacement to the workspace binding (attest it again), or the workspace stops attributing once the new key is used.');
  });
});

describe('suspectNotices', () => {
  const conflicts: ConflictRow[] = [
    { binding_id: 'b1', check: 'uncovered_principal', day: '2026-12-03', detail: {} },
    { binding_id: 'b1', check: 'uncovered_principal', day: '2026-12-04', detail: {} },
    { binding_id: 'b1', check: 'chain_conflict', day: '2026-12-04', detail: {} },
    { binding_id: 'other', check: 'specific_override', day: '2026-12-04', detail: {} },
  ];
  it('explains each suspect binding from its conflicts, newest first', () => {
    const n = suspectNotices([
      binding({ id: 'b1', state: 'suspect', suspect_since: '2026-12-03' }),
      binding({ id: 'b9', state: 'suspect', suspect_since: '2026-12-05', suspect_reason: 'specific_override' }),
      binding({ id: 'b2' }),
    ], conflicts);
    expect(n.map((x) => [x.binding.id, x.since, x.conflictDays])).toEqual([['b9', '2026-12-05', 0], ['b1', '2026-12-03', 2]]);
    expect(n[1].reasons).toEqual(['A key not on the confirmed list was used in this workspace', 'Two exclusive bindings on the same key or workspace point to different owners']);
    expect(n[0].reasons).toEqual(['A more specific binding points to a different owner']);
  });
});
