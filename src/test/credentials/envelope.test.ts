// @vitest-environment node
import { describe, expect, it } from 'vitest';
import {
  ENVELOPE_SCHEME, EnvelopeError, GcpKmsUnwrapper, LocalUnwrapper, crc32c, fromBase64, importKekPublicKey, kekKind,
  openSecret, sealSecret, toBase64, type CredentialContext, type DekUnwrapper,
} from '../../../supabase/functions/_shared/crypto/envelope.ts';

const pem = (label: string, der: ArrayBuffer) =>
  `-----BEGIN ${label}-----\n${toBase64(new Uint8Array(der)).replace(/(.{64})/g, '$1\n')}\n-----END ${label}-----\n`;

async function keyPair(bits = 3072) {
  const kp = await crypto.subtle.generateKey(
    { name: 'RSA-OAEP', modulusLength: bits, publicExponent: new Uint8Array([1, 0, 1]), hash: 'SHA-256' }, true, ['encrypt', 'decrypt']);
  return {
    pub: pem('PUBLIC KEY', await crypto.subtle.exportKey('spki', kp.publicKey)),
    priv: pem('PRIVATE KEY', await crypto.subtle.exportKey('pkcs8', kp.privateKey)),
  };
}

const CTX: CredentialContext = { orgId: 'org_a', connectorId: 'c1', credentialId: 'k1', provider: 'anthropic' };
const SECRET = 'sk-ant-admin01-test';

describe('credential envelope', async () => {
  const kp = await keyPair();
  const pub = await importKekPublicKey(kp.pub);
  const local = await LocalUnwrapper.fromPem('local:dev', kp.priv);

  it('round-trips, with a fresh data key and nonce every time', async () => {
    const a = await sealSecret(SECRET, CTX, 'local:dev', pub);
    const b = await sealSecret(SECRET, CTX, 'local:dev', pub);
    expect(a.scheme).toBe(ENVELOPE_SCHEME);
    expect(fromBase64(a.wrapped_dek)).toHaveLength(384);
    expect(fromBase64(a.nonce)).toHaveLength(12);
    expect(a.ciphertext).not.toBe(b.ciphertext);
    expect(a.wrapped_dek).not.toBe(b.wrapped_dek);
    expect(JSON.stringify(a)).not.toContain(SECRET);
    expect(await openSecret(a, CTX, local)).toBe(SECRET);
  });

  it('does not open under another org, connector, credential or provider', async () => {
    const env = await sealSecret(SECRET, CTX, 'local:dev', pub);
    for (const other of [{ orgId: 'org_b' }, { connectorId: 'c2' }, { credentialId: 'k2' }, { provider: 'openai' }]) {
      await expect(openSecret(env, { ...CTX, ...other }, local)).rejects.toThrow(EnvelopeError);
    }
  });

  it('detects tampering with the ciphertext, nonce or wrapped key', async () => {
    const env = await sealSecret(SECRET, CTX, 'local:dev', pub);
    const flip = (b64: string, i: number) => { const b = fromBase64(b64); b[i] ^= 1; return toBase64(b); };
    await expect(openSecret({ ...env, ciphertext: flip(env.ciphertext, 0) }, CTX, local)).rejects.toThrow(EnvelopeError);
    await expect(openSecret({ ...env, ciphertext: flip(env.ciphertext, fromBase64(env.ciphertext).length - 1) }, CTX, local)).rejects.toThrow(EnvelopeError);
    await expect(openSecret({ ...env, nonce: flip(env.nonce, 3) }, CTX, local)).rejects.toThrow(EnvelopeError);
    await expect(openSecret({ ...env, wrapped_dek: flip(env.wrapped_dek, 10) }, CTX, local)).rejects.toThrow(EnvelopeError);
  });

  it('does not open with another KEK', async () => {
    const env = await sealSecret(SECRET, CTX, 'local:dev', pub);
    const other = await LocalUnwrapper.fromPem('local:dev', (await keyPair()).priv);
    await expect(openSecret(env, CTX, other)).rejects.toThrow(EnvelopeError);
    const renamed = await LocalUnwrapper.fromPem('local:other', kp.priv);
    await expect(openSecret(env, CTX, renamed)).rejects.toThrow('No local key');
  });

  it('accepts only RSA-3072 KEKs and known KEK references', async () => {
    await expect(importKekPublicKey((await keyPair(2048)).pub)).rejects.toThrow('RSA-3072');
    await expect(sealSecret(SECRET, CTX, 'aws:arn', pub)).rejects.toThrow('Unknown KEK');
    expect(kekKind('gcpkms:projects/p/locations/europe-west2/keyRings/r/cryptoKeys/k/cryptoKeyVersions/3')).toBe('gcpkms');
    expect(kekKind('gcpkms:projects/p/locations/l/keyRings/r/cryptoKeys/k')).toBeNull();
    expect(kekKind('local:dev')).toBe('local');
    await expect(sealSecret(SECRET, { ...CTX, orgId: 'a|b' }, 'local:dev', pub)).rejects.toThrow('Invalid context');
  });

  it('computes CRC32C (Castagnoli)', () => {
    expect(crc32c(new TextEncoder().encode('123456789'))).toBe(0xe3069283);
    expect(crc32c(new Uint8Array())).toBe(0);
  });

  it('unwraps through Cloud KMS asymmetricDecrypt and checks both checksums', async () => {
    const der = fromBase64(kp.priv.replace(/-----[A-Z ]+-----|\s/g, ''));
    const privateKey = await crypto.subtle.importKey('pkcs8', der as BufferSource, { name: 'RSA-OAEP', hash: 'SHA-256' }, false, ['decrypt']);
    const ref = 'gcpkms:projects/p/locations/l/keyRings/r/cryptoKeys/k/cryptoKeyVersions/1';
    const env = await sealSecret(SECRET, CTX, ref, pub);
    const calls: Array<{ url: string; body: Record<string, string>; auth: string | null }> = [];
    let corrupt = false;
    const fakeKms: typeof fetch = async (input, init) => {
      const body = JSON.parse(String(init?.body));
      calls.push({ url: String(input), body, auth: new Headers(init?.headers).get('Authorization') });
      const wrapped = fromBase64(body.ciphertext);
      const ok = String(crc32c(wrapped)) === body.ciphertextCrc32c;
      const dek = new Uint8Array(await crypto.subtle.decrypt({ name: 'RSA-OAEP' }, privateKey, wrapped as BufferSource));
      return new Response(JSON.stringify({ plaintext: toBase64(dek), plaintextCrc32c: String(crc32c(dek) + (corrupt ? 1 : 0)), verifiedCiphertextCrc32c: ok }));
    };
    const kms: DekUnwrapper = new GcpKmsUnwrapper({ accessToken: async () => 'tok', fetchImpl: fakeKms });
    expect(await openSecret(env, CTX, kms)).toBe(SECRET);
    expect(calls[0].url).toBe('https://cloudkms.googleapis.com/v1/projects/p/locations/l/keyRings/r/cryptoKeys/k/cryptoKeyVersions/1:asymmetricDecrypt');
    expect(calls[0].auth).toBe('Bearer tok');
    corrupt = true;
    await expect(openSecret(env, CTX, kms)).rejects.toThrow('checksum');
  });
});
