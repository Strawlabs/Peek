# Connect once: stored credentials and the ingestion runtime (Phase 1 W2)

Peek refreshes provider data on a schedule. To do that, it keeps the customer's provider key, encrypted. This document covers how the key is stored (W2.1–2.2). The scheduler, the worker and the deployment are covered in the sections added by the later W2 changes.

## Envelope encryption (W2.1)

Code: `supabase/functions/_shared/crypto/envelope.ts`, scheme `peek.envelope.v1`.

| Part | Choice |
|---|---|
| Data key (DEK) | 256 bits, new for every stored key version |
| Sealing the secret | AES-256-GCM, 96-bit random nonce, 128-bit tag |
| AAD | `peek.envelope.v1\|org\|connector\|credential id\|provider`. A ciphertext moved to another row, connector or tenant does not open. |
| Wrapping the DEK | RSA-OAEP-3072 with SHA-256 for OAEP and MGF1, no label |
| Key-encryption key (KEK), production | Google Cloud KMS key, purpose `ASYMMETRIC_DECRYPT`, algorithm `RSA_DECRYPT_OAEP_3072_SHA256`. Unwrapping is `asymmetricDecrypt` with CRC32C checks on the request and the response. |
| KEK, local development | an RSA-3072 key pair from `node scripts/dev-kek.mjs`, written to git-ignored env files |

**Why asymmetric.**
- The intake function only needs the **public** half to seal a key, so it can encrypt but never decrypt.
- Decryption needs `cloudkms.cryptoKeyVersions.useToDecrypt`. Only the ingestion worker's service account is granted it.
- A database dump, a leaked service-role key or a compromised edge function exposes ciphertext only.

**Plan change.** The plan's local adapter was Supabase Vault. We dropped it because Vault's root key sits with the database, and intake would no longer be encrypt-only. The local key pair keeps a single code path for local and production.

`kek_ref` names the key: `gcpkms:projects/…/cryptoKeyVersions/N` or `local:<id>`. The intake function refuses `local:` references unless `PEEK_ALLOW_LOCAL_KEK=1`, which only local development sets.

## Storage and access (W2.2)

Migration: `20261228000000_connector_credentials.sql`.

**`connector_credential`** holds one row per key version:
- Contents: the envelope (`wrapped_dek`, `nonce`, `ciphertext`), the fingerprint, `key_sha256`, `kek_ref`, the expiry and the status (`active`, `superseded` or `revoked`).
- Access:
  - RLS is on and forced, with no policies.
  - Every privilege is revoked from `anon`, `authenticated` and **`service_role`**.
  - Only SECURITY DEFINER functions touch it, and only the worker role reads envelopes (W2.3).
- Guard trigger:
  - metadata is immutable;
  - key material can only be **shredded** (set to NULL), never replaced;
  - status only moves forward;
  - rows go only through the connector or org cascade.
- One active version per connector.

**`connector`** gains `credential_status`, `credential_version`, `credential_stored_at` and `credential_expires_at`. Members can see these; they never see key material.

**RPCs** (all audited):

| Function | Who | What |
|---|---|---|
| `credential_store` | Owner or admin who **signed in within 5 minutes** (`auth_recent(300)` reads the `amr` sign-in time, which survives token refresh) | Stores a sealed key. A different key for the same connector is a **rotation**: it must belong to the same provider organization; the previous version is superseded and kept for 24 hours, so a running sync can finish. |
| `credential_revoke` | Owner or admin, no re-sign-in needed | Shreds every version now. Data already loaded stays. |
| `credential_shred_superseded` | Scheduler only | Shreds superseded versions after 24 hours |

**The `credential-intake` edge function** has two actions.

`store`:
1. Verifies the JWT.
2. Reads owner/admin from `org_members`, never from token metadata.
3. Checks the sign-in time, and answers `reauth_required` if it is too old.
4. Probes the key with Anthropic and registers the connector.
   - For a rotation (`connector_id` given), it probes only, and checks that the new key's family and Anthropic organization match.
5. Seals the key with the public KEK and calls `credential_store`.

`revoke`: calls `credential_revoke`.

The key is never logged, stored in plaintext or returned. Intake still calls Anthropic directly to probe, so an org with an IP allowlist must also allow the edge network. Probing from the worker's static IP is a later improvement.

**UI** (Data sources → Anthropic):
- **Keep connected**, with an optional expiry date.
- A password confirmation when the sign-in is older than 5 minutes.
- Per connection: key status, **Replace key** and **Disconnect**, which destroys the stored key.

**Shared code.** The probe-and-register and sync flows moved from `anthropic-sync` into `_shared/anthropic/run.ts`, behind an `IngestPort`. The `anthropic-sync` function (supabase-js with the caller's JWT) and the ingestion worker (its own Postgres role) run the same code.

## Limits and open items

- **SSO-only users** can't confirm a password. They need to sign out and back in before storing a key.
- **Production KMS key.** Create it with `RSA_DECRYPT_OAEP_3072_SHA256`. Set its public PEM and `kek_ref` as edge-function secrets (`PEEK_CREDENTIAL_PUBLIC_KEY`, `PEEK_CREDENTIAL_KEK_REF`), and grant `useToDecrypt` only to the worker's service account. See the deployment section.
- **Key expiry is entered by the customer.** Peek doesn't yet read `expires_at` from the provider.
