// Puts stored files back after a database restore. See docs/runbooks/restore-drill.md.
//
//   RESTORE_SUPABASE_URL=<restored project> RESTORE_SERVICE_ROLE_KEY=<key> \
//   node scripts/restore-files.ts <folder>
//
// <folder> is a copy made with `supabase storage cp -r ss:///pilot-files <folder>`.
// Run it after the restore gate: it uploads only files the restored database
// lists, so files of customers deleted since the backup stay deleted. Each file
// keeps the type the database recorded (the CLI's own upload is refused by the
// bucket's type rules). Safe to run again.
//
// Exit codes: 0 every listed file is back, 1 some are not, 2 usage or setup error.
import { existsSync, readFileSync } from 'node:fs';
import { join, resolve, sep } from 'node:path';
import { createClient } from '@supabase/supabase-js';

const BUCKET = 'pilot-files';
const url = process.env.RESTORE_SUPABASE_URL;
const key = process.env.RESTORE_SERVICE_ROLE_KEY;
const folder = process.argv[2];
if (!url || !key || !folder || !existsSync(join(folder, BUCKET))) {
  console.error(`usage: RESTORE_SUPABASE_URL=… RESTORE_SERVICE_ROLE_KEY=… node scripts/restore-files.ts <folder holding ${BUCKET}/>`);
  process.exit(2);
}
const root = resolve(folder, BUCKET);
const bucket = createClient(url, key, { auth: { autoRefreshToken: false, persistSession: false } }).storage.from(BUCKET);

async function* listed(prefix: string): AsyncGenerator<{ path: string; type: string; size: number }> {
  for (let offset = 0; ; offset += 1000) {
    const { data, error } = await bucket.list(prefix, { limit: 1000, offset });
    if (error) throw new Error(`cannot list files: ${error.message}`);
    for (const f of data) {
      const path = prefix ? `${prefix}/${f.name}` : f.name;
      if (f.id === null) yield* listed(path);
      else yield { path, type: String(f.metadata?.mimetype ?? 'application/octet-stream'), size: Number(f.metadata?.size) };
    }
    if (data.length < 1000) return;
  }
}

try {
  let done = 0;
  const failed: string[] = [];
  // Collected first: uploading changes what a page of the listing holds.
  const files: Array<{ path: string; type: string; size: number }> = [];
  for await (const f of listed('')) files.push(f);
  for (const f of files) {
    const local = resolve(root, f.path);
    if (!local.startsWith(root + sep) || !existsSync(local)) { failed.push(`${f.path}: not in the copy`); continue; }
    const bytes = readFileSync(local);
    if (bytes.length !== f.size) { failed.push(`${f.path}: ${bytes.length} bytes, expected ${f.size}`); continue; }
    const { error } = await bucket.upload(f.path, bytes, { contentType: f.type, upsert: true });
    if (error) failed.push(`${f.path}: ${error.message}`);
    else done += 1;
  }
  console.log(`${done} of ${files.length} file(s) restored`);
  for (const f of failed) console.log(`  ${f}`);
  process.exit(failed.length ? 1 : 0);
} catch (e) {
  console.error((e as Error).message);
  process.exit(2);
}
