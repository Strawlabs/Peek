// Erasure and offboarding ports over supabase-js (service role). The storage ledger is a
// development stand-in: a private bucket inside the same project is NOT
// outside the database backup domain and has no retention lock.
import type { Completion, ErasureDb, Ledger, Tombstone } from './erasure.ts';
import type { TenantDb, TenantFiles, TenantLedger, TenantTombstone } from './offboarding.ts';
import type { LedgerIndex } from './restoreGate.ts';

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

// ---------------------------------------------------------------------------
// Offboarding ports (W5.4)
// ---------------------------------------------------------------------------
interface StorageAdmin {
  storage: {
    listBuckets(): PromiseLike<{ data: Array<{ id: string }> | null; error: { message: string } | null }>;
    from(bucket: string): {
      upload(path: string, body: Uint8Array, opts: { contentType: string; upsert: boolean }): PromiseLike<{ error: { message: string } | null }>;
      list(prefix: string, opts?: { limit?: number; offset?: number }): PromiseLike<{ data: Array<{ name: string; id: string | null }> | null; error: { message: string } | null }>;
      remove(paths: string[]): PromiseLike<{ data: unknown; error: { message: string } | null }>;
    };
  };
}

/** Every file under `${org}/` in a bucket, folders included (a folder lists with id null). */
async function listAll(client: StorageAdmin, bucket: string, prefix: string): Promise<string[]> {
  const out: string[] = [];
  for (let offset = 0; ; offset += 1000) {
    const { data, error } = await client.storage.from(bucket).list(prefix, { limit: 1000, offset });
    if (error) throw new Error(`list ${bucket}/${prefix} failed: ${error.message}`);
    for (const item of data ?? []) {
      const path = `${prefix}/${item.name}`;
      if (item.id === null) out.push(...await listAll(client, bucket, path));
      else out.push(path);
    }
    if (!data || data.length < 1000) return out;
  }
}

export function storageTenantFiles(client: StorageAdmin, ledgerBucket: string): TenantFiles {
  return {
    async deleteOrgFiles(orgId) {
      const prefix = safe(orgId);
      const { data: buckets, error } = await client.storage.listBuckets();
      if (error) throw new Error(`list buckets failed: ${error.message}`);
      const out: Record<string, number> = {};
      for (const b of (buckets ?? []).filter((x) => x.id !== ledgerBucket)) {
        const paths = await listAll(client, b.id, prefix);
        for (let i = 0; i < paths.length; i += 100) {
          const { error: e } = await client.storage.from(b.id).remove(paths.slice(i, i + 100));
          if (e) throw new Error(`delete in ${b.id} failed: ${e.message}`);
        }
        if (paths.length) out[b.id] = paths.length;
      }
      return out;
    },
  };
}

/** Files listed for these organizations, and how many storage can no longer open. */
export async function storedFiles(
  client: StorageAdmin, ledgerBucket: string, orgIds: string[], opens: (bucket: string, path: string) => Promise<boolean>,
): Promise<{ listed: number; missing: number }> {
  const { data: buckets, error } = await client.storage.listBuckets();
  if (error) throw new Error(`list buckets failed: ${error.message}`);
  const files: Array<[string, string]> = [];
  for (const b of (buckets ?? []).filter((x) => x.id !== ledgerBucket)) {
    for (const org of orgIds) files.push(...(await listAll(client, b.id, safe(org))).map((p): [string, string] => [b.id, p]));
  }
  let missing = 0;
  for (let i = 0; i < files.length; i += 10) {
    const ok = await Promise.all(files.slice(i, i + 10).map(([b, p]) => opens(b, p).catch(() => false)));
    missing += ok.filter((x) => !x).length;
  }
  return { listed: files.length, missing };
}

export function storageTenantLedger(client: StorageAdmin, bucket: string): TenantLedger {
  const put = async (path: string, value: unknown) => {
    const { error } = await client.storage.from(bucket).upload(path, new TextEncoder().encode(JSON.stringify(value)),
      { contentType: 'application/json', upsert: false });
    if (error) throw new Error(`ledger write failed: ${error.message}`);
  };
  return {
    putTenantTombstone: async (t) => put(`_tenants/${safe(t.org_id)}.${safe(t.tombstone_id)}.tombstone.json`, t),
    putTenantCompletion: async (c) => put(`_tenants/${safe(c.org_id)}.${safe(c.tombstone_id)}.completed.json`, c),
    async removePersonTombstones(orgId) {
      const paths = await listAll(client, bucket, safe(orgId));
      if (paths.length) {
        const { error } = await client.storage.from(bucket).remove(paths);
        if (error) throw new Error(`ledger cleanup failed: ${error.message}`);
      }
      return paths.filter((p) => p.endsWith('.tombstone.json')).length;
    },
  };
}

export function supabaseTenantDb(client: SupabaseLike): TenantDb {
  return {
    async offboard(orgId, tombstoneId, requestedAt, storage) {
      const { data, error } = await client.rpc('tenant_offboard', { p_org_id: orgId, p_tombstone_id: tombstoneId, p_requested_at: requestedAt, p_storage: storage });
      if (error) throw new Error(error.message);
      return data as { counts: Record<string, number>; completed_at: string; accounts_to_delete: string[] };
    },
  };
}

// ---------------------------------------------------------------------------
// Restore gate port (W5.3): what the ledger holds
// ---------------------------------------------------------------------------
interface StorageReader {
  storage: {
    from(bucket: string): {
      list(prefix: string, opts?: { limit?: number; offset?: number }): PromiseLike<{ data: Array<{ name: string; id: string | null }> | null; error: { message: string } | null }>;
      download(path: string): PromiseLike<{ data: Blob | null; error: { message: string } | null }>;
    };
  };
}

export function storageLedgerIndex(client: StorageReader, bucket: string): LedgerIndex {
  const list = async (prefix: string) => {
    const out: Array<{ name: string; id: string | null }> = [];
    for (let offset = 0; ; offset += 1000) {
      const { data, error } = await client.storage.from(bucket).list(prefix, { limit: 1000, offset });
      if (error) throw new Error(`ledger list failed: ${error.message}`);
      out.push(...(data ?? []));
      if (!data || data.length < 1000) return out;
    }
  };
  return {
    async tenantTombstones() {
      const out: TenantTombstone[] = [];
      for (const f of (await list('_tenants')).filter((x) => x.name.endsWith('.tombstone.json'))) {
        const { data, error } = await client.storage.from(bucket).download(`_tenants/${f.name}`);
        if (error || !data) throw new Error('ledger read failed');
        out.push(JSON.parse(await data.text()) as TenantTombstone);
      }
      return out;
    },
    async orgsWithPersonTombstones() {
      return (await list('')).filter((x) => x.id === null && x.name !== '_tenants').map((x) => x.name).sort();
    },
  };
}
