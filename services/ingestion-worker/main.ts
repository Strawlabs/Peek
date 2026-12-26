// Peek ingestion worker (Deno). Runs on Cloud Run with a static egress IP
// in production; locally, `deno task dev` or the Docker image.
//
// Environment:
//   PEEK_WORKER_DATABASE_URL   postgres://peek_ingest_worker:…@host:port/postgres   (required)
//   PEEK_KEK_REF               gcpkms:projects/…/cryptoKeyVersions/N  or  local:dev   (required)
//   PEEK_LOCAL_KEK_PRIVATE_KEY local KEK private key (PKCS#8 PEM), only with local:
//   PEEK_EVIDENCE_BUCKET       Cloud Storage bucket for evidence (production)
//   PEEK_EVIDENCE_DIR          local folder for evidence (development, instead of the bucket)
//   ANTHROPIC_API_BASE         override the Anthropic API base (local mock only)
//   PEEK_WORKER_ID             defaults to the host name
//   PEEK_POLL_SECONDS          idle wait between empty polls (default 15)
//   PEEK_LEASE_SECONDS         task lease (default 900)
//   PORT                       health endpoint (default 8080)
//   PEEK_RUN_ONCE=1            run until the queue is empty, then exit (tests, backfills)

import postgres from 'npm:postgres@3.4.5';
import { GcpKmsUnwrapper, LocalUnwrapper, kekKind, metadataServerToken, type DekUnwrapper } from '../../supabase/functions/_shared/crypto/envelope.ts';
import { postgresWorkerDb, type Sql } from './src/db.ts';
import { gcsEvidenceStore, localEvidenceStore, type EvidenceStore } from './src/evidence.ts';
import { runOnce, scrub } from './src/worker.ts';

const env = (k: string) => Deno.env.get(k)?.trim() || undefined;
const required = (k: string) => {
  const v = env(k);
  if (!v) throw new Error(`${k} is required`);
  return v;
};

function log(level: 'info' | 'warn' | 'error', message: string, fields: Record<string, unknown> = {}) {
  // One JSON line per event (Cloud Logging parses "severity"); scrubbed of anything key-like.
  const line = JSON.stringify({ severity: level.toUpperCase(), message, ...fields, time: new Date().toISOString() });
  console.log(scrub(line));
}

async function unwrapperFromEnv(): Promise<DekUnwrapper> {
  const ref = required('PEEK_KEK_REF');
  switch (kekKind(ref)) {
    case 'gcpkms':
      return new GcpKmsUnwrapper({ accessToken: metadataServerToken() });
    case 'local':
      return await LocalUnwrapper.fromPem(ref, required('PEEK_LOCAL_KEK_PRIVATE_KEY').replace(/\\n/g, '\n'));
    default:
      throw new Error('PEEK_KEK_REF is not a known KEK reference');
  }
}

function evidenceFromEnv(): EvidenceStore {
  const bucket = env('PEEK_EVIDENCE_BUCKET');
  if (bucket) return gcsEvidenceStore(bucket, metadataServerToken());
  const dir = env('PEEK_EVIDENCE_DIR');
  if (dir) {
    return localEvidenceStore(dir, {
      mkdir: (p, o) => Deno.mkdir(p, o),
      writeFile: (p, d, o) => Deno.writeFile(p, d, o),
    });
  }
  throw new Error('Set PEEK_EVIDENCE_BUCKET (production) or PEEK_EVIDENCE_DIR (development)');
}

const sql = postgres(required('PEEK_WORKER_DATABASE_URL'), {
  max: 2, idle_timeout: 60, connect_timeout: 15, prepare: false,
  connection: { application_name: 'peek-ingestion-worker' },
}) as unknown as Sql & { end(o?: { timeout?: number }): Promise<void> };

const deps = {
  db: postgresWorkerDb(sql, evidenceFromEnv()),
  unwrapper: await unwrapperFromEnv(),
  workerId: env('PEEK_WORKER_ID') ?? Deno.hostname(),
  leaseSeconds: Number(env('PEEK_LEASE_SECONDS') ?? 900),
  anthropicBaseUrl: env('ANTHROPIC_API_BASE'),
  log,
};
const pollMs = Number(env('PEEK_POLL_SECONDS') ?? 15) * 1000;
const runOnceMode = env('PEEK_RUN_ONCE') === '1';

let stopping = false;
let lastLoopAt = Date.now();
let wake: (() => void) | null = null;
// Cloud Run allows 10 s after SIGTERM: an idle wait ends at once; a running
// task finishes if it can, otherwise its lease runs out and it is requeued
// (loads are idempotent).
const stop = () => {
  if (!stopping) log('info', 'stopping after the current task');
  stopping = true;
  wake?.();
};
Deno.addSignalListener('SIGTERM', stop);
Deno.addSignalListener('SIGINT', stop);

// Health: healthy while the loop keeps turning (a task can take a few minutes).
const server = runOnceMode ? null : Deno.serve({ port: Number(env('PORT') ?? 8080), onListen: () => {} }, (req) => {
  const path = new URL(req.url).pathname;
  if (path !== '/healthz') return new Response('not found', { status: 404 });
  const stale = Date.now() - lastLoopAt > (deps.leaseSeconds + 120) * 1000;
  return new Response(stale ? 'stale' : 'ok', { status: stale ? 503 : 200 });
});

log('info', 'worker started', { worker: deps.workerId, run_once: runOnceMode });
let idleBackoff = pollMs;
while (!stopping) {
  lastLoopAt = Date.now();
  try {
    const worked = await runOnce(deps);
    if (worked) {
      idleBackoff = pollMs;
      continue;
    }
    if (runOnceMode) break;
  } catch (e) {
    // Database unreachable and the like: back off, up to 5 minutes.
    log('error', 'poll failed', { error: scrub(e instanceof Error ? e.message : String(e)) });
    idleBackoff = Math.min(idleBackoff * 2, 300_000);
    if (runOnceMode) break;
  }
  if (stopping) break;
  await new Promise<void>((resolve) => {
    const t = setTimeout(resolve, idleBackoff);
    wake = () => { clearTimeout(t); resolve(); };
  });
  wake = null;
}

await server?.shutdown();
await sql.end({ timeout: 5 });
log('info', 'worker stopped');
