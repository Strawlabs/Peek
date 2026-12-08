// @vitest-environment node
import { describe, expect, it } from 'vitest';
import { AnthropicApiError } from '../../../supabase/functions/_shared/anthropic/client.ts';
import { handleMockRequest } from '../../../supabase/functions/_shared/anthropic/mock.ts';
import { RunFailure, type IngestPort } from '../../../supabase/functions/_shared/anthropic/run.ts';
import { SyncInputError } from '../../../supabase/functions/_shared/anthropic/sync.ts';
import { EnvelopeError, LocalUnwrapper, importKekPublicKey, sealSecret, toBase64 } from '../../../supabase/functions/_shared/crypto/envelope.ts';
import { checkPath, gcsEvidenceStore } from '../../../services/ingestion-worker/src/evidence.ts';
import { classify, classifyAllocation, effectiveWindow, runOnce, scrub, transientRunFailure, type Lease, type Outcome, type WorkerDb } from '../../../services/ingestion-worker/src/worker.ts';

const pem = (label: string, der: ArrayBuffer) =>
  `-----BEGIN ${label}-----\n${toBase64(new Uint8Array(der)).replace(/(.{64})/g, '$1\n')}\n-----END ${label}-----\n`;

const KEY = 'sk-ant-admin01-demo-console';

async function setup(opts: { secret?: string; window?: [string, string]; family?: NonNullable<Lease['connector']>['family']; rpcError?: { code: string; message: string }; baseUrl?: string } = {}) {
  const kp = await crypto.subtle.generateKey(
    { name: 'RSA-OAEP', modulusLength: 3072, publicExponent: new Uint8Array([1, 0, 1]), hash: 'SHA-256' }, true, ['encrypt', 'decrypt']);
  const pub = await importKekPublicKey(pem('PUBLIC KEY', await crypto.subtle.exportKey('spki', kp.publicKey)));
  const unwrapper = await LocalUnwrapper.fromPem('local:t', pem('PRIVATE KEY', await crypto.subtle.exportKey('pkcs8', kp.privateKey)));
  const ctx = { orgId: 'org_w', connectorId: 'c1', credentialId: 'k1', provider: 'anthropic' };
  const envelope = await sealSecret(opts.secret ?? KEY, ctx, 'local:t', pub);
  const lease: Lease = {
    task: { id: 't1', org_id: 'org_w', connector_id: 'c1', kind: 'backfill',
            window_start: opts.window?.[0] ?? '2026-10-01', window_end: opts.window?.[1] ?? '2026-10-31', attempts: 1, max_attempts: 5 },
    connector: { family: opts.family ?? 'anthropic_console', name: 'Acme', external_org_id: 'org_01DEMOCONSOLE', auth_type: 'api_key',
                 capabilities: [{ adapter: 'analytics_usage', status: 'ok' }, { adapter: 'analytics_cost', status: 'ok' }] },
    credential: { id: 'k1', version: 1, envelope },
    context: { compliance_newest_at: null },
  };
  const calls = { rpc: [] as Array<{ fn: string; args: Record<string, unknown> }>, evidence: [] as string[],
                  finish: [] as Array<{ outcome: Outcome; result: unknown; error: unknown }>, leased: 0, heartbeats: 0 };
  const port: IngestPort = {
    findConnector: async () => null,
    newestComplianceAt: async () => null,
    storeEvidence: async (path) => { calls.evidence.push(path); },
    rpc: async (fn, args) => {
      calls.rpc.push({ fn, args });
      return opts.rpcError ? { data: null, error: opts.rpcError } : { data: { status: 'loaded' }, error: null };
    },
  };
  const db: WorkerDb = {
    lease: async () => (calls.leased++ === 0 ? lease : null),
    heartbeat: async () => { calls.heartbeats++; return true; },
    finish: async (_id, outcome, result, error) => { calls.finish.push({ outcome, result, error }); return outcome; },
    port: () => port,
  };
  const fetchImpl: typeof fetch = async (input, init) => {
    const h = new Headers(init?.headers);
    const r = handleMockRequest(String(input), { 'x-api-key': h.get('x-api-key'), authorization: h.get('authorization'),
      'anthropic-beta': h.get('anthropic-beta') }, new Date('2026-12-07T12:00:00Z'));
    return new Response(JSON.stringify(r.body), { status: r.status, headers: r.headers });
  };
  const logs: string[] = [];
  const deps = {
    db, unwrapper, workerId: 'w1', fetchImpl, anthropicBaseUrl: opts.baseUrl ?? 'https://mock.test', sleep: async () => {}, now: () => new Date('2026-12-07T12:00:00Z'),
    log: (_l: string, m: string, f?: Record<string, unknown>) => logs.push(`${m} ${JSON.stringify(f ?? {})}`),
    setInterval: () => 0, clearInterval: () => {},
  };
  return { deps, calls, logs };
}

describe('ingestion worker', () => {
  it('opens the stored key, syncs the window and reports success with counts only', async () => {
    const { deps, calls, logs } = await setup();
    expect(await runOnce(deps)).toBe(true);
    expect(calls.rpc.map((c) => c.fn)).toEqual(['connector_ingest']);
    expect(calls.rpc[0].args.p_org_id).toBe('org_w');
    expect(calls.evidence[0]).toMatch(/^org_w\/api\/anthropic\/c1\/2026-10-01_2026-10-31_[0-9a-f]{16}\.json$/);
    expect(calls.finish).toHaveLength(1);
    expect(calls.finish[0].outcome).toBe('succeeded');
    expect(Object.keys(calls.finish[0].result as object).sort()).toEqual(
      expect.arrayContaining(['rows', 'window_start', 'window_end']));
    expect(JSON.stringify(calls.finish[0].result)).not.toContain('"usage":[');
    expect(logs.join('\n')).not.toContain(KEY);
    expect(await runOnce(deps)).toBe(false);
  });

  it('pauses on a rejected key (auth_failed) and never logs it', async () => {
    const { deps, calls, logs } = await setup({ secret: 'sk-ant-admin01-unknown-key' });
    await runOnce(deps);
    expect(calls.finish[0].outcome).toBe('auth_failed');
    expect(logs.join('\n')).not.toContain('unknown-key');
  });

  it('fails a task whose key does not open (wrong context), without calling Anthropic', async () => {
    const s = await setup();
    // Same envelope, different connector: the AAD no longer matches.
    const orig = s.deps.db.lease;
    s.deps.db.lease = async (w, n) => { const l = await orig(w, n); return l && { ...l, task: { ...l.task, connector_id: 'c2' } }; };
    await runOnce(s.deps);
    expect(s.calls.finish[0]).toMatchObject({ outcome: 'failed', error: { kind: 'credential' } });
    expect(s.calls.rpc).toHaveLength(0);
  });

  it('retries load failures that are the server\'s fault and fails those that are not', async () => {
    const a = await setup({ rpcError: { code: 'XX000', message: 'boom' } });
    await runOnce(a.deps);
    expect(a.calls.finish[0].outcome).toBe('retry');
    const b = await setup({ rpcError: { code: '23514', message: 'check' } });
    await runOnce(b.deps);
    expect(b.calls.finish[0].outcome).toBe('failed');
  });

  it('retries a window when Anthropic is down, even though the sync itself returned', async () => {
    const { deps, calls, logs } = await setup({ baseUrl: 'https://mock.test/outage' });
    await runOnce(deps);
    expect(calls.finish).toHaveLength(1);
    expect(calls.finish[0]).toMatchObject({ outcome: 'retry', result: null, error: { kind: 'server_error', status: 503 } });
    expect(logs.join('\n')).not.toContain(KEY);
  });

  it('pauses when the key is revoked after it was stored', async () => {
    const { deps, calls } = await setup({ baseUrl: 'https://mock.test/revoked' });
    await runOnce(deps);
    expect(calls.finish[0]).toMatchObject({ outcome: 'auth_failed', error: { kind: 'unauthorized' } });
    expect(calls.rpc.map((c) => c.fn)).toEqual(['connector_record_failure']);
  });

  it('treats only transient source failures as a reason to retry', () => {
    const run = (adapter: string, status: string, kind?: string) =>
      ({ adapter, status, error: kind ? { kind, status: null, message: 'm sk-ant-admin01-secret' } : null });
    expect(transientRunFailure(undefined)).toBeNull();
    expect(transientRunFailure([run('analytics_usage', 'ok')])).toBeNull();
    // A missing scope or a check that did not reconcile will not change on a retry.
    expect(transientRunFailure([run('actor_usage', 'failed', 'forbidden'), run('analytics_cost', 'failed', 'reconciliation_mismatch')])).toBeNull();
    for (const k of ['rate_limited', 'server_error', 'network', 'cursor_expired']) {
      expect(transientRunFailure([run('analytics_usage', 'ok'), run('analytics_cost', 'failed', k)]))
        .toMatchObject({ kind: k, adapter: 'analytics_cost' });
    }
    expect(JSON.stringify(transientRunFailure([run('a', 'failed', 'network')]))).not.toContain('secret');
  });

  it('allocates the synced window after a successful sync and reports it on the task', async () => {
    const { deps, calls } = await setup({ window: ['2026-11-01', '2026-12-31'] });
    const seen: Array<[string, string, string]> = [];
    const summary = { run_id: 'r1', epoch: 4, calc_version: 'alloc-v1.0', cells: 2, rows: 4, direct_cells: 1, unattributed_cells: 3,
                      seat_charges: 0, seat_rows: 0 };
    deps.db.allocate = async (task, from, to) => { seen.push([task, from, to]); return summary; };
    await runOnce(deps);
    // The window as synced: clamped to today, inclusive days.
    expect(seen).toEqual([['t1', '2026-11-01', '2026-12-07']]);
    expect(calls.finish[0]).toMatchObject({ outcome: 'succeeded', result: { allocation: summary } });
  });

  it('keeps a sync that loaded even when its allocation fails, and records why', async () => {
    const { deps, calls, logs } = await setup();
    deps.db.allocate = async () => { throw Object.assign(new Error(`cell k is not fully allocated (key ${KEY})`), { code: '23514' }); };
    await runOnce(deps);
    expect(calls.finish).toHaveLength(1);
    expect(calls.finish[0]).toMatchObject({ outcome: 'succeeded', error: null,
      result: { rows: expect.anything(), allocation_error: { code: '23514', message: expect.stringContaining('not fully allocated') } } });
    expect(JSON.stringify(calls.finish[0].result)).not.toContain(KEY);
    expect(logs.join('\n')).toContain('allocation failed');
    expect(logs.join('\n')).not.toContain(KEY);
  });

  it('does not allocate a window that must be retried, nor a compliance sync', async () => {
    const a = await setup({ baseUrl: 'https://mock.test/outage' });
    let n = 0;
    a.deps.db.allocate = async () => { n++; throw new Error('not expected'); };
    await runOnce(a.deps);
    expect(a.calls.finish[0].outcome).toBe('retry');
    const b = await setup({ family: 'claude_compliance' });
    b.deps.db.allocate = async () => { n++; throw new Error('not expected'); };
    await runOnce(b.deps);
    expect(n).toBe(0);
  });

  it('clamps an aged-out backfill window, and skips one that is gone', async () => {
    expect(effectiveWindow('2026-01-01', '2026-01-31', '2026-12-07')).toEqual({ start: '2026-01-01', end: '2026-01-31' });
    expect(effectiveWindow('2026-12-01', '2026-12-31', '2026-12-07')).toEqual({ start: '2026-12-01', end: '2026-12-07' });
    expect(effectiveWindow('2026-11-01', '2026-11-30', '2027-12-20')).toBeNull();
    expect(effectiveWindow('2026-12-01', '2026-12-31', '2027-12-20')).toEqual({ start: '2026-12-21', end: '2026-12-31' });
    expect(effectiveWindow('2026-12-01', '2027-01-31', '2027-12-20')).toEqual({ start: '2026-12-21', end: '2027-01-31' });
    const { deps, calls } = await setup({ window: ['2026-01-01', '2026-01-31'] });
    deps.now = () => new Date('2027-03-01T00:00:00Z');
    await runOnce(deps);
    expect(calls.finish[0]).toMatchObject({ outcome: 'succeeded', result: { skipped: expect.any(String) } });
    expect(calls.rpc).toHaveLength(0);
  });

  describe('allocate tasks (re-allocation after a binding change)', () => {
    const allocLease = (lease: Lease): Lease => ({
      task: { ...lease.task, id: 'ta', connector_id: null, kind: 'allocate', window_start: '2026-11-08', window_end: '2026-12-07' },
      connector: null, credential: null, context: {},
    });
    const withAllocate = async () => {
      const s = await setup();
      const original = await s.deps.db.lease('w', 60);
      let leased = 0;
      s.deps.db.lease = async () => (leased++ === 0 ? allocLease(original!) : null);
      let fetched = 0;
      s.deps.fetchImpl = (async () => { fetched++; throw new Error('no provider call expected'); }) as typeof fetch;
      return { ...s, fetched: () => fetched };
    };

    it('runs the allocation alone: no key, no provider call, no ingest write', async () => {
      const { deps, calls, fetched, logs } = await withAllocate();
      const seen: Array<[string, string, string]> = [];
      const summary = { epoch: 14, cells: 31 } as never;
      deps.db.allocate = async (task, from, to) => { seen.push([task, from, to]); return summary; };
      expect(await runOnce(deps)).toBe(true);
      expect(seen).toEqual([['ta', '2026-11-08', '2026-12-07']]);
      expect(fetched()).toBe(0);
      expect(calls.rpc).toEqual([]);
      expect(calls.evidence).toEqual([]);
      expect(calls.finish).toEqual([{ outcome: 'succeeded', error: null,
        result: { window_start: '2026-11-08', window_end: '2026-12-07', allocation: summary } }]);
      expect(logs.join('\n')).not.toContain(KEY);
    });

    it('retries a stale snapshot or a lost connection, and fails a refused row', async () => {
      for (const [err, outcome] of [
        [Object.assign(new Error('could not serialize access'), { code: '40001' }), 'retry'],
        [Object.assign(new Error('connection terminated'), { code: '08006' }), 'retry'],
        [new Error('socket hang up'), 'retry'],
        [Object.assign(new Error(`cell k is not fully allocated (key ${KEY})`), { code: '23514' }), 'failed'],
      ] as const) {
        const { deps, calls } = await withAllocate();
        deps.db.allocate = async () => { throw err; };
        await runOnce(deps);
        expect(calls.finish).toHaveLength(1);
        expect(calls.finish[0].outcome).toBe(outcome);
        expect(calls.finish[0].error).toMatchObject({ kind: 'allocation' });
        expect(JSON.stringify(calls.finish[0].error)).not.toContain(KEY);
      }
    });

    it('fails, rather than syncing, when the worker cannot allocate', async () => {
      const { deps, calls, fetched } = await withAllocate();
      expect(await runOnce(deps)).toBe(true);
      expect(fetched()).toBe(0);
      expect(calls.finish).toEqual([{ outcome: 'failed', result: null, error: { kind: 'allocation', message: 'this worker cannot allocate' } }]);
    });

    it('classifies allocation failures', () => {
      expect(classifyAllocation(Object.assign(new Error('x'), { code: '23505', constraint_name: 'alloc_run_org_id_epoch_key' })).outcome).toBe('retry');
      expect(classifyAllocation(Object.assign(new Error('x'), { code: '23505', constraint_name: 'other' })).outcome).toBe('failed');
      expect(classifyAllocation(Object.assign(new Error('x'), { code: '57P01' })).outcome).toBe('retry');
      expect(classifyAllocation(Object.assign(new Error('x'), { code: '42501' })).outcome).toBe('failed');
    });
  });

  it('classifies failures', () => {
    const api = (kind: ConstructorParameters<typeof AnthropicApiError>[1]) => new AnthropicApiError(0, kind, 'x sk-ant-admin01-secret', '/p');
    expect(classify(api('unauthorized')).outcome).toBe('auth_failed');
    expect(classify(api('forbidden')).outcome).toBe('auth_failed');
    for (const k of ['rate_limited', 'server_error', 'network', 'cursor_expired'] as const) expect(classify(api(k)).outcome).toBe('retry');
    for (const k of ['bad_request', 'not_found', 'hipaa_unsupported'] as const) expect(classify(api(k)).outcome).toBe('failed');
    expect(JSON.stringify(classify(api('network')).error)).not.toContain('secret');
    expect(classify(new SyncInputError('bad dates')).outcome).toBe('failed');
    expect(classify(new RunFailure(503, { error: 'x' })).outcome).toBe('retry');
    expect(classify(new RunFailure(422, { error: 'x' })).outcome).toBe('failed');
    expect(classify(new EnvelopeError('Cloud KMS returned 503')).outcome).toBe('retry');
    expect(classify(new EnvelopeError('Metadata server returned 500')).outcome).toBe('retry');
    expect(classify(new EnvelopeError('The credential does not open in this context')).outcome).toBe('failed');
    expect(classify(new Error('socket hang up')).outcome).toBe('retry');
  });

  it('scrubs key-like strings', () => {
    expect(scrub('key sk-ant-admin01-abc.def and Bearer abc.def sk-proj-ABCDEFGHIJKLMNOPQRS'))
      .toBe('key sk-ant-[redacted] and Bearer [redacted] sk-[redacted]');
  });

  it('keeps evidence inside the org prefix and writes each object once', async () => {
    expect(() => checkPath('org_a/api/anthropic/c/2026-10-01_2026-10-31_ab.json')).not.toThrow();
    for (const bad of ['../x.json', 'org/../../x.json', '/abs.json', 'org/x.txt', 'org/a b.json']) expect(() => checkPath(bad)).toThrow();
    const seen: string[] = [];
    const store = gcsEvidenceStore('peek-evidence', async () => 'tok', async (url) => {
      seen.push(String(url));
      return new Response('', { status: seen.length === 1 ? 200 : 412 });
    });
    await store.put('org_a/api/x.json', new Uint8Array([1]));
    await store.put('org_a/api/x.json', new Uint8Array([1]));
    expect(seen[0]).toBe('https://storage.googleapis.com/upload/storage/v1/b/peek-evidence/o?uploadType=media&ifGenerationMatch=0&name=org_a%2Fapi%2Fx.json');
  });
});
