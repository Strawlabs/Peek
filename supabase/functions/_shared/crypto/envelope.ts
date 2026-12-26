// Envelope encryption for provider credentials (Phase 1 W2.1).
//
// Scheme "peek.envelope.v1":
//   * a fresh 256-bit data key (DEK) per credential version;
//   * the secret is sealed with AES-256-GCM under the DEK, 96-bit random
//     nonce, with additional authenticated data (AAD) that names the org,
//     connector, credential and provider, so a ciphertext copied to another
//     row or tenant does not open;
//   * the DEK is wrapped with RSA-OAEP-3072 / SHA-256 (OAEP and MGF1, no
//     label) under the key-encryption key (KEK).
//
// Sealing needs only the KEK's PUBLIC key, so the intake function can encrypt
// but never decrypt. Opening needs the private key, which in production never
// leaves Google Cloud KMS (asymmetricDecrypt, algorithm
// RSA_DECRYPT_OAEP_3072_SHA256); only the ingestion worker's service account
// may call it. For local development a local RSA key pair stands in for KMS.
//
// Runs on Deno (edge functions, worker) and Node (tests): Web Crypto only.

export const ENVELOPE_SCHEME = 'peek.envelope.v1';
/** RSA-3072 output size: every wrapped DEK is exactly this long. */
export const WRAPPED_DEK_BYTES = 384;
export const NONCE_BYTES = 12;

const GCP_REF = /^gcpkms:(projects\/[^/]+\/locations\/[^/]+\/keyRings\/[^/]+\/cryptoKeys\/[^/]+\/cryptoKeyVersions\/[0-9]+)$/;
const LOCAL_REF = /^local:[A-Za-z0-9_.-]{1,64}$/;

/** Where the KEK lives: "gcpkms:projects/…/cryptoKeyVersions/N" or "local:<id>". */
export function kekKind(kekRef: string): 'gcpkms' | 'local' | null {
  if (GCP_REF.test(kekRef)) return 'gcpkms';
  if (LOCAL_REF.test(kekRef)) return 'local';
  return null;
}

export interface CredentialContext {
  orgId: string;
  connectorId: string;
  credentialId: string;
  provider: string;
}

export interface Envelope {
  scheme: typeof ENVELOPE_SCHEME;
  kek_ref: string;
  /** base64 */
  wrapped_dek: string;
  /** base64, 12 bytes */
  nonce: string;
  /** base64, AES-GCM output (ciphertext followed by the 16-byte tag) */
  ciphertext: string;
}

/** Unwraps a DEK. Implementations: Google Cloud KMS, or a local private key. */
export interface DekUnwrapper {
  unwrap(kekRef: string, wrappedDek: Uint8Array): Promise<Uint8Array>;
}

export class EnvelopeError extends Error {
  constructor(message: string) {
    super(message);
    this.name = 'EnvelopeError';
  }
}

/** The AAD: fixed field order, so the same context always gives the same bytes. */
export function contextAad(ctx: CredentialContext): Uint8Array {
  for (const [k, v] of Object.entries(ctx)) {
    if (typeof v !== 'string' || !v || v.includes('|')) throw new EnvelopeError(`Invalid context field ${k}`);
  }
  return new TextEncoder().encode(`${ENVELOPE_SCHEME}|${ctx.orgId}|${ctx.connectorId}|${ctx.credentialId}|${ctx.provider}`);
}

// Web Crypto takes BufferSource; Uint8Array's generic buffer type differs
// between TypeScript versions (Deno, Node), so convert in one place.
const bs = (b: Uint8Array): BufferSource => b as BufferSource;

export const toBase64 = (b: Uint8Array): string => {
  let s = '';
  for (let i = 0; i < b.length; i += 0x8000) s += String.fromCharCode(...b.subarray(i, i + 0x8000));
  return btoa(s);
};
export const fromBase64 = (s: string): Uint8Array => {
  const bin = atob(s);
  const out = new Uint8Array(bin.length);
  for (let i = 0; i < bin.length; i++) out[i] = bin.charCodeAt(i);
  return out;
};

function pemBody(pem: string, label: string): Uint8Array {
  const m = pem.match(new RegExp(`-----BEGIN ${label}-----([A-Za-z0-9+/=\\s]+)-----END ${label}-----`));
  if (!m) throw new EnvelopeError(`Expected a PEM ${label}`);
  return fromBase64(m[1].replace(/\s+/g, ''));
}

const OAEP = { name: 'RSA-OAEP', hash: 'SHA-256' } as const;

export async function importKekPublicKey(pem: string): Promise<CryptoKey> {
  const key = await crypto.subtle.importKey('spki', bs(pemBody(pem, 'PUBLIC KEY')), OAEP, false, ['encrypt']);
  const alg = key.algorithm as RsaHashedKeyAlgorithm;
  if (alg.modulusLength !== 3072) throw new EnvelopeError('The KEK must be an RSA-3072 key');
  return key;
}

/**
 * Seals a secret. Needs only the KEK public key. The caller supplies the
 * credential id, which must be the id the row is stored under.
 */
export async function sealSecret(
  secret: string, ctx: CredentialContext, kekRef: string, publicKey: CryptoKey,
): Promise<Envelope> {
  if (!kekKind(kekRef)) throw new EnvelopeError('Unknown KEK reference');
  if (!secret) throw new EnvelopeError('Nothing to seal');
  const dek = crypto.getRandomValues(new Uint8Array(32));
  const nonce = crypto.getRandomValues(new Uint8Array(NONCE_BYTES));
  try {
    const aesKey = await crypto.subtle.importKey('raw', bs(dek), 'AES-GCM', false, ['encrypt']);
    const ct = new Uint8Array(await crypto.subtle.encrypt(
      { name: 'AES-GCM', iv: bs(nonce), additionalData: bs(contextAad(ctx)), tagLength: 128 },
      aesKey, bs(new TextEncoder().encode(secret))));
    const wrapped = new Uint8Array(await crypto.subtle.encrypt(OAEP, publicKey, bs(dek)));
    if (wrapped.length !== WRAPPED_DEK_BYTES) throw new EnvelopeError('Unexpected wrapped key size');
    return { scheme: ENVELOPE_SCHEME, kek_ref: kekRef, wrapped_dek: toBase64(wrapped), nonce: toBase64(nonce), ciphertext: toBase64(ct) };
  } finally {
    dek.fill(0);
  }
}

/** Opens an envelope. Any tampering, or a different context, fails. */
export async function openSecret(env: Envelope, ctx: CredentialContext, unwrapper: DekUnwrapper): Promise<string> {
  if (env.scheme !== ENVELOPE_SCHEME) throw new EnvelopeError('Unknown envelope scheme');
  const wrapped = fromBase64(env.wrapped_dek);
  const nonce = fromBase64(env.nonce);
  if (wrapped.length !== WRAPPED_DEK_BYTES || nonce.length !== NONCE_BYTES) throw new EnvelopeError('Malformed envelope');
  const dek = await unwrapper.unwrap(env.kek_ref, wrapped);
  try {
    if (dek.length !== 32) throw new EnvelopeError('Unwrapped key has the wrong size');
    const aesKey = await crypto.subtle.importKey('raw', bs(dek), 'AES-GCM', false, ['decrypt']);
    const pt = await crypto.subtle.decrypt(
      { name: 'AES-GCM', iv: bs(nonce), additionalData: bs(contextAad(ctx)), tagLength: 128 }, aesKey, bs(fromBase64(env.ciphertext)));
    return new TextDecoder().decode(pt);
  } catch (e) {
    if (e instanceof EnvelopeError) throw e;
    throw new EnvelopeError('The credential does not open in this context');
  } finally {
    dek.fill(0);
  }
}

// ---------------------------------------------------------------------------
// Unwrappers
// ---------------------------------------------------------------------------

/** Local development only: the KEK private key is held in the worker's environment. */
export class LocalUnwrapper implements DekUnwrapper {
  private readonly kekRef: string;
  private readonly key: CryptoKey;
  private constructor(kekRef: string, key: CryptoKey) {
    this.kekRef = kekRef;
    this.key = key;
  }

  static async fromPem(kekRef: string, pkcs8Pem: string): Promise<LocalUnwrapper> {
    if (kekKind(kekRef) !== 'local') throw new EnvelopeError('LocalUnwrapper needs a local: KEK reference');
    const key = await crypto.subtle.importKey('pkcs8', bs(pemBody(pkcs8Pem, 'PRIVATE KEY')), OAEP, false, ['decrypt']);
    return new LocalUnwrapper(kekRef, key);
  }

  async unwrap(kekRef: string, wrappedDek: Uint8Array): Promise<Uint8Array> {
    if (kekRef !== this.kekRef) throw new EnvelopeError('No local key for this KEK reference');
    try {
      return new Uint8Array(await crypto.subtle.decrypt(OAEP, this.key, bs(wrappedDek)));
    } catch {
      throw new EnvelopeError('The data key does not unwrap');
    }
  }
}

/** CRC32C (Castagnoli), used by Cloud KMS to check request and response integrity. */
const CRC32C_TABLE = (() => {
  const t = new Uint32Array(256);
  for (let i = 0; i < 256; i++) {
    let c = i;
    for (let k = 0; k < 8; k++) c = c & 1 ? 0x82f63b78 ^ (c >>> 1) : c >>> 1;
    t[i] = c >>> 0;
  }
  return t;
})();
export function crc32c(data: Uint8Array): number {
  let c = 0xffffffff;
  for (const b of data) c = CRC32C_TABLE[(c ^ b) & 0xff] ^ (c >>> 8);
  return (c ^ 0xffffffff) >>> 0;
}

export interface GcpKmsOptions {
  /** Returns an OAuth access token for the worker's service account. */
  accessToken: () => Promise<string>;
  fetchImpl?: typeof fetch;
  endpoint?: string;
}

/** Access token from the Cloud Run metadata server (only reachable inside Google Cloud). */
export function metadataServerToken(fetchImpl: typeof fetch = fetch): () => Promise<string> {
  let cached: { token: string; until: number } | null = null;
  return async () => {
    if (cached && Date.now() < cached.until) return cached.token;
    const res = await fetchImpl('http://metadata.google.internal/computeMetadata/v1/instance/service-accounts/default/token',
      { headers: { 'Metadata-Flavor': 'Google' } });
    if (!res.ok) throw new EnvelopeError(`Metadata server returned ${res.status}`);
    const body = await res.json() as { access_token?: string; expires_in?: number };
    if (!body.access_token) throw new EnvelopeError('Metadata server returned no token');
    // Refresh a minute early.
    cached = { token: body.access_token, until: Date.now() + Math.max(0, (body.expires_in ?? 0) - 60) * 1000 };
    return cached.token;
  };
}

/** Google Cloud KMS asymmetricDecrypt (key purpose ASYMMETRIC_DECRYPT, RSA_DECRYPT_OAEP_3072_SHA256). */
export class GcpKmsUnwrapper implements DekUnwrapper {
  private readonly opts: GcpKmsOptions;
  constructor(opts: GcpKmsOptions) {
    this.opts = opts;
  }

  async unwrap(kekRef: string, wrappedDek: Uint8Array): Promise<Uint8Array> {
    const m = kekRef.match(GCP_REF);
    if (!m) throw new EnvelopeError('GcpKmsUnwrapper needs a gcpkms: KEK reference');
    const fetchImpl = this.opts.fetchImpl ?? fetch;
    const res = await fetchImpl(`${this.opts.endpoint ?? 'https://cloudkms.googleapis.com'}/v1/${m[1]}:asymmetricDecrypt`, {
      method: 'POST',
      headers: { Authorization: `Bearer ${await this.opts.accessToken()}`, 'Content-Type': 'application/json' },
      body: JSON.stringify({ ciphertext: toBase64(wrappedDek), ciphertextCrc32c: String(crc32c(wrappedDek)) }),
    });
    if (!res.ok) throw new EnvelopeError(`Cloud KMS returned ${res.status}`);
    const body = await res.json() as { plaintext?: string; plaintextCrc32c?: string; verifiedCiphertextCrc32c?: boolean };
    if (body.verifiedCiphertextCrc32c !== true) throw new EnvelopeError('Cloud KMS did not verify the request checksum');
    if (!body.plaintext) throw new EnvelopeError('Cloud KMS returned no plaintext');
    const dek = fromBase64(body.plaintext);
    if (String(crc32c(dek)) !== body.plaintextCrc32c) {
      dek.fill(0);
      throw new EnvelopeError('Cloud KMS response failed its checksum');
    }
    return dek;
  }
}
