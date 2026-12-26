import { describe, expect, it, vi } from 'vitest';
import { probeAndRegister, replacementProblem, rpcFailure, type IngestPort, type PortError } from '../../../supabase/functions/_shared/anthropic/index.ts';
import { handleMockRequest } from '../../../supabase/functions/_shared/anthropic/mock.ts';

const fetchImpl = (async (url: string | URL | Request, init?: RequestInit) => {
  const r = handleMockRequest(String(url), Object.fromEntries(new Headers(init?.headers)), new Date('2026-12-26T12:00:00Z'));
  return new Response(JSON.stringify(r.body), { status: r.status });
}) as typeof fetch;

const register = (error: PortError) => {
  const port: IngestPort = {
    findConnector: async () => null, rpc: async () => ({ data: null, error }),
    storeEvidence: async () => {}, newestComplianceAt: async () => null,
  };
  return probeAndRegister(port, { orgId: 'o', credential: { type: 'api_key', value: 'sk-ant-api01-demo-enterprise' }, baseUrl: 'https://mock.test',
    fetchImpl, sleep: async () => {}, today: '2026-12-26', kind: 'analytics', forceProbe: true });
};
const refused = (details: string | null) => ({ code: 'PK409', message: 'this workspace already has a Claude Enterprise connection', details });

describe('a new Claude Enterprise key in a workspace that has one', () => {
  it('names the connection so its key can be replaced', async () => {
    await expect(register(refused(JSON.stringify({ id: 'c1', name: 'Acme Enterprise', fingerprint: 'sk-ant-api01-…aaaa', different_organization: false }))))
      .rejects.toMatchObject({ status: 409, body: { code: 'enterprise_already_connected', existing: { id: 'c1', name: 'Acme Enterprise' },
        error: expect.stringContaining('replace the key on that connection') } });
  });
  it('does not offer a replacement for a different organization', async () => {
    const e = await register(refused(JSON.stringify({ id: 'c1', name: 'Acme Enterprise', different_organization: true }))).catch((x) => x);
    expect(e.body.code).toBe('other_enterprise_connected');
    expect(e.body.existing).toBeUndefined();
  });
  it('still explains itself without details', async () => {
    await expect(register(refused(null))).rejects.toMatchObject({ status: 409, body: { existing: { id: null } } });
  });
});

describe('replacementProblem', () => {
  const reg = (family: 'claude_enterprise' | 'anthropic_console', id: string | null) => ({ family, organization: { id, name: null } });
  it('accepts the same kind and organization, or an organization nobody can name', () => {
    expect(replacementProblem({ family: 'claude_enterprise', external_org_id: null }, reg('claude_enterprise', null))).toBeNull();
    expect(replacementProblem({ family: 'anthropic_console', external_org_id: 'a' }, reg('anthropic_console', 'a'))).toBeNull();
  });
  it('refuses another kind or another organization', () => {
    expect(replacementProblem({ family: 'claude_enterprise' }, reg('anthropic_console', 'a'))).toMatch(/different kind/);
    expect(replacementProblem({ family: 'anthropic_console', external_org_id: 'a' }, reg('anthropic_console', 'b'))).toMatch(/different Anthropic organization/);
  });
});

describe('rpcFailure', () => {
  it('never shows constraint names, but keeps messages written for people', () => {
    const log = vi.spyOn(console, 'error').mockImplementation(() => {});
    const raw = rpcFailure({ code: '23505', message: 'duplicate key value violates unique constraint "consumption_org_id_source_kind_dedupe_key_revision_key"' });
    expect(raw.status).toBe(422);
    expect(raw.body.error).toBe('Peek could not load this data. Nothing was added.');
    expect(log).toHaveBeenCalledOnce();
    log.mockRestore();
    expect(rpcFailure({ code: '22023', message: 'connector not found' }).body.error).toBe('connector not found');
  });
});
