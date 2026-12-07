#!/usr/bin/env node
// Local development only: creates an RSA-3072 key-encryption key pair that
// stands in for Cloud KMS, so stored provider keys can be sealed by the
// credential-intake function and opened by a local ingestion worker.
//
//   node scripts/dev-kek.mjs          writes the keys if they are missing
//   node scripts/dev-kek.mjs --force  replaces them (stored keys stop opening)
//
// Writes two git-ignored files:
//   supabase/functions/.env               public key (+ PEEK_ALLOW_LOCAL_KEK=1)
//   services/ingestion-worker/.env.local  private key
// Never use these keys outside your machine. Production uses Cloud KMS.
import { generateKeyPairSync } from 'node:crypto';
import { existsSync, mkdirSync, readFileSync, writeFileSync } from 'node:fs';
import { dirname, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';

const root = resolve(dirname(fileURLToPath(import.meta.url)), '..');
const fnEnv = resolve(root, 'supabase/functions/.env');
const workerEnv = resolve(root, 'services/ingestion-worker/.env.local');
const force = process.argv.includes('--force');
const REF = 'local:dev';

const read = (p) => (existsSync(p) ? readFileSync(p, 'utf8') : '');
if (!force && read(fnEnv).includes('PEEK_CREDENTIAL_PUBLIC_KEY=') && read(workerEnv).includes('PEEK_LOCAL_KEK_PRIVATE_KEY=')) {
  console.log('Local KEK already present (use --force to replace it).');
  process.exit(0);
}

const { publicKey, privateKey } = generateKeyPairSync('rsa', {
  modulusLength: 3072,
  publicKeyEncoding: { type: 'spki', format: 'pem' },
  privateKeyEncoding: { type: 'pkcs8', format: 'pem' },
});
const oneLine = (pem) => `"${pem.trim().replace(/\n/g, '\\n')}"`;

/** Replaces or appends KEY=value lines, keeping everything else. */
function upsert(path, values) {
  let text = read(path);
  for (const [k, v] of Object.entries(values)) {
    const line = `${k}=${v}`;
    const re = new RegExp(`^${k}=.*$`, 'm');
    text = re.test(text) ? text.replace(re, line) : `${text}${text && !text.endsWith('\n') ? '\n' : ''}${line}\n`;
  }
  mkdirSync(dirname(path), { recursive: true });
  writeFileSync(path, text, { mode: 0o600 });
}

upsert(fnEnv, {
  PEEK_CREDENTIAL_KEK_REF: REF,
  PEEK_CREDENTIAL_PUBLIC_KEY: oneLine(publicKey),
  PEEK_ALLOW_LOCAL_KEK: '1',
});
upsert(workerEnv, {
  PEEK_KEK_REF: REF,
  PEEK_LOCAL_KEK_PRIVATE_KEY: oneLine(privateKey),
});
console.log(`Wrote a local KEK (${REF}) to supabase/functions/.env and services/ingestion-worker/.env.local.`);
console.log('Restart `supabase functions serve` to pick it up.');
