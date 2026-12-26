// @vitest-environment node
import { describe, expect, it, vi } from 'vitest';
import {
  AnthropicAdminClient, keyRow, probe, probeAdminListing, pullAdminListing, workspaceRow,
} from '../../../supabase/functions/_shared/anthropic/index.ts';
import { handleMockRequest } from '../../../supabase/functions/_shared/anthropic/mock.ts';

const NOW = new Date('2026-12-06T12:00:00Z');
const TODAY = '2026-12-06';

function mockFetch(override?: (url: string) => Response | null) {
  const calls: string[] = [];
  const impl = vi.fn(async (input: string | URL | Request, init?: RequestInit) => {
    const url = String(input);
    calls.push(url);
    const o = override?.(url);
    if (o) return o;
    const headers = Object.fromEntries(Object.entries((init?.headers ?? {}) as Record<string, string>).map(([k, v]) => [k.toLowerCase(), v]));
    const res = handleMockRequest(url, headers, NOW);
    return new Response(JSON.stringify(res.body), { status: res.status, headers: { 'content-type': 'application/json' } });
  });
  return { impl: impl as unknown as typeof fetch, calls };
}
const client = (key: string, f: typeof fetch) =>
  new AnthropicAdminClient({ credential: { type: 'api_key', value: key }, baseUrl: 'https://mock.anthropic.test', fetchImpl: f, sleep: async () => {} });

describe('keyRow and workspaceRow', () => {
  it('keeps only the documented fields', () => {
    expect(keyRow({
      id: 'apikey_1', type: 'api_key', name: ' prod ', partial_key_hint: 'sk-ant-api03-R2D...igAA', status: 'active',
      created_at: '2026-01-05T00:00:00Z', expires_at: '2027-01-05T00:00:00+01:00', created_by: { id: 'user_1', type: 'user' },
      scope: { type: 'workspace', workspace_id: 'wrkspc_1' },
      // Not documented for Peek's use: dropped.
      ...({ principal: { type: 'user_actor', user_id: 'user_1' } } as object),
    })).toEqual({
      id: 'apikey_1', name: 'prod', partial_key_hint: 'sk-ant-api03-R2D...igAA', status: 'active', workspace_id: 'wrkspc_1',
      expires_at: '2027-01-04T23:00:00.000Z', created_at: '2026-01-05T00:00:00.000Z', created_by_type: 'user',
    });
  });

  it('treats an organization-scoped key as having no workspace, and a null expiry as never', () => {
    const r = keyRow({ id: 'apikey_2', status: 'inactive', scope: { type: 'organization' }, expires_at: null, created_by: null });
    expect(r).toMatchObject({ workspace_id: null, expires_at: null, created_by_type: null, name: null, partial_key_hint: null });
  });

  it('fails loudly on an unknown status or a missing id', () => {
    expect(() => keyRow({ id: 'apikey_3', status: 'deleted' })).toThrow(/unknown status "deleted"/);
    expect(() => keyRow({ id: '', status: 'active' })).toThrow(/without id/);
    expect(() => workspaceRow({ id: ' ' })).toThrow(/without id/);
  });

  it('reads a workspace name and archive time', () => {
    expect(workspaceRow({ id: 'wrkspc_1', name: 'Old', archived_at: '2026-06-30T00:00:00Z' }))
      .toEqual({ id: 'wrkspc_1', name: 'Old', archived_at: '2026-06-30T00:00:00.000Z' });
  });
});

describe('probing the listings', () => {
  it('finds both listings readable with a Console admin key, and adds them to the Console probe', async () => {
    const caps = await probeAdminListing(client('sk-ant-admin01-demo-console', mockFetch().impl));
    expect(caps.map((c) => [c.adapter, c.status])).toEqual([['admin_api_keys', 'ok'], ['admin_workspaces', 'ok']]);
    const p = await probe(client('sk-ant-admin01-demo-console', mockFetch().impl), TODAY);
    expect(p.capabilities.filter((c) => c.adapter.startsWith('admin_')).map((c) => c.status)).toEqual(['ok', 'ok']);
  });

  it('does not probe them for Claude Enterprise', async () => {
    const { impl, calls } = mockFetch();
    const p = await probe(client('sk-ant-api01-demo-enterprise', impl), TODAY);
    expect(p.family).toBe('claude_enterprise');
    expect(p.capabilities.some((c) => c.adapter.startsWith('admin_'))).toBe(false);
    expect(calls.some((u) => u.includes('/api_keys') || u.includes('/workspaces'))).toBe(false);
  });

  it('records a key without access as forbidden', async () => {
    const caps = await probeAdminListing(client('sk-ant-api01-demo-enterprise', mockFetch().impl));
    expect(caps.map((c) => c.status)).toEqual(['forbidden', 'forbidden']);
  });
});

describe('pullAdminListing', () => {
  it('reads every key (all statuses) and every workspace, default and archived included, across pages', async () => {
    const { impl, calls } = mockFetch();
    const c = new AnthropicAdminClient({ credential: { type: 'api_key', value: 'sk-ant-admin01-demo-console' }, baseUrl: 'https://mock.anthropic.test', fetchImpl: impl, sleep: async () => {} });
    const l = await pullAdminListing(c, { keys: true, workspaces: true });
    expect(l.keys?.map((k) => [k.id, k.status, k.workspace_id])).toEqual([
      ['apikey_01SEARCHPLATFORM', 'active', 'wrkspc_01PLATFORM'],
      ['apikey_01BATCHRESEARCH', 'active', 'wrkspc_01RESEARCH'],
      ['apikey_01OLDPROTO', 'expired', 'wrkspc_01OLD'],
    ]);
    expect(l.keys?.[0].expires_at).toBe('2026-12-16T12:00:00.000Z');
    expect(l.workspaces?.map((w) => [w.id, w.archived_at])).toEqual([
      ['wrkspc_01DEFAULT', null], ['wrkspc_01PLATFORM', null], ['wrkspc_01RESEARCH', null], ['wrkspc_01OLD', '2026-06-30T00:00:00.000Z'],
    ]);
    expect(calls.find((u) => u.includes('/workspaces'))).toMatch(/include_archived=true.*include_default=true/);
    expect(calls.find((u) => u.includes('/api_keys'))).not.toContain('status=');
    expect(l.runs.map((r) => [r.adapter, r.status, r.rows_read])).toEqual([['admin_workspaces', 'ok', 4], ['admin_api_keys', 'ok', 3]]);
  });

  it('follows after_id pages', async () => {
    const { impl, calls } = mockFetch((url) => {
      if (!url.includes('/api_keys')) return null;
      const after = new URL(url).searchParams.get('after_id');
      const page = after
        ? { data: [{ id: 'apikey_b', status: 'archived' }], has_more: false, first_id: 'apikey_b', last_id: 'apikey_b' }
        : { data: [{ id: 'apikey_a', status: 'active' }], has_more: true, first_id: 'apikey_a', last_id: 'apikey_a' };
      return new Response(JSON.stringify(page), { status: 200 });
    });
    const l = await pullAdminListing(client('sk-ant-admin01-demo-console', impl), { keys: true, workspaces: false });
    expect(l.keys?.map((k) => k.id)).toEqual(['apikey_a', 'apikey_b']);
    expect(calls.filter((u) => u.includes('/api_keys'))[1]).toContain('after_id=apikey_a');
  });

  it('leaves a list it could not read as null and records the failure, without failing the other', async () => {
    const l = await pullAdminListing(client('sk-ant-admin01-demo-console', mockFetch((url) =>
      url.includes('/api_keys') ? new Response(JSON.stringify({ type: 'error', error: { type: 'permission_error', message: 'no' } }), { status: 403 }) : null).impl),
    { keys: true, workspaces: true });
    expect(l.keys).toBeNull();
    expect(l.workspaces).toHaveLength(4);
    expect(l.runs.find((r) => r.adapter === 'admin_api_keys')).toMatchObject({ status: 'failed', error: { kind: 'forbidden', status: 403 } });
  });

  it('stops on a rejected key', async () => {
    await expect(pullAdminListing(client('sk-ant-admin01-demo-console', mockFetch(() =>
      new Response(JSON.stringify({ type: 'error', error: { type: 'authentication_error', message: 'invalid x-api-key' } }), { status: 401 })).impl),
    { keys: true, workspaces: true })).rejects.toMatchObject({ kind: 'unauthorized' });
  });
});
