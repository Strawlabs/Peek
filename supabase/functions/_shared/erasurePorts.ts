// Erasure ports over supabase-js (service role). The storage ledger is a
// development stand-in: a private bucket inside the same project is NOT
// outside the database backup domain and has no retention lock.
import type { Completion, ErasureDb, Ledger, Tombstone } from './erasure.ts';

interface SupabaseLike {
  rpc(fn: string, args: Record<string, unknown>): PromiseLike<{ data: unknown; error: { code?: string; message: string } | null }>;
  storage: {
    from(bucket: string): {
      upload(path: string, body: Blob | Uint8Array, opts: { contentType: string; upsert: boolean }): PromiseLike<{ error: { message: string } | null }>;
      list(prefix: string, opts?: { limit?: number }): PromiseLike<{ data: Array<{ name: string }> | null; error: { message: string } | null }>;
      download(path: string): PromiseLike<{ data: Blob | null; error: { message: string } | null }>;
    };
  };
}

const safe = (s: string) => {
  if (!/^[A-Za-z0-9_-][A-Za-z0-9._-]*$/.test(s) || s.includes('..')) throw new Error('unsafe ledger path');
  return s;
};

export function storageLedger(client: SupabaseLike, bucket: string): Ledger {
  const put = async (path: string, value: unknown) => {
    const bytes = new TextEncoder().encode(JSON.stringify(value));
    const { error } = await client.storage.from(bucket).upload(path, bytes, { contentType: 'application/json', upsert: false });
    if (error) throw new Error(`ledger write failed: ${error.message}`);
  };
  return {
    putTombstone: async (t: Tombstone) => put(`${safe(t.org_id)}/${safe(t.tombstone_id)}.tombstone.json`, t),
    putCompletion: async (c: Completion) => put(`${safe(c.org_id)}/${safe(c.tombstone_id)}.completed.json`, c),
    async tombstones(orgId) {
      const { data, error } = await client.storage.from(bucket).list(safe(orgId), { limit: 10000 });
      if (error) throw new Error(`ledger list failed: ${error.message}`);
      const out: Tombstone[] = [];
      for (const f of (data ?? []).filter((x) => x.name.endsWith('.tombstone.json'))) {
        const { data: blob, error: e } = await client.storage.from(bucket).download(`${orgId}/${f.name}`);
        if (e || !blob) throw new Error('ledger read failed');
        out.push(JSON.parse(await blob.text()) as Tombstone);
      }
      return out;
    },
  };
}

export function supabaseErasureDb(client: SupabaseLike): ErasureDb {
  return {
    async identifiers(orgId, personId) {
      const { data, error } = await client.rpc('erasure_identifiers', { p_org_id: orgId, p_person_id: personId });
      if (error) throw new Error(error.message);
      return (data as Array<{ person_id: string; identifier: string }>) ?? [];
    },
    async erase(a) {
      const { data, error } = await client.rpc('person_erase', {
        p_org_id: a.orgId, p_person_id: a.personId, p_tombstone_id: a.tombstoneId, p_subject_hmacs: a.hmacs,
        p_requested_at: a.requestedAt, p_requested_by: a.requestedBy, p_controller_ref: a.controllerRef, p_replay: a.replay,
      });
      if (error) throw new Error(error.message);
      return data as { counts: Record<string, number>; completed_at: string };
    },
  };
}
