// IngestPort over supabase-js, acting as the signed-in caller (their JWT):
// RLS and the RPCs' own owner/admin checks apply.
import type { ConnectorRow, IngestPort } from './anthropic/run.ts';

export const EVIDENCE_BUCKET = 'pilot-files';

// Only the methods used here, so this module type-checks without the SDK.
interface SupabaseLike {
  // deno-lint-ignore no-explicit-any
  from(table: string): any;
  rpc(fn: string, args: Record<string, unknown>): PromiseLike<{ data: unknown; error: { code?: string; message: string; details?: string | null } | null }>;
  storage: {
    from(bucket: string): {
      upload(path: string, body: Uint8Array, opts: { contentType: string; upsert: boolean }):
        PromiseLike<{ error: { message: string } | null }>;
    };
  };
}

export function supabaseIngestPort(supabase: SupabaseLike): IngestPort {
  return {
    async findConnector(orgId, keySha256) {
      const { data } = await supabase.from('connector').select('id, family, capabilities, external_org_id')
        .eq('org_id', orgId).eq('provider', 'anthropic').eq('key_sha256', keySha256).maybeSingle();
      return (data as ConnectorRow | null) ?? null;
    },
    async rpc(fn, args) {
      const { data, error } = await supabase.rpc(fn, args);
      return { data, error };
    },
    async storeEvidence(path, bytes) {
      const { error } = await supabase.storage.from(EVIDENCE_BUCKET).upload(path, bytes, { contentType: 'application/json', upsert: false });
      if (error && !/exists|duplicate/i.test(error.message)) throw new Error('evidence');
    },
    async newestComplianceAt(orgId, connectorId) {
      const { data } = await supabase.from('compliance_activity').select('occurred_at')
        .eq('org_id', orgId).eq('connector_id', connectorId).order('occurred_at', { ascending: false }).limit(1).maybeSingle();
      return (data as { occurred_at?: string } | null)?.occurred_at ?? null;
    },
  };
}
