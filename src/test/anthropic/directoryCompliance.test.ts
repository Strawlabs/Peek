// @vitest-environment node
import { describe, expect, it, vi } from 'vitest';
import {
  AnthropicAdminClient,
  activityMetadata,
  probe,
  probeCompliance,
  pullCompliance,
  pullMembers,
  type ApiActivity,
} from '../../../supabase/functions/_shared/anthropic/index.ts';
import { handleMockRequest } from '../../../supabase/functions/_shared/anthropic/mock.ts';

const NOW = new Date('2026-12-06T12:00:00Z');
const TODAY = '2026-12-06';
const ENTERPRISE_KEY = 'sk-ant-api01-demo-enterprise';
const COMPLIANCE_KEY = 'sk-ant-api01-demo-compliance';

function mockFetch() {
  const calls: Array<{ url: string; method: string }> = [];
  const impl = vi.fn(async (input: string | URL | Request, init?: RequestInit) => {
    const url = String(input);
    calls.push({ url, method: init?.method ?? 'GET' });
    const headers = Object.fromEntries(Object.entries((init?.headers ?? {}) as Record<string, string>).map(([k, v]) => [k.toLowerCase(), v]));
    const res = handleMockRequest(url, headers, NOW);
    return new Response(JSON.stringify(res.body), { status: res.status, headers: { 'content-type': 'application/json' } });
  });
  return { impl: impl as unknown as typeof fetch, calls };
}
const client = (key: string, f: typeof fetch) =>
  new AnthropicAdminClient({ credential: { type: 'api_key', value: key }, baseUrl: 'https://mock.anthropic.test', fetchImpl: f, sleep: async () => {} });

// Values in the mock's activity records that are NOT metadata.
const CONTENT = ['Q3 board pack draft', 'salaries.xlsx', '203.0.113.7', 'Mozilla/5.0', '"off"', '"previous_value":', '"chat_name":'];

describe('activityMetadata (the allowlist)', () => {
  const rec = (extra: Record<string, unknown>): ApiActivity => ({
    id: 'activity_1', created_at: '2026-10-03T09:15:00+02:00', type: 'claude_chat_created',
    organization_id: 'org_1', organization_uuid: 'uuid-1',
    actor: { type: 'user_actor', id: 'user_01A', email_address: 'Alice@Acme.test', ip_address: '203.0.113.7' }, ...extra,
  });

  it('keeps common fields, the actor and ID references; drops everything else by name', () => {
    const row = activityMetadata(rec({ claude_chat_id: 'claude_chat_9', claude_file_ids: ['claude_file_1', 'claude_file_2'], chat_name: 'Q3 board pack draft' }));
    expect(row).toEqual({
      activity_id: 'activity_1', occurred_at: '2026-10-03T07:15:00.000Z', activity_type: 'claude_chat_created',
      organization_external_id: 'uuid-1', actor_type: 'user_actor', actor_external_id: 'user_01A', actor_email: 'alice@acme.test',
      refs: { claude_chat_id: 'claude_chat_9', claude_file_ids: ['claude_file_1', 'claude_file_2'] },
      dropped_fields: ['actor.ip_address', 'chat_name'],
    });
  });

  it('drops an ID-named field whose value is not an ID', () => {
    const row = activityMetadata(rec({ project_id: 'my secret project name', session_id: { nested: true } }));
    expect(row.refs).toEqual({});
    expect(row.dropped_fields).toEqual(['actor.ip_address', 'project_id', 'session_id']);
  });

  it('fails loudly on a record without the documented common fields', () => {
    expect(() => activityMetadata({ id: 'a', type: 't' } as unknown as ApiActivity)).toThrow(/created_at/);
    expect(() => activityMetadata({ id: 'a', type: 't', created_at: 'yesterday' })).toThrow(/unreadable/);
  });

  it('ignores an email-shaped value that is not an email', () => {
    const row = activityMetadata(rec({ actor: { type: 'api_actor', api_key_id: 'apikey_01X', email_address: 'not an email' } }));
    expect([row.actor_external_id, row.actor_email]).toEqual(['apikey_01X', null]);
  });
});

describe('directory and compliance pulls against the mock', () => {
  it('lists members with the analytics key, paging by ID', async () => {
    const { impl, calls } = mockFetch();
    const c = new AnthropicAdminClient({ credential: { type: 'api_key', value: ENTERPRISE_KEY }, baseUrl: 'https://mock.anthropic.test', fetchImpl: impl, sleep: async () => {} });
    const res = await c.getAll<{ id: string }>('/v1/organizations/users', { limit: 2 });
    expect(res.rows.map((r) => r.id)).toEqual(['user_01ALICE', 'user_01BOB', 'user_01DAVE']);
    expect(calls[1].url).toContain('after_id=user_01BOB');
    const m = await pullMembers(client(ENTERPRISE_KEY, mockFetch().impl));
    expect(m.members?.map((x) => x.email)).toEqual(['alice@acme.test', 'bob@acme.test', 'dave@acme.test']);
    expect(m.runs).toEqual([expect.objectContaining({ adapter: 'directory_members', status: 'ok', complete: true })]);
  });

  it('reports members as forbidden, not failed, when the analytics key lacks read:members', async () => {
    const m = await pullMembers(client(COMPLIANCE_KEY, mockFetch().impl));
    expect(m.members).toBeNull();
    expect(m.runs[0]).toMatchObject({ status: 'failed', complete: false, error: { kind: 'forbidden' } });
  });

  it('probes an Enterprise key for members as an optional capability', async () => {
    const p = await probe(client(ENTERPRISE_KEY, mockFetch().impl), TODAY);
    expect(p.capabilities.find((c) => c.adapter === 'directory_members')).toMatchObject({ status: 'ok' });
  });

  it('probes the Compliance key and finds the parent organization', async () => {
    const p = await probeCompliance(client(COMPLIANCE_KEY, mockFetch().impl), TODAY);
    expect(Object.fromEntries(p.capabilities.map((c) => [c.adapter, c.status]))).toEqual(
      { compliance_activities: 'ok', directory_groups: 'ok', compliance_organizations: 'ok' });
    expect(p.organization).toEqual({ id: '0f0e0d0c-1111-4222-8333-444455556666', name: 'Acme (demo)' });
    const wrong = await probeCompliance(client(ENTERPRISE_KEY, mockFetch().impl), TODAY);
    expect(wrong.capabilities.every((c) => c.status === 'forbidden')).toBe(true);
  });

  it('pulls groups, members and the October Activity Feed as metadata only', async () => {
    const { impl, calls } = mockFetch();
    const r = await pullCompliance(client(COMPLIANCE_KEY, impl), '2026-10-01T00:00:00Z', '2026-11-01T00:00:00Z');
    expect(r.runs.every((x) => x.status === 'ok' && x.complete)).toBe(true);
    expect(r.groups?.map((g) => [g.external_group_id, g.source_type, g.role_ids])).toEqual([
      ['rbac_grp_01ENG', 'scim', ['rbac_role_01USER']], ['rbac_grp_01FIN', 'direct', []]]);
    expect(r.group_members?.map((m) => `${m.external_group_id}:${m.email}`)).toEqual([
      'rbac_grp_01ENG:bob@acme.test', 'rbac_grp_01ENG:dave@acme.test', 'rbac_grp_01FIN:alice@acme.test']);
    // 31 days x 2 records, plus one admin event on days 5, 10, ... 30.
    expect(r.activities).toHaveLength(31 * 2 + 6);
    expect(r.activities[0].occurred_at < r.activities[r.activities.length - 1].occurred_at).toBe(true);
    expect(r.activities.find((a) => a.activity_type === 'claude_file_uploaded')?.refs).toEqual({ claude_chat_id: 'claude_chat_1A', claude_file_id: 'claude_file_1B' });
    expect(r.warnings.join(' ')).toMatch(/not stored \(metadata only\): actor\.ip_address, actor\.user_agent, chat_name, file_name, new_value, previous_value, setting_name/);
    // No content value survives, and Peek only ever reads.
    const serialized = JSON.stringify(r);
    for (const v of CONTENT) expect(serialized).not.toContain(v);
    expect(calls.every((c) => c.method === 'GET')).toBe(true);
    expect(calls.some((c) => /\/v1\/compliance\/(apps|organizations\/[^/]+\/users|groups\/[^/]+\/members)/.test(c.url))).toBe(false);
  });

  it('keeps the activity window it read and rejects nothing silently', async () => {
    const r = await pullCompliance(client(COMPLIANCE_KEY, mockFetch().impl), '2026-10-05T00:00:00Z', '2026-10-06T00:00:00Z');
    expect(r.activity_window).toEqual({ since: '2026-10-05T00:00:00Z', until: '2026-10-06T00:00:00Z' });
    expect(r.activities.map((a) => a.activity_type)).toEqual(['claude_chat_created', 'claude_file_uploaded', 'claude_organization_settings_updated']);
    expect(r.activities[2]).toMatchObject({ actor_type: 'admin_api_key_actor', actor_external_id: 'apikey_01ADMIN', actor_email: null });
  });

  it('refuses the Compliance key on the usage and cost endpoints', async () => {
    const p = await probe(client(COMPLIANCE_KEY, mockFetch().impl), TODAY);
    expect(p.capabilities.filter((c) => c.adapter.startsWith('analytics_')).every((c) => c.status === 'forbidden')).toBe(true);
  });
});
