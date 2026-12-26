// W6: the ingestion worker under Deno, the runtime it ships on (Vitest covers
// the same code under Node in src/test/credentials/worker.test.ts).
//
// Runs the real task loop, envelope opening (WebCrypto RSA-OAEP + AES-GCM) and
// the Anthropic client against the in-process Anthropic mock and recorded
// fault responses: 429 with retry-after, 410 cursor restart, 403 missing
// scope, HIPAA 400, an outage and a revoked key. Ingest revisions are covered
// in the database tests (usage_cost_facts, anthropic_connector).
//
//   deno test worker_test.ts        (no permissions needed: nothing touches the network)

import { AnthropicAdminClient, ANALYTICS_USAGE_COST_BETA, type AnthropicApiError } from '../../supabase/functions/_shared/anthropic/client.ts';
import { handleMockRequest } from '../../supabase/functions/_shared/anthropic/mock.ts';
import type { IngestPort } from '../../supabase/functions/_shared/anthropic/run.ts';
import { LocalUnwrapper, importKekPublicKey, sealSecret, toBase64 } from '../../supabase/functions/_shared/crypto/envelope.ts';
import { postgresWorkerDb, type Sql } from './src/db.ts';
import { runOnce, type Lease, type Outcome, type WorkerDb } from './src/worker.ts';

function assert(cond: unknown, msg: string): asserts cond {
  if (!cond) throw new Error(`assertion failed: ${msg}`);
}
function assertEquals(actual: unknown, expected: unknown, msg: string) {
  const a = JSON.stringify(actual);
  const e = JSON.stringify(expected);
  if (a !== e) throw new Error(`${msg}\n  actual:   ${a}\n  expected: ${e}`);
}
async function assertRejectsWith(p: Promise<unknown>, fields: Partial<AnthropicApiError>, msg: string) {
  try {
    await p;
  } catch (e) {
    for (const [k, v] of Object.entries(fields)) assertEquals((e as Record<string, unknown>)[k], v, `${msg} (${k})`);
    return;
  }
  throw new Error(`${msg}: expected a rejection`);
}

const NOW = new Date('2026-12-07T12:00:00Z');
const KEY = 'sk-ant-admin01-demo-console';
const pem = (label: string, der: ArrayBuffer) =>
  `-----BEGIN ${label}-----\n${toBase64(new Uint8Array(der)).replace(/(.{64})/g, '$1\n')}\n-----END ${label}-----\n`;

type Override = (url: string, n: number) => Response | undefined;

function mockFetch(overrides: Override[] = []) {
  const calls: string[] = [];
  const impl: typeof fetch = async (input, init) => {
    const url = String(input);
    calls.push(url);
    for (const o of overrides) {
      const r = o(url, calls.length);
      if (r) return r;
    }
    const res = handleMockRequest(url, Object.fromEntries(new Headers(init?.headers).entries()), NOW);
    return new Response(JSON.stringify(res.body), { status: res.status, headers: { 'content-type': 'application/json', ...(res.headers ?? {}) } });
  };
  return { impl, calls };
}

async function setup(opts: { secret?: string; baseUrl?: string } = {}) {
  const kp = await crypto.subtle.generateKey(
    { name: 'RSA-OAEP', modulusLength: 3072, publicExponent: new Uint8Array([1, 0, 1]), hash: 'SHA-256' }, true, ['encrypt', 'decrypt']);
  const pub = await importKekPublicKey(pem('PUBLIC KEY', await crypto.subtle.exportKey('spki', kp.publicKey)));
  const unwrapper = await LocalUnwrapper.fromPem('local:t', pem('PRIVATE KEY', await crypto.subtle.exportKey('pkcs8', kp.privateKey)));
  const envelope = await sealSecret(opts.secret ?? KEY, { orgId: 'org_d', connectorId: 'c1', credentialId: 'k1', provider: 'anthropic' }, 'local:t', pub);
  const lease: Lease = {
    task: { id: 't1', org_id: 'org_d', connector_id: 'c1', kind: 'backfill', window_start: '2026-10-01', window_end: '2026-10-31', attempts: 1, max_attempts: 5 },
    connector: { family: 'anthropic_console', name: 'Acme', external_org_id: 'org_01DEMOCONSOLE', auth_type: 'api_key',
                 capabilities: [{ adapter: 'analytics_usage', status: 'ok' }, { adapter: 'analytics_cost', status: 'ok' }] },
    credential: { id: 'k1', version: 1, envelope },
    context: { compliance_newest_at: null },
  };
  const calls = { rpc: [] as string[], evidence: [] as string[], finish: [] as Array<{ outcome: Outcome; result: unknown; error: unknown }> };
  let leased = 0;
  const port: IngestPort = {
    findConnector: async () => null,
    newestComplianceAt: async () => null,
    storeEvidence: async (path) => { calls.evidence.push(path); },
    rpc: async (fn) => { calls.rpc.push(fn); return { data: { status: 'loaded' }, error: null }; },
  };
  const db: WorkerDb = {
    lease: async () => (leased++ === 0 ? lease : null),
    heartbeat: async () => true,
    finish: async (_id, outcome, result, error) => { calls.finish.push({ outcome, result, error }); return outcome; },
    port: () => port,
  };
  const logs: string[] = [];
  const deps = {
    db, unwrapper, workerId: 'w1', fetchImpl: mockFetch().impl, anthropicBaseUrl: opts.baseUrl ?? 'https://mock.test',
    sleep: async () => {}, now: () => NOW, setInterval: () => 0, clearInterval: () => {},
    log: (_l: string, m: string, f?: Record<string, unknown>) => { logs.push(`${m} ${JSON.stringify(f ?? {})}`); },
  };
  return { deps, calls, logs };
}

const client = (key: string, f: typeof fetch) =>
  new AnthropicAdminClient({ credential: { type: 'api_key', value: key }, baseUrl: 'https://mock.anthropic.test', fetchImpl: f, sleep: async () => {} });

Deno.test('worker: opens the sealed key, syncs the window, reports counts only, never logs the key', async () => {
  const { deps, calls, logs } = await setup();
  assert(await runOnce(deps), 'a task was run');
  assertEquals(calls.rpc, ['connector_ingest'], 'one ingest call');
  assert(/^org_d\/api\/anthropic\/c1\/2026-10-01_2026-10-31_[0-9a-f]{16}\.json$/.test(calls.evidence[0]), 'evidence under the org prefix');
  assertEquals(calls.finish.map((f) => f.outcome), ['succeeded'], 'task succeeded');
  assert(!JSON.stringify(calls.finish[0].result).includes('"usage":['), 'no rows on the task record');
  assert(!logs.join('\n').includes(KEY), 'key not logged');
  assert(!(await runOnce(deps)), 'queue empty afterwards');
});

// The other tests use a fake port, which accepts any call. This one goes
// through the real port, whose list of permitted calls must cover the sync.
Deno.test('worker: a Console sync also loads keys and workspaces through the real database port', async () => {
  const { deps, calls } = await setup();
  const orig = deps.db.lease;
  deps.db.lease = async (w, n) => {
    const l = await orig(w, n);
    return l && { ...l, connector: { ...l.connector!, capabilities: [...l.connector!.capabilities,
      { adapter: 'admin_api_keys', status: 'ok' }, { adapter: 'admin_workspaces', status: 'ok' }] } } as Lease;
  };
  const queries: string[] = [];
  const batches: Array<Record<string, unknown>> = [];
  const sql = {
    unsafe: async (q: string, params: unknown[] = []) => {
      queries.push(q);
      if (q.includes('connector_ingest_admin_listing')) batches.push(params[2] as Record<string, unknown>);
      return [{ r: { status: 'loaded' } }];
    },
    begin: async (fn: (tx: Sql) => Promise<unknown>) => await fn(sql as unknown as Sql),
  };
  deps.db.port = postgresWorkerDb(sql as unknown as Sql, { backend: 'test', put: async () => {} } as never).port;
  await runOnce(deps);
  assertEquals(queries.filter((q) => q.includes('connector_ingest')).map((q) => /public\.(\w+)/.exec(q)![1]),
    ['connector_ingest', 'connector_ingest_admin_listing'], 'both loads reached the database');
  assert((batches[0].keys as unknown[]).length > 0 && (batches[0].workspaces as unknown[]).length > 0, 'with keys and workspaces');
  assertEquals((calls.finish[0].result as Record<string, unknown>).listing, { status: 'loaded' }, 'recorded on the task');
});

Deno.test('worker: a refused key list is on the task and in the log, and the usage still counts', async () => {
  const { deps, calls, logs } = await setup();
  const orig = deps.db.lease;
  deps.db.lease = async (w, n) => {
    const l = await orig(w, n);
    return l && { ...l, connector: { ...l.connector!, capabilities: [...l.connector!.capabilities, { adapter: 'admin_api_keys', status: 'ok' }] } } as Lease;
  };
  const port = deps.db.port('t1');
  deps.db.port = () => ({ ...port, rpc: async (fn, args) =>
    fn === 'connector_ingest_admin_listing' ? { data: null, error: { code: '42501', message: 'refused' } } : port.rpc(fn, args) });
  await runOnce(deps);
  assertEquals(calls.finish[0].outcome, 'succeeded', 'the usage sync stands');
  assertEquals((calls.finish[0].result as { listing?: { code?: string } }).listing?.code, '42501', 'the refusal is on the task');
  assert(logs.some((l) => l.startsWith('part of the sync was not loaded')), 'and logged');
});

Deno.test('worker: an allocate task runs the allocation alone, with no key and no provider call', async () => {
  const { deps, calls } = await setup();
  let leased = 0;
  deps.db.lease = async () => (leased++ === 0 ? {
    task: { id: 'ta', org_id: 'org_d', connector_id: null, kind: 'allocate', window_start: '2026-11-08', window_end: '2026-12-07', attempts: 1, max_attempts: 5 },
    connector: null, credential: null, context: {},
  } : null);
  let fetched = 0;
  deps.fetchImpl = (async () => { fetched++; throw new Error('no provider call expected'); }) as typeof fetch;
  const seen: string[] = [];
  deps.db.allocate = async (task, from, to) => { seen.push(`${task} ${from} ${to}`); return { epoch: 2 } as never; };
  assert(await runOnce(deps), 'a task was run');
  assertEquals(seen, ['ta 2026-11-08 2026-12-07'], 'allocated the task window');
  assertEquals(fetched, 0, 'Anthropic not called');
  assertEquals(calls.rpc, [], 'no ingest write');
  assertEquals(calls.finish.map((f) => f.outcome), ['succeeded'], 'task succeeded');
});

Deno.test('worker: a key sealed for another connector does not open, and Anthropic is not called', async () => {
  const s = await setup();
  const orig = s.deps.db.lease;
  s.deps.db.lease = async (w, n) => { const l = await orig(w, n); return l && { ...l, task: { ...l.task, connector_id: 'c2' } }; };
  await runOnce(s.deps);
  assertEquals(s.calls.finish[0].outcome, 'failed', 'wrong AAD fails the task');
  assertEquals((s.calls.finish[0].error as { kind?: string }).kind, 'credential', 'as a credential error');
  assertEquals(s.calls.rpc, [], 'nothing loaded');
});

Deno.test('worker: an outage retries the window; a revoked key pauses the connector', async () => {
  const down = await setup({ baseUrl: 'https://mock.test/outage' });
  await runOnce(down.deps);
  assertEquals(down.calls.finish[0].outcome, 'retry', 'outage retries');
  assertEquals((down.calls.finish[0].error as { status?: number }).status, 503, 'with the 503');
  const revoked = await setup({ baseUrl: 'https://mock.test/revoked' });
  await runOnce(revoked.deps);
  assertEquals(revoked.calls.finish[0].outcome, 'auth_failed', 'revoked key pauses');
  assertEquals(revoked.calls.rpc, ['connector_record_failure'], 'and the failure is recorded');
});

Deno.test('worker: a rejected key is never logged', async () => {
  const { deps, calls, logs } = await setup({ secret: 'sk-ant-admin01-unknown-key' });
  await runOnce(deps);
  assertEquals(calls.finish[0].outcome, 'auth_failed', 'auth_failed');
  assert(!logs.join('\n').includes('unknown-key'), 'key not logged');
});

Deno.test('client: 429 waits for retry-after, then succeeds', async () => {
  const sleeps: number[] = [];
  const { impl, calls } = mockFetch([(_, n) => (n === 1 ? new Response('{}', { status: 429, headers: { 'retry-after': '2' } }) : undefined)]);
  const c = new AnthropicAdminClient({ credential: { type: 'api_key', value: KEY }, baseUrl: 'https://mock.anthropic.test', fetchImpl: impl,
    sleep: async (ms) => { sleeps.push(ms); } });
  await c.get('/v1/organizations/me');
  assertEquals(calls.length, 2, 'one retry');
  assertEquals(sleeps, [2000], 'waited retry-after');
});

Deno.test('client: an expired cursor (410) restarts pagination from page one without duplicates', async () => {
  let expired = false;
  const { impl, calls } = mockFetch([(url) => {
    if (!expired && url.includes('page=')) {
      expired = true;
      return new Response(JSON.stringify({ error: { type: 'gone', message: 'cursor expired' } }), { status: 410 });
    }
    return undefined;
  }]);
  const res = await client(KEY, impl).getAll<unknown>('/v1/organizations/analytics/usage',
    { starting_at: '2026-10-01T00:00:00Z', ending_at: '2026-10-11T00:00:00Z', time_bucket_width: '1d', limit: 3 }, ANALYTICS_USAGE_COST_BETA);
  assertEquals(res.rows.length, 10, 'ten days, once each');
  assertEquals(calls.filter((u) => !u.includes('page=')).length, 2, 'restarted once from page one');
});

Deno.test('client: 403 missing scope, 401 and HIPAA 400 are classified', async () => {
  const { impl } = mockFetch([(url) => (url.includes('/cost')
    ? new Response(JSON.stringify({ error: { type: 'invalid_request_error', message: 'Not available to organizations with HIPAA readiness enabled' } }), { status: 400 })
    : undefined)]);
  await assertRejectsWith(client('sk-ant-admin01-demo-noscope-x', impl).get('/v1/organizations/analytics/usage', { starting_at: '2026-10-01T00:00:00Z' }, ANALYTICS_USAGE_COST_BETA),
    { kind: 'forbidden', status: 403 }, 'missing scope');
  await assertRejectsWith(client('sk-ant-admin01-wrong', impl).get('/v1/organizations/me'), { kind: 'unauthorized' }, 'bad key');
  await assertRejectsWith(client(KEY, impl).get('/v1/organizations/analytics/cost', { starting_at: '2026-10-01T00:00:00Z' }, ANALYTICS_USAGE_COST_BETA),
    { kind: 'hipaa_unsupported' }, 'HIPAA org');
});

Deno.test('client: refuses to send the key over plain http to a non-local host', () => {
  let threw = false;
  try {
    new AnthropicAdminClient({ credential: { type: 'api_key', value: KEY }, baseUrl: 'http://api.anthropic.com' });
  } catch {
    threw = true;
  }
  assert(threw, 'http base refused');
});
