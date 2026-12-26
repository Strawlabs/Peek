// S3 file-first pilot: upload one CSV/XLSX file, validate it against its
// versioned schema, keep the original in the private 'pilot-files' bucket and
// load it through public.pilot_ingest.
//
// Everything runs as the caller (their JWT), so storage policies and the RPC's
// owner/admin check decide what they may do; the service role is never used.
//
// POST multipart/form-data: org_id, kind (SourceKind), file, [sheet]
// Load invoices before usage files: usage is refused for vendors with no invoice. Seat
// inventory may load first (it is not money) and feeds the estimated seats of the spend view.

// @ts-ignore Deno resolves URL imports
import { createClient } from 'https://esm.sh/@supabase/supabase-js@2';
import { duplicateResult } from '../_shared/pilot/duplicate.ts';
import { ADAPTERS, MAX_FILE_BYTES, parseUpload, type SourceKind } from '../_shared/pilot/index.ts';

declare const Deno: {
  serve: (handler: (req: Request) => Promise<Response>) => void;
  env: { get: (key: string) => string | undefined };
};

const BUCKET = 'pilot-files';

const corsHeaders = {
  'Access-Control-Allow-Origin': '*',
  'Access-Control-Allow-Headers': 'authorization, x-client-info, apikey, content-type',
  'Access-Control-Allow-Methods': 'POST, OPTIONS',
};

const json = (body: unknown, status: number) =>
  new Response(JSON.stringify(body), { status, headers: { ...corsHeaders, 'Content-Type': 'application/json' } });

const safeName = (name: string) => name.replace(/[^A-Za-z0-9._-]+/g, '_').slice(-120) || 'upload';

Deno.serve(async (req: Request) => {
  if (req.method === 'OPTIONS') return new Response('ok', { headers: corsHeaders });
  if (req.method !== 'POST') return json({ error: 'Method not allowed' }, 405);

  const authorization = req.headers.get('Authorization') ?? '';
  if (!/^Bearer\s+\S+/i.test(authorization)) return json({ error: 'Authentication required' }, 401);

  const supabase = createClient(Deno.env.get('SUPABASE_URL') ?? '', Deno.env.get('SUPABASE_ANON_KEY') ?? '', {
    global: { headers: { Authorization: authorization } },
    auth: { autoRefreshToken: false, persistSession: false },
  });

  let form: FormData;
  try {
    form = await req.formData();
  } catch {
    return json({ error: 'Send multipart/form-data with org_id, kind and file' }, 400);
  }
  const orgId = String(form.get('org_id') ?? '');
  const kind = String(form.get('kind') ?? '') as SourceKind;
  const file = form.get('file');
  const sheet = form.get('sheet');
  if (!orgId || !(kind in ADAPTERS) || !(file instanceof File)) {
    return json({ error: `org_id, file and kind (${Object.keys(ADAPTERS).join(', ')}) are required` }, 400);
  }
  if (file.size > MAX_FILE_BYTES) return json({ error: 'File is too large' }, 413);

  const bytes = new Uint8Array(await file.arrayBuffer());
  const batch = await parseUpload({ kind, fileName: file.name, bytes, sheetName: typeof sheet === 'string' && sheet ? sheet : undefined });

  // Keep the original bytes as evidence, addressed by content hash so a
  // re-upload of the same file lands on the same object.
  const day = new Date().toISOString().slice(0, 10);
  const path = `${orgId}/${day}/${batch.manifest.sha256}-${safeName(file.name)}`;
  const { error: uploadError } = await supabase.storage.from(BUCKET).upload(path, bytes, {
    contentType: batch.manifest.media_type,
    upsert: false,
  });
  if (uploadError && !/exists|duplicate/i.test(uploadError.message)) {
    const denied = /row-level security|unauthorized|not authorized|403/i.test(uploadError.message);
    return json({ error: denied ? 'Only an owner or admin of this organization can upload files' : 'Could not store the file' }, denied ? 403 : 500);
  }
  batch.manifest.storage_path = path;

  const { data, error } = await supabase.rpc('pilot_ingest', { p_org_id: orgId, p_batch: batch });
  if (error) {
    // Database messages here are written for the analyst (unbalanced invoice,
    // load invoices first, invoice already loaded); no stack traces.
    const status = error.code === '42501' ? 403 : ['23514', '23505', '23503', 'P0001', '22023'].includes(error.code ?? '') ? 422 : 500;
    return json({ error: status === 500 ? 'Load failed' : error.message, file_name: file.name, row_count: batch.manifest.row_count, warnings: batch.warnings }, status);
  }
  const result = data as { status: string; raw_id?: string };
  if (result.status === 'duplicate') {
    const { data: loaded } = await supabase.from('raw_manifest')
      .select('source_kind, schema_version, row_count').eq('org_id', orgId).eq('id', result.raw_id).maybeSingle();
    return json(duplicateResult(loaded, file.name), 200);
  }
  return json(
    {
      ...result,
      file_name: file.name,
      schema_version: batch.manifest.schema_version,
      row_count: batch.manifest.row_count,
      errors: batch.errors,
      warnings: batch.warnings,
    },
    result.status === 'rejected' ? 422 : 200,
  );
});
