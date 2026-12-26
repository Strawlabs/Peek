// WorkerDb over a direct Postgres connection as the peek_ingest_worker role.
// The role has no table privileges; it calls worker_* functions, and the
// ingest RPCs inside worker_begin(task), which binds the transaction to the
// leased task's org.
//
// `Sql` is the subset of postgres.js (npm:postgres) used here, so this file
// does not depend on the driver's types.

import type { IngestPort, PortError } from '../../../supabase/functions/_shared/anthropic/run.ts';
import type { EvidenceStore } from './evidence.ts';
import type { Lease, Outcome, WorkerDb } from './worker.ts';
import { runAllocation } from './allocation/run.ts';

export interface Sql {
  unsafe(query: string, params?: unknown[]): Promise<Array<Record<string, unknown>>>;
  begin<T>(fn: (tx: Sql) => Promise<T>): Promise<T>;
  begin<T>(options: string, fn: (tx: Sql) => Promise<T>): Promise<T>;
}

// An allocation run is retried when its snapshot went stale (40001: facts
// changed, or a serialization failure) or another run took the same epoch.
const ALLOC_ATTEMPTS = 3;
function allocRetryable(e: unknown): boolean {
  const err = e as { code?: string; constraint_name?: string };
  return err.code === '40001' || (err.code === '23505' && err.constraint_name === 'alloc_run_org_id_epoch_key');
}

// The RPCs the worker may call, with each argument's SQL type.
const RPC_ARGS: Record<string, Record<string, string>> = {
  connector_ingest: { p_org_id: 'text', p_connector_id: 'uuid', p_batch: 'jsonb' },
  connector_ingest_directory: { p_org_id: 'text', p_connector_id: 'uuid', p_batch: 'jsonb' },
  connector_ingest_admin_listing: { p_org_id: 'text', p_connector_id: 'uuid', p_batch: 'jsonb' },
  connector_record_failure: { p_org_id: 'text', p_connector_id: 'uuid', p_runs: 'jsonb' },
};

// postgres.js serialises a jsonb parameter itself (from the type the server
// describes), so objects go in as objects; stringifying here would store a
// JSON string instead of the document.
const asParam = (v: unknown, type: string) =>
  v === null || v === undefined ? null : type === 'jsonb' ? v : String(v);

export function postgresWorkerDb(sql: Sql, evidence: EvidenceStore): WorkerDb {
  return {
    async lease(workerId, leaseSeconds) {
      const [row] = await sql.unsafe('SELECT public.worker_lease($1::text, $2::integer) AS lease', [workerId, leaseSeconds]);
      return (row?.lease as Lease | null) ?? null;
    },
    async heartbeat(taskId, leaseSeconds) {
      const [row] = await sql.unsafe('SELECT public.worker_heartbeat($1::uuid, $2::integer) AS ok', [taskId, leaseSeconds]);
      return row?.ok === true;
    },
    async finish(taskId, outcome: Outcome, result, error) {
      const [row] = await sql.unsafe('SELECT public.worker_finish($1::uuid, $2::text, $3::jsonb, $4::jsonb) AS status',
        [taskId, outcome, result ?? null, error ?? null]);
      return String(row?.status ?? 'unknown');
    },
    async allocate(taskId, from, to) {
      for (let attempt = 1; ; attempt++) {
        try {
          return await sql.begin('isolation level repeatable read', async (tx) => {
            const [row] = await tx.unsafe('SELECT public.worker_begin($1::uuid, $2::text) AS org', [taskId, evidence.backend]);
            return runAllocation(tx, String(row.org), from, to);
          });
        } catch (e) {
          if (attempt >= ALLOC_ATTEMPTS || !allocRetryable(e)) throw e;
        }
      }
    },
    port(taskId): IngestPort {
      return {
        findConnector: () => Promise.reject(new Error('the worker always knows its connector')),
        newestComplianceAt: () => Promise.reject(new Error('passed in the lease context')),
        storeEvidence: (path, bytes) => evidence.put(path, bytes),
        async rpc(fn, args) {
          const types = RPC_ARGS[fn];
          if (!types) return { data: null, error: { code: '42501', message: `the worker may not call ${fn}` } };
          const names = Object.keys(types);
          if (Object.keys(args).some((k) => !(k in types))) {
            return { data: null, error: { code: '22023', message: `unexpected argument for ${fn}` } };
          }
          const call = `SELECT public.${fn}(${names.map((n, i) => `${n} => $${i + 1}::${types[n]}`).join(', ')}) AS r`;
          try {
            const data = await sql.begin(async (tx) => {
              await tx.unsafe('SELECT public.worker_begin($1::uuid, $2::text)', [taskId, evidence.backend]);
              const [row] = await tx.unsafe(call, names.map((n) => asParam(args[n], types[n])));
              return row?.r ?? null;
            });
            return { data, error: null };
          } catch (e) {
            const err = e as { code?: string; message?: string };
            const error: PortError = { code: err.code, message: err.message ?? 'database error' };
            return { data: null, error };
          }
        },
      };
    },
  };
}
